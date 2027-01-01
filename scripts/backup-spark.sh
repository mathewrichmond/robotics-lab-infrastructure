#!/bin/sh
# =============================================================================
# backup-spark.sh — nightly backup of spark's critical user data
# =============================================================================
# What gets backed up (the ONLY things on spark that are not re-creatable):
#   /var/infra-data/open-webui              open-webui backend: webui.db
#                                           (SQLite: users, chats, keys),
#                                           uploads, vector_db cache
#   /home/labadmin/.local/state/vector-checkpoints
#                                           vector pipeline checkpoints (tiny)
# Everything else on spark is either re-pullable (container images, HF weights
# under /mnt/nas) or already lives on the NAS (datasets via NFS).
#
# Method: tar+gz of the source dirs straight onto the fermi NAS backup sink
# (/mnt/lab-backups -> 192.168.0.148:/volume1/lab-backups, NFS automount).
# The webui sqlite db is quiesced with sqlite3 .backup when the CLI exists
# (spark has it via the open-webui container), else tar'd as-is — the WAL
# files are included either way so nothing is lost.
#
# Layout on the sink (same contract as backup-fermi.sh / backup-gateway.sh):
#   /mnt/lab-backups/spark/<YYYYmmdd-HHMMSS>/
#     open-webui.tar.gz
#     vector-checkpoints.tar.gz
#     SHA256SUMS
#   /mnt/lab-backups/spark/manifest.json   (rolling run list, keep 5)
#
# Modes:
#   --install   install the daily 03:15 root cron (self-copies to
#               /usr/local/sbin/backup-spark.sh)
#   --check     verify preconditions (mount present, sources exist)
#   --run       do the backup (also the default)
#
# Usage (on spark, as a sudo-capable user):
#   sudo sh /path/to/backup-spark.sh --install
#   sudo sh /path/to/backup-spark.sh --run
#
# Exit codes: 0 = success, 1 = failure (cron log catches it).
# =============================================================================
set -eu

HOSTNAME_LBL="spark"
# NAS backup sink mount (systemd automount from /etc/fstab; see
# provisioning/ansible group_vars storage.yml lab_backup_clients)
BACKUP_MOUNT="${BACKUP_MOUNT:-/mnt/lab-backups}"
BACKUP_DEST="$BACKUP_MOUNT/$HOSTNAME_LBL"
KEEP_RUNS="${KEEP_RUNS:-5}"
# sources: absolute host paths
SRC_OPENWEBUI="/var/infra-data/open-webui"
SRC_VECTORS="/home/labadmin/.local/state/vector-checkpoints"

mkdir -p "$(dirname "$BACKUP_MOUNT")" 2>/dev/null || true
LOG_FILE="${SPARK_LOG:-$BACKUP_MOUNT/spark-backup.log}"
say() { echo "$*"; echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE" 2>/dev/null || true; }
die() { say "FATAL: $*"; exit 1; }

# ---------------------------------------------------------------- modes ------
case "${1:---run}" in
  --install)
      # Self-copy to a stable path, then install the 03:15 daily root cron
      # (offset from fermi's 02:30 and shannon's schedule so the sink is not
      # hammered by three hosts at once).
      SBIN="/usr/local/sbin/backup-spark.sh"
      mkdir -p "$(dirname "$SBIN")"
      if [ "$(readlink -f "$0")" != "$SBIN" ]; then
          cp "$0" "$SBIN"
          chmod 755 "$SBIN"
      fi
      LINE="15 3 * * * sh $SBIN --run >> $LOG_FILE 2>&1"
      ( crontab -l 2>/dev/null | grep -v backup-spark.sh; echo "$LINE" ) | crontab -
      echo "installed root cron: 03:15 daily -> $LINE"
      exit 0 ;;
  --check)
      [ -d "$BACKUP_MOUNT" ] || { echo "backup mount $BACKUP_MOUNT missing (automount down?)"; exit 1; }
      [ -d "$SRC_OPENWEBUI" ] || { echo "$SRC_OPENWEBUI missing"; exit 1; }
      echo "preconditions ok"; exit 0 ;;
  --run) : ;;
  *) echo "usage: $0 --install|--run|--check"; exit 2 ;;
esac

# ------------------------------------------------------- preconditions ------
# The automount must be live before we can write; touch it to force the mount.
ls "$BACKUP_MOUNT" >/dev/null 2>&1 || die "backup mount $BACKUP_MOUNT not responding (automount?)"
[ -w "$BACKUP_MOUNT" ] || die "backup mount $BACKUP_MOUNT not writable"
[ -d "$SRC_OPENWEBUI" ] || die "source $SRC_OPENWEBUI missing"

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
RUN_DIR="$BACKUP_DEST/$TS"
mkdir -p "$RUN_DIR"
chmod 700 "$RUN_DIR" 2>/dev/null || true

