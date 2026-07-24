#!/usr/bin/env bash
# =============================================================================
# Fermi NAS — First-Time Setup Helper
# -----------------------------------------------------------------------------
# Delegates secrets management and provisioning to Ansible. Fermi's storage role
# does NOT include vars_files: [vars/vault.yml] in playbook.yml, so secrets live
# in the host-local .env file consumed by docker-compose.yml. This script copies
# the template (if missing), opens your editor for secrets, then runs the
# storage playbook + Docker Compose deploy — no per-variable bash validation.
# Safe to re-run: existing .env is preserved unless you choose to overwrite;
# Ansible tasks are idempotent and Docker compose up -d converges safely.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ANSIBLE_DIR="$REPO_ROOT/provisioning/ansible"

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
command -v ansible-playbook &>/dev/null || missing+=("ansible")
command -v docker &>/dev/null       || missing+=("docker")

if [[ ${#missing[@]} -gt 0 ]]; then
    log_error "Missing required tools: ${missing[*]}"
    echo ""
    echo "Install on Fermi (Ubuntu/Debian):"
    echo "  sudo apt update && sudo apt install -y ansible docker.io"
    exit 1
fi

log_ok "Ansible: $(ansible-playbook --version | head -n1)"
log_ok "Docker: $(docker --version)"

if [[ ! -f "${REPO_ROOT}/provisioning/ansible/playbook.yml" ]]; then
    log_error "playbook.yml not found — wrong directory?"
    exit 1
fi
log_ok "Repo structure verified."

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
Fermi uses a .env file (not Ansible Vault) because the storage role in
playbook.yml does NOT include vars_files: [vars/vault.yml].

Replace all 'changeme-*' and 'your-*-here' placeholder values with real secrets.
The root-aider agent will be deployed by Ansible alongside your services — no
manual per-variable validation needed here; the playbook handles it idempotently.
INSTRUCTIONS
echo ""

if confirm "Open .env in your editor now?"; then
    ${EDITOR:-nano} "${SCRIPT_DIR}/.env" || { log_error "Editor failed."; exit 1; }
fi

# --- Step 4: Provision via Ansible + deploy stack (idempotent) ---------------
log_info "Step 4/4 — Provisioning and deploying..."

if confirm "Run Ansible storage playbook now?"; then
    cd "$ANSIBLE_DIR"
    ansible-playbook -i inventory.ini playbook.yml --limit storage
    log_ok "Storage provisioning complete (Btrfs CoW, NFS exports, root-aider)."
fi

echo ""
if confirm "Deploy Docker Compose stack now?"; then
    cd "$SCRIPT_DIR"
    docker compose up -d
    echo ""
    log_ok "Stack deployed. Verifying:"
    docker ps | grep fermi_ || true
fi

echo ""
log_ok "Fermi setup complete!"