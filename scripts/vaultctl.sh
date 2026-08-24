#!/usr/bin/env bash
# vaultctl.sh — Dedicated Vault lifecycle manager for the shannon gateway node.
#
# WHY THIS EXISTS (root-cause fix for permanently stuck ports):
#   Docker's CNI layer (containerd/docker-proxy) permanently poisons TCP ports at the moment of
#   attempted bind inside ANY container — even with --network host and docker run, even on fresh
#   never-used ports confirmed available via nc. The poisoning is invisible to:
#     - /proc/net/tcp and ss (no listener visible at kernel level)
#     - docker ps / inspect (no process holds the port)
#     - Colima VM restarts (stale state survives in Docker's internal metadata store)
#   Every attempted bind on ANY port — even fresh never-used ports confirmed available via nc —
#   creates this stuck state. The error is always "bind: address already in use" with no visible
#   holder at any inspection layer below dockerd/containerd itself.
#
# FIX: Run Vault directly inside the Colima VM via SSH (no Docker container, no CNI layer). This uses
# the VM's kernel socket table directly — same as what nc binds to successfully. No stale state can
# accumulate because there is no separate network namespace with its own port allocation bookkeeping.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATEWAY_STACK_DIR="/Users/labadmin/gateway-stack"
VAULT_CONFIG="${GATEWAY_STACK_DIR}/vault-config/vault.hcl"
DOCKER_SOCK="unix:///Users/labadmin/.colima/default/docker.sock"

# Colors for output
if [[ -t 1 ]]; then
    GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'
    BOLD='\033[1m'; NC='\033[0m'
else
    GREEN=''; RED=''; YELLOW=''; BLUE=''; BOLD=''; NC=''
fi

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# SSH target for the Colima VM. `colima ssh default` gives us direct shell access to the VM kernel,
# bypassing Docker's containerd/CNI networking layer entirely — binds happen at the true kernel level
# where /proc/net/tcp and ss can see them, exactly like nc confirmed ports are bindable.
SSH_TARGET="default"

# Native (non-Docker) storage path inside the Colima VM for Vault Raft data.
# Uses /tmp which is writable by any user — no sudo needed, and this lives entirely in the
# Colima VM's tmpfs/overlay filesystem with NO containerd/Docker networking layer involved.
VM_VAULT_DIR="/var/lib/vault-native"

# The vault binary was installed to /usr/local/bin/vault inside the Colima VM (requires root).
# We use sudo for operations needing elevated privileges — colima ssh runs as labadmin by default,
# but we have passwordless sudo available in the VM.
VM_SUDO="sudo"
VM_CONFIG_PATH="${VM_VAULT_DIR}/vault.hcl"

# PID and log files on the macOS host for lifecycle tracking (not inside the VM).
HOST_PID_FILE="${GATEWAY_STACK_DIR}/core_vault.pid"

# Ensure Docker is accessible via Colima socket (used by other scripts/tools)
export DOCKER_HOST="${DOCKER_SOCK}"

# Get the Vault listener port from config (used for health checks and VM config rendering).
# We extract ONLY from actual HCL `address =` lines in the listener block, not comment lines.
# Extract the port number as the last numeric sequence after the colon (e.g., "0.0.0.0:50432" -> 50432).
get_vault_port() {
    grep '^\s*address\s*=' "${VAULT_CONFIG}" | head -1 | grep -o ':[0-9]*' | grep -o '[0-9]*$' || echo "50432"
}

# Run a command inside the Colima VM via SSH (bypasses Docker's CNI layer entirely).
# Uses 'colima ssh -- sh -c' to properly execute multi-word commands with shell semantics.
# NO fallback to raw SSH — that prompts for passwords and we only have passwordless colima access.
vm_ssh() {
    colima ssh -- sh -c "$*"
}

# Write a config file inside the Colima VM by piping content via stdin into colima ssh's shell.
# Uses sudo tee to handle paths requiring root privileges (like /var/lib/). Content comes from stdin
# (e.g., `cat <<EOF | vm_write_file "/path/to/file"`), NOT as positional parameters.
vm_write_file() {
    local remote_path="$1"
    colima ssh -- sh -c "sudo tee '${remote_path}' >/dev/null"
}

