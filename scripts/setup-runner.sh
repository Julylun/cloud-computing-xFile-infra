#!/usr/bin/env bash
# ==============================================================================
# Script: setup-runner.sh
# Purpose: Automate GitHub Actions Self-Hosted Runner setup on Linux VPS
#          (Supports Arch Linux, Debian/Ubuntu, Fedora/RHEL/Rocky/Alma, openSUSE)
# Target Repo: Julylun/cloud-computing-xFile-infra
# Usage: ./scripts/setup-runner.sh <GITHUB_RUNNER_TOKEN> [RUNNER_NAME]
# ==============================================================================
set -euo pipefail

RUNNER_TOKEN="${1:-}"
RUNNER_NAME="${2:-vps-self-hosted-runner}"
DEFAULT_RUNNER_VERSION="2.322.0"
REPO_URL="https://github.com/Julylun/cloud-computing-xFile-infra"
RUNNER_DIR="${HOME}/actions-runner"

if [ -z "$RUNNER_TOKEN" ]; then
  echo "❌ Error: Runner token is required."
  echo "Usage: ./scripts/setup-runner.sh <GITHUB_RUNNER_TOKEN> [RUNNER_NAME]"
  echo "Get your runner registration token from:"
  echo "  https://github.com/Julylun/cloud-computing-xFile-infra/settings/actions/runners/new"
  exit 1
fi

if [ "$(id -u)" -eq 0 ] && [ "${RUNNER_ALLOW_RUNASROOT:-0}" != "1" ]; then
  echo "❌ Không nên chạy trực tiếp bằng root. Hãy chạy bằng user thường có quyền sudo:"
  echo "   ./scripts/setup-runner.sh <TOKEN> ${RUNNER_NAME}"
  echo "   (Nếu bắt buộc chạy bằng root, đặt RUNNER_ALLOW_RUNASROOT=1 trước lệnh.)"
  exit 1
fi

# Detect Linux distribution & package manager
DISTRO_NAME="Unknown Linux"
if [ -f /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  DISTRO_NAME="${PRETTY_NAME:-${ID:-unknown}}"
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
fi

echo "=================================================="
echo "🤖 Setting up GitHub Self-Hosted Runner"
echo "OS:     ${DISTRO_NAME} (${PKG_MGR:-manual})"
echo "Repo:   ${REPO_URL}"
echo "Name:   ${RUNNER_NAME}"
echo "Dir:    ${RUNNER_DIR}"
echo "=================================================="

# Install runtime dependencies required by GitHub Actions Runner (.NET / ICU / curl / tar / git)
echo "📦 Ensuring runner runtime dependencies are installed..."
case "$PKG_MGR" in
  pacman)
    # Arch Linux requires 'icu' for .NET Runner.Listener.
    # Tránh 'pacman -Sy <pkg>' (partial upgrade); dùng '-S --needed' và yêu cầu 'pacman -Syu' nếu DB cũ.
    if ! sudo pacman -S --noconfirm --needed curl tar git icu krb5 zlib openssl; then
      echo "❌ Cài gói bằng pacman thất bại (có thể database gói đang cũ)."
      echo "👉 Hãy chạy 'sudo pacman -Syu && sudo reboot' rồi chạy lại setup-runner.sh."
      exit 1
    fi
    ;;
  apt)
    sudo apt-get update -y
    sudo apt-get install -y curl tar git ca-certificates libkrb5-3 zlib1g
    ;;
  dnf)
    sudo dnf install -y curl tar git libicu krb5-libs zlib openssl-libs
    ;;
  yum)
    sudo yum install -y curl tar git libicu krb5-libs zlib openssl-libs
    ;;
  zypper)
    sudo zypper --non-interactive install curl tar git libicu krb5 libz1
    ;;
  *)
    echo "⚠️ Unknown package manager; assuming curl, tar, git, and libicu are already installed."
    ;;
esac

# Ensure user is in docker group
if getent group docker >/dev/null 2>&1; then
  if ! id -nG "$USER" | grep -qw "docker"; then
    echo "🐳 Adding $USER to docker group..."
    sudo usermod -aG docker "$USER" || true
  fi
else
  echo "⚠️ Docker group not found. Make sure Docker Engine is installed and running."
fi

# Ensure Docker daemon is enabled and started
if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files docker.service >/dev/null 2>&1; then
  sudo systemctl enable --now docker || true
fi

mkdir -p "${RUNNER_DIR}"
cd "${RUNNER_DIR}"

# Detect CPU architecture
ARCH=$(uname -m)
case "$ARCH" in
  x86_64|amd64)
    PKG_ARCH="x64"
    ;;
  aarch64|arm64)
    PKG_ARCH="arm64"
    ;;
  armv7l)
    PKG_ARCH="arm"
    ;;
  *)
    echo "❌ Unsupported architecture: ${ARCH}"
    exit 1
    ;;
esac

# Fetch latest actions/runner release version (fallback to DEFAULT_RUNNER_VERSION)
LATEST_TAG=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest 2>/dev/null \
  | grep -m1 '"tag_name"' \
  | sed -E 's/.*"v?([^"]+)".*/\1/' || true)
RUNNER_VERSION="${LATEST_TAG:-$DEFAULT_RUNNER_VERSION}"
RUNNER_TAR="actions-runner-linux-${PKG_ARCH}-${RUNNER_VERSION}.tar.gz"

if [ ! -f "$RUNNER_TAR" ]; then
  echo "📥 Downloading GitHub Actions Runner v${RUNNER_VERSION} (${PKG_ARCH})..."
  curl -fsSL -o "$RUNNER_TAR" "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${RUNNER_TAR}"
  tar xzf "./${RUNNER_TAR}"
fi

# On Debian/Ubuntu/RHEL, also run official dependency helper if available (Arch already installed icu above)
if [ "$PKG_MGR" = "apt" ] || [ "$PKG_MGR" = "dnf" ] || [ "$PKG_MGR" = "yum" ]; then
  if [ -x ./bin/installdependencies.sh ]; then
    sudo ./bin/installdependencies.sh || true
  fi
fi

echo "⚙️ Configuring runner with GitHub..."
./config.sh \
  --url "${REPO_URL}" \
  --token "${RUNNER_TOKEN}" \
  --name "${RUNNER_NAME}" \
  --labels "self-hosted,linux,${PKG_ARCH}" \
  --work "_work" \
  --unattended \
  --replace

echo "🚀 Installing runner as systemd service..."
sudo ./svc.sh stop 2>/dev/null || true
sudo ./svc.sh uninstall 2>/dev/null || true
sudo ./svc.sh install "$USER"
sudo ./svc.sh start
sudo ./svc.sh status --no-pager || sudo ./svc.sh status || true

echo "=================================================="
echo "🎉 Self-Hosted Runner is active and listening for CD jobs!"
echo "=================================================="
