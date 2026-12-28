#!/usr/bin/env bash
# =============================================================================
# manage.sh — Central Management CLI (the "mesh" operator entrypoint)
# -----------------------------------------------------------------------------
# Administer every lab node FROM this workstation over SSH, using the
# central-management playbooks in provisioning/ansible/:
#
#   ./scripts/manage.sh status                     # reachability + node state
#   ./scripts/manage.sh health                     # service endpoint checks
#   ./scripts/manage.sh bootstrap                  # one-time: sudo password prompt
#   ./scripts/manage.sh converge [options]         # converge everything to repo
#   ./scripts/manage.sh converge --limit gateway   # one node/group
#   ./scripts/manage.sh converge --skip-stack      # access + gateway + monitoring
#   ./scripts/manage.sh converge --force-stack     # recreate containers too
#   ./scripts/manage.sh update                     # converge + repo pull first
#   ./scripts/manage.sh vault-edit                 # edit vars/vault.yml
#
# Workflow (once per node, after bringup):
#   1. ./scripts/manage.sh bootstrap        (prompts once for the sudo password)
#   2. ./scripts/manage.sh converge         (now non-interactive, re-run anytime)
#
# See docs/ansible-central-management.md for the full architecture.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ANSIBLE_DIR="$REPO_ROOT/provisioning/ansible"
INVENTORY="$ANSIBLE_DIR/mgmt-inventory.ini"

# Color (disabled when not a TTY)
if [[ -t 1 ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
    BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; BOLD=''; NC=''
fi

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

require_ansible() {
    if ! command -v ansible-playbook >/dev/null 2>&1; then
        log_error "ansible-playbook not found. Install it first:  brew install ansible"
        exit 1
    fi
}

# --- Node → SSH target (lab account, key-based, matching mgmt-inventory.ini) --
ssh_target() {
    case "$1" in
        shannon)    echo "labadmin@192.168.0.15" ;;
        spark)      echo "labadmin@192.168.0.163" ;;
        spark-902f) echo "labadmin@192.168.0.163" ;;
        fermi)      echo "LabAdmin@192.168.0.148" ;;
        *) log_error "Unknown node: $1 (expected shannon|spark|fermi)"; return 1 ;;
    esac
}

ssh_key_for() {
    case "$1" in
        fermi)    echo "$HOME/.ssh/fermi-labadmin" ;;
        *)        echo "$HOME/.ssh/labadmin-maintenance" ;;
    esac
}

NODES=(shannon spark fermi)

# =============================================================================
# status — reachability + per-node state
# =============================================================================
cmd_status() {
    printf "%-10s %-22s %-8s %-28s %s\n" "NODE" "SSH" "USER" "OS" "DOCKERS"
    for n in "${NODES[@]}"; do
        local target key remote_cmd
        target="$(ssh_target "$n")"
        key="$(ssh_key_for "$n")"
        # Shannon's containers run inside the Colima VM (not the macOS
        # host docker), so scope the listing at the colima socket.
        # Two-line protocol: line 1 = OS, line 2 = container names (may be empty).
        if [[ "$n" == "shannon" ]]; then
            remote_cmd='echo "$(uname -s) $(uname -m)"; PATH=/usr/local/bin:/opt/homebrew/bin:$PATH DOCKER_HOST=unix:///Users/labadmin/.colima/default/docker.sock docker ps --format "{{.Names}}" 2>/dev/null | tr "\n" " " | head -c 100; echo'
        else
            remote_cmd='echo "$(uname -s) $(uname -m)"; docker ps --format "{{.Names}}" 2>/dev/null | tr "\n" " " | head -c 100; echo'
        fi
        if line=$(ssh -o BatchMode=yes -o ConnectTimeout=6 -i "$key" "$target" "$remote_cmd" 2>/dev/null); then
            os="$(sed -n '1p' <<<"$line")"
            docker="$(sed -n '2p' <<<"$line")"
            printf "%-10s ${GREEN}%s${NC} %-22s %-28s %s\n" "$n" "up" "${target%%@*} ($target)" "$os" "${docker:-none}"
        else
            printf "%-10s ${RED}%s${NC} %-22s %-28s %s\n" "$n" "DOWN" "$target" "-" "-"
        fi
    done
}