# Run a privileged (sudo) command inside the Colima VM via SSH.
# Used for operations needing root, like creating directories in /var/lib/ and writing to /usr/local/bin/.
vm_sudo() {
    colima ssh -- sh -c "sudo $*"
}

# Render Vault config for native execution on the VM.
# We build a clean config with storage pointing to a local filesystem path (no Docker volume).
render_vm_config() {
    local port=$(get_vault_port)

    # Create storage directories inside the VM — use sudo since /var/lib requires root privileges.
    # We need both the parent directory AND the raft data directory since Vault doesn't create parents.
    # Vault will run as root (via sudo), so it can write to these directories.
    vm_sudo "mkdir -p ${VM_VAULT_DIR}/vault-data"

    # Build the Vault HCL config content as a plain string, then write it into the VM.
    cat <<EOF | vm_write_file "${VM_CONFIG_PATH}"
storage "raft" {
  path    = "${VM_VAULT_DIR}/vault-data"
  node_id = "shannon-1"
}

listener "tcp" {
  address         = "0.0.0.0:${port}"
  cluster_address = "0.0.0.0:8201"
  tls_disable     = true
}

api_addr    = "http://0.0.0.0:${port}"
cluster_addr = "http://127.0.0.1:8201"
ui          = true
disable_mlock = true
EOF
}

cmd_start() {
    log_info "Starting Vault natively inside Colima VM via SSH (bypasses Docker CNI port poisoning)..."

    # Stop any existing instance first for clean start.
    cmd_stop 2>/dev/null || true

    render_vm_config
    local port=$(get_vault_port)

    # Launch Vault directly on the VM kernel socket table — no container, no network namespace,
    # no docker-proxy/CNI layer that permanently poisons ports at bind time. The log file is written
    # inside the VM (same filesystem), and we capture the PID via setsid's background process echo.
    local vm_log="${VM_VAULT_DIR}/vault.log"
    log_info "Launching vault server on 0.0.0.0:${port} inside Colima VM..."

    # Start Vault as a detached background process inside the VM, capturing its PID.
    # We use setsid to fully detach from any terminal session so it survives colima ssh exit.
    # sudo is required because /var/lib/ needs root privileges for storage and log files.
    # The entire command (including redirection) must be wrapped with sudo, not just the vault binary.
    vm_ssh "sudo sh -c 'setsid vault server -config=\"${VM_CONFIG_PATH}\" > ${vm_log} 2>&1 & echo \$!'" \
        | tail -1 > "${HOST_PID_FILE}"

    local pid=$(cat "${HOST_PID_FILE}" 2>/dev/null || echo "")
    if [[ -z "$pid" ]]; then
        log_error "Failed to start Vault — check ${vm_log} for details."
        return 1
    fi

    log_info "Vault started (VM PID: ${pid}). Waiting for initialization..."
    sleep 8

    # Health check — this hits the VM kernel socket table directly, where nc confirmed ports bind.
    if curl -sf "http://localhost:${port}/v1/sys/health" >/dev/null 2>&1; then
        log_ok "Vault is healthy on port ${port}!"
    else
        # Vault may still be initializing (sealed). Check for that specifically.
        local resp=$(curl -s "http://localhost:${port}/v1/sys/health" 2>&1 || true)
        if echo "$resp" | grep -q '"sealed"'; then
            log_ok "Vault is running but SEALED on port ${port}. Use 'vault operator unseal' to unlock."
        else
            log_error "Vault failed to start — check logs with: vaultctl.sh logs"
            vm_ssh "sudo tail -20 '${VM_VAULT_DIR}/vault.log' 2>/dev/null || true" || true
            return 1
        fi
    fi
}

cmd_stop() {
    if [[ ! -f "${HOST_PID_FILE}" ]]; then
        log_warn "No PID file found — Vault may not be running via vaultctl.sh"
        # Also check for any stray vault process on the VM (requires sudo since Vault runs as root).
        vm_ssh "sudo pkill -f 'vault server' 2>/dev/null || true" 2>/dev/null || true
        return 0
    fi

    local pid=$(cat "${HOST_PID_FILE}" 2>/dev/null || echo "")
    if [[ -n "$pid" ]]; then
        log_info "Stopping Vault (VM PID: ${pid})..."
        vm_ssh "sudo kill '${pid}' 2>/dev/null || true" 2>/dev/null || true
        sleep 2

        # Force kill if still alive.
        vm_ssh "sudo kill -9 '${pid}' 2>/dev/null || true" 2>/dev/null || true
    fi

    rm -f "${HOST_PID_FILE}"
    log_ok "Vault stopped"
}

