#!/usr/bin/env bash
# ==============================================================================
# Script: deploy.sh
# Purpose: Zero-downtime rolling deployment with automatic healthcheck & rollback
#          (Multi-distro portable: Arch, Debian/Ubuntu, Fedora/RHEL, Alpine)
# Usage: ./scripts/deploy.sh <backend|frontend|all> [image-tag]
# ==============================================================================
set -euo pipefail

SERVICE="${1:-all}"
TAG="${2:-latest}"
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
echo "🚀 [Deploy] Service: ${SERVICE} | Tag: ${TAG}"
echo "📂 [Dir]:  ${DEPLOY_DIR}"
echo "📅 [Time]: $(date '+%Y-%m-%d %H:%M:%S')"
echo "=================================================="

# Ensure .env exists in persistent deploy directory
if [ ! -f .env ]; then
  echo "❌ Error: ${DEPLOY_DIR}/.env not found."
  echo "👉 Hãy tạo file cấu hình thật trước khi deploy:"
  echo "   cp ${DEPLOY_DIR}/.env.example ${DEPLOY_DIR}/.env && nano ${DEPLOY_DIR}/.env"
  exit 1
fi

# Create state file if not existing
touch "${STATE_FILE}"

# Function to update tag in .env & state file
update_env_tag() {
  local svc="$1"
  local new_tag="$2"
  local var_name
  var_name="$(printf '%s' "$svc" | tr '[:lower:]' '[:upper:]')_TAG"

  # Find current active tag before overwrite
  local prev_tag
  prev_tag=$(grep "^${var_name}=" "${STATE_FILE}" 2>/dev/null | cut -d'=' -f2- || true)
  if [ -z "$prev_tag" ]; then
    prev_tag=$(grep "^${var_name}=" .env 2>/dev/null | cut -d'=' -f2- || echo "latest")
  fi
  if [ -z "$prev_tag" ]; then
    prev_tag="latest"
  fi

  set_kv "${STATE_FILE}" "PREV_${var_name}" "${prev_tag}"
  set_kv ".env" "${var_name}" "${new_tag}"
  set_kv "${STATE_FILE}" "${var_name}" "${new_tag}"
}

# Function to check health of deployed service container
verify_health() {
  local svc="$1"
  local container_name="xfile-${svc}"
  local max_attempts=30
  local attempt=1

  echo "🩺 Checking health of ${container_name}..."

  while [ $attempt -le $max_attempts ]; do
    local container_state
    container_state=$(docker inspect --format='{{.State.Status}}' "${container_name}" 2>/dev/null || echo "not_found")

    if [ "$container_state" = "exited" ] || [ "$container_state" = "dead" ]; then
      echo "❌ Container ${container_name} has crashed (status: ${container_state})!"
      echo "📋 Recent container logs:"
      docker logs --tail 20 "${container_name}" 2>&1 || true
      return 1
    fi

    local health_status
    health_status=$(docker inspect --format='{{json .State.Health.Status}}' "${container_name}" 2>/dev/null || echo "not_found")
    health_status=$(printf '%s' "${health_status}" | tr -d '"')

    if [ "$health_status" = "healthy" ]; then
      echo "✅ Container ${container_name} is healthy! (attempt ${attempt}/${max_attempts})"
      return 0
    elif [ "$health_status" = "unhealthy" ]; then
      echo "❌ Container ${container_name} reported UNHEALTHY!"
      echo "📋 Recent container logs:"
      docker logs --tail 20 "${container_name}" 2>&1 || true
      return 1
    fi

    echo "⏳ Waiting for healthcheck (${attempt}/${max_attempts}, status: ${health_status}, state: ${container_state})..."
    sleep 2
    attempt=$((attempt + 1))
  done

  echo "❌ Timeout waiting for ${container_name} to become healthy."
  echo "📋 Recent container logs:"
  docker logs --tail 20 "${container_name}" 2>&1 || true
  return 1
}

deploy_single_service() {
  local svc="$1"
  local tag="$2"

  echo "--------------------------------------------------"
  echo "📦 Triển khai: ${svc} (Tag: ${tag})"
  echo "--------------------------------------------------"

  # Save previous tag
  local var_name
  var_name="$(printf '%s' "$svc" | tr '[:lower:]' '[:upper:]')_TAG"
  local prev_tag
  prev_tag=$(grep "^${var_name}=" "${STATE_FILE}" 2>/dev/null | cut -d'=' -f2- || true)
  if [ -z "$prev_tag" ]; then
    prev_tag=$(grep "^${var_name}=" .env 2>/dev/null | cut -d'=' -f2- || echo "latest")
  fi
  if [ -z "$prev_tag" ]; then
    prev_tag="latest"
  fi

  update_env_tag "$svc" "$tag"

  echo "📥 Pulling latest image..."
  dc pull "$svc" || true

  echo "🔄 Recreating container with zero downtime..."
  dc up -d --no-deps "$svc"

  if verify_health "$svc"; then
    echo "🎉 Service ${svc} deployed successfully!"
  else
    echo "🚨 Healthcheck failed for ${svc}! Initiating automatic rollback to: ${prev_tag}"
    ./scripts/rollback.sh "$svc" "$prev_tag"
    exit 1
  fi
}

# Ensure proxy_net network exists
if ! docker network inspect proxy_net >/dev/null 2>&1; then
  echo "🌐 Creating docker network: proxy_net"
  docker network create proxy_net
fi

# Ensure Traefik is running and up to date (idempotent: only recreates if compose config changed)
echo "🚦 Ensuring Traefik Reverse Proxy is running..."
dc up -d traefik

if [ "$SERVICE" = "all" ]; then
  deploy_single_service "backend" "$TAG"
  deploy_single_service "frontend" "$TAG"
else
  deploy_single_service "$SERVICE" "$TAG"
fi

echo "🧹 Cleaning up dangling Docker images..."
docker image prune -f || true

echo "=================================================="
echo "✨ Deployment completed successfully!"
echo "=================================================="
