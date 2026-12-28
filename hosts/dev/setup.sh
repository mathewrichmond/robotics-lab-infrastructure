#!/usr/bin/env bash
# =============================================================================
# Dev Host — Target Provisioning Setup Helper (slim orchestrator)
# -----------------------------------------------------------------------------
# Run this from your laptop/dev host to prepare a target node for labadmin SSH
# access. The workflow is: password-SSH into the fresh target (optional, one-time),
# configure SSH config + auto-mounts on the dev host so you can browse the
# target in VSCode Remote-SSH. All steps are idempotent — safe to re-run if
# interrupted or for adding new targets later.
#
# Target-side SSH key provisioning is now handled by Ansible via the roles/ssh-keys/
# role (see provisioning/ansible/playbook.yml). This script only manages dev-host-side
# configuration (keygen, ssh_config, mount helpers) and can optionally bootstrap
# access on a fresh target using password-SSH so that Ansible has an entry point.
# For ongoing key management use:
#   ansible-playbook -i provisioning/ansible/inventory.ini \
#     --limit <group> --tags ssh-keys provisioning/ansible/playbook.yml
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ANSIBLE_DIR="$REPO_ROOT/provisioning/ansible"

# --- Source reusable libraries -------------------------------------------------
source "$SCRIPT_DIR/lib/logging.sh"
source "$SCRIPT_DIR/lib/ssh-config.sh"
source "$SCRIPT_DIR/lib/git-key.sh"
source "$SCRIPT_DIR/lib/mount-helpers.sh"

print_banner "Dev Host — Target Provisioning Helper" "SSH Key Setup · Auto-Mounts · VSCode Remote-SSH"

# --- Validate arguments -------------------------------------------------------
GENERATE_ONLY=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --generate-keys-only)
            GENERATE_ONLY=true
            shift
            ;;
        *)
            break
            ;;
    esac
done

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 [--generate-keys-only] <target-hostname> [<target-hostname2> ...]"
    echo ""
    echo "--generate-keys-only  Only generate SSH keypairs + register git deploy key, skip target config."
    echo ""
    echo "Targets must be defined in provisioning/ansible/inventory.ini."
    echo "Examples:"
    echo "  $0 shannon.local"
    echo "  $0 --generate-keys-only"
    echo "  $0 fermi.local spark-902f.local"
    exit 1
fi

# --- Step 1: Generate SSH maintenance + git keypairs --------------------------
log_info "Step 1/3 — Generating maintenance and git SSH keys..."

SSH_DIR="$HOME/.ssh"
if [[ ! -d "$SSH_DIR" ]]; then
    mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR"
fi

# --- Maintenance keypair (for SSH access to target hosts as labadmin) ---------
KEY_NAME="labadmin-maintenance"
PUB_KEY="${SSH_DIR}/${KEY_NAME}.pub"
PRIV_KEY="${SSH_DIR}/${KEY_NAME}"

gitkey_generate_keypair "$PRIV_KEY" "$(whoami)@$(hostname)-$(date +%Y%m%d)" || {
    log_error "Maintenance SSH key generation failed."
    exit 1
}

# --- Git keypair (for cloning the infra repo over SSH as labadmin on targets) -
GIT_KEY_NAME="labadmin-git"
GIT_PRIV_KEY="${SSH_DIR}/${GIT_KEY_NAME}"
GIT_PUB_KEY="${SSH_DIR}/${GIT_KEY_NAME}.pub"

gitkey_generate_keypair "$GIT_PRIV_KEY" "$(whoami)@$(hostname)-git-$(date +%Y%m%d)" || {
    log_error "Git SSH key generation failed."
    exit 1
}

# --- Register the git public key as a GitHub repo deploy key (read-only) ------
REPO_OWNER="mathewrichmond"
REPO_NAME="robotics-lab-infrastructure"
DEPLOY_LABEL="${GIT_KEY_NAME}-$(hostname)"

gitkey_register_deploy_key "$REPO_OWNER" "$REPO_NAME" "$DEPLOY_LABEL" "$GIT_PUB_KEY" \
    "repo,read:public_key,write:public_key" || true

# --- If --generate-keys-only, stop here (skip target configuration) ------------
if [[ "$GENERATE_ONLY" == "true" ]]; then
    echo ""
    log_ok "Keys generated and registered. Skipping target configuration."
    echo -e "${YELLOW}Maintenance key:${NC} ${PRIV_KEY}"
    echo -e "${YELLOW}Git key:${NC}        ${GIT_PRIV_KEY}"
    exit 0
fi

# --- Step 2: Configure SSH config + optional one-time bootstrap per target ----
log_info "Step 2/3 — Configuring SSH access for targets..."

