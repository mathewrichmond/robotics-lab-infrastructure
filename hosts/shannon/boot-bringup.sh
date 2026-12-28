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
#
# GitOps era (after scripts/shannon-gitops-cutover.sh --swap writes the marker
# ~/gateway-stack/.gitops-cutover-done): the shannon-stack project is owned by
# Portainer GitOps + container restart policies, so boot only (a) starts the
# standalone lab-registry project (the registry must exist before any GitOps
# deploy can pull stack images) and (b) keeps the Vault auto-unseal. The legacy
# compose up in step 2 is skipped entirely. Remove the marker to go back to the
# ansible-driven path.
# =============================================================================
set -u

export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
LABADMIN_HOME="${HOME:-/Users/labadmin}"
STACK_DIR="$LABADMIN_HOME/gateway-stack"
LOG_FILE="$STACK_DIR/logs/boot.log"
# Canonical unseal-key store on the durable Mac system volume (virtiofs-shared into the
# VM, survives VM recreation). The old /var/gateway-data paths are deprecated.
KEYS_FILE="/Users/labadmin/gateway-data/vault-unseal-keys.json"

mkdir -p "$STACK_DIR/logs" 2>/dev/null || true
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

log "=== boot-bringup started (pid $$) ==="

# --- Step 0: Disk-space preflight ---------------------------------------------
# 2026-10-04 incident: the Mac system volume filled up (100%) and the resulting
# I/O pressure corrupted the Colima VM's virtual disk, destroying every VM-local
# file (all NPM TLS material, /etc, ...) and forcing a full stack rebuild.
# Warn loudly if headroom is low so the next boot catches it early.
FREE_MB=$(df -k "$LABADMIN_HOME" | awk 'NR==2 {printf "%d", ($4*1024)/1024/1024}')
if (( FREE_MB < 5120 )); then
    log "WARN: only ${FREE_MB}MB free on the system volume (<5GB). This is the condition that corrupted the Colima VM disk on 2026-10-04 — free space NOW (see docs/backup-restore.md 'Disk hygiene')."
elif (( FREE_MB < 10240 )); then
    log "WARN: ${FREE_MB}MB free on the system volume (<10GB) — consider cleanup or running a backup (scripts/backup-gateway.sh) and old-run rotation."
else
    log "Disk preflight OK: ${FREE_MB}MB free on the system volume."
fi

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

COMPOSE_CMD=""
if command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_CMD="docker-compose"
elif docker compose version >/dev/null 2>&1; then
    COMPOSE_CMD="docker compose"
else
    log "ERROR: no docker-compose binary or docker compose plugin found."
    exit 1
fi

# --- Step 1b: GitOps-era branch ----------------------------------------------
# Marker written by scripts/shannon-gitops-cutover.sh --swap. When present,
# shannon-stack is Portainer-owned: do NOT run the legacy compose up (it would
# name-conflict with the GitOps project). Only the standalone registry comes up
# here, from the repo clone; Vault auto-unseal still applies.
MARKER="$STACK_DIR/.gitops-cutover-done"
REPO_DIR="${LAB_REPO_DIR:-$LABADMIN_HOME/robotics-lab-infrastructure}"
if [[ -f "$MARKER" ]]; then
    log "GitOps cutover marker present — shannon-stack is Portainer-owned; starting standalone lab-registry only."
    if [[ -f "$REPO_DIR/hosts/shannon/registry-compose.yml" ]]; then
        $COMPOSE_CMD -f "$REPO_DIR/hosts/shannon/registry-compose.yml" -p lab-registry up -d >>"$LOG_FILE" 2>&1 \
            && log "lab-registry project is up." \
            || log "WARN: lab-registry bring-up failed — see $LOG_FILE (GitOps deploys will fail to pull until fixed)."
    else
        log "WARN: repo clone not found at $REPO_DIR (or registry-compose.yml missing) — cannot start lab-registry at boot. GitOps deploys will fail to pull images until it is up. Fix: git clone/pull the repo there, or start the registry manually and re-run scripts/shannon-gitops-cutover.sh --mirror-only."
    fi
    # Control plane (Portainer CE, project shannon-controller — deliberately
    # outside GitOps since 2026-12-17; see controller-compose.yml header).
    # Containers carry restart: always so the daemon normally brings them back
    # by itself; this only matters after VM/container loss. Portainer runs on
    # its OWN dedicated network (controller_net) so a shannon-stack redeploy can
    # tear down the stack network without portainer blocking it (2026-12-24 fix).
    # The gateway's edge agent (portainer_edge_agent) was RETIRED 2026-12-21
    # and RESTORED 2026-12-29 as the "shannon-local" edge endpoint — the wiped
    # Portainer has no built-in local endpoint, and ci-redeploy.sh resolves
    # shannon deploys through that endpoint NAME. Endpoint ids are NOT stable
    # across rebuilds — scripts resolve endpoints by NAME (spark-edge-node-01
    # / fermi-edge-node-01 / oppy-edge-node-01 / shannon-local). If the local
    # endpoint is ever removed again: run scripts/portainer-edge-setup.sh
    # shannon-local to mint a fresh key, update PORTAINER_EDGE_AGENT_ID /
    # PORTAINER_EDGE_KEY in ~/gateway-stack/gitops/shannon.env, restart
    # portainer, and re-check the wiring.
    if [[ -f "$REPO_DIR/hosts/shannon/controller-compose.yml" ]]; then
        # --env-file shannon.env: the portainer_edge_agent service maps
        # EDGE_ID/EDGE_KEY from compose interpolation vars
        # ${PORTAINER_EDGE_AGENT_ID}/${PORTAINER_EDGE_KEY} (env_file feeds the
        # CONTAINER, not interpolation). Without it the agent starts identityless
        # and never checks in (2026-12-29 fix, PR #124).
        $COMPOSE_CMD --env-file /Users/labadmin/gateway-stack/gitops/shannon.env \
            -f "$REPO_DIR/hosts/shannon/controller-compose.yml" -p shannon-controller up -d >>"$LOG_FILE" 2>&1 \
            && log "shannon-controller (portainer) is up." \
            || log "WARN: shannon-controller bring-up failed — see $LOG_FILE. (Portainer UI/API at :9000 will be down until fixed.)"
    else
        log "WARN: controller-compose.yml missing from clone — cannot start portainer/edge agent at boot."
    fi
    cd "$STACK_DIR" || { log "ERROR: stack directory $STACK_DIR not found."; exit 1; }

    # Vault auto-unseal (same as the legacy path below)
    log "Checking Vault seal state ..."
    if python3 "$STACK_DIR/auto_unseal.py" >>"$LOG_FILE" 2>&1; then
        log "Vault is initialized and UNSEALED — gateway stack fully operational."
    else
        rc=$?
        [[ "$rc" == "2" ]] && log "WARN: Vault not reachable yet (may still be starting). Check $LOG_FILE / curl http://localhost:8200/v1/sys/health" \
                           || log "ERROR: auto-unseal failed (exit $rc) — unseal manually, keys at $KEYS_FILE"
    fi
    log "=== boot-bringup finished (GitOps mode) ==="
    exit 0
fi

# --- Step 2: Bring the compose stack up (idempotent) --------------------------
cd "$STACK_DIR" || { log "ERROR: stack directory $STACK_DIR not found."; exit 1; }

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

log "=== boot-bringup finished ==="
