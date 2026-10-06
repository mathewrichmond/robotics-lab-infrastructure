#!/usr/bin/env bash
# =============================================================================
# apply-mem-fixes.sh — apply the 2026-10-05 spark-902f GB10 lockup fixes.
# -----------------------------------------------------------------------------
# Run as root on spark-902f:
#   sudo /home/labadmin/robotics-lab-infrastructure/hosts/spark-902f/apply-mem-fixes.sh
#
# Idempotent + safe to re-run. Applies the host-side half of the GB10
# whole-box-freeze mitigation (the env-side half — VLLM_GPU_MEMORY_UTILIZATION
# 0.50 — lives in the repo .env/.env.template and is picked up when the stack
# is (re)started below):
#
#   1. vm.vfs_cache_pressure=1000  — kernel proactively reclaims NFS page cache
#      instead of stalling into a driver-burst freeze.
#   2. spark-mem-guard service+timer — every 60s, drop clean page cache on a
#      fresh NV_ERR_NO_MEMORY or when MemAvailable < 12 GiB (pre-freeze rescue).
#   3. restart spark-stack.service  — picks up the boot-race unit fix + the
#      0.50 utilization from .env, cleanly recreating the stack.
# =============================================================================
set -euo pipefail

REPO="/home/labadmin/robotics-lab-infrastructure"
HOST_DIR="$REPO/hosts/spark-902f"

[ "$(id -u)" -eq 0 ] || { echo "Run this with sudo: sudo $0" >&2; exit 1; }
[ -f "$HOST_DIR/systemd/spark-mem-guard.service" ] || { echo "Missing $HOST_DIR/systemd/* — is the repo clone current?" >&2; exit 1; }

log() { echo "[apply-mem-fixes] $*"; }

# --- 1. Kernel reclaim tuning -------------------------------------------------
log "installing /etc/sysctl.d/99-spark-vm-tune.conf (vm.vfs_cache_pressure=1000)"
install -m 0644 "$HOST_DIR/systemd/99-spark-vm-tune.conf" /etc/sysctl.d/99-spark-vm-tune.conf
sysctl --system >/dev/null
log "active vm.vfs_cache_pressure = $(sysctl -n vm.vfs_cache_pressure)"

# --- 2. Pre-freeze memory guard ------------------------------------------------
log "installing spark-mem-guard service + timer"
install -m 0644 "$HOST_DIR/systemd/spark-mem-guard.service" /etc/systemd/system/spark-mem-guard.service
install -m 0644 "$HOST_DIR/systemd/spark-mem-guard.timer"  /etc/systemd/system/spark-mem-guard.timer
systemctl daemon-reload
systemctl enable --now spark-mem-guard.timer
systemctl restart spark-mem-guard.service 2>/dev/null || true   # one-shot; may be a no-op
log "guard log -> /var/log/spark-mem-guard.log ; state -> /var/lib/spark-mem-guard/nv_err_count"

# --- 3. Restart the stack with the new unit + .env (0.50) ---------------------
log "reset-failed + restarting spark-stack.service (boot-race fix + 0.50 util)"
systemctl reset-failed spark-stack.service 2>/dev/null || true
systemctl restart spark-stack.service

# --- 4. Verify -----------------------------------------------------------------
sleep 3
echo; log "timer:  $(systemctl is-active spark-mem-guard.timer)"
echo; log "stack:  $(systemctl is-active spark-stack.service)"
echo; log "vllm util (expect VLLM_GPU_MEMORY_UTILIZATION=0.50):"
docker inspect spark_vllm --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
    | grep '^VLLM_GPU_MEMORY_UTILIZATION=' || echo "   (spark_vllm not yet recreated — first 'up' in progress; re-check in ~30s)"
echo; log "done. Watch: journalctl -k -f  (NV_ERR?)  and  journalctl -u spark-mem-guard.timer -f"
