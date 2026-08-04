#!/usr/bin/env bash
# =============================================================================
# Shannon Gateway — First-Time Setup Helper
# -----------------------------------------------------------------------------
# Delegates secrets management and provisioning to Ansible. The root-aider role
# + vars/vault.yml template handle config deployment; this script only checks
# prerequisites, guides you through the vault password file, opens your editor
# for secrets, then runs the onboarding playbook. Safe to re-run — all steps are
# idempotent: existing files/secrets/services are preserved and Ansible handles
# no-op convergence on already-configured hosts.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ANSIBLE_DIR="$REPO_ROOT/provisioning/ansible"

# --- Parse flags (scan all args so order doesn't matter) ----------------------
GENERATE_SECRETS=false
TARGETS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --generate-secrets) GENERATE_SECRETS=true; shift ;;
        *) TARGETS+=("$1"); shift ;;
    esac
done
# Restore positional args as just the targets (no flags mixed in)
set -- "${TARGETS[@]}"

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
║          Shannon Gateway — Setup Helper                   ║
║  Authentik · NPM · Portainer · Vault · NFS Core Services  ║
╚═══════════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

# --- Step 1: Prerequisites ----------------------------------------------------
log_info "Step 1/4 — Checking prerequisites..."

if ! command -v ansible-playbook &>/dev/null; then
    log_error "Ansible is not installed. Install with: pip install ansible"
    exit 1
fi
log_ok "Ansible: $(ansible-playbook --version | head -n1)"

cd "$ANSIBLE_DIR" || { log_error "Cannot cd to $ANSIBLE_DIR"; exit 1; }
if [[ ! -f inventory.ini ]]; then
    log_error "inventory.ini not found in ${ANSIBLE_DIR}"
    exit 1
fi
log_ok "Inventory present."

# --- Step 2: Vault password file ----------------------------------------------
log_info "Step 2/4 — Vault password file..."

VAULT_PASS_PLACEHOLDER='REPLACE_WITH_STRONG_VAULT_PASSPHRASE_AT_LEAST_32_CHARACTERS_LONG'

if [[ -f .vault_pass.txt ]] && ! head -n1 .vault_pass.txt | grep -q "$VAULT_PASS_PLACEHOLDER"; then
    log_ok ".vault_pass.txt already configured — skipping."