# =============================================================================
# health — service endpoint checks from the control node
# =============================================================================
cmd_health() {
    local url name rc
    check_url() {
        local name="$1" url="$2"
        if rc=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null); then
            if [[ "$rc" =~ ^[234][0-9][0-9]$ ]]; then
                printf "%-28s ${GREEN}up${NC}   (HTTP %s)\n" "$name" "$rc"
            else
                printf "%-28s ${YELLOW}degraded${NC}   (HTTP %s)\n" "$name" "$rc"
            fi
        else
            printf "%-28s ${RED}down${NC}\n" "$name"
        fi
    }
    check_url "gateway vault (:8200)"     "http://192.168.0.15:8200/v1/sys/health"
    check_url "gateway prometheus (:9090)" "http://192.168.0.15:9090/-/healthy"
    check_url "gateway portainer (:9000)"  "http://192.168.0.15:9000/api/status"
    check_url "gateway authentik (:9002)"  "http://192.168.0.15:9002/-/health"
    check_url "gateway npm (:81)"          "http://192.168.0.15:81/"
    check_url "shannon node_exporter"      "http://192.168.0.15:19999/metrics"
    check_url "fermi netdata (:19999)"     "http://192.168.0.148:19999/"
    check_url "spark netdata (:19999)"     "http://192.168.0.163:19999/"
}

# =============================================================================
# ansible-playbook wrapper
# =============================================================================
run_playbook() {
    local play="$1"; shift
    (
        cd "$ANSIBLE_DIR"
        # shellcheck disable=SC2086
        ansible-playbook -i "$INVENTORY" "$play" "$@"
    )
}

# =============================================================================
# Commands
# =============================================================================
cmd_bootstrap() {
    require_ansible
    log_info "Bootstrap grants passwordless sudo to the lab account on all lab nodes."
    log_info "You will be prompted ONCE for the sudo password (per node group)."
    echo ""
    read -rp "Continue? [y/N] " -r reply
    [[ "$reply" =~ ^[Yy]$ ]] || { log_warn "Aborted."; exit 0; }
    echo ""
    # Python-less nodes (Fermi/Asustor) get a portable CPython first — every
    # Ansible module needs a target-side interpreter to run.
    "$SCRIPT_DIR/seed-host-python.sh"
    echo ""
    run_playbook mgmt-bootstrap.yml --ask-become-pass "$@"
    log_ok "Bootstrap complete — future runs are non-interactive."
    log_info "Next:  ./scripts/manage.sh converge"
}

cmd_converge() {
    require_ansible
    local extra_args=()
    local stack_enabled=true force_stack=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --skip-stack)   stack_enabled=false; shift ;;
            --force-stack)  force_stack=true; shift ;;
            --stack-only)   shift; extra_args+=(--tags stack); ;;
            *)              extra_args+=("$1"); shift ;;
        esac
    done
    [[ "$stack_enabled" == "true" ]] && extra_args+=(-e "mgmt_stack_enabled=true") \
                                     || extra_args+=(-e "mgmt_stack_enabled=false")
    [[ "$force_stack" == "true" ]] && extra_args+=(-e "mgmt_stack_force=true")
    log_info "Converging lab nodes to the repo (source of truth)..."
    # shellcheck disable=SC2086
    run_playbook mgmt-converge.yml "${extra_args[@]}"
}

cmd_update() {
    log_info "Pulling latest repo on the workstation first..."
    git -C "$REPO_ROOT" fetch origin
    if ! git -C "$REPO_ROOT" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
        log_warn "Branch has no upstream — using the current branch as-is."
    else
        git -C "$REPO_ROOT" pull --ff-only || log_warn "Fast-forward failed — converge with current state."
    fi
    cmd_converge "$@"
}

cmd_vault_edit() {
    require_ansible
    ( cd "$ANSIBLE_DIR" && ansible-vault edit vars/vault.yml )
}

# =============================================================================
# main
# =============================================================================
usage() {
    sed -n '3,30p' "$0" | sed 's/^# \{0,1\}//'
}

COMMAND="${1:-help}"
shift || true

case "$COMMAND" in
    status)     cmd_status "$@" ;;
    health)     cmd_health ;;
    bootstrap)  cmd_bootstrap "$@" ;;
    converge)   cmd_converge "$@" ;;
    update)     cmd_update "$@" ;;
    vault-edit) cmd_vault_edit ;;
    help|-h|--help) usage ;;
    *) log_error "Unknown command: $COMMAND"; usage; exit 1 ;;
esac
