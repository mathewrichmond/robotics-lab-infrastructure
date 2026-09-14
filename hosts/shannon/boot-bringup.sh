#!/bin/bash
# =============================================================================
# boot-bringup.sh — Idempotent post-boot bring-up of the Shannon gateway stack
# -----------------------------------------------------------------------------
# Invoked by /Library/LaunchDaemons/com.shannon.gateway-stack.plist (runs as
# labadmin at every boot, no GUI login required). Safe to re-run manually:
#     bash ~/gateway-stack/boot-bringup.sh
# Steps: wait for Colima's Docker API -> docker-compose up -d --remove-orphans
#        in this directory -> auto-unseal Vault if it came up sealed.
# All output is appended to logs/boot.log next to this script.
# =============================================================================
set -u

export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
LABADMIN_HOME="${HOME:-/Users/labadmin}"
STACK_DIR="$LABADMIN_HOME/gateway-stack"
LOG_FILE="$STACK_DIR/logs/boot.log"
KEYS_FILE="/var/gateway-data/vault-unseal-keys.json"

mkdir -p "$STACK_DIR/logs" 2>/dev/null || true
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

log "=== boot-bringup started (pid $$) ==="

# --- Step 1: Wait for Colima's Docker API (max ~5 minutes) -------------------
docker_ready=0
for i in $(seq 1 60); do
    if docker info >/dev/null 2>&1; then
        docker_ready=1
        break
    fi
    sleep 5
done
if [[ "$docker_ready" != "1" ]]; then
    log "ERROR: Docker daemon never became ready — aborting bring-up."
    exit 1
fi
log "Docker daemon is up ($(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 'version unknown'))."

# --- Step 2: Bring the compose stack up (idempotent) --------------------------
cd "$STACK_DIR" || { log "ERROR: stack directory $STACK_DIR not found."; exit 1; }

COMPOSE_CMD=""
if command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_CMD="docker-compose"
elif docker compose version >/dev/null 2>&1; then
    COMPOSE_CMD="docker compose"
else
    log "ERROR: no docker-compose binary or docker compose plugin found."
    exit 1
fi

log "Running '$COMPOSE_CMD up -d --remove-orphans' in $STACK_DIR ..."
$COMPOSE_CMD up -d --remove-orphans >>"$LOG_FILE" 2>&1 \
    && log "Compose stack is up (existing containers left untouched)." \
    || log "WARN: 'up -d' reported errors — see output above in $LOG_FILE. Re-running once after a pause..."
if ! $COMPOSE_CMD up -d --remove-orphans >>"$LOG_FILE" 2>&1; then
    log "ERROR: compose bring-up failed twice."
fi

# --- Step 3: Auto-unseal Vault if it came up sealed ---------------------------
# Shamir shares + root token are already persisted on this host at $KEYS_FILE
# (chmod 600, owner labadmin), so automating the unseal adds no new exposure
# beyond what manual unsealing required. Remove this block to force manual-only.
log "Checking Vault seal state ..."
if python3 "$STACK_DIR/auto_unseal.py" >>"$LOG_FILE" 2>&1; then
    log "Vault is initialized and UNSEALED — gateway stack fully operational."
else
    rc=$?
    [[ "$rc" == "2" ]] && log "WARN: Vault not reachable yet (may still be starting). Check $LOG_FILE / curl http://localhost:8200/v1/sys/health" \
                       || log "ERROR: auto-unseal failed (exit $rc) — unseal manually, keys at $KEYS_FILE"
fi

# --- Step 4: HomeKit mDNS publisher (_hap._tcp relay for LAN discovery) -------
# The homebridge container's ciao advertiser only joins Docker bridge multicast;
# this host-side process advertises both HAP bridges on the real LAN interface so
# Apple Home can find them. Idempotent: skips if already running. Requires the
# zeroconf venv created by Ansible (roles/gateway). See homebridge-mdns-publisher.py.
MDNS_VENV_PY="$LABADMIN_HOME/Library/Python/homebridge-mdns-venv/bin/python3"
if [[ -x "$MDNS_VENV_PY" && -f "$STACK_DIR/homebridge-mdns-publisher.py" ]]; then
    if pgrep -f "homebridge-mdns-publisher.py" >/dev/null 2>&1; then
        log "mDNS publisher already running — skipping."
    else
        nohup "$MDNS_VENV_PY" "$STACK_DIR/homebridge-mdns-publisher.py" >>"$LOG_FILE" 2>&1 &
        log "HomeKit mDNS publisher started (pid $!)."
    fi
else
    log "WARN: HomeKit mDNS publisher skipped ($MDNS_VENV_PY or script missing). Run the gateway Ansible role to set up the venv."
fi

log "=== boot-bringup finished ==="