for TARGET in "$@"; do
    echo ""
    echo -e "${BOLD}Target: $TARGET${NC}"
    SHORT_NAME="${TARGET%%.*}"

    # Check if key-based SSH already works (Ansible ssh-keys role provisioned it)
    if ssh -o BatchMode=yes -o ConnectTimeout=5 \
        -i "$PRIV_KEY" "labadmin@${TARGET}" 'echo' &>/dev/null 2>&1; then
        log_ok "Key-based access to labadmin@${TARGET} already working."

        # Even if SSH works, ensure the git private key + config are present so
        # `git clone` over SSH succeeds without prompting for a passphrase.
        install_git_key_on_target "$TARGET"
    else
        log_warn "No key-based SSH access to ${TARGET} yet."

        # Offer optional password-SSH bootstrap so Ansible has an entry point.
        if confirm "Attempt one-time password bootstrap for ${TARGET}? (recommended)"; then
            echo ""
            read -rs -p "  Enter password for labadmin@${TARGET}: " SSH_PASS && echo ""

            if command -v sshpass &>/dev/null; then
                # --- Bootstrap: install maintenance pubkey + git private key ----
                if sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no \
                    "labadmin@${TARGET}" "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys << 'KEYEOF'
$(cat "$PUB_KEY")
KEYEOF
chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys" 2>/dev/null; then
                    log_ok "Key installed on ${TARGET} via password-SSH."

                    # Install git private key + ssh config so `git clone` works
                    install_git_key_on_target "$TARGET" "$SSH_PASS"
                else
                    log_error "Could not install key on ${TARGET}. See manual instructions below."
                fi
            else
                _bootstrap_manual_instructions "$TARGET" "$PUB_KEY" "$GIT_PRIV_KEY"
            fi

            # Verify key access now works
            if ssh -o BatchMode=yes -o ConnectTimeout=5 \
                -i "$PRIV_KEY" "labadmin@${TARGET}" 'echo' &>/dev/null 2>&1; then
                log_ok "Key-based SSH to labadmin@${TARGET} verified."
            else
                log_error "Could not verify key access to ${TARGET}. Check the target host."
            fi

            echo ""
            echo -e "${YELLOW}NOTE:${NC} Ongoing key management is handled by Ansible. Run:"
            echo "  ansible-playbook -i provisioning/ansible/inventory.ini \\"
            echo "    --limit <group> --tags ssh-keys provisioning/ansible/playbook.yml"
        else
            log_warn "Password bootstrap declined. Skipping automated key install for ${TARGET}."
        fi
    fi

    # --- Update ~/.ssh/config (idempotent) -----------------------------------
    SSH_CONFIG="$HOME/.ssh/config"
    if [[ ! -f "$SSH_CONFIG" ]]; then touch "$SSH_CONFIG"; chmod 600 "$SSH_CONFIG"; fi

    sshconfig_remove_block "$SSH_CONFIG" "$SHORT_NAME"
    cat <<EOF | sshconfig_upsert_block "$SSH_CONFIG" "$SHORT_NAME"

# --- BEGIN ${SHORT_NAME} --- (managed by hosts/dev/setup.sh)
Host ${SHORT_NAME}
    HostName ${TARGET}
    User labadmin
    IdentityFile ${PRIV_KEY}
    IdentitiesOnly yes
# --- END ${SHORT_NAME} ---
EOF

    echo -e "${GREEN}[OK]${NC} SSH config updated for ${SHORT_NAME}"
done

# --- Step 3: Generate mount helpers + VSCode instructions --------------------
log_info "Step 3/3 — Generating auto-mount helpers and VSCode instructions..."

MOUNT_DIR="$HOME/mnt"
mkdir -p "$MOUNT_DIR"

echo ""
for TARGET in "$@"; do
    SHORT_NAME="${TARGET%%.*}"
    mount_generate_helper "$SCRIPT_DIR" "$SHORT_NAME" "$TARGET" "$PRIV_KEY"
done

# --- Final instructions -------------------------------------------------------
echo ""
echo -e "${BOLD}${GREEN}=== Setup Complete ===${NC}"
echo ""
echo -e "${YELLOW}Next steps for each target:${NC}"
for TARGET in "$@"; do
    SHORT="${TARGET%%.*}"
    echo "  ${BOLD}$SHORT${NC}:"
    echo "    1. Connect via VSCode Remote-SSH: Cmd+Shift+P → 'Remote-SSH: Connect to Host' → select '${SHORT}'"
    echo "    2. In the remote window, clone this repo as labadmin (the git key is already installed):"
    echo "       git clone git@github.com:mathewrichmond/robotics-lab-infrastructure.git ~/robotics-lab-infrastructure"
    echo "    3. Run that target's setup script:"
    echo "       cd ~/robotics-lab-infrastructure/hosts/${SHORT}"
    echo "       ./setup.sh"
    echo ""
done

echo -e "${BOLD}Mount commands (optional, for browsing files in VSCode):${NC}"
for TARGET in "$@"; do
    SHORT="${TARGET%%.*}"
    echo "  ${SCRIPT_DIR}/mount-${SHORT}.sh"
done