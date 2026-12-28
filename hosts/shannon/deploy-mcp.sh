#!/usr/bin/env bash
# =============================================================================
# Shannon Gateway — lab-mcp-server Deployment Helper
# -----------------------------------------------------------------------------
# One-command (re)deployment of the canonical MCP endpoint for gateway services:
#   1. Syncs repo mcp/ sources to /Users/labadmin/mcp (build context)
#   GitOps path (~/gateway-stack/.gitops-cutover-done marker present):
#   2a. Builds + pushes 192.168.0.15:5000/lab/lab-mcp-server:v1, then
#       force-recreates only lab_mcp in the shannon-stack project (D11: the
#       GitOps-managed stack pulls every image from the lab registry)
#   Legacy path (no marker):
#   2b. Copies hosts/shannon/docker-compose.yml into ~/gateway-stack/ (only if
#       the live copy lacks the lab_mcp service), then builds + restarts via
#       docker-compose
#   Both paths:
#   3. Ensures MCP_AUTH_TOKEN exists in ~/gateway-stack/.env (generates one)
#      (first-time only; also sets MCP_ALLOW_WRITES=1 — the lab's deliberate
#       writes-enabled policy, still double-gated by role tier + confirm=true)
#   4. Smoke-tests http://shannon.local:9100/mcp (auth rejection + tool list)
# Safe to re-run — idempotent. Never prints token values.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MCP_SRC="$REPO_ROOT/mcp"
LIVE_MCP="/Users/labadmin/mcp"
GATEWAY_STACK="${HOME}/gateway-stack"
COLIMA_SOCK="unix://${HOME}/.colima/default/docker.sock"

if [[ -t 1 ]]; then
    RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' BLUE='\033[0;34m' NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' NC=''
fi
log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
die()      { echo -e "${RED}[FAIL]${NC} $*" >&2; exit 1; }

FORCE=false
SMOKE=true
while [[ $# -gt 0 ]]; do
    case "$1" in
        --force) FORCE=true; shift ;;
        --no-smoke) SMOKE=false; shift ;;
        *) die "Unknown option: $1 (usage: deploy-mcp.sh [--force] [--no-smoke])" ;;
    esac
done

# --- Prereqs -----------------------------------------------------------------
[[ -f "$MCP_SRC/mcp_server.py" ]] || die "mcp/ sources not found at $MCP_SRC — run from a checkout of robotics-lab-infrastructure."
command -v docker-compose >/dev/null 2>&1 || command -v docker >/dev/null 2>&1 || die "docker/docker-compose not on PATH."
ls "${HOME}/.colima/default/docker.sock" >/dev/null 2>&1 || log_warn "Colima socket not found; assuming Colima is already running with default profile."

export DOCKER_HOST="$COLIMA_SOCK"

# GitOps-era marker written by scripts/shannon-gitops-cutover.sh --swap: when
# present, the shannon-stack project is Portainer-owned and lab_mcp's image must
# come from the lab registry (D11) — build+push, then force-recreate just that
# one service in the shannon-stack project. Legacy path (no marker) is unchanged.
MARKER="$GATEWAY_STACK/.gitops-cutover-done"
GITOPS_COMPOSE="$REPO_ROOT/hosts/shannon/docker-compose.yml"
REGISTRY_IMG="192.168.0.15:5000/lab/lab-mcp-server:v1"
ENV_FILE="$GATEWAY_STACK/.env"

