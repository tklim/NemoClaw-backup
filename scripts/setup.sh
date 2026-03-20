#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# NemoClaw setup — run this on the HOST to set up everything.
#
# Prerequisites:
#   - Docker running (Colima, Docker Desktop, or native)
#   - openshell CLI installed (pip install openshell @ git+https://github.com/NVIDIA/OpenShell.git)
#   - NVIDIA_API_KEY set in environment (from build.nvidia.com)
#
# Usage:
#   export NVIDIA_API_KEY=nvapi-...
#   ./scripts/setup.sh
#
# What it does:
#   1. Starts an OpenShell gateway (or reuses existing)
#   2. Fixes CoreDNS for Colima environments
#   3. Creates nvidia-nim provider (build.nvidia.com)
#   4. Creates vllm-local provider (if vLLM is running)
#   5. Sets inference route to nvidia-nim by default
#   6. Builds and creates the NemoClaw sandbox
#   7. Prints next steps

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info() { echo -e "${GREEN}>>>${NC} $1"; }
warn() { echo -e "${YELLOW}>>>${NC} $1"; }
fail() { echo -e "${RED}>>>${NC} $1"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ACTIVE_GATEWAY_FILE="${HOME:-/tmp}/.config/openshell/active_gateway"
ACTIVE_GATEWAY_NAME=""

if [ -f "$ACTIVE_GATEWAY_FILE" ]; then
  ACTIVE_GATEWAY_NAME="$(tr -d '\r\n' < "$ACTIVE_GATEWAY_FILE" 2>/dev/null || true)"
fi

gateway_container_name() {
  local gateway_name="${1:-nemoclaw}"
  printf 'openshell-cluster-%s' "$gateway_name"
}

resolve_gateway_runtime_name() {
  local gateway_name="${1:-nemoclaw}"
  local container_name
  local known_name

  container_name="$(gateway_container_name "$gateway_name")"
  if docker inspect "$container_name" > /dev/null 2>&1; then
    printf '%s' "$gateway_name"
    return 0
  fi

  for known_name in nemoclaw "${ACTIVE_GATEWAY_NAME:-}"; do
    [ -n "$known_name" ] || continue
    container_name="$(gateway_container_name "$known_name")"
    if docker inspect "$container_name" > /dev/null 2>&1; then
      printf '%s' "$known_name"
      return 0
    fi
  done

  printf '%s' "$gateway_name"
}

gateway_status_output() {
  openshell status 2>&1 || true
}

repair_gateway_tls_if_needed() {
  local gateway_name="${1:-nemoclaw}"

  if bash "$SCRIPT_DIR/repair-openshell-tls.sh" "$gateway_name" > /dev/null 2>&1; then
    return 0
  fi

  warn "Automatic OpenShell TLS repair failed for gateway '$gateway_name'"
  return 1
}

gateway_needs_client_trust_refresh() {
  local status
  status="$(gateway_status_output)"
  [[ "$status" == *"UnknownIssuer"* || "$status" == *"tls handshake eof"* || "$status" == *"invalid peer certificate"* ]]
}

refresh_local_gateway_trust() {
  local gateway_name="${1:-nemoclaw}"
  local local_name="${gateway_name}-local-fixed"
  local endpoint="https://127.0.0.1:8080"

  if openshell gateway add --local --name "$local_name" "$endpoint" > /dev/null 2>&1; then
    info "Refreshed local OpenShell TLS client certificates"
    return 0
  fi

  local add_output
  add_output="$(openshell gateway add --local --name "$local_name" "$endpoint" 2>&1 || true)"
  if echo "$add_output" | grep -qi "AlreadyExists"; then
    warn "Gateway '$local_name' already exists but trust refresh is still needed."
    warn "Remove the stale gateway entry and re-run setup if TLS errors persist."
  else
    warn "Failed to refresh local OpenShell trust: $(echo "$add_output" | tail -1)"
  fi
  return 1
}

set_active_gateway_name() {
  local gateway_name="$1"
  mkdir -p "$(dirname "$ACTIVE_GATEWAY_FILE")"
  printf '%s\n' "$gateway_name" > "$ACTIVE_GATEWAY_FILE"
}

ensure_gateway_metadata() {
  local gateway_name="$1"
  local gateway_dir="$HOME/.config/openshell/gateways/$gateway_name"

  mkdir -p "$gateway_dir"
  if [ ! -f "$gateway_dir/metadata.json" ]; then
    cat > "$gateway_dir/metadata.json" <<EOF
{
  "name": "$gateway_name",
  "gateway_endpoint": "https://127.0.0.1:8080",
  "is_remote": false,
  "gateway_port": 0,
  "auth_mode": "mtls"
}
EOF
  fi
}

align_active_gateway_with_runtime() {
  local requested_name="${1:-nemoclaw}"
  local runtime_name

  runtime_name="$(resolve_gateway_runtime_name "$requested_name")"
  ensure_gateway_metadata "$runtime_name"
  set_active_gateway_name "$runtime_name"
  ACTIVE_GATEWAY_NAME="$runtime_name"
}

patch_gateway_pull_policy_if_needed() {
  local gateway_name
  local container_name
  local pull_policy

  gateway_name="$(resolve_gateway_runtime_name "${1:-nemoclaw}")"
  container_name="$(gateway_container_name "$gateway_name")"
  if ! docker inspect "$container_name" > /dev/null 2>&1; then
    return 0
  fi

  if ! docker exec "$container_name" kubectl get statefulset -n openshell openshell > /dev/null 2>&1; then
    return 0
  fi

  pull_policy="$(docker exec "$container_name" kubectl get statefulset -n openshell openshell -o jsonpath='{.spec.template.spec.containers[0].imagePullPolicy}' 2>/dev/null || true)"
  if [ "$pull_policy" = "IfNotPresent" ]; then
    return 0
  fi

  docker exec "$container_name" kubectl patch statefulset -n openshell openshell --type strategic \
    -p '{"spec":{"template":{"spec":{"containers":[{"name":"openshell","imagePullPolicy":"IfNotPresent"}]}}}}' > /dev/null 2>&1 || true
}

sync_gateway_image_into_cluster() {
  local gateway_name
  local container_name
  local host_image="ghcr.io/nvidia/openshell/gateway:0.0.9"
  local arch
  local platform
  local tmp_tar=""

  gateway_name="$(resolve_gateway_runtime_name "${1:-nemoclaw}")"
  container_name="$(gateway_container_name "$gateway_name")"
  if ! docker inspect "$container_name" > /dev/null 2>&1; then
    return 0
  fi

  if ! docker image inspect "$host_image" > /dev/null 2>&1; then
    return 0
  fi

  arch="$(docker exec "$container_name" uname -m 2>/dev/null || true)"
  case "$arch" in
    x86_64) platform="linux/amd64" ;;
    aarch64|arm64) platform="linux/arm64" ;;
    *) return 0 ;;
  esac

  tmp_tar="$(mktemp /tmp/openshell-gateway-XXXXXX.tar)"
  trap '[ -n "$tmp_tar" ] && rm -f "$tmp_tar"' RETURN
  docker save -o "$tmp_tar" "$host_image" > /dev/null 2>&1
  docker cp "$tmp_tar" "$container_name:/tmp/openshell-gateway.tar" > /dev/null 2>&1
  docker exec "$container_name" sh -lc \
    "ctr -n k8s.io images import --local --platform $platform /tmp/openshell-gateway.tar && rm -f /tmp/openshell-gateway.tar" \
    > /dev/null 2>&1 || true
}

