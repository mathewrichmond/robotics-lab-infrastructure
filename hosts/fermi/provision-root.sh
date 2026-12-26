#!/bin/bash
# =============================================================================
# Fermi NAS — Phase 2: Root Provisioning (NFS exports) + Docker Stack Deploy
# -----------------------------------------------------------------------------
# Run AS LabAdmin with sudo available:   bash provision-root.sh
#   - Deploys /etc/exports from the repo template (nfs-exports.j2, static copy)
#     and reloads them via exportfs. On Asustor ADM the NFS server is managed by
#     the vendor daemon stack; if `exportfs` reports no effect, enable "NFS Server"
#     in the NAS UI so it picks up /etc/exports on next start.
#   - Then deploys the docker-compose stack (sudo docker compose).
# Idempotent — safe to re-run after changing .env or exports.
# =============================================================================

set -euo pipefail

if [[ ! -t 1 ]]; then RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''
else RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
fi
log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error(){ echo -e "${RED}[ERROR]${NC} $*" >&2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
EXPORTS_TEMPLATE="$REPO_ROOT/provisioning/ansible/templates/nfs-exports.j2"

# --- Precondition: .env with real secrets --------------------------------------
ENV_FILE="$SCRIPT_DIR/.env"
if [[ ! -f "$ENV_FILE" ]]; then
    log_error ".env not found at $ENV_FILE — run 'cp .env.template .env' and fill in secrets first." >&2; exit 1
fi
if grep -qE '^([A-Z_]+)=(changeme|your-[a-z-]*here)' <(grep -vE '^\s*#' "$ENV_FILE"); then
    log_warn "WARNING: placeholder values (changeme*/your-*-here) still present in .env:"
    grep -nE '(changeme|your-[a-z-]*here)' "$ENV_FILE" | sed 's/^/         /' || true
    echo ""
    read -rp "Continue anyway? [y/N]: " ans; [[ "$ans" =~ ^[Yy] ]] || { log_info "Aborted."; exit 1; }
fi

# --- Phase A: NFS exports --------------------------------------------------------
log_info "Deploying NFS exports from $EXPORTS_TEMPLATE ..."
if [[ ! -f "$EXPORTS_TEMPLATE" ]]; then
    log_error "Exports template not found — wrong repo checkout?" >&2; exit 1
fi

sudo cp "$EXPORTS_TEMPLATE" /etc/exports.new
sudo chmod 0644 /etc/exports.new
sudo mv /etc/exports.new /etc/exports   # atomic replace, avoids truncating live file as non-root
log_ok "/etc/exports updated:"
sudo grep -vE '^\s*(#|$)' /etc/exports | sed 's/^/         /' || true

if command -v exportfs >/dev/null 2>&1; then
    sudo exportfs -ra && log_ok "exportfs -ra succeeded — exports reloaded in kernel NFS server" \
        || log_warn "exportfs failed (rc=$?) — if the vendor NFS app manages exports, enable/restart it via NAS UI"
else
    log_warn "exportfs not found on PATH — reload NFS service via NAS UI instead."
fi

sleep 1
echo ""
log_info "Active exports as seen by this host:"
showmount -e localhost 2>/dev/null | sed 's/^/         /' || log_warn "showmount returned nothing — check NFS Server is enabled in NAS UI"

# --- Phase A2: host-mounted data dir ownership (containers run as PUID:PGID 1000:1000) ------
# Asustor creates new dirs owned by uid/gid 70 ('admin'), which is NOT our container identity,
# so every host path we bind-mount read-write must be chowned or the service crash-loops with
# 'file access denied' (observed with MinIO on /volume1/dataset-library).
log_info "Setting host-mounted data directory ownership to 1000:1000 for container users..."
for d in /volume2/postgres-data /volume2/mariadb-data \
         /volume1/dataset-library /volume1/model-registry /volume1/model-mgr/weights \
         /volume1/dataset-mgr/s3_data /volume1/dataset-mgr/master; do
    if [[ -d "$d" ]]; then
        sudo chown -R 1000:1000 "$d" && log_ok "chown 1000:1000 $d" || log_warn "chown failed on $d — check manually before compose up"
    fi
done

# --- Phase B: Docker compose stack -------------------------------------------------
cd "$SCRIPT_DIR"
SUDO_DOCKER="sudo docker"

log_info "Deploying compose stack (this pulls images on first run)..."
$SUDO_DOCKER compose pull   # surfaces auth/network failures early, before up -d
$SUDO_DOCKER compose up -d

echo ""
log_ok "Stack started. Container status:"
$SUDO_DOCKER ps --format 'table {{.Names}}\t{{.Status}}' | sed 's/^/         /' || true

cat <<'NEXT'

Next verification steps (from any host with network access):
  - psql:      docker exec nas_postgres pg_isready
  - MinIO:     curl http://192.168.0.148:9000/minio/health/live   (expect {"status":"OK"})
  - MLflow:    curl -I http://192.168.0.148:5000
  - NFS from Spark later: showmount -e fermi.local && mount test per scripts/setup-nfs-mount.sh
NEXT
