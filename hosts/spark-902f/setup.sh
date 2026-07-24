#!/usr/bin/env bash
# =============================================================================
# Spark Compute Node (spark-902f) — First-Time Setup Helper (Minimal Wrapper)
# -----------------------------------------------------------------------------
# Thin wrapper that delegates secrets management and provisioning to Ansible.
# The compute role includes vars_files: [vars/vault.yml], so vault secrets are
# required for provisioning. Image overrides live in the host-local .env file.
# This script copies the template, opens your editor for image/secret config,
# then runs the compute playbook + Docker Compose deploy — no per-variable bash
# validation; Ansible handles that via its idempotent task system.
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
    [[ $exit_code -ne 0 ]] && echo "" >&2 && log_error "Setup failed (exit ${exit_code}). Review output above."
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
    case "$response" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

# --- Banner ------------------------------------------------------------------
echo -e "${BOLD}${BLUE}"
cat <<'BANNER'
╔═══════════════════════════════════════════════════════════╗
║   Spark Compute Node — Setup Helper (Minimal)            ║
║  Ollama · Open WebUI · OpenHands · netdata · NFS Mounts  ║
╚═══════════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

# --- Step 1: Prerequisites ----------------------------------------------------
log_info "Step 1/4 — Checking prerequisites..."

local missing=()
command -v ansible-playbook &>/dev/null || missing+=("ansible")
command -v docker &>/dev/null       || missing+=("docker")

if [[ ${#missing[@]} -gt 0 ]]; then
    log_error "Missing required tools: ${missing[*]}"
    echo ""
    echo "Install on Spark (Ubuntu/Debian):"
    echo "  sudo apt update && sudo apt install -y ansible docker.io"
    exit 1
fi

log_ok "Ansible: $(ansible-playbook --version | head -n1)"
log_ok "Docker: $(docker --version)"

[[ ! -f "${REPO_ROOT}/provisioning/ansible/playbook.yml" ]] && { log_error "playbook.yml not found — wrong directory?"; exit 1; }
[[ ! -f "${ANSIBLE_DIR}/inventory.ini" ]] && { log_error "inventory.ini not found."; exit 1; }

if grep -q 'spark-902f' "${ANSIBLE_DIR}/inventory.ini"; then
    log_ok "Inventory contains spark-902f entry."
else
    log_warn "spark-902f not in inventory.ini — ensure it's in the [compute] group."
fi

# --- Step 2: Create .env from template ---------------------------------------
log_info "Step 2/4 — Preparing .env file..."

if [[ -f "${SCRIPT_DIR}/.env" ]]; then
    if confirm ".env already exists at ${SCRIPT_DIR}/.env — overwrite?"; then
        cp "${SCRIPT_DIR}/.env.template" "${SCRIPT_DIR}/.env"
        log_ok "Fresh .env created from template."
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
Spark uses two sources of configuration:
1. Host-local .env file (image overrides, PGID, optional API keys)
2. vars/vault.yml encrypted with Ansible Vault (compute role includes it)

The root-aider agent will be deployed by Ansible alongside your services — no
manual per-variable validation needed here; the playbook handles idempotency.
INSTRUCTIONS
echo ""

if confirm "Open .env in your editor now?"; then
    ${EDITOR:-nano} "${SCRIPT_DIR}/.env" || { log_error "Editor failed."; exit 1; }
fi

# Check vault access for Ansible provisioning
cd "$ANSIBLE_DIR"
if [[ ! -f ".vault_pass.txt" ]]; then
    log_warn "No .vault_pass.txt found — the compute role requires vars/vault.yml (encrypted)."
    if confirm "Continue anyway? (provisioning will fail without vault access)"; then
        : # fall through to optional provisioning below
    else
        echo ""
        log_info "Run Ansible manually when ready:"
        echo "  cd ${ANSIBLE_DIR}"
        echo "  ansible-playbook -i inventory.ini playbook.yml --limit compute"
        exit 0
    fi
else
    # --- Step 4: Provision via Ansible + deploy stack ------------------------
    log_info "Step 4/4 — Provisioning and deploying..."

    if confirm "Run Ansible compute provisioning now?"; then
        ansible-playbook -i inventory.ini playbook.yml --limit compute --tags compute
        log_ok "Compute node provisioned (SSSD, Docker, root-aider agent)."
    fi

    echo ""
    if confirm "Deploy Docker Compose stack now?"; then
        cd "$SCRIPT_DIR"
        docker compose up -d
        echo ""
        log_ok "Stack deployed. Verifying:"
        docker ps | grep spark_ || true
    fi
fi

echo ""
log_ok "Spark setup complete!"