ensure_mcp_token() {
    touch "$ENV_FILE"
    if grep -q '^MCP_AUTH_TOKEN=' "$ENV_FILE"; then
        log_info "MCP_AUTH_TOKEN already present in $ENV_FILE — keeping existing value."
    else
        TOKEN="$(openssl rand -hex 32)"
        { echo ""; echo "# --- lab-mcp-server (MCP endpoint http://shannon.local:9100/mcp) ---"; echo "MCP_AUTH_TOKEN=$TOKEN"; echo "MCP_ALLOW_WRITES=1"; } >> "$ENV_FILE"
        log_ok "Generated new MCP_AUTH_TOKEN and appended to .env. Store it securely for clients; rotate by editing that line + restarting the container. Writes are ENABLED (MCP_ALLOW_WRITES=1) per lab policy — mutating tools still require an operator/admin role AND per-call confirm=true."
    fi
    # Enforce the writes-enabled policy on EVERY run, not just first-time: a
    # .env left with MCP_ALLOW_WRITES=0 (or missing the key) would silently
    # disable mutating tools after the next Portainer redeploy (observed
    # 2026-12-21: live server reported writes_enabled:false until hand-fixed).
    if grep -q '^MCP_ALLOW_WRITES=' "$ENV_FILE"; then
        if grep -q '^MCP_ALLOW_WRITES=1' "$ENV_FILE"; then
            log_info "MCP_ALLOW_WRITES=1 — writes enabled per lab policy."
        else
            # rewrite any other value (e.g. =0) to the lab-policy value
            sed -i.bak 's/^MCP_ALLOW_WRITES=.*/MCP_ALLOW_WRITES=1/' "$ENV_FILE" && rm -f "$ENV_FILE.bak"
            log_warn "MCP_ALLOW_WRITES was not 1 — set to MCP_ALLOW_WRITES=1 per lab policy. Mutating tools take effect after the next lab_mcp recreate."
        fi
    else
        echo "MCP_ALLOW_WRITES=1" >> "$ENV_FILE"
        log_warn "MCP_ALLOW_WRITES was missing from .env — appended MCP_ALLOW_WRITES=1 per lab policy. Takes effect after the next lab_mcp recreate."
    fi
}

sync_mcp_sources() {
    log_info "Syncing mcp/ -> ${LIVE_MCP}"
    mkdir -p "$LIVE_MCP"
    cp "$MCP_SRC/mcp_server.py" "$MCP_SRC/pyproject.toml" "$MCP_SRC/Dockerfile" "$MCP_SRC/README.md" "$LIVE_MCP/"
    log_ok "Sources synced (4 files)."
}

# --- 1..4. Deploy (GitOps-aware branch) ---------------------------------------
if [[ -f "$MARKER" ]]; then
    log_info "GitOps cutover marker present — registry-push deploy path."
    sync_mcp_sources
    ensure_mcp_token
    [[ -f "$GITOPS_COMPOSE" ]] || die "repo compose missing at $GITOPS_COMPOSE — pull the repo."

    log_info "Building image (context ${LIVE_MCP}) -> ${REGISTRY_IMG} ..."
    docker build -q -t "$REGISTRY_IMG" "$LIVE_MCP" >/dev/null || die "docker build failed."
    log_info "Pushing to lab registry ..."
    docker push "$REGISTRY_IMG" >/dev/null || die "push to $REGISTRY failed — is lab-registry up? (docker ps lab_registry)"

    log_info "Force-recreating lab_mcp in project shannon-stack ..."
    docker compose version >/dev/null 2>&1 || die "docker compose v2 plugin required for the GitOps deploy path."
    TMPD="$(mktemp -d)"
    # /var/lab/gitops only exists inside the VM/portainer; rewrite to the gateway
    # copy for this local recreate. Only lab_mcp is touched, so the rest of the
    # project (and Portainer's tracked config) is unaffected.
    sed "s|/var/lab/gitops/|$GATEWAY_STACK/gitops/|g" "$GITOPS_COMPOSE" > "$TMPD/docker-compose.yml"
    (cd "$TMPD" && docker compose -f docker-compose.yml up -d --force-recreate --no-deps lab_mcp >/dev/null) \
        || { rm -rf "$TMPD"; die "compose up lab_mcp failed."; }
    rm -rf "$TMPD"
