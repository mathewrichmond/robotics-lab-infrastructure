#!/usr/bin/env bash
# =============================================================================
# spark-mem-guard.sh — pre-freeze rescue for the GB10 unified-memory lockup.
# -----------------------------------------------------------------------------
# Root-cause chain (see .env VLLM_GPU_MEMORY_UTILIZATION comment + SETUP.md
# "Known Caveats"): on GB10 a failed NVIDIA driver allocation under
# unified-pool pressure freezes the WHOLE machine (dmesg `NV_ERR_NO_MEMORY`,
# then a hard freeze) instead of raising CUDA OOM. The recurring trigger is
# vLLM's KV-cache reservation + ~30 GiB of NFS page cache from weight loads
# starving the free pool the driver's burst allocator needs.
#
# This timer-driven guard is the surgical safety net: when the kernel reports a
# fresh NV_ERR_NO_MEMORY, or MemAvailable drops under the floor, it drops the
# clean, reclaimable page cache so the driver's next burst allocation has real
# free pages and the box survives. vLLM keeps weights resident in GPU memory
# after load, so dropping NFS/other page cache never forces a weight re-load.
# =============================================================================
set -uo pipefail

LOG_TAG="spark-mem-guard"
LOG_FILE="/var/log/spark-mem-guard.log"

# MemAvailable floor (~12 GiB on the 121 GiB box). Below this, drop page cache.
MEM_AVAIL_FLOOR_BYTES=$((12 * 1024 * 1024 * 1024))

STATE_DIR="/var/lib/spark-mem-guard"
STATE_FILE="$STATE_DIR/nv_err_count"
mkdir -p "$STATE_DIR"

drop_caches() {
    sync
    echo 3 > /proc/sys/vm/drop_caches
    echo "$(date -Is) ${LOG_TAG}: dropped page cache to free driver burst pool" >> "$LOG_FILE"
}

# --- Trigger 1: a NEW NV_ERR_NO_MEMORY since the last check ------------------
# journalctl -k is readable without root on this host; count this boot's NV_ERR
# occurrences and compare against the last-seen count.
NV_ERR_TOTAL="$(journalctl -k --no-pager -q 2>/dev/null | grep -c 'NV_ERR_NO_MEMORY' || true)"
PREV_NV_ERR="$(cat "$STATE_FILE" 2>/dev/null || echo 0)"
echo "${NV_ERR_TOTAL:-0}" > "$STATE_FILE"
if [ "${NV_ERR_TOTAL:-0}" -gt "${PREV_NV_ERR:-0}" ]; then
    echo "$(date -Is) ${LOG_TAG}: NV_ERR_NO_MEMORY count ${PREV_NV_ERR} -> ${NV_ERR_TOTAL}" >> "$LOG_FILE"
    drop_caches
fi

# --- Trigger 2: MemAvailable below the floor ---------------------------------
MEM_AVAIL_KI="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
if [ -n "${MEM_AVAIL_KI:-}" ] && [ "$MEM_AVAIL_KI" -lt "$((MEM_AVAIL_FLOOR_BYTES / 1024))" ]; then
    echo "$(date -Is) ${LOG_TAG}: MemAvailable ${MEM_AVAIL_KI}KiB < floor $((MEM_AVAIL_FLOOR_BYTES / 1024))KiB" >> "$LOG_FILE"
    drop_caches
fi
