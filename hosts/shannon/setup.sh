#!/usr/bin/env bash
# =============================================================================
# Shannon Gateway — First-Time Setup Helper
# -----------------------------------------------------------------------------
# This script walks you through preparing secrets and running the gateway
# provisioning playbook on Shannon for the first time. It does NOT run the
# actual Ansible playbook against your host until you've reviewed everything.
# =============================================================================

set -euo pipefail

# --- Globals -----------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ANSIBLE_DIR="$REPO_ROOT/provisioning/ansible"

# Color codes for terminal output (disabled if not a TTY)
if [[ -t 1 ]]; then
    RED='\033[0;31m'   GREEN='\033[0;32m'   YELLOW='\033[1;33m'
    BLUE='\033[0;34m'  BOLD='\033[1m'       NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

# Track temp files for cleanup trap
TEMP_FILES=()

cleanup() {
    local exit_code=$?
    if [[ ${#TEMP_FILES[@]} -gt 0 ]]; then
        rm -f "${TEMP_FILES[@]}" 2>/dev/null || true
    fi
    if [[ $exit_code -ne 0 ]]; then
        echo "" >&2
        log_error "Setup failed with exit code ${exit_code}. Review the output above."
    fi
    exit "$exit_code"
}
trap cleanup EXIT INT TERM

# --- Helper Functions --------------------------------------------------------

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

confirm() {
    local prompt="${1:-Continue?}"
    local response
    read -rp "$(echo -e "${YELLOW}${prompt} [y/N]: ${NC}")" response
    case "$response" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

# --- Step 1: Check prerequisites ------------------------------------------------
echo -e "${BOLD}${BLUE}"
cat <<'BANNER'
╔═══════════════════════════════════════════════════════════╗
║     Shannon Gateway — First-Time Setup Helper            ║
║  Authentik · NPM · Portainer · Vault · NFS Core Services  ║
╚═══════════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

log_info "This will:"
echo "  1. Check prerequisites (Ansible, repo structure)"
echo "  2. Help you set up the vault password file"
echo "  3. Guide you through filling in secrets in vars/vault.yml"
echo "  4. Encrypt vars/vault.yml with Ansible Vault"
echo "  5. Validate with a dry-run (--check)"
echo ""

log_info "[1/5] Checking prerequisites..."

if ! command -v ansible &>/dev/null; then
    log_error "Ansible is not installed."
    echo "  Install it with: pip install ansible"
    exit 1
fi
log_ok "Ansible found: $(ansible --version | head -n 1)"

cd "$ANSIBLE_DIR" || { log_error "Cannot cd to $ANSIBLE_DIR"; exit 1; }

if [[ ! -f inventory.ini ]]; then
    log_error "inventory.ini not found in ${ANSIBLE_DIR}"
    exit 1
fi
log_ok "Inventory file present."

# --- Step 2: Vault password file ------------------------------------------------
echo ""
log_info "[2/5] Setting up vault password file..."

VAULT_PASS_PLACEHOLDER='REPLACE_WITH_STRONG_VAULT_PASSPHRASE_AT_LEAST_32_CHARACTERS_LONG'

if [[ -f .vault_pass.txt ]] && ! head -n 1 .vault_pass.txt | grep -q "$VAULT_PASS_PLACEHOLDER"; then
    log_ok ".vault_pass.txt already configured (not the placeholder)."
else
    echo ""
    log_info "You need to set a strong vault password (>= 32 characters)."

    local VAULT_PASS=""
    # Use read -s for silent input; loop until valid or user aborts
    while true; do
        read -rs -p "  Enter your vault passphrase: " VAULT_PASS
        echo ""
        if [[ ${#VAULT_PASS} -lt 32 ]]; then
            log_error "Passphrase must be at least 32 characters. Try again."
            continue
        fi

        local CONFIRM_PASS=""
        read -rs -p "  Confirm passphrase: " CONFIRM_PASS
        echo ""
        if [[ "$VAULT_PASS" != "$CONFIRM_PASS" ]]; then
            log_error "Passphrases do not match. Try again."
            continue
        fi
        break
    done

    # Write with restricted permissions — use a temp file + mv for atomicity
    local tmp_pass
    tmp_pass=$(mktemp)
    TEMP_FILES+=("$tmp_pass")
    printf '%s\n' "$VAULT_PASS" > "$tmp_pass"
    chmod 600 "$tmp_pass"
    mv "$tmp_pass" .vault_pass.txt

    # Remove from temp tracking since it's now moved
    TEMP_FILES=("${TEMP_FILES[@]/$tmp_pass}")

    log_ok ".vault_pass.txt created with mode 600."
fi

# --- Vault variable definitions -------------------------------------------------
# Each entry is a vault variable we expect to find in vars/vault.yml. The script
# validates each one individually so the user knows exactly which secret is still
# a placeholder, rather than just a count of unmatched lines.
VAULT_VARS=(
    "vault_ssh_key"
    "vault_portainer_edge_agent_id"
    "vault_portainer_edge_agent_key"
    "vault_npm_admin_password"
    "vault_authentik_secret_key"
)

# --- Step 3: Check vars/vault.yml ------------------------------------------------
echo ""
log_info "[3/5] Checking vars/vault.yml..."

if head -n 1 vars/vault.yml | grep -q '\$ANSIBLE_VAULT;'; then
    log_ok "vars/vault.yml is already encrypted."
    echo "  If you need to edit secrets, run:"
    echo "    ansible-vault decrypt vars/vault.yml --vault-password-file .vault_pass.txt"

    # --- Step 5: Dry-run validation (encrypted path) ----------------------------
    echo ""
    log_info "[5/5] Running dry-run validation (--check)..."
    if ! ansible-playbook -i inventory.ini onboard-gateway-node.yml \
        --vault-password-file .vault_pass.txt --check; then
        log_error "Dry-run validation failed."
        if confirm "Proceed anyway? (secrets may be incomplete or incorrect)"; then
            log_warn "Continuing despite dry-run failure — review the output above carefully."
        else
            exit 1
        fi
    else
        echo ""
        log_ok "Dry-run passed. Proceed to deployment below."
    fi
else
    # vars/vault.yml is plaintext — validate each variable individually
    local remaining_placeholders=()
    for var_name in "${VAULT_VARS[@]}"; do
        if grep -qE "(changeme-|your-)" <<< "$(grep "$var_name" vars/vault.yml 2>/dev/null || echo '')"; then
            remaining_placeholders+=("$var_name")
        fi
    done

    if [[ ${#remaining_placeholders[@]} -gt 0 ]]; then
        log_warn "vars/vault.yml contains placeholder values for the following variables:"
        for var_name in "${remaining_placeholders[@]}"; do
            echo "    • $var_name"
        done
        echo ""
        if confirm "Open vars/vault.yml in your editor to fill them in?"; then
            ${EDITOR:-nano} vars/vault.yml

            # Re-check each variable after editing
            remaining_placeholders=()
            for var_name in "${VAULT_VARS[@]}"; do
                if grep -qE "(changeme-|your-)" <<< "$(grep "$var_name" vars/vault.yml 2>/dev/null || echo '')"; then
                    remaining_placeholders+=("$var_name")
                fi
            done

            if [[ ${#remaining_placeholders[@]} -gt 0 ]]; then
                log_error "Placeholder values remain for: ${remaining_placeholders[*]}"
                exit 1
            fi
        else
            log_error "All placeholders must be replaced before encryption. Aborting."
            exit 1
        fi
    else
        log_ok "No placeholder values found in vars/vault.yml (secrets appear to be filled)."
    fi

    # --- Step 4: Encrypt --------------------------------------------------------
    echo ""
    log_info "[4/5] Encrypting vars/vault.yml with Ansible Vault..."
    if confirm "Encrypt vars/vault.yml now?"; then
        ansible-vault encrypt vars/vault.yml --vault-password-file .vault_pass.txt
        if head -n 1 vars/vault.yml | grep -q '\$ANSIBLE_VAULT;'; then
            log_ok "Encryption complete and verified."
        else
            log_error "Encryption verification failed — file does not appear to be encrypted."
            exit 1
        fi

        # --- Step 5: Dry-run validation (newly-encrypted path) ------------------
        echo ""
        log_info "[5/5] Running dry-run validation (--check)..."
        if ! ansible-playbook -i inventory.ini onboard-gateway-node.yml \
            --vault-password-file .vault_pass.txt --check; then
            log_error "Dry-run validation failed."
            if confirm "Proceed anyway? (secrets may be incomplete or incorrect)"; then
                log_warn "Continuing despite dry-run failure — review the output above carefully."
            else
                exit 1
            fi
        else
            echo ""
            log_ok "Dry-run passed. Proceed to deployment below."
        fi
    else
        log_error "vars/vault.yml must be encrypted before deployment. Aborting."
        exit 1
    fi
fi

echo ""
echo -e "${BOLD}═══════════════════════════════════════════════════════"
echo "  Setup preparation complete!"
echo -e "═══════════════════════════════════════════════════════${NC}"
echo ""
log_info "To deploy Shannon, run:"
echo ""
echo "  cd provisioning/ansible"
echo "  ansible-playbook -i inventory.ini onboard-gateway-node.yml \\"
echo "    --vault-password-file .vault_pass.txt"
echo ""
echo "After Portainer initializes (https://shannon.local:9000), update the"
echo "portainer edge key in vars/vault.yml and re-run to redeploy."
echo ""