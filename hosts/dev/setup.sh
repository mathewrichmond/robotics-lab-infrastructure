#!/usr/bin/env bash
# =============================================================================
# Dev Host — Target Provisioning Setup Helper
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

if [[ -t 1 ]]; then
    RED='\033[0;31m'   GREEN='\033[0;32m'   YELLOW='\033[1;33m'
    BLUE='\033[0;34m'  BOLD='\033[1m'       NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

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
║          Dev Host — Target Provisioning Helper            ║
║   SSH Key Setup · Auto-Mounts · VSCode Remote-SSH        ║
╚═══════════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

# --- Validate arguments -------------------------------------------------------
if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <target-hostname> [<target-hostname2> ...]"
    echo ""
    echo "Targets must be defined in provisioning/ansible/inventory.ini."
    echo "Examples:"
    echo "  $0 shannon.local"
    echo "  $0 fermi.local spark-902f.local"
    exit 1
fi

# --- Step 1: Generate SSH maintenance keypair ---------------------------------
log_info "Step 1/3 — Generating maintenance SSH key..."

SSH_DIR="$HOME/.ssh"
KEY_NAME="labadmin-maintenance"
PUB_KEY="${SSH_DIR}/${KEY_NAME}.pub"
PRIV_KEY="${SSH_DIR}/${KEY_NAME}"

if [[ ! -d "$SSH_DIR" ]]; then
    mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR"
fi

if [[ -f "$PRIV_KEY" ]]; then
    log_ok "Key already exists at $PRIV_KEY — skipping generation."
else
    echo ""
    ssh-keygen -t ed25519 -f "$PRIV_KEY" -N '' \
        -C "$(whoami)@$(hostname)-$(date +%Y%m%d)" || {
        log_error "SSH key generation failed."
        exit 1
    }
    chmod 600 "$PRIV_KEY" && chmod 644 "$PUB_KEY"
    log_ok "Generated ed25519 keypair: $PRIV_KEY"
fi

# --- Step 2: Configure SSH config + optional one-time bootstrap per target ----
log_info "Step 2/3 — Configuring SSH access for targets..."

for TARGET in "$@"; do
    echo ""
    echo -e "${BOLD}Target: $TARGET${NC}"

    # Check if key-based SSH already works (Ansible ssh-keys role provisioned it)
    if ssh -o BatchMode=yes -o ConnectTimeout=5 \
        -i "$PRIV_KEY" "labadmin@${TARGET}" 'echo' &>/dev/null 2>&1; then
        log_ok "Key-based access to labadmin@${TARGET} already working."
    else
        log_warn "No key-based SSH access to ${TARGET} yet."

        # Offer optional password-SSH bootstrap so Ansible has an entry point.
        if confirm "Attempt one-time password bootstrap for ${TARGET}? (recommended)"; then
            echo ""
            read -rs -p "  Enter password for labadmin@${TARGET}: " SSH_PASS && echo ""

            if command -v sshpass &>/dev/null; then
                if sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no \
                    "labadmin@${TARGET}" "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys << 'KEYEOF'
$(cat "$PUB_KEY")
KEYEOF
chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys" 2>/dev/null; then
                    log_ok "Key installed on ${TARGET} via password-SSH."
                else
                    log_error "Could not install key on ${TARGET}. See manual instructions below."
                fi
            else
                log_warn "sshpass not installed — cannot automate. Manual bootstrap required:"
                echo ""
                echo "    ssh labadmin@${TARGET}"
                echo "    mkdir -p ~/.ssh"
                echo "    cat >> ~/.ssh/authorized_keys <<< '\$(cat $PUB_KEY)'"
                echo "    chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys"
            fi

            # Verify key access now works
            if ssh -o BatchMode=yes -o ConnectTimeout=5 \
                -i "$PRIV_KEY" "labadmin@${TARGET}" 'echo' &>/dev/null 2>&1; then
                log_ok "Key-based SSH to labadmin@${TARGET} verified."
            else
                log_error "Could not verify key access to ${TARGET}. Check the target host."
            fi
        fi

        echo ""
        echo -e "${YELLOW}NOTE:${NC} Ongoing key management is handled by Ansible. Run:"
        echo "  ansible-playbook -i provisioning/ansible/inventory.ini \\"
        echo "    --limit <group> --tags ssh-keys provisioning/ansible/playbook.yml"
    fi

    # --- Update ~/.ssh/config (idempotent) -----------------------------------
    SSH_CONFIG="$HOME/.ssh/config"
    if [[ ! -f "$SSH_CONFIG" ]]; then touch "$SSH_CONFIG"; chmod 600 "$SSH_CONFIG"; fi

    SHORT_NAME="${TARGET%%.*}"

    # Remove existing block and re-add (idempotent update)
    grep -v "^Host ${SHORT_NAME}$" "$SSH_CONFIG" | \
        awk "/^Host /{p=0} /^# --- BEGIN ${SHORT_NAME} ---/{p=1;next} /^# --- END ${SHORT_NAME} ---/{p=0;next} !p" > "${SSH_CONFIG}.tmp" || true
    mv "${SSH_CONFIG}.tmp" "$SSH_CONFIG" 2>/dev/null || true

    cat >> "$SSH_CONFIG" <<EOF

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
    MOUNT_POINT="${MOUNT_DIR}/${SHORT_NAME}"
    mkdir -p "$MOUNT_POINT"

    # Generate per-target mount helper script
    HELPER_SCRIPT="$SCRIPT_DIR/mount-${SHORT_NAME}.sh"
    cat > "$HELPER_SCRIPT" <<EOF
#!/usr/bin/env bash
# Auto-generated by hosts/dev/setup.sh — mounts ${TARGET} via SSHFS.
set -euo pipefail

MOUNT_POINT="${MOUNT_POINT}"
HOST="${SHORT_NAME}"
KEY="$(echo ~)/.ssh/${KEY_NAME}"

if mount | grep -q "\$MOUNT_POINT"; then
    echo "Already mounted at \$MOUNT_POINT"
    exit 0
fi

mkdir -p "\$MOUNT_POINT"
EOF

    # OS-specific mount command
    if [[ "$(uname)" == "Darwin" ]]; then
        cat >> "$HELPER_SCRIPT" <<EOF
sshfs -o IdentityFile="\$KEY" -o IdentitiesOnly=yes \${HOST}:"/" "\$MOUNT_POINT" 2>/dev/null || {
    echo "Install sshfs: brew install gromgit/fuse-sshfs/sshfs"
    exit 1
}
echo "Mounted ${TARGET} at \$MOUNT_POINT"
EOF
    else
        cat >> "$HELPER_SCRIPT" <<EOF
sshfs -o IdentityFile="\$KEY" -o IdentitiesOnly=yes \${HOST}:"/" "\$MOUNT_POINT" || {
    echo "Install sshfs: sudo apt install sshfs"
    exit 1
}
echo "Mounted ${TARGET} at \$MOUNT_POINT"
EOF
    fi

    chmod +x "$HELPER_SCRIPT"
    log_ok "Mount helper generated: $HELPER_SCRIPT (run to mount)"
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
    echo "    2. In the remote window, clone this repo as labadmin:"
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