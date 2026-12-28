#!/usr/bin/env bash
# =============================================================================
# labctl — Unified Lab Infrastructure Lifecycle Manager
# -----------------------------------------------------------------------------
# Provides consistent bringup, teardown, update, and cleanup operations across
# all nodes (shannon gateway, fermi storage NAS, spark DGX compute, oppy Ubuntu inference workstation) to prevent
# stale container/volume issues that cause authentication failures and port bind
# conflicts after version upgrades or crashes.
#
# Usage: ./labctl.sh <command> [options]
#   Commands: bringup | teardown | update | cleanup | status | verify-auth | backup
#   (backup is shannon-only: targeted gateway-stack backup to /Volumes/shannon-backup,
#    see scripts/backup-gateway.sh and docs/backup-restore.md)
# Options: --node shannon|fermi|spark-902f|oppy|all  (default: all)
#          --yes    Skip interactive confirmation prompts
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ANSIBLE_DIR="$REPO_ROOT/provisioning/ansible"
HOSTS_DIR="$REPO_ROOT/hosts"

# Color codes for output (disabled if not a TTY)
if [[ -t 1 ]]; then
    RED='\033[0;31m'   GREEN='\033[0;32m'   YELLOW='\033[1;33m'
    BLUE='\033[0;34m'  BOLD='\033[1m'       NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

# Default options
NODE="all"
ASSUME_YES=false

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

confirm() {
    if [[ "$ASSUME_YES" == "true" ]]; then return 0; fi
    local prompt="${1:-Continue?}" response
    read -rp "$(echo -e "${YELLOW}${prompt} [y/N]: ${NC}")" response
    case "$response" in [yY]|[yE][eE][sS]) return 0 ;; *) return 1 ;; esac
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        bringup|teardown|update|cleanup|status|verify-auth|backup) COMMAND="$1"; shift ;;
        --node) NODE="$2"; shift 2 ;;
        --yes|-y) ASSUME_YES=true; shift ;;
        *) log_error "Unknown option: $1"; exit 1 ;;
    esac
done

COMMAND="${COMMAND:-status}"

# Map node names to their compose file paths and SSH targets
get_node_config() {
    case "$NODE" in
        shannon|shannon.local)   echo "compose=$HOSTS_DIR/shannon/docker-compose.yml;data_dir=/var/gateway-data/portainer/data;ssh_target=labadmin@192.168.0.15" ;;
        fermi|fermi.local)      echo "compose=$HOSTS_DIR/fermi/docker-compose.yml;data_dir=/volume2/postgres-data;ssh_target=labadmin@192.168.0.148" ;;
        spark-902f|spark)       echo "compose=$HOSTS_DIR/spark-902f/docker-compose.yml;data_dir=/var/infra-data;ssh_target=labadmin@192.168.0.163" ;;
        oppy|oppy.local)        echo "compose=$HOSTS_DIR/oppy/docker-compose.yml;data_dir=/var/infra-data;ssh_target=labadmin@192.168.0.17" ;;  # Ubuntu x86_64 inference node (re-imaged from Windows 2026-10-01); vLLM 5090 :8000, Netdata :19999, router :4000 (profile)
        all)                    echo "all" ;;
        *)                      log_error "Unknown node: $NODE"; exit 1 ;;
    esac
}

# =============================================================================
# Commands
# =============================================================================

