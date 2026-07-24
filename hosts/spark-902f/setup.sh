#!/usr/bin/env bash
# =============================================================================
# Spark Compute Node (spark-902f) — First-Time Setup Helper Script
# -----------------------------------------------------------------------------
# This script guides you through configuring the .env file and running Ansible
# provisioning for the Spark compute node. Spark runs Ollama, Open WebUI,
# OpenHands AI agent runtime, and netdata monitoring, with 10GbE NFS mounts to
# Fermi's dataset library.
#
# Usage:  ./setup.sh          # interactive walkthrough + optional Ansible run
#         bash -n setup.sh    # syntax check only
# =============================================================================

set -euo pipefail

# --- Globals -----------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"
ENV_TEMPLATE="${SCRIPT_DIR}/.env.template"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
ANSIBLE_DIR="${REPO_ROOT}/provisioning/ansible"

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
        echo -e "\n${RED}✗ Setup failed with exit code ${exit_code}. Check the output above.${NC}" >&2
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

check_prerequisites() {
    local missing=()

    log_info "Checking prerequisites..."

    # Ansible (required for provisioning)
    if ! command -v ansible-playbook &>/dev/null; then
        missing+=("ansible")
    else
        log_ok "Ansible found: $(ansible-playbook --version | head -1)"
    fi

    # Docker (for deploying the stack after provisioning)
    if ! command -v docker &>/dev/null; then
        missing+=("docker")
    else
        log_ok "Docker found: $(docker --version)"
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required tools: ${missing[*]}"
        echo ""
        echo "Install on Spark (Ubuntu/Debian):"
        echo "  sudo apt update && sudo apt install -y ansible docker.io"
        exit 1
    fi

    # Check that we're in the right repo structure
    if [[ ! -f "${REPO_ROOT}/provisioning/ansible/playbook.yml" ]]; then
        log_error "Could not find provisioning/ansible/playbook.yml — are you in the right directory?"
        exit 1
    fi

    # Verify inventory.ini contains spark-902f
    if [[ ! -f "${ANSIBLE_DIR}/inventory.ini" ]]; then
        log_error "Inventory file not found at ${ANSIBLE_DIR}/inventory.ini"
        exit 1
    fi

    if ! grep -q 'spark-902f' "${ANSIBLE_DIR}/inventory.ini"; then
        log_warn "spark-902f not found in inventory.ini — ensure it's added to the [compute] group."
    else
        log_ok "Inventory contains spark-902f entry."
    fi

    log_ok "All prerequisites satisfied."
}

validate_env_template() {
    if [[ ! -f "$ENV_TEMPLATE" ]]; then
        log_error ".env.template not found at ${ENV_TEMPLATE}"
        exit 1
    fi
    log_info "Reference template: ${ENV_TEMPLATE}"
}

create_env_file() {
    # If .env already exists, ask whether to overwrite or edit in place
    if [[ -f "$ENV_FILE" ]]; then
        echo ""
        log_warn ".env already exists at ${ENV_FILE}"
        if confirm "Overwrite with fresh template?"; then
            cp "$ENV_TEMPLATE" "$ENV_FILE"
            log_ok "Fresh .env created from template."
        else
            log_info "Keeping existing .env. You will edit it manually after this script exits."
            return 0
        fi
    else
        if [[ -f "$ENV_TEMPLATE" ]]; then
            cp "$ENV_TEMPLATE" "$ENV_FILE"
            log_ok ".env created from template."
        else
            generate_minimal_env
            log_warn "No .env.template found — generated minimal .env."
        fi
    fi
}

generate_minimal_env() {
    cat > "$ENV_FILE" <<'ENVEOF'
# Spark Node Environment Variables (minimal fallback)
PGID=1001

OLLAMA_IMAGE=ollama/ollama:0.6.7
OPEN_WEBUI_IMAGE=ghcr.io/open-webui/open-webui:v1.7.9
NETDATA_IMAGE=netdata/netdata:v2.0.3
OPENHANDS_IMAGE=ghcr.io/all-hands-ai/openhands:v0.21.3

WEBUI_AUTH=true
OPEN_WEBUI_ADMIN_USERNAME=labadmin
# OPEN_WEBUI_ADMIN_PASSWORD=<set-via-vault-or-generate-randomly>

OPENHANDS_OPENAI_API_KEY=
OPENHANDS_ANTHROPIC_API_KEY=
ENVEOF
}

