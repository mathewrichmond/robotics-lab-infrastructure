#!/bin/bash
# ============================================================================
# diskguard — keep the Colima datadisk (ext4 sparse on APFS) + the Mac's
# APFS Data volume from silently filling and corrupting the gateway stack.
#
# Why this exists: the datadisk is a 100G-sparse ext4 file on the Mac's APFS
# Data volume. When APFS runs out of space, ext4's journal aborts and the
# whole in-VM stack dies with I/O errors. This has happened repeatedly
# (see docs/remote-ops-runbook.md "APFS-disk watch" +
# memories/repo/apfs-full-datadisk-incident-2026-10-06.md). The biggest
# consumer is the Docker build cache: OpenHands' runtime image build and
# agent activity accumulate ~12GB of it inside the VM, growing the
# datadisk and re-consuming APFS headroom.
#
# What it does (fast, quiet, every 30 min via com.shannon.diskguard):
#   1. docker builder prune -f   -> keeps the build cache at ~0
#   2. docker system prune -f    -> removes dangling images/networks (cache growth)
#   3. fstrim / inside the VM    -> returns unallocated blocks to APFS (the
#      rebuilt single-disk VM has no /mnt/lima-colima datadisk; / is the only
#      trimmable mount as of 2026-12-22)
#   4. reports VM image/APFS sizes to the log
#   5. loud log + macOS notification when APFS free < 5Gi (warn) / < 1Gi (emerg)
#
# It does NOT try to run e2fsck unattended (too destructive for an unmonitored
# job); if docker is EIO-broken it logs the recovery pointer instead.
# ============================================================================
set -u
LOGDIR="${HOME}/gateway-stack/logs"
LOG="${LOGDIR}/diskguard.log"
# Legacy pre-rebuild datadisk path (removed with the 2026-12-20 VM wipe; the
# current VM is a single 100G vda with no separate datadisk).
DATADISK="${HOME}/.colima/_lima/_disks/colima/datadisk"
VMIMG="${HOME}/.colima/_lima/colima/basedisk"
mkdir -p "$LOGDIR"

{
  echo "=== $(date '+%Y-%m-%d %H:%M:%S') diskguard ==="

  free_kb=$(df -k /System/Volumes/Data | awk 'NR==2{print $4}')
  free_gi=$((free_kb / 1048576))
  echo "APFS Data free: ${free_gi}Gi"
  du -sh "$DATADISK" 2>/dev/null | sed 's/^/datadisk: /' || echo "datadisk: (not present)"
  du -sh "$VMIMG" 2>/dev/null | sed 's/^/vm-image: /' || echo "vm-image: (not present)"

  vm_up=0
  if colima status >/dev/null 2>&1; then
    vm_up=1
  fi

  if [ "$vm_up" = "1" ]; then
    # 1) Reclaim Docker build cache + dangling artifacts (the main consumer;
    #    no-op when already clean).
    export DOCKER_HOST="unix://${HOME}/.colima/default/docker.sock"
    if timeout 90 docker builder prune -f >/dev/null 2>&1; then
      echo "builder prune: ok"
    else
      echo "builder prune: failed (daemon EIO-broken? see runbook recovery recipe)"
    fi
    if timeout 90 docker system prune -f >/dev/null 2>&1; then
      echo "system prune: ok"
    else
      echo "system prune: failed"
    fi

    # 2) fstrim the VM's root filesystem (via the proven tee-script pattern;
    #    colima ssh swallows inline multi-commands). The rebuilt single-disk
    #    VM stores everything on /, so / is the only mount worth trimming —
    #    the overlayfs/tmpfs/cidata mounts either don't support discard or
    #    back onto it. Verified live 2026-12-21: / trims ~1.7GiB.
    if printf '%s\n' '#!/bin/sh' \
         'fstrim -v / 2>/dev/null || echo "/: discard unsupported"' \
         'sync' \
         | colima ssh sudo tee /tmp/dg-trim.sh >/dev/null 2>&1; then
      colima ssh sudo sh /tmp/dg-trim.sh 2>&1 | sed 's/^/fstrim: /' || echo "fstrim: (no output)"
    else
      echo "fstrim: skipped (colima ssh unavailable)"
    fi
  else
    echo "colima VM not running: skipped prune+trim"
  fi

  # 3) Threshold checks (post-reclaim).
  free_kb=$(df -k /System/Volumes/Data | awk 'NR==2{print $4}')
  free_gi=$((free_kb / 1048576))
  if [ "$free_gi" -lt 1 ]; then
    msg="Lab disk CRITICAL: ${free_gi}Gi free — ext4 journal abort likely. Run the runbook recovery recipe NOW."
    echo "!! EMERG: APFS free ${free_gi}Gi (<1Gi) — stack will corrupt on next write"
    osascript -e "display notification \"${msg}\" with title \"lab diskguard (CRITICAL)\"" >/dev/null 2>&1 || true
  elif [ "$free_gi" -lt 5 ]; then
    msg="Lab disk low: ${free_gi}Gi free on Mac Data volume. Free space (see docs/remote-ops-runbook.md) — gateway stack at risk."
    echo "!! WARN: APFS free ${free_gi}Gi (<5Gi)"
    osascript -e "display notification \"${msg}\" with title \"lab diskguard\"" >/dev/null 2>&1 || true
  fi
} >> "$LOG" 2>&1
exit 0
