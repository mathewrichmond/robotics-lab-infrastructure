#!/usr/bin/env bash
# =============================================================================
# apply-mem-fixes.sh — apply the 2026-10-05 spark-902f GB10 lockup fixes.
# -----------------------------------------------------------------------------
# Run as root on spark-902f:
#   sudo /home/labadmin/robotics-lab-infrastructure/hosts/spark-902f/apply-mem-fixes.sh
#
# Idempotent + safe to re-run. Applies the host-side half of the GB10
# stability mitigations (the env-side half — VLLM_GPU_MEMORY_UTILIZATION 0.50 —
# lives in the repo .env/.env.template and is picked up when the stack is
# (re)started below):
#
#   1. vm.vfs_cache_pressure=1000  — kernel proactively reclaims NFS page cache
#      instead of stalling into a driver-burst freeze.
#   2. spark-mem-guard service+timer — every 60s, drop clean page cache on a
#      fresh NV_ERR_NO_MEMORY or when MemAvailable < 12 GiB (pre-freeze rescue).
#   3. NFS hardening (2026-10-06 12:25 incident: a Fermi-path glitch + hard
#      mounts wedged the box in D state): /mnt/datasets -> `soft` (I/O fails
#      in ~1.2s instead of blocking forever), spark-nfs-watchdog (lazy-unmount
#      on sustained Fermi path loss), fixed spark-fermi-nfs-route.sh (waits
#      for uplink IPs instead of failing at boot) + 5-min re-pin timer.
#   4. restart spark-stack.service only if the running vLLM env is stale.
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

# --- 3. NFS hardening (2026-10-06 12:25 incident) -----------------------------
log "NFS hardening: /mnt/datasets -> soft; spark-nfs-watchdog; fixed route script + 5-min timer"

# 3a. fstab: add `soft` to the /mnt/datasets line if absent (idempotent).
#     With soft + timeo=6 + retrans=2, NFS calls fail after ~1.2s instead of
#     blocking D-state forever (the 12:25 wedge). /mnt/nas/model_weights stays
#     hard: spark only touches it during boot-time weight load, no live writer.
awk '
    /volume1\/dataset-mgr/ && !/^#/ {
        n = split($4, opts, ",");
        has = 0
        for (i = 1; i <= n; i++) if (opts[i] == "soft") has = 1
        if (!has) $4 = $4 ",soft"
    }
    { print }
' /etc/fstab > /etc/fstab.new
cat /etc/fstab.new > /etc/fstab && rm -f /etc/fstab.new
log "fstab /mnt/datasets opts now: $(awk '/volume1\/dataset-mgr/ && !/^#/ {print $4; exit}' /etc/fstab)"

# Pick up the new options on the live mount (best-effort: if busy, the 5-min
# idle-unmount cycle re-mounts with the new options automatically; the
# watchdog frees any stuck tasks in the meantime):
if mountpoint -q /mnt/datasets; then
    systemctl restart mnt-datasets.automount 2>/dev/null || umount -l /mnt/datasets 2>/dev/null || true
    systemctl start mnt-datasets.mount 2>/dev/null || true
fi
log "live /mnt/datasets opts now:  $(awk '$2 == "/mnt/datasets" {print $4}' /proc/mounts)"

# 3b. Fermi reachability watchdog (lazy-unmount on 2 consecutive ping fails):
install -m 0644 "$HOST_DIR/systemd/spark-nfs-watchdog.service" /etc/systemd/system/spark-nfs-watchdog.service
install -m 0644 "$HOST_DIR/systemd/spark-nfs-watchdog.timer"  /etc/systemd/system/spark-nfs-watchdog.timer
systemctl daemon-reload
systemctl enable --now spark-nfs-watchdog.timer
log "nfs-watchdog log -> /var/log/spark-nfs-watchdog.log"

# 3c. Fixed route-pinning script (waits for uplink IPs; non-fatal) + 5-min timer:
install -m 0755 "$HOST_DIR/systemd/spark-fermi-nfs-route.sh" /usr/local/sbin/spark-fermi-nfs-route.sh
install -m 0644 "$HOST_DIR/systemd/spark-fermi-nfs-route.timer" /etc/systemd/system/spark-fermi-nfs-route.timer
systemctl daemon-reload
systemctl enable --now spark-fermi-nfs-route.timer
log "pinning Fermi routes now (waits up to 60s for uplink IPs; no-op-safe):"
/usr/local/sbin/spark-fermi-nfs-route.sh 2>&1 | sed 's/^/    /' || true

# --- 4. Restart the stack only if the running vLLM env is stale ---------------
if docker inspect spark_vllm --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
    | grep -q '^VLLM_GPU_MEMORY_UTILIZATION=0.50$'; then
    log "spark_vllm already running at 0.50 — skipping stack restart (no vLLM downtime)"
else
    log "reset-failed + restarting spark-stack.service (boot-race unit fix + 0.50 util)"
    systemctl reset-failed spark-stack.service 2>/dev/null || true
    systemctl restart spark-stack.service
fi

# --- 5. Verify -----------------------------------------------------------------
sleep 3
echo; log "mem-guard timer:   $(systemctl is-active spark-mem-guard.timer)"
echo; log "nfs-watchdog timer: $(systemctl is-active spark-nfs-watchdog.timer)"
echo; log "route timer:       $(systemctl is-active spark-fermi-nfs-route.timer)"
echo; log "stack:             $(systemctl is-active spark-stack.service)"
echo; log "route .148:        $(ip route get 192.168.0.148 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1), $NF; exit}}')"
echo; log "vllm util (expect VLLM_GPU_MEMORY_UTILIZATION=0.50):"
docker inspect spark_vllm --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
    | grep '^VLLM_GPU_MEMORY_UTILIZATION=' || echo "   (spark_vllm not yet recreated — first 'up' in progress; re-check in ~30s)"
echo; log "done. Watch: journalctl -k -f (NV_ERR?) ; /var/log/spark-mem-guard.log ; /var/log/spark-nfs-watchdog.log"