stabilize_gateway_runtime() {
  local gateway_name
  local container_name

  gateway_name="$(resolve_gateway_runtime_name "${1:-nemoclaw}")"
  container_name="$(gateway_container_name "$gateway_name")"
  if ! docker inspect "$container_name" > /dev/null 2>&1; then
    return 0
  fi

  # Wait briefly for the Helm chart to create the openshell namespace/statefulset.
  for _ in $(seq 1 45); do
    if docker exec "$container_name" kubectl get statefulset -n openshell openshell > /dev/null 2>&1; then
      break
    fi
    sleep 2
  done

  patch_gateway_pull_policy_if_needed "$gateway_name"
  sync_gateway_image_into_cluster "$gateway_name"

  if docker exec "$container_name" kubectl get pod -n openshell openshell-0 > /dev/null 2>&1; then
    docker exec "$container_name" kubectl delete pod -n openshell openshell-0 --grace-period=0 --force > /dev/null 2>&1 || true
  fi
}

upsert_provider() {
  local name="$1"
  local type="$2"
  local credential="$3"
  local config="$4"

  if openshell provider create --name "$name" --type "$type" \
    --credential "$credential" \
    --config "$config" 2>&1 | grep -q "AlreadyExists"; then
    openshell provider update "$name" \
      --credential "$credential" \
      --config "$config" > /dev/null
    info "Updated $name provider"
  else
    info "Created $name provider"
  fi
}

