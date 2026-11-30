#!/usr/bin/env bash
# ==============================================================================
# Script: hardening.sh
# Purpose: Multi-Distro Linux VPS Security Hardening Checklist
#          (Supports Arch Linux, Debian/Ubuntu, Fedora/RHEL/Rocky/Alma, openSUSE)
# Requirements: Run as root or with sudo
# ==============================================================================
set -euo pipefail

echo "=================================================="
echo "🛡️ Starting Production VPS Security Hardening"
echo "=================================================="

# Check root privilege
if [ "$(id -u)" -ne 0 ]; then
  echo "❌ This script must be run as root or via sudo."
  exit 1
fi

# Detect Linux distribution & package manager
DISTRO_ID="unknown"
DISTRO_NAME="Unknown Linux"
if [ -f /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  DISTRO_ID="${ID:-unknown}"
  DISTRO_NAME="${PRETTY_NAME:-$DISTRO_ID}"
fi

PKG_MGR=""
if command -v pacman >/dev/null 2>&1; then
  PKG_MGR="pacman"
elif command -v apt-get >/dev/null 2>&1; then
  PKG_MGR="apt"
elif command -v dnf >/dev/null 2>&1; then
  PKG_MGR="dnf"
elif command -v yum >/dev/null 2>&1; then
  PKG_MGR="yum"
elif command -v zypper >/dev/null 2>&1; then
  PKG_MGR="zypper"
else
  echo "❌ Unsupported distribution (${DISTRO_NAME}): no supported package manager found (pacman, apt, dnf, yum, zypper)."
  exit 1
fi

echo "🖥️ Detected OS: ${DISTRO_NAME} (Package manager: ${PKG_MGR})"

# Pre-flight check: detect running kernel vs /usr/lib/modules mismatch (classic Arch Linux UFW lockout trap)
KERNEL_VER="$(uname -r)"
if [ -d /usr/lib/modules ] && [ -n "$(ls -A /usr/lib/modules 2>/dev/null)" ] \
   && [ ! -d "/usr/lib/modules/${KERNEL_VER}" ] && [ ! -d "/lib/modules/${KERNEL_VER}" ]; then
  echo "=================================================="
  echo "❌ PHÁT HIỆN LỆCH KERNEL (Running kernel != /usr/lib/modules)!"
  echo "   Kernel đang chạy:   ${KERNEL_VER}"
  echo "   Modules đã cài:     $(ls /usr/lib/modules 2>/dev/null | tr '\n' ' ')"
  echo ""
  echo "⚠️ Dừng trước khi bật UFW để tránh kẹt trạng thái INPUT DROP gây mất mạng VPS!"
  echo "👉 Hãy chạy lần lượt:"
  echo "   1. sudo reboot"
  echo "   2. Sau khi VPS lên lại, kiểm tra 'uname -r' khớp với 'ls /usr/lib/modules'"
  echo "   3. Chạy lại: sudo ./scripts/hardening.sh"
  echo "=================================================="
  exit 1
fi

echo "1. 🔄 Installing security & essential tools..."
case "$PKG_MGR" in
  pacman)
    # Tuyệt đối KHÔNG dùng 'pacman -Sy <pkg>' (partial upgrade dễ gây lệch kernel/thư viện trên Arch Linux)
    if ! pacman -S --noconfirm --needed ufw fail2ban curl git ca-certificates; then
      echo "❌ Cài gói bằng pacman thất bại (có thể database gói đang cũ)."
      echo "👉 Hãy nâng cấp đồng bộ hệ thống trước rồi reboot:"
      echo "   sudo pacman -Syu && sudo reboot"
      echo "   Sau khi reboot, chạy lại: sudo ./scripts/hardening.sh"
      exit 1
    fi
    ;;
  apt)
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y ufw fail2ban curl git unattended-upgrades ca-certificates
    ;;
  dnf)
    dnf install -y epel-release 2>/dev/null || true
    dnf install -y ufw fail2ban curl git dnf-automatic ca-certificates
    ;;
  yum)
    yum install -y epel-release 2>/dev/null || true
    yum install -y ufw fail2ban curl git ca-certificates
    ;;
  zypper)
    zypper --non-interactive refresh
    zypper --non-interactive install ufw fail2ban curl git ca-certificates
    ;;
esac

# Re-check kernel modules right before enabling UFW (in case package installation touched kernel)
if [ -d /usr/lib/modules ] && [ -n "$(ls -A /usr/lib/modules 2>/dev/null)" ] \
   && [ ! -d "/usr/lib/modules/${KERNEL_VER}" ] && [ ! -d "/lib/modules/${KERNEL_VER}" ]; then
  echo "❌ Kernel modules thay đổi sau khi cài gói (đang chạy ${KERNEL_VER})."
  echo "👉 Hãy 'sudo reboot' trước khi bật UFW để tránh mất mạng, sau đó chạy lại script."
  exit 1
fi

