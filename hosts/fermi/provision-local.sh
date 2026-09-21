#!/bin/bash
# =============================================================================
# Fermi NAS — Phase 1: Local (non-privileged) Provisioning
# -----------------------------------------------------------------------------
# Run AS LabAdmin (no sudo):            bash provision-local.sh
# Creates the storage directory ledger, applies Btrfs CoW attributes where safe,
# and verifies the NFS daemon stack is alive before root-phase work begins.
# Idempotent — safe to re-run. Directory paths mirror
# provisioning/ansible/group_vars/storage.yml (kept in sync manually; this host
# has no local Ansible runtime on Asustor ADM).
# =============================================================================

set -euo pipefail

RED='' GREEN='' YELLOW='' BLUE='' NC=''
if [ -t 1 ]; then
    RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' BLUE='\033[0;34m' NC='\033[0m'
fi

log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error(){ echo -e "${RED}[ERROR]${NC} $*" >&2; }

# --- Precondition: bash (Entware) must exist ---------------------------------
case "$(readlink /proc/$$/exe)" in
    *bash*) : ;;
    *) log_error "This script requires bash. Install via Entware first (opkg install bash)."; exit 1 ;;
esac

# --- Identity ------------------------------------------------------------------
LAB_UID=$(id -u LabAdmin 2>/dev/null || id -u labadmin 2>/dev/null || id -u)
LAB_GID=100   # Asustor 'users' group — Fermi's local admin GID is NOT 1000
log_info "Using UID ${LAB_UID} / GID ${LAB_GID}"

is_empty() { [[ -z "$(ls -A "$1" 2>/dev/null)" ]]; }

declare -a DIRS=(
    "/volume1/dataset-library|0775"
    "/volume1/model-registry|0755"
    "/volume1/model-mgr/weights|0755"
    "/volume1/dataset-mgr/s3_data|0755"
    "/volume1/dataset-mgr/master|0775"
    "/volume2/docker-stacks/ml-storage|0750"
)

log_info "Creating storage directory ledger..."
for entry in "${DIRS[@]}"; do
    path="${entry%%|*}"; mode="${entry##*|}"
    mkdir -p "$path"
    chmod "$mode" "$path" 2>/dev/null || true   # best-effort; owner is LabAdmin anyway
    log_ok "$(printf '%-4s %s' "$path" "(mode $mode)")"
done

# --- Btrfs CoW: disable only on EMPTY SSD-backed paths -------------------------
log_info "Applying chattr +C (CoW off) to empty SSD database paths..."
declare -a NO_COW=("/volume2/postgres-data" "/volume2/docker-stacks/ml-storage")
for path in "${NO_COW[@]}"; do
    if [[ ! -d "$path" ]]; then continue; fi
    if is_empty "$path"; then
        chattr +C "$path" 2>/dev/null && log_ok "chattr +C applied: $path" \
            || log_warn "chattr +C failed for $path (filesystem may not support it)"
    else
        log_warn "Skipping chattr +C — NOT empty: $path (data already present)"
    fi
done

# --- Writability spot-check -----------------------------------------------------
if touch /volume1/dataset-library/.wtest.$$ 2>/dev/null; then
    rm -f /volume1/dataset-library/.wtest.$$
    log_ok "/volume1/dataset-library is writable by LabAdmin"
else
    log_warn "/volume1/dataset-library is NOT writable — check ownership before compose phase"
fi

# --- NFS daemon liveness (root-phase prerequisite) ------------------------------
if ps w | grep -qE '^\s*[0-9]+ root.*rpc\.nfsd'; then
    log_ok "NFS server daemons running (rpc.nfsd)"
else
    log_warn "rpc.nfsd not found in process list. On Asustor ADM, enable the NFS Server app via the NAS UI (Apps → NFS Server), then re-run this script."
fi

# --- Housekeeping note -----------------------------------------------------------
[[ -d /volume1/postgres-data ]] && \
    log_warn "Legacy dir /volume1/postgres-data exists — compose uses /volume2/postgres-data; verify it's empty and remove if unused"

echo ""
log_info "Phase 1 complete. Next steps:"
log_info "  1) Edit hosts/fermi/.env with real secrets (see .env.template)"
log_info "  2) Run: sudo bash provision-root.sh   (NFS exports + Docker stack)"