# Resolve DOCKER_HOST for Colima if needed (legacy ~/.colima or XDG ~/.config/colima)
if [ -z "${DOCKER_HOST:-}" ]; then
  for _sock in "$HOME/.colima/default/docker.sock" "$HOME/.config/colima/default/docker.sock"; do
    if [ -S "$_sock" ]; then
      export DOCKER_HOST="unix://$_sock"
      warn "Using Colima Docker socket: $_sock"
      break
    fi
  done
  unset _sock
fi

# Check prerequisites
command -v openshell > /dev/null || fail "openshell CLI not found. Install the binary from https://github.com/NVIDIA/OpenShell/releases"
command -v docker > /dev/null || fail "docker not found"
[ -n "${NVIDIA_API_KEY:-}" ] || fail "NVIDIA_API_KEY not set. Get one from build.nvidia.com"

# 1. Gateway — reuse a healthy existing connection when available.
if gateway_status_output | grep -q "Connected"; then
  info "Reusing existing connected OpenShell gateway"
  align_active_gateway_with_runtime "${ACTIVE_GATEWAY_NAME:-nemoclaw}"
else
  GATEWAY_NAME="${ACTIVE_GATEWAY_NAME:-nemoclaw}"
  info "Starting OpenShell gateway '${GATEWAY_NAME}'..."
  # Preserve gateway state and local image caches. Destroying the gateway here
  # forces large OpenShell image re-downloads and discards recoverable state.
  GATEWAY_ARGS=(--name "$GATEWAY_NAME")
  command -v nvidia-smi > /dev/null 2>&1 && GATEWAY_ARGS+=(--gpu)
  openshell gateway start "${GATEWAY_ARGS[@]}" 2>&1 | grep -E "Gateway|✓|Error|error" || true
  align_active_gateway_with_runtime "$GATEWAY_NAME"
  repair_gateway_tls_if_needed "$GATEWAY_NAME" || true
  stabilize_gateway_runtime "$GATEWAY_NAME" || true
  if gateway_needs_client_trust_refresh; then
    refresh_local_gateway_trust "$GATEWAY_NAME" || true
  fi

  # Verify gateway is actually healthy (may need a moment after start)
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if gateway_status_output | grep -q "Connected"; then
      break
    fi
    if [ "$i" -eq 3 ]; then
      repair_gateway_tls_if_needed "$GATEWAY_NAME" || true
      if gateway_needs_client_trust_refresh; then
        refresh_local_gateway_trust "$GATEWAY_NAME" || true
      fi
    fi
    if [ "$i" -eq 5 ]; then
      stabilize_gateway_runtime "$GATEWAY_NAME" || true
      if gateway_needs_client_trust_refresh; then
        refresh_local_gateway_trust "$GATEWAY_NAME" || true
      fi
    fi
    [ "$i" -eq 15 ] && fail "Gateway failed to start. Check 'openshell gateway info' and Docker logs."
    sleep 2
  done
  info "Gateway is healthy"
fi

# 2. CoreDNS fix (Colima only)
if [ -S "$HOME/.colima/default/docker.sock" ]; then
  info "Patching CoreDNS for Colima..."
  bash "$SCRIPT_DIR/fix-coredns.sh" 2>&1 || warn "CoreDNS patch failed (may not be needed)"
fi

# 3. Providers
info "Setting up inference providers..."

# nvidia-nim (build.nvidia.com)
upsert_provider \
  "nvidia-nim" \
  "openai" \
  "NVIDIA_API_KEY=$NVIDIA_API_KEY" \
  "OPENAI_BASE_URL=https://integrate.api.nvidia.com/v1"

# vllm-local (if vLLM is installed or running)
if curl -s http://localhost:8000/v1/models > /dev/null 2>&1 || python3 -c "import vllm" 2>/dev/null; then
  upsert_provider \
    "vllm-local" \
    "openai" \
    "OPENAI_API_KEY=dummy" \
    "OPENAI_BASE_URL=http://host.openshell.internal:8000/v1"
fi

# 4a. Ollama (macOS local inference)
if [ "$(uname -s)" = "Darwin" ]; then
  if ! command -v ollama > /dev/null 2>&1; then
    info "Installing Ollama..."
    brew install ollama 2>/dev/null || warn "Ollama install failed (brew required). Install manually: https://ollama.com"
  fi
  if command -v ollama > /dev/null 2>&1; then
    # Start Ollama service if not running
    if ! curl -s http://localhost:11434/api/tags > /dev/null 2>&1; then
      info "Starting Ollama service..."
      OLLAMA_HOST=0.0.0.0:11434 ollama serve > /dev/null 2>&1 &
      sleep 2
    fi
    upsert_provider \
      "ollama-local" \
      "openai" \
      "OPENAI_API_KEY=ollama" \
      "OPENAI_BASE_URL=http://host.openshell.internal:11434/v1"
  fi