cmd_bringup() {
    log_info "${BOLD}Bringing up${NC} stack on node(s): $NODE"

    if [[ "$NODE" == "all" ]]; then
        for n in shannon fermi spark-902f oppy; do
            echo "" && log_info "=== Bringing up $n ==="
            ./labctl.sh bringup --node "$n"$([[ "$ASSUME_YES" == "true" ]] && echo ' --yes')
        done
        return
    fi

    local config=$(get_node_config)
    IFS=';' read -r compose data_dir ssh_target <<< "$config"

    # 1. Pre-flight: ensure no stale containers/volumes from previous runs  
    log_info "Step 1/4 — Cleaning stale state..."
    docker-compose -f "$compose" down --remove-orphans --timeout 10 2>/dev/null || true
    # Remove unnamed Docker volumes that persist across deployments and cause auth issues  
    docker volume ls -q --filter dangling=true | while read vol; do docker volume rm "$vol" 2>/dev/null || true; done

    # Explicitly remove the compose-managed network to clear Docker's internal port allocation map.
    # When containers crash-loop during deployment, dockerd retains stale "port already allocated"
    # bookkeeping in its own metadata store (NOT visible via /proc/net/tcp or docker ps). This causes
    # subsequent deploys to fail with "bind: address already in use" even though no socket is bound.
    # Removing and recreating the network forces a clean allocation state for all published ports.
    local net_name=""
    if grep -q "networks:" "$compose"; then
        net_name=$(grep -oP '^\s+\K\w+(?=\s*:$)' "$compose" | head -1) || true
    fi
    [[ -z "$net_name" ]] && net_name="${NODE}_lab_network"
    docker network rm "${NODE}_${net_name}" 2>/dev/null || \
        docker network rm "gateway-stack_lab_network" 2>/dev/null || true

    # Node-specific cleanup (Portainer DB wipe for shannon, etc.)  
    case "$NODE" in
        shannon|shannon.local)
            log_info "  Wiping stale Portainer database volumes..."
            rm -rf /var/gateway-data/portainer/data/* 2>/dev/null || true
            mkdir -p /var/gateway-data/portainer/data
            ;;
        fermi|fermi.local)
            log_info "  Ensuring Btrfs CoW settings are correct on NAS volumes..."
            # CoW must be disabled for database paths, enabled for data integrity dirs  
            chattr +C "$data_dir" 2>/dev/null || true
            ;;
    esac

    # 2. Deploy via Ansible (handles secrets, config, and container lifecycle)  
    log_info "Step 2/4 — Provisioning via Ansible..."
    cd "$ANSIBLE_DIR"
    case "$NODE" in
        # NOTE: --yes must NOT enable check mode (was a latent bug: ${ASSUME_YES:+--check})
        shannon|shannon.local) ansible-playbook -i inventory.ini playbook.yml --limit gateway ;;
        fermi|fermi.local)     ansible-playbook -i inventory.ini playbook.yml --limit storage ;;
        spark-902f|spark)      ansible-playbook -i inventory.ini playbook.yml --limit compute --tags compute ;;
        oppy|oppy.local)       ansible-playbook -i inventory.ini playbook.yml --limit compute --tags compute ;;  # Ubuntu compute node (re-imaged 2026-10-01) — same Linux roles as spark-902f
    esac

    # 3. Start Docker Compose stack (use docker-compose v1 — Colima doesn't have the v2 plugin)  
    log_info "Step 3/4 — Starting containers..."
    cd "$HOSTS_DIR/$NODE"
    docker-compose -f "$compose" up -d --force-recreate

    # 4. Verify health  
    log_info "Step 4/4 — Verifying service health..."
    sleep 5
    ./labctl.sh status --node "$NODE" ${ASSUME_YES:+--yes} || true

    echo "" && log_ok "Bringup complete for $NODE!"
}

cmd_backup() {
    # shannon-only: the backup script is hardcoded for the gateway stack.
    # --node is ignored (and 'all' is not an error).
    if [[ "$NODE" != "shannon" && "$NODE" != "shannon.local" && "$NODE" != "all" ]]; then
        log_error "backup is only defined for node 'shannon' (got: $NODE)"
        exit 1
    fi
    log_info "Backing up shannon gateway stack -> /Volumes/shannon-backup (see docs/backup-restore.md)"
    exec "$SCRIPT_DIR/backup-gateway.sh"
}

cmd_teardown() {
    log_info "${BOLD}Tearing down${NC} stack on node(s): $NODE"

    if [[ "$NODE" == "all" ]]; then
        for n in oppy spark-902f fermi shannon; do  # Reverse order: workstation → compute → storage → gateway
            echo "" && log_info "=== Tearing down $n ==="
            ./labctl.sh teardown --node "$n"$([[ "$ASSUME_YES" == "true" ]] && echo ' --yes')
        done
        return
    fi

    local config=$(get_node_config)
    IFS=';' read -r compose data_dir ssh_target <<< "$config"

    confirm "Stop and remove ALL containers, networks, AND volumes for $NODE?" || { log_info "Aborted."; return; }

    # Stop all services — use docker-compose v1 (Colima doesn't have the v2 plugin)  
    docker-compose -f "$compose" down --remove-orphans --timeout 10 2>/dev/null || true

    # Remove named volumes (persistent data) — WARNING: destroys databases!  
    confirm "Also remove persistent Docker VOLUMES for $NODE? This deletes databases and is IRREVERSIBLE!" && {
        docker-compose -f "$compose" down -v --remove-orphans 2>/dev/null || true
        # Also clean up any dangling volumes not tracked by compose  
        docker volume ls -q --filter dangling=true | while read vol; do docker volume rm "$vol" 2>/dev/null || true; done
    }

    echo "" && log_ok "Teardown complete for $NODE."
}

cmd_update() {
    local IMAGE_TAG="${1:-latest}"
    log_info "${BOLD}Updating${NC} stack on node(s): $NODE (tag: $IMAGE_TAG)"

    if [[ "$NODE" == "all" ]]; then
        for n in shannon fermi spark-902f oppy; do
            echo "" && log_info "=== Updating $n ==="
            ./labctl.sh update --node "$n"$([[ "$ASSUME_YES" == "true" ]] && echo ' --yes')
        done
        return
    fi

    local config=$(get_node_config)
    IFS=';' read -r compose data_dir ssh_target <<< "$config"

    # 1. Pull latest images  
    log_info "Step 1/3 — Pulling updated images..."
    docker-compose -f "$compose" pull --ignore-pull-failures

    # 2. Force recreate containers with new image versions (preserves volumes)  
    log_info "Step 2/3 — Recreating containers..."
    confirm "Recreate all $NODE containers with updated images? Existing data is preserved." || { log_info "Aborted."; return; }
    docker-compose -f "$compose" up -d --force-recreate

    # 3. Verify health  
    log_info "Step 3/3 — Verifying service health..."
    sleep 10
    ./labctl.sh status --node "$NODE" ${ASSUME_YES:+--yes} || true

    echo "" && log_ok "Update complete for $NODE!"
}

cmd_cleanup() {
    log_info "${BOLD}Cleaning up${NC} stale Docker resources..."

    # Remove stopped containers  
    docker container prune -f 2>/dev/null || true

    # Remove dangling images (untagged, not referenced by any container)  
    docker image prune -f --filter "dangling=true" 2>/dev/null || true

    # Remove unused networks  
    docker network prune -f 2>/dev/null || true

    # Remove ALL dangling volumes — the primary cause of stale auth state and port conflicts!  
    log_info "Removing dangling Docker volumes (stale databases, old configs)..."
    docker volume ls -q --filter dangling=true | while read vol; do docker volume rm "$vol" 2>/dev/null || true; done

    echo "" && log_ok "Cleanup complete. Reclaimed space from stopped containers and stale volumes."
}

cmd_status() {
    if [[ "$NODE" == "all" ]]; then
        for n in shannon fermi spark-902f oppy; do
            echo "" && echo -e "${BOLD}=== $n ===${NC}"
            ./labctl.sh status --node "$n" ${ASSUME_YES:+--yes} || true
        done
        return
    fi

    local config=$(get_node_config)
    IFS=';' read -r compose data_dir ssh_target <<< "$config"

    echo "" && log_info "Container Status for $NODE:"
    docker-compose -f "$compose" ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}" 2>&1 || true

    # Show volume usage  
    echo "" && log_info "Docker Volume Usage:"
    docker volume ls --filter dangling=false --format "table {{.Name}}\t{{.Driver}}" 2>&1 | head -10 || true
}

cmd_verify_auth() {
    log_info "${BOLD}Verifying authentication${NC} across all services..."

    echo "" && echo -e "${BOLD}[shannon.local]${NC}"
    # Check Portainer is serving setup page (no stale auth)  
    curl -skI https://shannon.local:9443/api/status 2>/dev/null | head -1 || log_warn "Portainer unreachable"

    # Verify Vault health on host port 8200 — canonical durable core_vault (listener [::]:8200 published as host :8200; see docs/gateway-manual.md "Vault Findings")
    curl -s http://localhost:8200/v1/sys/health 2>/dev/null | head -c 100 || log_warn "Vault unreachable"

    # Verify Authentik is responding  
    curl -skI http://shannon.local:9002/ 2>/dev/null | head -1 || log_warn "Authentik unreachable"

    echo "" && echo -e "${BOLD}[fermi.local]${NC}"
    curl -s http://localhost:5000/health 2>/dev/null || log_warn "MLflow unreachable on fermi"

    echo "" && echo -e "${BOLD}[spark-902f.local]${NC}"
    # Check Triton inference readiness  
    curl -s http://localhost:8000/v2/health/ready 2>/dev/null | head -c 100 || log_warn "Triton unreachable on spark"

    echo "" && echo -e "${BOLD}[oppy.local]${NC}"
    # Ubuntu inference node — verify vLLM OpenAI API + SSH (break-glass parity with Linux nodes)
    if (exec 3<>"/dev/tcp/oppy.local/22") 2>/dev/null; then exec 3>&- 3<&-; log_ok "OpenSSH reachable on oppy.local:22"; else log_warn "OpenSSH not reachable on oppy.local:22 — run hosts/oppy/setup.sh first"; fi
    if curl -fsS --max-time 5 http://192.168.0.17:8000/v1/models >/dev/null 2>&1; then log_ok "vLLM responding on oppy.local:8000"; else log_warn "vLLM not responding on oppy.local:8000 (may still be cold-starting)"; fi

    echo "" && log_ok "Auth verification complete."
}

# =============================================================================
# Main dispatch
# =============================================================================

case "$COMMAND" in
    bringup)      cmd_bringup ;;
    teardown)     cmd_teardown ;;
    update)       cmd_update "$@" ;;  # Pass extra args (like IMAGE_TAG) to update
    cleanup)      cmd_cleanup ;;
    status)       cmd_status ;;
    verify-auth)  cmd_verify_auth ;;
    backup)       cmd_backup ;;
    *)            log_error "Unknown command: $COMMAND"; echo ""; exit 1 ;;
esac