#!/bin/sh
# =============================================================================
# backup-oppy.sh — nightly backup of oppy's critical user data
# =============================================================================
# What gets backed up (the ONLY things on oppy that are not re-creatable):
#   /home/labadmin/gateway-stack/services/openhands
#     state/            openhands server state: sessions (conversation history),
#                       settings.json, .jwt_secret, secrets.json
#     home/             runtime home bits (tiny)
#     mcpconfig/        MCP server config
#     git-credentials/  stored git credentials
#     agent-tools/      agent tool bundles
# Everything else on oppy is re-creatable: container images (lab registry),
# vLLM weights (under /mnt/nas, re-pullable).
#
# Method: rsync the source to LOCAL staging (session logs are actively
# appended by openhands-runtime containers, so tarring the live tree can
# trip over files changing mid-read), then tar+gz the staging copy onto the
# fermi NAS backup sink (/mnt/lab-backups -> 192.168.0.148:/volume1/lab-backups,
# NFS automount).
#
# Layout on the sink (same contract as backup-fermi.sh / backup-spark.sh):
#   /mnt/lab-backups/oppy/<YYYYmmdd-HHMMSS>/
#     openhands.tar.gz
#     SHA256SUMS
#   /mnt/lab-backups/oppy/manifest.json   (rolling run list, keep 5)
#
# Modes:
#   --install   install the daily 03:45 root cron (self-copies to
#               /usr/local/sbin/backup-oppy.sh)
#   --check     verify preconditions (mount present, sources exist)
#   --run       do the backup (also the default)
#
# Usage (on oppy, as a sudo-capable user):
#   sudo sh /path/to/backup-oppy.sh --install
#   sudo sh /path/to/backup-oppy.sh --run
#
# Exit codes: 0 = success, 1 = failure (cron log catches it).
# =============================================================================
set -eu

HOSTNAME_LBL="oppy"
# NAS backup sink mount (systemd automount from /etc/fstab; see
# provisioning/ansible group_vars storage.yml lab_backup_clients)
BACKUP_MOUNT="${BACKUP_MOUNT:-/mnt/lab-backups}"
BACKUP_DEST="$BACKUP_MOUNT/$HOSTNAME_LBL"
KEEP_RUNS="${KEEP_RUNS:-5}"
SRC_OPENHANDS="/home/labadmin/gateway-stack/services/openhands"

mkdir -p "$(dirname "$BACKUP_MOUNT")" 2>/dev/null || true
LOG_FILE="${OPPY_LOG:-$BACKUP_MOUNT/oppy-backup.log}"
say() { echo "$*"; echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE" 2>/dev/null || true; }
die() { say "FATAL: $*"; exit 1; }

# ---------------------------------------------------------------- modes ------
case "${1:---run}" in
  --install)
      # Self-copy to a stable path, then install the 03:45 daily root cron
      # (staggered from fermi 02:30 and spark 03:15 so the sink is not
      # hammered by three hosts at once).
      SBIN="/usr/local/sbin/backup-oppy.sh"
      mkdir -p "$(dirname "$SBIN")"
      if [ "$(readlink -f "$0")" != "$SBIN" ]; then
          cp "$0" "$SBIN"
          chmod 755 "$SBIN"
      fi
      LINE="45 3 * * * sh $SBIN --run >> $LOG_FILE 2>&1"
      ( crontab -l 2>/dev/null | grep -v backup-oppy.sh; echo "$LINE" ) | crontab -
      echo "installed root cron: 03:45 daily -> $LINE"
      exit 0 ;;
  --check)
      [ -d "$BACKUP_MOUNT" ] || { echo "backup mount $BACKUP_MOUNT missing (automount down?)"; exit 1; }
      [ -d "$SRC_OPENHANDS" ] || { echo "$SRC_OPENHANDS missing"; exit 1; }
      echo "preconditions ok"; exit 0 ;;
  --run) : ;;
  *) echo "usage: $0 --install|--run|--check"; exit 2 ;;
esac

# ------------------------------------------------------- preconditions ------
ls "$BACKUP_MOUNT" >/dev/null 2>&1 || die "backup mount $BACKUP_MOUNT not responding (automount?)"
[ -w "$BACKUP_MOUNT" ] || die "backup mount $BACKUP_MOUNT not writable"
[ -d "$SRC_OPENHANDS" ] || die "source $SRC_OPENHANDS missing"

# lock (one backup at a time)
mkdir -p "$BACKUP_DEST" 2>/dev/null || die "cannot create $BACKUP_DEST"
LOCK_DIR="$BACKUP_DEST/.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    # stale-lock takeover: dead recorded pid = stale; 2h mtime is the
    # last-resort fallback (a live run must never be cleared mid-flight)
    stale=0
    lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ -n "$lock_pid" ] && ! kill -0 "$lock_pid" 2>/dev/null; then
        stale=1; say "WARN: clearing stale lock (pid $lock_pid is dead)"
    else
        lock_age=$(( $(date +%s) - $(stat -c %Y "$LOCK_DIR" 2>/dev/null || stat -f %m "$LOCK_DIR") ))
        if [ "$lock_age" -gt 7200 ]; then
            stale=1; say "WARN: clearing stale lock (age ${lock_age}s)"
        fi
    fi
    if [ "$stale" -eq 1 ]; then
        rm -rf "$LOCK_DIR"
        mkdir "$LOCK_DIR" 2>/dev/null || die "another backup is running"
    else
        die "another backup is running (lock: $LOCK_DIR)"
    fi
