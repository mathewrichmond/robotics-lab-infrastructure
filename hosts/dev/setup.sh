#!/usr/bin/env bash
# =============================================================================
# Dev Host — Target Provisioning Setup Helper
# -----------------------------------------------------------------------------
# Run this from your laptop/dev host to prepare a target node for labadmin SSH
# access. The workflow is: password-SSH into the fresh target, install the dev
# host's maintenance key as labadmin, configure SSH config + auto-mounts on the
# dev host so you can browse the target in VSCode Remote-SSH. All steps are
# idempotent — safe to re-run if interrupted or for adding new targets later.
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
log_info "Step 1/4 — Generating maintenance SSH key..."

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

# --- Step 2: Bootstrap SSH key onto each target -------------------------------
log_info "Step 2/4 — Bootstrapping labadmin access on targets..."

if [[ ! -f "${ANSIBLE_DIR}/inventory.ini" ]]; then
    log_error "inventory.ini not found at ${ANSIBLE_DIR}"
    exit 1
fi

for TARGET in "$@"; do
    echo ""
    echo -e "${BOLD}Target: $TARGET${NC}"

    # Look up host details from inventory.ini
    INVENTORY_LINE=$(grep "^${TARGET%%.*}\." "${ANSIBLE_DIR}/inventory.ini" 2>/dev/null || \
                     grep -E "^\s*${TARGET}\b" "${ANSIBLE_DIR}/inventory.ini" 2>/dev/null || true)

    if [[ -z "$INVENTORY_LINE" ]]; then
        log_warn "Target '$TARGET' not found in inventory.ini — proceeding with hostname only."
        TARGET_IP="$TARGET"
        BOOTSTRAP_USER=""
    else
        # Extract ansible_host and ansible_user from the inventory line
        TARGET_IP=$(echo "$INVENTORY_LINE" | grep -oP 'ansible_host=\K\S+' || echo "")
        BOOTSTRAP_USER=$(echo "$INVENTORY_LINE" | grep -oP 'ansible_user=\K\S+' || echo "root")
    fi

    HOST_TO_SSH="${TARGET_IP:-$TARGET}"
    USER_FOR_BOOTSTRAP="${BOOTSTRAP_USER:-root}"

    # Check if key is already installed (idempotent)
    if ssh -o BatchMode=yes -o ConnectTimeout=5 \
        -i "$PRIV_KEY" "labadmin@${HOST_TO_SSH}" 'echo' &>/dev/null 2>&1; then
        log_ok "Key-based access to labadmin@${TARGET} already working — skipping bootstrap."
    else
        echo ""
        read -rs -p "  Enter password for ${USER_FOR_BOOTSTRAP}@${HOST_TO_SSH}: " SSH_PASS && echo ""

        # Use sshpass if available, otherwise fall back to manual instructions
        if command -v sshpass &>/dev/null; then
            install_key_to_target() {
                local host="$1" user="$2" pass="$3" pubkey="$4"
                # Try creating labadmin user + installing key (Linux) or just adding key (macOS/existing)
                sshpass -p "$pass" ssh -o StrictHostKeyChecking=no \
                    "${user}@${host}" "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys <<< '$(cat "$pubkey")' && chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys" 2>/dev/null || {
                    # If direct append fails, try with sudo for root user creating labadmin home
                    sshpass -p "$pass" ssh -o StrictHostKeyChecking=no \
                        "${user}@${host}" "mkdir -p /home/labadmin/.ssh && echo '$(cat "$pubkey")' >> /home/labadmin/.ssh/authorized_keys && chmod 700 /home/labadmin/.ssh && chmod 600 /home/labadmin/.ssh/authorized_keys" 2>/dev/null || return 1
                }
            }

            if install_key_to_target "$HOST_TO_SSH" "$USER_FOR_BOOTSTRAP" "$SSH_PASS" "$PUB_KEY"; then
                log_ok "Key installed on ${TARGET}."
            else
                # On macOS (shannon) the home is /Users/labadmin, not /home/labadmin
                sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no \
                    "${USER_FOR_BOOTSTRAP}@${HOST_TO_SSH}" "mkdir -p /Users/labadmin/.ssh && echo '$(cat "$PUB_KEY")' >> /Users/labadmin/.ssh/authorized_keys && chmod 700 /Users/labadmin/.ssh && chmod 600 /Users/labadmin/.ssh/authorized_keys" 2>/dev/null || {
                    log_error "Could not install key on ${TARGET}. You may need to do this manually."
                    echo "    Manual: SSH as root/temp-user and run:"
                    echo "      mkdir -p ~labadmin/.ssh"
                    echo "      cat >> ~labadmin/.ssh/authorized_keys <<< '\$(cat $PUB_KEY)'"
                    echo "      chmod 700 ~labadmin/.ssh && chmod 600 ~labadmin/.ssh/authorized_keys"
                }
            fi
        else
            log_warn "sshpass not installed — providing manual bootstrap instructions."
            echo ""
            echo "    Run this manually to install your key on ${TARGET}:"
            echo "      ssh ${USER_FOR_BOOTSTRAP}@${HOST_TO_SSH}"
            echo "      mkdir -p ~labadmin/.ssh"
            echo "      cat >> ~labadmin/.ssh/authorized_keys <<< '\$(cat $PUB_KEY)'"
            echo "      chmod 700 ~labadmin/.ssh && chmod 600 ~labadmin/.ssh/authorized_keys"
            confirm "Did you manually install the key?" || { log_error "Cannot continue without key installed."; exit 1; }
        fi

        # Verify key access now works
        if ssh -o BatchMode=yes -o ConnectTimeout=5 \
            -i "$PRIV_KEY" "labadmin@${HOST_TO_SSH}" 'echo' &>/dev/null 2>&1; then
            log_ok "Key-based SSH to labadmin@${TARGET} verified."
        else
            log_error "Could not verify key access to labadmin@${TARGET}. Check the target host."
            exit 1
        fi
    fi

    # --- Step 3: Update ~/.ssh/config (idempotent) ---------------------------
    SSH_CONFIG="$HOME/.ssh/config"
    if [[ -f "$SSH_CONFIG" ]] && grep -q "^Host ${TARGET%%.*}$" "$SSH_CONFIG"; then
        log_ok "SSH config entry for ${TARGET%%.*} already exists — updating."
    fi

    # Remove existing block and re-add (idempotent update)
    if [[ -f "$SSH_CONFIG" ]]; then
        grep -v "^Host ${TARGET%%.*}$" "$SSH_CONFIG" | \
            awk "/^Host /{p=0} /^# --- BEGIN ${TARGET%%.*} ---/{p=1;next} /^# --- END ${TARGET%%.*} ---/{p=0;next} !p" > "${SSH_CONFIG}.tmp" || true
        mv "${SSH_CONFIG}.tmp" "$SSH_CONFIG" 2>/dev/null || true
    fi

    cat >> "$SSH_CONFIG" <<EOF

# --- BEGIN ${TARGET%%.*} --- (managed by hosts/dev/setup.sh)
Host ${TARGET%%.*}
    HostName ${HOST_TO_SSH}
    User labadmin
    IdentityFile ${PRIV_KEY}
    IdentitiesOnly yes
# --- END ${TARGET%%.*} ---
EOF

    echo -e "${GREEN}[OK]${NC} SSH config updated for ${TARGET%%.*}"
done

# --- Step 4: Generate mount helpers + VSCode instructions --------------------
log_info "Step 4/4 — Generating auto-mount helpers and VSCode instructions..."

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