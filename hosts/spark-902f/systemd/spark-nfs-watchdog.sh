#!/usr/bin/env bash
# =============================================================================
# spark-nfs-watchdog.sh — keep a Fermi NFS outage from wedging the whole box.
# -----------------------------------------------------------------------------
# 2026-10-06 12:25 PDT incident: a network-side glitch on the Fermi path cut
# NFS reachability for a short window. The Fermi exports are (default) HARD
# mounts, so every process doing I/O on /mnt/datasets (vector-shipper
# telemetry, OpenHands) blocked in D state until a power cycle — the box went
# "non-responsive" while memory was healthy (PSI 0%, 38-80 GiB MemAvail) and
# Fermi itself was up.
#
# This watchdog (spark-nfs-watchdog.timer, every 30s) pings the NFS server and,
# after 2 consecutive failures, LAZY-UNMOUNTS the exports: that instantly
# releases every D-state task (they wake with EIO), and the x-systemd.automount
# entries re-trigger the mount on next access once the path recovers. On
# recovery it force-starts the mount units so the mounts come back without
# waiting for a first access.
#
# Note: /mnt/datasets is additionally switched to `soft` (apply-mem-fixes.sh)
# so its I/O fails after timeo*retrans instead of blocking — this watchdog is
# the belt-and-suspenders for the remaining hard mounts + for stuck
# automounts.
# =============================================================================
set -uo pipefail

NFS_SERVER="192.168.0.148"          # Fermi NAS
DATASETS_MP="/mnt/datasets"
MODELS_MP="/mnt/nas/model_weights"
STATE_DIR="/var/lib/spark-nfs-watchdog"
STATE_FILE="$STATE_DIR/fail_count"
LOG="/var/log/spark-nfs-watchdog.log"
mkdir -p "$STATE_DIR"

log() { echo "$(date -Is) spark-nfs-watchdog: $*" >> "$LOG"; }

if ping -c1 -W1 "$NFS_SERVER" >/dev/null 2>&1; then
    FAILS=0
else
    FAILS=$(( $(cat "$STATE_FILE" 2>/dev/null || echo 0) + 1 ))
fi
PREV=$(cat "$STATE_FILE" 2>/dev/null || echo 0)
echo "$FAILS" > "$STATE_FILE"

if [ "$FAILS" -eq 2 ]; then
    # Transition point: path down for ~30-60s. Release every blocked task.
    log "Fermi ($NFS_SERVER) unreachable (2 consecutive checks) — lazy-unmounting NFS exports to free D-state tasks"
    umount -l "$DATASETS_MP" 2>/dev/null && log "lazy-unmounted $DATASETS_MP" || log "$DATASETS_MP not mounted (nothing to free)"
    umount -l "$MODELS_MP" 2>/dev/null && log "lazy-unmounted $MODELS_MP" || log "$MODELS_MP not mounted (nothing to free)"
    # The x-systemd.automount entries stay armed; next access re-triggers the
    # mount (and fails fast while the path is still down: device-timeout=15s).
elif [ "$FAILS" -ge 12 ] && [ $(( FAILS % 12 )) -eq 0 ]; then
    log "Fermi ($NFS_SERVER) still unreachable after $(( FAILS * 30 ))s — mounts stay down until the path recovers"
fi

if [ "$FAILS" -eq 0 ] && [ "$PREV" -ge 2 ]; then
    log "Fermi ($NFS_SERVER) reachable again — re-arming mounts"
    systemctl start mnt-datasets.mount 2>/dev/null && log "re-mounted $DATASETS_MP" || log "re-mount of $DATASETS_MP deferred (will trigger on next access)"
    systemctl start mnt-nas-model_weights.mount 2>/dev/null && log "re-mounted $MODELS_MP" || log "re-mount of $MODELS_MP deferred (will trigger on next access)"
fi