fi
echo $$ > "$LOCK_DIR/pid"
cleanup() {
    if [ -d "$LOCK_DIR" ] && [ -f "$LOCK_DIR/pid" ] \
       && [ "$(cat "$LOCK_DIR/pid" 2>/dev/null)" = "$$" ]; then
        rm -rf "$LOCK_DIR"
    fi
}
trap cleanup EXIT

TS="$(date '+%Y%m%d-%H%M%S')"
say "=== backup-oppy: run $TS starting (dest=$BACKUP_DEST, keep=$KEEP_RUNS) ==="
STARTED=$(date +%s)

# ------------------------------------------ 1. openhands dir archive --------
say "step 1/2: openhands state ($SRC_OPENHANDS)"
# Stage on LOCAL disk: runtime containers actively append session logs, and
# tar'ing a changing tree can fail or capture torn files. rsync -a gives a
# stable snapshot copy to tar. Staging must fit in /tmp (source is ~8M).
# The finished run tree is published to the sink as ONE mv — files created
# directly on the all_squash NFS sink are not writable by labadmin afterwards
# (uid squash), so nothing is ever written in place on the sink.
STAGE="$(mktemp -d /tmp/backup-oppy.XXXXXX)"
cleanup_stage() { rm -rf "$STAGE"; }
trap 'cleanup_stage; cleanup' EXIT
rsync -a --delete "$SRC_OPENHANDS/" "$STAGE/" || die "stage rsync failed"
# sanity: session history actually made it across
if [ -d "$STAGE/state/sessions" ]; then
    say "  staged sessions: $(ls -1 "$STAGE/state/sessions" | wc -l | tr -d ' ')"
fi
# tar exit 1 = "file changed as we read it": runtime containers append
# session logs live, and we tar a stable rsync SNAPSHOT — a changed file in
# the snapshot only means rsync caught the tree mid-write. Exit 1 is a
# warning; empty/missing output is the real failure (checked below).
# Capture rc with the `&& rc=0 || rc=$?` or-form: bare `cmd; rc=$?` under
# `set -e` never reaches the second line, and `if ! cmd` reports success.
rc=0
tar -czf "$STAGE/openhands.tar.gz" -C "$STAGE" . && rc=0 || rc=$?
if [ "$rc" -gt 1 ]; then die "tar failed (rc=$rc)"; fi
if [ "$rc" -eq 1 ]; then say "  WARN: tar rc=1 — files changed during snapshot (expected for a live tree)"; fi
[ -s "$STAGE/openhands.tar.gz" ] || die "openhands archive missing/empty"

# ------------------------------------------- 2. checksums, publish, retain --
say "step 2/2: checksums, publish to sink, manifest, retention"
( cd "$STAGE" && find . -type f ! -name SHA256SUMS -print0 \
    | xargs -0 sha256sum > SHA256SUMS )
[ -s "$STAGE/SHA256SUMS" ] || die "run produced no artifacts — refusing an empty backup"
( cd "$STAGE" && sha256sum -c SHA256SUMS >/dev/null ) || die "checksum verification failed"

# publish: one cross-filesystem mv of the finished run tree onto the sink.
# After the move every path is referenced through $RUN_DIR (the sink copy).
RUN_DIR="$BACKUP_DEST/$TS"
if [ -e "$RUN_DIR" ]; then die "run dir $RUN_DIR already exists on the sink — refusing to overwrite"; fi
# "failed to preserve ownership" warnings are expected when moving root-owned
# staged files onto the all_squash sink — the bytes land and squash maps the
# owner to the mount uid anyway, so tolerate the nonzero mv exit.
mv "$STAGE" "$RUN_DIR" || true
[ -d "$RUN_DIR" ] || die "publish: failed to move run dir onto sink"
say "  published artifacts OK ($(du -sh "$RUN_DIR" | cut -f1))"

# manifest + retention: rebuild the runs list from the run directories,
# newest first; anything past KEEP_RUNS is removed.
N=0
RUNS_JSON=""
for d in $(ls -1 "$BACKUP_DEST" | grep -E '^[0-9]{8}-[0-9]{6}$' | sort -r); do
    if [ -d "$BACKUP_DEST/$d" ]; then
        kb=$(du -sk "$BACKUP_DEST/$d" 2>/dev/null | cut -f1)
        [ -n "$kb" ] || kb=0
        if [ -n "$RUNS_JSON" ]; then RUNS_JSON="$RUNS_JSON,"; fi
        RUNS_JSON="$RUNS_JSON{\"ts\": \"$d\", \"kb\": $kb}"
        N=$((N + 1))
        if [ "$N" -gt "$KEEP_RUNS" ]; then
            rm -rf "$BACKUP_DEST/$d"
            say "  retention: removed old run $d"
        fi
    fi
done
{
    echo "{"
    echo "  \"host\": \"$HOSTNAME_LBL\","
    echo "  \"keep\": $KEEP_RUNS,"
    echo "  \"last_ok\": \"$TS\","
    echo "  \"runs\": [${RUNS_JSON}]"
    echo "}"
} > "$BACKUP_DEST/manifest.json.tmp"
mv "$BACKUP_DEST/manifest.json.tmp" "$BACKUP_DEST/manifest.json"

ELAPSED=$(( $(date +%s) - STARTED ))
say "=== backup-oppy: run $TS COMPLETE in ${ELAPSED}s (run dir: $RUN_DIR) ==="
exit 0