say "=== backup-spark: run $TS starting (dest=$BACKUP_DEST, keep=$KEEP_RUNS) ==="
STARTED=$(date +%s)

# ------------------------------------------------- 1. open-webui archive -----
say "step 1/2: open-webui data ($SRC_OPENWEBUI)"
# Quiesce the sqlite db with .backup when sqlite3 is available (host or via
# the open-webui container) so the archive is transaction-consistent; the
# WAL/SHM files ride along either way. Everything lands in a LOCAL staging
# dir that is tarred in one pass — NOT on the sink: a root-owned file on the
# all_squash NFS sink cannot be mv'd onto the run dir (mv preserves
# owner/mode across filesystems; the squashed root can't set them).
STAGE_LOCAL="$(mktemp -d /tmp/backup-spark-stage.XXXXXX)"
cleanup_stage() { rm -rf "$STAGE_LOCAL"; }
trap 'cleanup_stage; cleanup' EXIT
SNAP="$STAGE_LOCAL/.webui-stage"
SNAPDB="$STAGE_LOCAL/.webui-snap.db"
mkdir -p "$SNAP"
if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$SRC_OPENWEBUI/webui.db" ".backup '$SNAPDB'" \
        || die "sqlite .backup failed"
elif docker ps --format '{{.Names}}' 2>/dev/null | grep -qx spark_webui; then
    docker exec spark_webui sh -c 'mkdir -p /tmp/snap && python3 -c "import sqlite3; s=sqlite3.connect(\"/app/backend/data/webui.db\"); d=sqlite3.connect(\"/tmp/snap/webui.db\"); s.backup(d); d.close(); s.close()"' \
        || die "sqlite quiesce via spark_webui failed"
    docker cp spark_webui:/tmp/snap/webui.db "$SNAPDB" \
        || die "docker cp of snapshot failed"
    docker exec spark_webui rm -rf /tmp/snap || true
fi
# stage the live tree (uploads, vector_db, cache, wal/shm), minus stale
# manual .bak files; then overlay the consistent snapshot db on top if we
# managed to quiesce one. --no-owner/--no-group: the sink is NFS with
# all_squash→labadmin(1000), so root cannot chown staged files.
STAGE_OPTS="-a --no-owner --no-group --exclude=webui.db.bak-*"
if command -v rsync >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    rsync $STAGE_OPTS "$SRC_OPENWEBUI/" "$SNAP/" \
        || die "stage rsync failed"
else
    # cp -R preserves mode but not owner (root's chown would fail on NFS)
    cp -RP "$SRC_OPENWEBUI/." "$SNAP/" || die "stage copy failed"
fi
if [ -f "$SNAPDB" ]; then
    mv "$SNAPDB" "$SNAP/webui.db"
else
    say "  WARN: no consistent snapshot — archiving live db files as-is"
fi
tar -czf "$RUN_DIR/open-webui.tar.gz" -C "$SNAP" . || die "tar failed"
rm -rf "$SNAP"
[ -s "$RUN_DIR/open-webui.tar.gz" ] || die "open-webui archive missing/empty"
say "  open-webui.tar.gz OK ($(du -h "$RUN_DIR/open-webui.tar.gz" | cut -f1))"

# ------------------------------------------- 2. vector-checkpoints archive ---
say "step 2/2: vector checkpoints ($SRC_VECTORS)"
if [ -d "$SRC_VECTORS" ]; then
    tar -czf "$RUN_DIR/vector-checkpoints.tar.gz" -C "$SRC_VECTORS" . \
        || die "vector-checkpoints tar failed"
    [ -s "$RUN_DIR/vector-checkpoints.tar.gz" ] || die "vector-checkpoints archive missing/empty"
    say "  vector-checkpoints.tar.gz OK ($(du -h "$RUN_DIR/vector-checkpoints.tar.gz" | cut -f1))"
else
    say "  NOTE: $SRC_VECTORS not present — skipping"
fi

# ------------------------------------------- 3. checksums, manifest, retain --
say "step 3/3: checksums, manifest, retention"
( cd "$RUN_DIR" && find . -type f ! -name SHA256SUMS -print0 \
    | xargs -0 sha256sum > SHA256SUMS )
[ -s "$RUN_DIR/SHA256SUMS" ] || die "run produced no artifacts — refusing an empty backup"
( cd "$RUN_DIR" && sha256sum -c SHA256SUMS >/dev/null ) || die "checksum verification failed"

# manifest + retention in pure POSIX sh: rebuild the runs list from the run
# directories themselves, newest first; anything past KEEP_RUNS is removed.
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
say "=== backup-spark: run $TS COMPLETE in ${ELAPSED}s (run dir: $RUN_DIR) ==="
exit 0