else
    echo ""
    while true; do
        read -rs -p "  Enter vault passphrase (>=32 chars): " VAULT_PASS && echo ""
        [[ ${#VAULT_PASS} -lt 32 ]] && { log_error "Must be >=32 characters."; continue; }
        CONFIRM_PASS=""
        read -rs -p "  Confirm: " CONFIRM_PASS && echo ""
        [[ "$VAULT_PASS" != "$CONFIRM_PASS" ]] && { log_error "No match. Try again."; continue; }
        break
    done

    tmp_pass="$(mktemp)"
    TEMP_FILES+=("$tmp_pass")
    printf '%s\n' "$VAULT_PASS" > "$tmp_pass"
    chmod 600 "$tmp_pass" && mv "$tmp_pass" .vault_pass.txt
    # Remove from temp cleanup list since it was moved (renamed) successfully
    for i in "${!TEMP_FILES[@]}"; do [[ "${TEMP_FILES[$i]}" == "$tmp_pass" ]] && unset 'TEMP_FILES[i]' && break; done

    log_ok ".vault_pass.txt created (mode 600)."
fi

# --- Step 3: Edit secrets in vars/vault.yml -----------------------------------
log_info "Step 3/4 — Secrets editor..."

ENCRYPTED=false
if head -n1 vars/vault.yml | grep -q '\$ANSIBLE_VAULT;'; then
    ENCRYPTED=true
    log_ok "vars/vault.yml is encrypted."
else
    if [[ "$GENERATE_SECRETS" == true ]]; then
        # Auto-generate strong random secrets for all placeholder values
        gen_pass() { LC_ALL=C tr -dc 'A-Za-z0-9!@#$%^&*()-_=+' < /dev/urandom | head -c 48; echo; }

        sed \
            -e "s|changeme-authentik-postgres-password|$(gen_pass)|" \
            -e "s|changeme-32-char-minimum-secret-key-for-authentik|$(gen_pass)|" \
            -e "s|your-authentik-outpost-token-here|ak-$(LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 32)|" \
            -e "s|changeme-npm-db-password|$(gen_pass)|" \
            -e "s|your-portainer-edge-registration-key-here|$(cat ~/.ssh/labadmin-maintenance.pub 2>/dev/null || echo 'REPLACE_WITH_PORTAINER_EDGE_KEY')|" \
            -e "s|changeme-root-aider-api-key-minimum-32-chars|$(gen_pass)|" \
            vars/vault.yml > vars/vault.yml.tmp && mv vars/vault.yml.tmp vars/vault.yml

        log_ok "Auto-generated strong secrets in vars/vault.yml."
    else
        echo ""
        if confirm "Open vars/vault.yml in your editor to fill secrets?"; then
            ${EDITOR:-nano} vars/vault.yml || { log_error "Editor failed. Edit manually: ${ANSIBLE_DIR}/vars/vault.yml"; exit 1; }
        fi
    fi
fi

# --- Step 4: Encrypt + run onboarding playbook --------------------------------
log_info "Step 4/4 — Provision host..."

# Unset any stale ANSIBLE_VAULT_PASSWORD_FILE from prior runs that may point to a
# non-existent path. We pass --vault-password-file explicitly with an absolute path below.
unset ANSIBLE_VAULT_PASSWORD_FILE
VAULT_PASS="${ANSIBLE_DIR}/.vault_pass.txt"
INVENTORY="${ANSIBLE_DIR}/inventory.ini"

# Shannon (macOS) requires a sudo password for privilege escalation — the playbook uses
# `become: true` but macOS doesn't grant passwordless sudo by default. We prompt once and
# pass --ask-become-pass so Ansible can escalate without interactive prompts mid-playbook.
BECOME_ARGS=""
if [[ -t 0 ]]; then
    echo ""
    read -rs -p "  Enter sudo password for labadmin@shannon.local (for Ansible become): " SUDO_PASS && echo ""
    BECOME_ARGS="--ask-become-pass"
else
    log_warn "Non-interactive mode — if the playbook fails with 'Missing sudo password',"
    log_warn "re-run from a terminal and enter your sudo password when prompted."
fi

if [[ "$ENCRYPTED" == false ]]; then
    if confirm "Encrypt vars/vault.yml with Ansible Vault now?"; then
        ansible-vault encrypt "${ANSIBLE_DIR}/vars/vault.yml" --vault-password-file "$VAULT_PASS" --encrypt-vault-id default
        head -n1 vars/vault.yml | grep -q '\$ANSIBLE_VAULT;' && log_ok "Encryption verified." || { log_error "Encryption failed."; exit 1; }
    else
        log_error "vars/vault.yml must be encrypted before deployment. Aborting."
        exit 1
    fi
fi

echo ""
if confirm "Run onboarding playbook now (dry-run first)?"; then
    log_info "Running --check..."
    if ! ansible-playbook -i "$INVENTORY" "${ANSIBLE_DIR}/onboard-gateway-node.yml" \
        --vault-password-file "$VAULT_PASS" $BECOME_ARGS --check; then
        confirm "Dry-run reported issues. Proceed anyway?" || exit 1
    fi

    echo ""
    log_info "Deploying Shannon gateway stack (idempotent — safe to re-run)..."
    ansible-playbook -i "$INVENTORY" "${ANSIBLE_DIR}/onboard-gateway-node.yml" \
        --vault-password-file "$VAULT_PASS" $BECOME_ARGS
fi

echo ""
log_ok "Setup complete! After Portainer initializes (https://shannon.local:9000),"
echo     "update the edge key in vars/vault.yml and re-run to redeploy."