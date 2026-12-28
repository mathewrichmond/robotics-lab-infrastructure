#!/usr/bin/env bash
# =============================================================================
# Fermi NAS — First-Time Setup Helper
# -----------------------------------------------------------------------------
# Fermi is an Asustor ADM appliance, NOT a standard Ubuntu/Debian box: there is no
# apt package manager and no Ansible available locally (confirmed during bringup).
# All provisioning therefore goes through the plain-bash scripts in this directory
# (provision-local.sh for non-sudo work, provision-root.sh for sudo-gated NFS export
# + ownership fixes), followed by `sudo docker compose up -d --build`. Secrets live
# in the host-local .env file consumed by docker-compose.yml. Safe to re-run: existing
# .env is preserved unless you choose to overwrite; both bash phases are idempotent and
# Docker Compose converges safely on repeated invocations.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -t 1 ]]; then
    RED='\033[0;31m'   GREEN='\033[0;32m'   YELLOW='\033[1;33m'
    BLUE='\033[0;34m'  BOLD='\033[1m'       NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

TEMP_FILES=()
cleanup() {
    local exit_code=$?
    [[ ${#TEMP_FILES[@]} -gt 0 ]] && rm -f "${TEMP_FILES[@]}" 2>/dev/null || true
    if [[ $exit_code -ne 0 ]]; then
        echo "" >&2 && log_error "Setup failed (exit ${exit_code}). Review output above."
    fi
    exit "$exit_code"
}
trap cleanup EXIT INT TERM

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

confirm() {
    local prompt="${1:-Continue?}" response
    read -rp "$(echo -e "${YELLOW}${prompt} [y/N]: ${NC}")" response
    case "$response" in [yY]|[yE][eE][sS]) return 0 ;; *) return 1 ;; esac
}

# --- Banner ------------------------------------------------------------------
echo -e "${BOLD}${BLUE}"
cat <<'BANNER'
╔═══════════════════════════════════════════════════════════╗
║          Fermi NAS — Setup Helper                        ║
║  Storage Node | PostgreSQL · pgAdmin · MariaDB · MinIO   ║
╚═══════════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

# --- Step 1: Prerequisites ----------------------------------------------------
log_info "Step 1/4 — Checking prerequisites..."

missing=()
command -v docker &>/dev/null || missing+=("docker")

if [[ ${#missing[@]} -gt 0 ]]; then
    log_error "Missing required tools: ${missing[*]}"
    echo ""
    echo "Fermi is an Asustor ADM appliance (NOT standard Ubuntu/Debian) — there is no apt and"
    echo "no Ansible available on this host. Docker must already be installed via AppCentral,"
    echo "and all provisioning in this repo for Fermi uses the plain-bash scripts below instead."
    exit 1
fi

log_ok "Docker: $(sudo docker --version)"

for f in provision-local.sh provision-root.sh; do
    if [[ ! -f "${SCRIPT_DIR}/${f}" ]]; then
        log_error "${f} not found next to setup.sh — wrong directory?"
        exit 1
    fi
done
log_ok "Repo structure verified (provision-local.sh + provision-root.sh present)."

# --- Step 2: Create .env from template (idempotent) --------------------------
log_info "Step 2/4 — Preparing .env file..."

if [[ -f "${SCRIPT_DIR}/.env" ]]; then
    log_ok ".env already exists at ${SCRIPT_DIR}/.env."
    if confirm "Overwrite with fresh template?"; then
        cp "${SCRIPT_DIR}/.env.template" "${SCRIPT_DIR}/.env"
        log_ok "Fresh .env created from template (existing secrets overwritten)."
    else
        log_info "Keeping existing .env."
    fi
else
    cp "${SCRIPT_DIR}/.env.template" "${SCRIPT_DIR}/.env"
    log_ok ".env created from template at ${SCRIPT_DIR}/.env"
fi

# --- Step 3: Edit secrets ----------------------------------------------------
log_info "Step 3/4 — Secrets editor..."
echo ""
cat <<'INSTRUCTIONS'
Fermi has NO local package manager or provisioning toolchain of its own, so all
secrets live directly in this .env file (consumed by docker-compose.yml) rather than
any vault system. There is nothing else to install on the host itself.

Replace all 'changeme-*' and 'your-*-here' placeholder values with real secrets.
provision-local.sh / provision-root.sh handle directory creation, CoW attributes, NFS
exports, and ownership — no manual per-variable validation needed here; both scripts are idempotent.
INSTRUCTIONS
echo ""

if confirm "Open .env in your editor now?"; then
    ${EDITOR:-nano} "${SCRIPT_DIR}/.env" || { log_error "Editor failed."; exit 1; }
fi

# --- Step 4: Provision via plain-bash scripts + deploy stack -----------------
log_info "Step 4/4 — Provisioning and deploying..."

if confirm "Run Phase 1 storage provisioning (non-sudo) now?"; then
    bash "${SCRIPT_DIR}/provision-local.sh"
    log_ok "Phase 1 complete (storage dirs, CoW attributes)."
fi

echo ""
if confirm "Run Phase 2 root-gated provisioning (.env check, NFS exports, DB ownership)?"; then
    sudo bash "${SCRIPT_DIR}/provision-root.sh"
    log_ok "Phase 2 complete."
fi

echo ""
if confirm "Deploy Docker Compose stack now?"; then
    cd "$SCRIPT_DIR"
    sudo docker compose up -d --build
    echo ""
    log_ok "Stack deployed. Verifying:"
    sudo docker ps | grep nas_ || true
fi

echo ""
log_ok "Fermi setup complete!"