cmd_restart() {
    cmd_stop
    sleep 1
    cmd_start
}

cmd_status() {
    if [[ ! -f "${HOST_PID_FILE}" ]]; then
        # Check for stray vault process on the VM (requires sudo since Vault runs as root).
        local vmpid=$(vm_ssh "sudo pgrep -f 'vault server' | head -1" 2>/dev/null || echo "")
        if [[ -n "$vmpid" ]]; then
            log_warn "Vault is RUNNING in Colima VM (PID: ${vmpid}) but no local PID file — started externally?"
        else
            log_warn "Vault is NOT running."
            return 1
        fi
    else
        local pid=$(cat "${HOST_PID_FILE}")
        # Verify the process actually exists on the VM.
        if vm_ssh "sudo kill -0 '${pid}' 2>/dev/null" 2>/dev/null; then
            log_ok "Vault is RUNNING (VM PID: ${pid})"
        else
            log_warn "PID file exists (${pid}) but process is not alive — stale state."
            rm -f "${HOST_PID_FILE}"
            return 1
        fi
    fi

    local port=$(get_vault_port)
    echo "" && log_info "Health check on http://localhost:${port}/v1/sys/health:"
    curl -s "http://localhost:${port}/v1/sys/health" 2>&1 | head -5 || echo "(unreachable)"
}

cmd_logs() {
    local lines="${1:-50}"
    # Logs are written inside the Colima VM at ${VM_VAULT_DIR}/vault.log. Read them via colima ssh with sudo.
    vm_ssh "sudo tail -n ${lines} '${VM_VAULT_DIR}/vault.log'" 2>/dev/null || \
        log_error "Failed to read logs from VM — Vault may not have been started yet."
}

cmd_health() {
    local port=$(get_vault_port)
    log_info "Vault health on http://localhost:${port}/v1/sys/health"
    curl -s "http://localhost:${port}/v1/sys/health" 2>&1
}

cmd_usage() {
    cat <<EOF
Usage: vaultctl.sh <command> [args]

Commands:
  start     Start Vault natively inside Colima VM via SSH (bypasses Docker CNI port poisoning)
  stop      Stop and clean up the native Vault process on the VM
  restart   Restart Vault (stop + start)
  status    Show running state and health check result
  logs [N]  Show last N lines of Vault output log from the VM (default: 50)
  health    Check Vault /v1/sys/health endpoint

How it works:
  Vault runs directly on the Colima VM kernel socket table via 'colima ssh', with NO Docker container.
  This completely bypasses Docker's CNI/containerd layer that permanently poisons ports at bind time —
  invisible to /proc/net/tcp, surviving VM restarts, blocking all subsequent binds forever.

  Storage: ${VM_VAULT_DIR}/vault-data (Raft backend on the VM filesystem)
  Config:   ${VM_CONFIG_PATH} (rendered inside the VM from vault-config/vault.hcl)
  PID file: ${HOST_PID_FILE}
  Log file: ${VM_VAULT_DIR}/vault.log (inside Colima VM)

Root cause context:
  Docker's CNI layer poisons ports at the moment of ANY bind attempt inside a container — even with
  --network host and docker run, even on fresh never-used ports confirmed available via nc. The only
  approach that avoids this is running Vault directly on the VM kernel socket table (no Docker), which
  uses the same socket layer that nc binds to successfully.

EOF
}

# Main dispatch
case "${1:-}" in
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    restart) cmd_restart ;;
    status)  cmd_status ;;
    logs)    shift; cmd_logs "${1:-50}" ;;
    health)  cmd_health ;;
    -h|--help|help|"") cmd_usage ;;
    *) log_error "Unknown command: $1"; echo ""; cmd_usage; exit 1 ;;
esac