fi

# 4b. Inference route — default to nvidia-nim
info "Setting inference route to nvidia-nim / Nemotron 3 Super..."
openshell inference set --no-verify --provider nvidia-nim --model nvidia/nemotron-3-super-120b-a12b > /dev/null 2>&1

# 5. Build and create sandbox
info "Deleting old nemoclaw sandbox (if any)..."
openshell sandbox delete nemoclaw > /dev/null 2>&1 || true

info "Building and creating NemoClaw sandbox (this takes a few minutes on first run)..."

# Stage a clean build context (openshell doesn't honor .dockerignore)
BUILD_CTX="$(mktemp -d)"
cp "$REPO_DIR/Dockerfile" "$BUILD_CTX/"
cp -r "$REPO_DIR/nemoclaw" "$BUILD_CTX/nemoclaw"
cp -r "$REPO_DIR/nemoclaw-blueprint" "$BUILD_CTX/nemoclaw-blueprint"
cp -r "$REPO_DIR/scripts" "$BUILD_CTX/scripts"
rm -rf "$BUILD_CTX/nemoclaw/node_modules" "$BUILD_CTX/nemoclaw/src"

# Verify nemoclaw/dist/ exists (TypeScript must be pre-built)
if [ ! -d "$BUILD_CTX/nemoclaw/dist" ] || [ -z "$(ls -A "$BUILD_CTX/nemoclaw/dist" 2>/dev/null)" ]; then
  rm -rf "$BUILD_CTX"
  fail "nemoclaw/dist/ is missing or empty. Run 'cd nemoclaw && npm install && npm run build' first."
fi

# Capture full output to a temp file so we can filter for display but still
# detect failures. The raw log is kept on failure for debugging.
CREATE_LOG=$(mktemp /tmp/nemoclaw-create-XXXXXX.log)
set +e
openshell sandbox create --from "$BUILD_CTX/Dockerfile" --name nemoclaw \
  --provider nvidia-nim \
  -- env NVIDIA_API_KEY="$NVIDIA_API_KEY" > "$CREATE_LOG" 2>&1
CREATE_RC=$?
set -e
rm -rf "$BUILD_CTX"

# Show progress lines (filter apt noise and env var dumps that contain NVIDIA_API_KEY)
grep -E "^  (Step |Building |Built |Pushing |\[progress\]|Successfully |Created sandbox|Image )|✓" "$CREATE_LOG" || true

if [ "$CREATE_RC" != "0" ]; then
  echo ""
  warn "Last 20 lines of build output:"
  tail -20 "$CREATE_LOG" | grep -v "NVIDIA_API_KEY"
  echo ""
  fail "Sandbox creation failed (exit $CREATE_RC). Full log: $CREATE_LOG"
fi
rm -f "$CREATE_LOG"

# Verify sandbox is Ready (not just that a record exists)
# Strip ANSI color codes before checking phase
SANDBOX_LINE=$(openshell sandbox list 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep "nemoclaw")
if ! echo "$SANDBOX_LINE" | grep -q "Ready"; then
  SANDBOX_PHASE=$(echo "$SANDBOX_LINE" | awk '{print $NF}')
  echo ""
  warn "Sandbox phase: ${SANDBOX_PHASE:-unknown}"
  # Check for common failure modes
  SB_DETAIL=$(openshell sandbox get nemoclaw 2>&1 || true)
  if echo "$SB_DETAIL" | grep -qi "ImagePull\|ErrImagePull\|image.*not found"; then
    warn "Image pull failure detected. The sandbox image was built inside the"
    warn "gateway but k3s can't find it. This is a known openshell issue."
    warn "Workaround: run 'openshell gateway destroy && openshell gateway start'"
    warn "and re-run this script."
  fi
  fail "Sandbox created but not Ready (phase: ${SANDBOX_PHASE:-unknown}). Check 'openshell sandbox get nemoclaw'."
fi

# Register the sandbox in NemoClaw's local registry so `nemoclaw list` and
# `nemoclaw status` can discover sandboxes created through this host script.
node <<'EOF'
const registry = require('./bin/lib/registry');
registry.registerSandbox({
  name: 'nemoclaw',
  provider: 'nvidia-nim',
});
EOF

# 6. Done
echo ""
info "Setup complete!"
echo ""
echo "  openclaw agent --agent main --local -m 'how many rs are there in strawberry?' --session-id s1"
echo ""