validate_secrets() {
    local placeholders_found=()

    if [[ ! -f "$ENV_FILE" ]]; then
        log_error ".env file not found after creation attempt."
        exit 1
    fi

    # Spark's .env has optional secrets — only validate that required vars are present.
    # The following are NOT hard requirements (can be blank for local-only LLM usage):
    #   OPEN_WEBUI_ADMIN_PASSWORD, OPENHANDS_OPENAI_API_KEY, OPENHANDS_ANTHROPIC_API_KEY

    echo ""
    log_info "Validating .env configuration..."

    # Check that PGID is set and not a placeholder
    if ! grep -qE '^PGID=[0-9]+' "$ENV_FILE"; then
        placeholders_found+=("PGID (must be numeric, default 1001)")
    fi

    # Check image override vars are present (can use defaults but should exist)
    local required_vars=(
        OLLAMA_IMAGE
        OPEN_WEBUI_IMAGE
        NETDATA_IMAGE
        OPENHANDS_IMAGE
        WEBUI_AUTH
        OPEN_WEBUI_ADMIN_USERNAME
    )

    for req_var in "${required_vars[@]}"; do
        if ! grep -qE "^${req_var}=" "$ENV_FILE"; then
            placeholders_found+=("${req_var}")
        fi
    done

    # Warn (but don't fail) on optional cloud API keys being set to placeholder-like values
    local optional_vars=(OPENHANDS_OPENAI_API_KEY OPENHANDS_ANTHROPIC_API_KEY)
    for opt_var in "${optional_vars[@]}"; do
        local value=""
        value=$(grep -E "^${opt_var}=" "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- || true)
        if [[ -n "$value" ]] && echo "$value" | grep -qiE '(changeme|your-|sk-placeholder)'; then
            log_warn "${opt_var} appears to contain a placeholder value — clear it if using local Ollama only."
        fi
    done

    # Check for any remaining 'changeme' or 'your-' patterns in non-comment lines
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        if echo "$line" | grep -qE '(changeme-|your-[a-z]+-)'; then
            local var_name="${line%%=*}"
            placeholders_found+=("${var_name} (contains placeholder pattern)")
        fi
    done < "$ENV_FILE"

    if [[ ${#placeholders_found[@]} -gt 0 ]]; then
        echo ""
        log_error "The following variables are missing or contain invalid values:"
        for v in "${placeholders_found[@]}"; do
            echo "   • ${v}"
        done
        echo ""
        echo "Edit ${ENV_FILE} to fix these issues."
        exit 1
    else
        local count=${#required_vars[@]}
        log_ok "All ${count} required variables validated. Optional cloud API keys are empty (local Ollama mode)."
    fi
}

run_ansible_provisioning() {
    echo ""
    log_info "Running Ansible provisioning for compute node..."
    echo ""

    cd "$ANSIBLE_DIR"

    # The compute role includes vars_files: [vars/vault.yml] — so vault secrets are needed.
    local vault_pass_hint=""
    if [[ -f ".vault_pass.txt" ]]; then
        log_ok "Vault password file found at .vault_pass.txt"
    else
        log_warn "No .vault_pass.txt found in ${ANSIBLE_DIR}"
        echo "  The compute role requires vars/vault.yml (encrypted with ansible-vault)."
        echo "  You need to create a vault password file or pass --ask-vault-pass."
        if confirm "Continue anyway? (provisioning will likely fail without vault access)"; then
            return 0
        else
            log_info "Skipping Ansible provisioning. Run manually when ready:"
            echo ""
            echo "    cd ${ANSIBLE_DIR}"
            echo "    ansible-playbook -i inventory.ini playbook.yml --limit compute"
            exit 0
        fi
    fi

    # Dry-run first (check mode) to catch issues before applying
    log_info "Running Ansible dry-run (--check)..."
    if confirm "Run 'ansible-playbook --check' first?"; then
        set +e
        ansible-playbook -i inventory.ini playbook.yml \
            --limit compute \
            --tags compute \
            --check 2>&1 | tee /dev/stderr
        local check_exit=${PIPESTATUS[0]}
        set -e

        if [[ $check_exit -ne 0 ]]; then
            log_warn "Dry-run reported issues (exit code ${check_exit})."
            echo ""
            if confirm "Continue with live provisioning anyway?"; then
                : # fall through to live run below
            else
                log_info "Aborting. Fix the dry-run errors and re-run setup.sh."
                exit 0
            fi
        else
            log_ok "Dry-run passed — no issues detected in check mode."
        fi
    fi

    # Live provisioning
    echo ""
    log_info "Running live Ansible provisioning..."
    ansible-playbook -i inventory.ini playbook.yml \
        --limit compute \
        --tags compute
}

deploy_stack() {
    echo ""
    if confirm "Deploy the Docker Compose stack now?"; then
        cd "$SCRIPT_DIR"
        log_info "Starting containers..."
        docker compose up -d

        echo ""
        log_ok "Stack deployed. Verifying containers:"
        docker ps | grep spark_ || true
    else
        log_info "Skipping stack deployment. Run manually when ready:"
        echo ""
        echo "    cd ${SCRIPT_DIR}"
        echo "    docker compose up -d"
    fi
}

explain_next_steps() {
    cat <<STEPS

${BOLD}${GREEN}=== Spark Compute Node Setup Complete ===${NC}

Your .env file is ready at:  ${ENV_FILE}

${BOLD}Next steps:${NC}

1. Review and edit secrets (if not done already):
   $EDITOR "${ENV_FILE}"

2. Provision the compute node with Ansible (creates directories, configures SSSD,
   installs NVIDIA toolkit if enabled in inventory.ini):
   cd "${ANSIBLE_DIR}"
   ansible-playbook -i inventory.ini playbook.yml --limit compute

3. Deploy Docker Compose stack:
   cd "${SCRIPT_DIR}"
   docker compose up -d

4. Set up NFS mounts from Fermi (10GbE optimized for /mnt/datasets):
   # Run on Spark after Fermi's NFS is active:
   ${REPO_ROOT}/scripts/setup-nfs-mount.sh

5. Verify services are running:
   docker ps | grep spark_

${BOLD}Important notes for Spark:${NC}
  • OpenHands API keys (OPENAI/ANTHROPIC) are OPTIONAL — leave blank to use local Ollama only
  • If OPEN_WEBUI_ADMIN_PASSWORD is left unset, Open Web UI generates a random password on first boot
    and prints it to the container logs: docker logs spark_webui | grep -i password
  • NVIDIA toolkit support is controlled by install_nvidia_toolkit=true in inventory.ini (per-host)
  • The compute role includes vars_files: [vars/vault.yml] — vault secrets are required for provisioning

STEPS
}

# --- Main --------------------------------------------------------------------

main() {
    echo -e "${BOLD}${BLUE}"
    cat <<'BANNER'
╔═══════════════════════════════════════════════════════════╗
║     Spark Compute Node (spark-902f) — Setup Helper        ║
║  Ollama · Open WebUI · OpenHands · Netdata | NFS to Fermi ║
╚═══════════════════════════════════════════════════════════╝
BANNER
    echo -e "${NC}"

    check_prerequisites
    validate_env_template
    create_env_file

    echo ""
    log_info "The .env file has been created at: ${ENV_FILE}"
    echo ""
    cat <<'INSTRUCTIONS'
Spark uses a .env file for Docker Compose image overrides and web UI settings.
The Ansible compute role ALSO requires vars/vault.yml (encrypted with ansible-vault)
for Portainer edge agent secrets and other provisioning variables.

This script will:
  1. Create/refresh your .env from the template
  2. Let you edit it in your editor to set image overrides and auth settings
  3. Validate that no placeholders remain
  4. Optionally run Ansible provisioning + Docker stack deployment
INSTRUCTIONS
    echo ""

    if confirm "Open ${ENV_FILE} in your editor now?"; then
        local editor="${EDITOR:-${VISUAL:-vi}}"
        "$editor" "$ENV_FILE" || {
            log_warn "Editor exited with an error or was not found."
            log_info "Please manually edit: ${ENV_FILE}"
        }
    fi

    validate_secrets

    if confirm "Run Ansible provisioning now?"; then
        run_ansible_provisioning
        deploy_stack
    else
        explain_next_steps
    fi

    echo ""
    log_ok "Setup complete!"
}

main "$@"