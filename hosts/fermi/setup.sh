#!/usr/bin/env bash
# =============================================================================
# Fermi NAS — First-Time Setup Helper Script
# -----------------------------------------------------------------------------
# This script guides you through the manual secrets configuration required to
# deploy the Fermi storage node (PostgreSQL, pgAdmin, MariaDB/NPM DB, MinIO).
# It does NOT run any Ansible playbooks — it only prepares .env and validates.
#
# Usage:  ./setup.sh          # interactive walkthrough
#         bash -n setup.sh    # syntax check only
# =============================================================================

set -euo pipefail

# --- Globals -----------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"
ENV_TEMPLATE="${SCRIPT_DIR}/.env.template"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
VAULT_PASS_FILE="${REPO_ROOT}/provisioning/ansible/.vault_pass.txt"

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

    # Ansible (for later playbook runs)
    if ! command -v ansible-playbook &>/dev/null; then
        missing+=("ansible")
    else
        log_ok "Ansible found: $(ansible-playbook --version | head -1)"
    fi

    # Docker / docker compose (Fermi runs containers directly, not via Ansible)
    if ! command -v docker &>/dev/null; then
        missing+=("docker")
    else
        log_ok "Docker found: $(docker --version)"
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required tools: ${missing[*]}"
        echo ""
        echo "Install on Fermi (Ubuntu/Debian ADM):"
        echo "  sudo apt update && sudo apt install -y ansible docker.io"
        exit 1
    fi

    # Check that we're in the right repo structure
    if [[ ! -f "${REPO_ROOT}/provisioning/ansible/playbook.yml" ]]; then
        log_error "Could not find provisioning/ansible/playbook.yml — are you in the right directory?"
        exit 1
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
            # Generate a minimal .env inline
            generate_minimal_env
            log_warn "No .env.template found — generated minimal .env."
        fi
    fi
}

generate_minimal_env() {
    cat > "$ENV_FILE" <<'ENVEOF'
# Fermi Node Environment Variables (minimal fallback)
PUID=1000
PGID=1000

POSTGRES_USER=labadmin
POSTGRES_PASSWORD=changeme_postgres_password
POSTGRES_DB=grafana

PGADMIN_DEFAULT_EMAIL=admin@robotics-lab.org
PGADMIN_DEFAULT_PASSWORD=changeme_pgadmin_password

MYSQL_ROOT_PASSWORD=changeme_mysql_root_password
MYSQL_DATABASE=npm
MYSQL_USER=npm_user
MYSQL_PASSWORD=changeme_mysql_password

MINIO_ROOT_USER=labadmin
MINIO_ROOT_PASSWORD=changeme_minio_password

PORTAINER_EDGE_AGENT_ID=fermi-edge-node-01
PORTAINER_EDGE_KEY=your-portainer-edge-registration-key-here
ENVEOF
}

validate_secrets() {
    local placeholder_pattern='(changeme-|your-[a-z]+-)'
    local placeholders_found=()

    if [[ ! -f "$ENV_FILE" ]]; then
        log_error ".env file not found after creation attempt."
        exit 1
    fi

    # Check each known secret variable individually for placeholders
    local required_vars=(
        POSTGRES_PASSWORD
        PGADMIN_DEFAULT_PASSWORD
        MYSQL_ROOT_PASSWORD
        MYSQL_PASSWORD
        MINIO_ROOT_PASSWORD
        PORTAINER_EDGE_KEY
    )

    echo ""
    log_info "Validating secrets in ${ENV_FILE}..."

    while IFS= read -r line; do
        # Skip comments and blank lines
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue

        local var_name="${line%%=*}"
        local var_value="${line#*=}"

        for req_var in "${required_vars[@]}"; do
            if [[ "$var_name" == "$req_var" ]]; then
                # Check for placeholder patterns: changeme-*, your-*-here, <...>
                if echo "$var_value" | grep -qE '(changeme-|your-[a-z]+-)' \
                   || [[ "$var_value" == *"changeme"* ]] \
                   || [[ "$var_value" == "<set-"* ]]; then
                    placeholders_found+=("$var_name")
                fi
            fi
        done
    done < "$ENV_FILE"

    if [[ ${#placeholders_found[@]} -gt 0 ]]; then
        echo ""
        log_error "The following secrets still contain placeholder values:"
        for v in "${placeholders_found[@]}"; do
            echo "   • ${v}"
        done
        echo ""
        echo "Edit ${ENV_FILE} and replace all 'changeme-*' / 'your-*-here' values."
        exit 1
    else
        log_ok "All ${#required_vars[@]} secret variables validated — no placeholders remain."
    fi
}

explain_next_steps() {
    cat <<STEPS

${BOLD}${GREEN}=== Fermi NAS Setup Complete ===${NC}

Your .env file is ready at:  ${ENV_FILE}

${BOLD}Next steps:${NC}

1. Review and edit secrets (if not done already):
   $EDITOR "${ENV_FILE}"

2. Deploy the storage stack with Docker Compose:
   cd "${SCRIPT_DIR}"
   docker compose up -d

3. Provision NFS exports and directory structure via Ansible:
   cd "${REPO_ROOT}/provisioning/ansible"
   ansible-playbook -i inventory.ini playbook.yml --limit storage

4. Verify services are running:
   docker ps | grep nas_

5. Configure Portainer edge agent (registers Fermi with Shannon):
   The PORTAINER_EDGE_KEY in .env is used by the deploy-stack.sh script.
   Ensure it matches your Shannon Portainer Edge endpoint key.

${BOLD}Important notes for Fermi:${NC}
  • PostgreSQL data lives on /volume2/postgres-data (SSD — CoW disabled via chattr +C)
  • Dataset library is exported over NFS at /volume1/dataset-library (HDD pool, CoW enabled)
  • The Ansible storage role handles Btrfs CoW attributes and NFS exports automatically
  • Spark compute nodes mount datasets from Fermi's NFS exports — run Spark setup after this

STEPS
}

# --- Main --------------------------------------------------------------------

main() {
    echo -e "${BOLD}${BLUE}"
    cat <<'BANNER'
╔═══════════════════════════════════════════════════════════╗
║          Fermi NAS — First-Time Setup Helper             ║
║  Storage Node | PostgreSQL · pgAdmin · MariaDB · MinIO   ║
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
Fermi uses a .env file (not Ansible Vault) for Docker Compose secrets because
the storage role in playbook.yml does NOT include vars_files: [vars/vault.yml].

This means you must manually edit .env to replace all placeholder values.
The script will now validate that no placeholders remain.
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
    explain_next_steps
}

main "$@"