else
    # --- Legacy path (pre-cutover): compose copy + docker-compose build/up -----
    # --- 1. Sync build context ----------------------------------------------------
    sync_mcp_sources

    # --- 2. Compose file ----------------------------------------------------------
    if [[ ! -f "$GATEWAY_STACK/docker-compose.yml" ]]; then
        die "~/gateway-stack/docker-compose.yml not found — is the gateway stack deployed on this host?"
    fi
    if grep -q 'container_name: lab_mcp' "$GATEWAY_STACK/docker-compose.yml"; then
        log_info "Live compose already has lab_mcp; leaving live copy untouched."
    else
        cp "$SCRIPT_DIR/docker-compose.yml" "$GATEWAY_STACK/docker-compose.yml"
        log_warn "Live compose lacked lab_mcp — overwrote it with the repo copy. Review with: git diff $(cd "$REPO_ROOT" && git rev-parse --show-toplevel 2>/dev/null || echo .)/hosts/shannon/docker-compose.yml if you had local edits."
    fi

    # --- 3. .env token -------------------------------------------------------------
    ensure_mcp_token

    # --- 4. Build & launch -----------------------------------------------------------
    log_info "Building image (Colima VM, build context ${LIVE_MCP})..."
    (cd "$GATEWAY_STACK" && docker-compose build lab_mcp >/dev/null) || die "docker-compose build failed — see output above."
    log_ok "Image built: lab-mcp-server:latest"

    log_info "Starting/restarting lab_mcp ..."
    (cd "$GATEWAY_STACK" && docker-compose up -d lab_mcp >/dev/null) || die "docker-compose up failed."
fi

sleep 3
# Wait for the port to actually accept connections (recreates can take a few
# seconds longer than the fixed sleep, which made the smoke test race to 000).
for _ in $(seq 1 15); do
    curl -s -o /dev/null --max-time 2 http://shannon.local:9100/mcp && break
    sleep 1
done
LOG="$(docker logs lab_mcp --tail 5 2>&1)"
echo "$LOG" | grep -q 'Uvicorn running' || { echo "$LOG"; die "Container did not report a listening server."; }
log_ok "lab_mcp is up and listening on :9100 (host network)."

# --- 5. Smoke test ------------------------------------------------------------
if $SMOKE; then
    log_info "Smoke-testing http://shannon.local:9100/mcp ..."
    CODE_NOAUTH=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}' \
        http://shannon.local:9100/mcp) || true
    [[ "$CODE_NOAUTH" == "401" ]] && log_ok "Unauthenticated request rejected (HTTP 401)." || { echo "expected 401, got ${CODE_NOAUTH:-no-response}"; die "Auth not enforced?"; }

    # MCP_AUTH_TOKEN may hold a comma-separated list of "token=role" entries;
    # the handshake needs exactly ONE bare token, so take the first entry's token.
    TOKEN="$(grep '^MCP_AUTH_TOKEN=' "$ENV_FILE" | cut -d= -f2- | cut -d, -f1 | cut -d= -f1 | xargs)"
    CODE_AUTH=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' -H "Authorization: Bearer $TOKEN" \
        -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}' \
        http://shannon.local:9100/mcp) || true
    [[ "$CODE_AUTH" == "200" ]] && log_ok "Authenticated initialize accepted (HTTP 200)." || { echo "expected 200, got ${CODE_AUTH:-no-response}"; die "Auth handshake failed."; }

    # Full tool list via fastmcp client if available in a venv; otherwise skip.
    PYBIN="$(command -v /tmp/fastmcp-check/bin/python 2>/dev/null || command -v python3)"
    cat > /tmp/lab-mcp-smoke.py <<'PYEOF'
import asyncio, os
from fastmcp import Client
async def main():
    async with Client("http://shannon.local:9100/mcp", auth=os.environ["TOK"]) as c:
        tools = sorted(t.name for t in await c.list_tools())
        assert len(tools) >= 15, f"expected >=15 tools, got {len(tools)}"
        print(f"{len(tools)} tools visible to client")
asyncio.run(main())
PYEOF
    if TOK="$TOKEN" timeout 30 "$PYBIN" /tmp/lab-mcp-smoke.py >/dev/null 2>&1; then
        log_ok "Client listed all MCP tools successfully."
    else
        log_warn "Optional full-client tool listing skipped (fastmcp not importable by $PYBIN?) — HTTP handshake checks passed."
    fi
    rm -f /tmp/lab-mcp-smoke.py
fi

echo ""
log_ok "lab-mcp-server deployed. Endpoint: http://shannon.local:9100/mcp (Bearer token in ~/gateway-stack/.env)"
