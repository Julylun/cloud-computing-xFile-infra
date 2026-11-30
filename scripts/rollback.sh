#!/usr/bin/env bash
# ==============================================================================
# Script: rollback.sh
# Purpose: Instant rollback to a previous known working image tag
#          (Multi-distro portable: Arch, Debian/Ubuntu, Fedora/RHEL, Alpine)
# Usage: ./scripts/rollback.sh <backend|frontend> [rollback-tag]
# ==============================================================================
set -euo pipefail

SERVICE="${1:-backend}"
TAG="${2:-}"
DEPLOY_DIR="${DEPLOY_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "${DEPLOY_DIR}"
STATE_FILE=".deploy_state"

# Detect Docker Compose command (supports both Compose v2 plugin and standalone docker-compose)
if docker compose version >/dev/null 2>&1; then
  dc() { docker compose "$@"; }
elif command -v docker-compose >/dev/null 2>&1; then
  dc() { docker-compose "$@"; }
else
  echo "❌ Error: Neither 'docker compose' nor 'docker-compose' was found."
  exit 1
fi

# Portable KEY=VALUE updater (avoids GNU/BusyBox/BSD sed -i incompatibilities)
set_kv() {
  local file="$1"
  local key="$2"
  local val="$3"
  local tmp="${file}.tmp.$$"

  if [ -f "$file" ] && grep -q "^${key}=" "$file"; then
    awk -v k="$key" -v v="$val" '
      index($0, k "=") == 1 { print k "=" v; next }
      { print }
    ' "$file" > "$tmp" && mv "$tmp" "$file"
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
}

echo "=================================================="
echo "⏪ [Rollback] Service: ${SERVICE}"
echo "📂 [Dir]:  ${DEPLOY_DIR}"
echo "📅 [Time]: $(date '+%Y-%m-%d %H:%M:%S')"
echo "=================================================="

if [ ! -f .env ]; then
  echo "❌ Error: ${DEPLOY_DIR}/.env not found."
  exit 1
fi

VAR_NAME="$(printf '%s' "$SERVICE" | tr '[:lower:]' '[:upper:]')_TAG"

if [ -z "$TAG" ]; then
  if [ -f "$STATE_FILE" ]; then
    TAG=$(grep "^PREV_${VAR_NAME}=" "$STATE_FILE" 2>/dev/null | cut -d'=' -f2- || echo "")
  fi
fi

if [ -z "$TAG" ]; then
  TAG="latest"
  echo "⚠️ Không tìm thấy tag trước đó trong ${STATE_FILE}. Mặc định rollback về: ${TAG}"
else
  echo "🎯 Khôi phục về tag: ${TAG}"
fi

set_kv ".env" "${VAR_NAME}" "${TAG}"

# Update state file to reflect current rolled-back version
if [ -f "$STATE_FILE" ]; then
  set_kv "${STATE_FILE}" "${VAR_NAME}" "${TAG}"
fi

echo "📥 Pulling rollback image ${SERVICE}:${TAG}..."
dc pull "$SERVICE" || true

echo "🔄 Recreating container with rollback version..."
dc up -d --no-deps "$SERVICE"

echo "🩺 Verifying container status..."
sleep 5
dc ps "$SERVICE"

echo "=================================================="
echo "✅ Rollback completed for ${SERVICE} to tag ${TAG}!"
echo "=================================================="
