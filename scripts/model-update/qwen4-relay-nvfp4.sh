#!/bin/bash
# qwen4 NVFP4 relay: pull the finished checkpoint from spark's Fermi-NFS export
# onto oppy's local NVMe over the 100GbE DAC (spark .164 <-> oppy .156),
# then atomically swap it into the serving path.
#
# Runs on oppy under nohup so it survives flaky control-link resets:
#   nohup bash /tmp/qwen4-relay.sh > /tmp/qwen4-relay.log 2>&1 &
# Idempotent: safe to re-run (wipes staging and re-relays).
set -u

KEY="$HOME/.ssh/labadmin-maintenance"
SPARK="labadmin@192.168.0.164"          # DAC endpoint (100GbE)
BASE="/opt/oppy-models/weights/qwen4"
FINAL="$BASE/nvfp4-v2026-12"
OLD="$BASE/nvfp4-v2026-12.old"
INC="$BASE/nvfp4-v2026-12.incoming"
SRC_DIR="/mnt/nas/model_weights/weights/qwen4/nvfp4-v2026-12"   # on spark (Fermi NFS)

ts() { date "+%H:%M:%S"; }

echo "[$(ts)] stop the slow curl downloader (it targets the same FINAL dir)"
pkill -f qwen4-dl.sh 2>/dev/null
pkill -f "curl -fL" 2>/dev/null
sleep 3
pgrep -f "qwen4-dl.sh|curl -fL" >/dev/null && echo "[$(ts)] WARN curl still alive" || echo "[$(ts)] curl stopped"

echo "[$(ts)] park old partial + clear staging"
[ -d "$FINAL" ] && mv "$FINAL" "$OLD" 2>/dev/null && echo "[$(ts)] parked old partial -> .old"
rm -rf "$INC"
mkdir -p "$INC"

echo "[$(ts)] relay over DAC ($SPARK : $SRC_DIR)"
ok=0
for try in 1 2 3; do
  echo "[$(ts)] relay attempt $try"
  if ssh -i "$KEY" "$SPARK" "tar -C $SRC_DIR -cf - ." | tar -C "$INC" -xf -; then
    ok=1; echo "[$(ts)] relay stream OK on attempt $try"; break
  fi
  echo "[$(ts)] relay attempt $try failed; re-staging"
  rm -rf "$INC"; mkdir -p "$INC"; sleep 5
done
[ "$ok" -eq 1 ] || { echo "[$(ts)] RELAY-FAILED (3 attempts)"; exit 1; }

FILES=$(find "$INC" -type f | wc -l | tr -d ' ')
SIZE=$(du -sh "$INC" | cut -f1)
echo "[$(ts)] staged: files=$FILES size=$SIZE"
[ -f "$INC/config.json" ] && echo "[$(ts)] config.json present" || { echo "[$(ts)] MISSING config.json"; exit 1; }

echo "[$(ts)] swap staged -> FINAL"
mv "$INC" "$FINAL"
rm -rf "$OLD" 2>/dev/null
echo "[$(ts)] FINAL now: files=$(find "$FINAL" -type f | wc -l | tr -d ' ') size=$(du -sh "$FINAL" | cut -f1)"
echo "[$(ts)] RELAY-AND-SWAP-DONE"