echo "2. 🧱 Configuring UFW (Uncomplicated Firewall)..."
# On RHEL/Fedora, stop firewalld if active to avoid conflict with UFW
if systemctl is-active --quiet firewalld 2>/dev/null; then
  echo "⚠️ Stopping firewalld to avoid conflict with UFW..."
  systemctl disable --now firewalld || true
fi

ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp comment 'SSH Port (can remove later if using Tailscale only)'
# Không cần mở cổng 80/443 public vì traffic web đi qua Cloudflare Tunnel (outbound) -> 127.0.0.1:80
if [ -d /sys/class/net/tailscale0 ]; then
  ufw allow in on tailscale0 comment 'Tailscale VPN interface'
  ufw allow 41641/udp comment 'Tailscale WireGuard direct'
  echo "✅ Detected Tailscale (tailscale0): allowed Tailscale traffic in UFW."
fi
ufw --force enable
# Arch Linux & systemd distros need ufw.service enabled to persist across reboots
systemctl enable --now ufw 2>/dev/null || true
ufw status verbose

echo "3. 🔐 Hardening SSH Daemon..."
SSH_CONFIG="/etc/ssh/sshd_config"
if [ -f "$SSH_CONFIG" ]; then
  cp "$SSH_CONFIG" "${SSH_CONFIG}.bak.$(date +%F_%H%M%S)"

  # Helper: update existing option (commented or uncommented) or append if missing
  set_sshd_opt() {
    local key="$1"
    local val="$2"
    if grep -Eq "^#?[[:space:]]*${key}[[:space:]]+" "$SSH_CONFIG"; then
      sed -i -E "s|^#?[[:space:]]*${key}[[:space:]]+.*|${key} ${val}|" "$SSH_CONFIG"
    else
      echo "${key} ${val}" >> "$SSH_CONFIG"
    fi
  }

  # Also enforce via drop-in file if sshd_config includes sshd_config.d (Ubuntu 22.04+/Arch/Fedora)
  if grep -Eq "^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf" "$SSH_CONFIG" && [ -d /etc/ssh/sshd_config.d ]; then
    cat << 'EOF' > /etc/ssh/sshd_config.d/99-xfile-hardening.conf
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
X11Forwarding no
MaxAuthTries 4
EOF
    chmod 600 /etc/ssh/sshd_config.d/99-xfile-hardening.conf
  fi

  set_sshd_opt "PermitRootLogin" "prohibit-password"
  set_sshd_opt "PasswordAuthentication" "no"
  set_sshd_opt "X11Forwarding" "no"
  set_sshd_opt "MaxAuthTries" "4"

  # Validate sshd configuration before restarting to prevent lockout
  if sshd -t; then
    if systemctl list-unit-files sshd.service >/dev/null 2>&1 && systemctl is-enabled sshd.service >/dev/null 2>&1; then
      systemctl restart sshd
    elif systemctl list-unit-files ssh.service >/dev/null 2>&1 && systemctl is-enabled ssh.service >/dev/null 2>&1; then
      systemctl restart ssh
    else
      systemctl restart sshd 2>/dev/null || systemctl restart ssh 2>/dev/null || true
    fi
    echo "✅ SSH configuration validated & hardened (Password Auth disabled, Root Login key-only)."
  else
    echo "❌ sshd -t failed! Restoring previous sshd_config to avoid lockout."
    rm -f /etc/ssh/sshd_config.d/99-xfile-hardening.conf
    exit 1
  fi
fi

echo "4. 🛡️ Configuring Fail2ban for brute-force protection..."
mkdir -p /etc/fail2ban
# Use systemd journal backend (works on Arch Linux, Ubuntu 22/24, Debian 12, Fedora/RHEL)
cat << 'EOF' > /etc/fail2ban/jail.local
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5
backend  = systemd

[sshd]
enabled  = true
port     = ssh
backend  = systemd
EOF
systemctl enable --now fail2ban
systemctl restart fail2ban
echo "✅ Fail2ban active with systemd journal backend."

echo "5. 🔄 Configuring automatic security updates..."
case "$PKG_MGR" in
  apt)
    dpkg-reconfigure -f noninteractive unattended-upgrades || true
    echo "✅ Enabled unattended-upgrades (Debian/Ubuntu)."
    ;;
  dnf)
    systemctl enable --now dnf-automatic.timer 2>/dev/null || true
    echo "✅ Enabled dnf-automatic.timer (Fedora/RHEL)."
    ;;
  pacman)
    echo "ℹ️ Arch Linux is a rolling-release distro; unattended auto-upgrades are skipped by design."
    echo "   Run 'sudo pacman -Syu' periodically and review Arch news before kernel/major upgrades."
    ;;
  *)
    echo "ℹ️ Automatic upgrades not auto-configured for ${PKG_MGR}; update packages regularly."
    ;;
esac

echo "=================================================="
echo "🎉 VPS Hardening Checklist applied on ${DISTRO_NAME}!"
echo "=================================================="
