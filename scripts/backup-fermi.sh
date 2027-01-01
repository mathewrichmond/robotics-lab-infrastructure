#!/bin/sh
# =============================================================================
# backup-fermi.sh — Targeted backup of the fermi (Asustor NAS) node's critical
# user data to the SAME btrfs volume that stores everyone's backups.
# -----------------------------------------------------------------------------
# WHY A TARGETED BACKUP (see docs/backup-restore.md):
#   The NAS is a single point of failure for its own data: model weights
#   (/volume1/model-mgr/weights, 128G) are deliberately SKIPPED (HF-cache
#   re-downloadable), but the database state and the dataset library are not
#   reproducible anywhere else.
#
# WHAT IS BACKED UP (one run = one timestamped directory):
#   dumps/grafana.sql.gz      LIVE pg_dump — grafana db (mlflow tracking +
#                             pgadmin state)
#   dumps/litellm.sql.gz      LIVE pg_dump — litellm db (gateway keys,
#                             inference telemetry, spend logs)
#   dumps/postgres-globals.sql.gz  pg_dumpall --globals-only (roles/pg_hba)
#   dumps/npm-mariadb.sql.gz  LIVE mariadb-dump of the real user databases
#                             (NPM) — explicit list, never --all-databases
#                             (ADM's #Recycle dir in the datadir breaks that)
#   minio/                    object data mirrored out of the MinIO server
#                             via `mc mirror` through the S3 API (a raw file
#                             copy of the data dir is unsafe: .minio.sys
#                             internals change under a running server)
#   SHA256SUMS                checksums of all artifacts
#
# LAYOUT:
#   /volume1/lab-backups/fermi/<TS>/...   (same sink shape as shannon)
#   manifest.json + retention KEEP_RUNS (default 5).
#   The dest lives on /volume1 (btrfs, CoW on) which also carries fermi's
#   ADM snapshots — local snapshots are the first line of defense; this run
#   adds logical, checksum-verified copies of the critical state.
#
# WHERE IT RUNS: as root on fermi. ADM has NO bash anywhere (host or cron),
# so this script is strict POSIX sh (dash-compatible) and follows the proven
# telemetry-retention.sh pattern: the root cron line wraps the script in
#   sudo docker run --rm --network host -v /:/host -v /volume1:/host/volume1 \
#       -e BACKUP_FERMI_ROOT=/host <pg-image> bash /host/usr/local/sbin/backup-fermi.sh --run
# so the backup steps execute inside the postgres image (bash + pg tools),
# with / bind-mounted at /host. If invoked by hand under a bash-less shell
# with --run, the script re-execs itself into the same container.
#
# Scheduling: root crontab. Install:
#   sudo /path/to/backup-fermi.sh --install
# Manual run:
#   sudo sh /path/to/backup-fermi.sh --run
#
# Credentials: read from /var/lab/gitops/fermi.env (the canonical GitOps env
# file the compose services use) with fallback to the running containers' own
# environment — passwords never appear on a host command line (everything
# sensitive is expanded inside `docker exec` shells).
#
# Exit codes: 0 = success, 1 = failure (cron mail / log catches it).
# =============================================================================
set -eu

# ---------------------------------------------------------------- re-exec ----
# ADM has no bash: --install/--check run on the HOST (they need docker and
# crontab); --run inside the postgres image (BACKUP_FERMI_ROOT re-roots every
# path). If bash is missing and we were asked to run, re-exec into the image
# ourselves (safe manual invocation).
if [ -z "${BACKUP_FERMI_ROOT:-}" ] && ! command -v bash >/dev/null 2>&1 \
   && [ "${1:---run}" = "--run" ]; then
    # The backup steps drive the HOST daemon, so the container needs the CLI
    # + socket mounted in. ADM's /usr/local is a symlink to
    # /volume1/.@plugins, so the docker tree is NOT visible under a plain
    # `-v /:/host` bind — mount it at its real path and export it on PATH.
    # The CLI is a shell wrapper around docker.real in the same dir.
    exec /usr/local/bin/docker run --rm --network host \
        -v /:/host -v /volume1:/host/volume1 -e BACKUP_FERMI_ROOT=/host \
        -e "PATH=/host/volume1/.@plugins/AppCentral/docker-ce/bin:/usr/local/bin:/usr/bin:/bin" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        192.168.0.15:5000/lab/postgres:16-alpine \
        bash "/host$0" "$@"
fi
if [ -n "${BACKUP_FERMI_ROOT:-}" ]; then
    R() { echo "${BACKUP_FERMI_ROOT}$1"; }
else
    R() { echo "$1"; }
fi

# ---------------------------------------------------------------- config ----
HOSTNAME_LBL="fermi"
BACKUP_DEST=$(R "${BACKUP_DEST:-/volume1/lab-backups}")
KEEP_RUNS="${KEEP_RUNS:-5}"
ENV_FILE=$(R "${FERMI_ENV_FILE:-/var/lab/gitops/fermi.env}")
LOG_FILE=$(R "${FERMI_LOG:-/volume1/lab-backups/fermi-backup.log}")
DRIVE_SUB="$BACKUP_DEST/$HOSTNAME_LBL"
# canonical script location (host path): where --install self-copies the
# script so the cron line never depends on a git checkout being present
SBIN="${FERMI_SBIN:-/var/backups/backup-fermi.sh}"
# PATH the cron line gets exported under: ADM's cron PATH is minimal and the
# docker CLI lives under AppCentral
CRON_PATH="/volume1/.@plugins/AppCentral/docker-ce/bin:/usr/local/bin:/usr/bin:/bin"
MC_IMG="${FERMI_MC_IMAGE:-192.168.0.15:5000/lab/minio:latest}"
PG_IMG="${FERMI_PG_IMAGE:-192.168.0.15:5000/lab/postgres:16-alpine}"

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
say() { echo "$*"; echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE" 2>/dev/null || true; }
die() { say "FATAL: $*"; exit 1; }

# docker wrapper: inside the container we are root already; on the host the
# daemon socket requires root (sudo -A caches credentials). In container mode
# the re-exec mounted the host docker CLI (under its real AppCentral path)
# onto PATH and the daemon socket, so plain `docker` just works.
if [ -n "${BACKUP_FERMI_ROOT:-}" ]; then D="docker"; else
    if [ "$(id -u)" = "0" ]; then D="docker"; else D="sudo -A docker"; fi
fi
dk() { $D "$@"; }

# hard failover, not soft: a bare `command -v docker` hit is worthless if the
# daemon is unreachable. 2027-01-01: the daemon was down and every "run"
# completed with EMPTY dumps and a manifest last_ok — backups overwriting
# good ones with nothing. Probe `dk info` before any dump; fail loudly.
if [ "${1:---run}" = "--run" ]; then
    dk info >/dev/null 2>&1 || die "docker daemon not reachable — refusing to write an empty backup"
fi

# ---------------------------------------------------------------- modes ------
case "${1:---run}" in
  --install)
      # Self-copy to the stable cron path, then install the 02:30 daily root
      # cron (container-bash pattern, see telemetry-retention.sh). Log lives
      # next to the backups on /volume1. The cron line runs under sh (ADM has
      # no bash anywhere) with an explicit PATH: cron's default PATH is
      # minimal and the docker CLI lives under AppCentral.
      mkdir -p "$(dirname "$SBIN")"
      cp "$0" "$SBIN"
      chmod 755 "$SBIN"
      LINE="30 2 * * * PATH=$CRON_PATH; sh $SBIN --run >> $LOG_FILE 2>&1"
      ( crontab -l 2>/dev/null | grep -v backup-fermi.sh; echo "$LINE" ) | crontab -
      echo "installed root cron: 02:30 daily -> $LINE"
      exit 0 ;;
  --check)
      command -v docker >/dev/null || { echo "docker missing"; exit 1; }
      dk ps --format '{{.Names}}' | grep -qx nas_postgres || { echo "nas_postgres down"; exit 1; }
      dk ps --format '{{.Names}}' | grep -qx npm_db || { echo "npm_db down"; exit 1; }
      dk ps --format '{{.Names}}' | grep -qx nas_minio || echo "NOTE: nas_minio down (minio step will skip)"
      [ -d "$BACKUP_DEST" ] || { echo "dest $BACKUP_DEST missing"; exit 1; }
      echo "preconditions ok"; exit 0 ;;
  --run) : ;;
  *) echo "usage: $0 --install|--run|--check"; exit 2 ;;
esac

# ------------------------------------------------------- preconditions ------
[ -d "$BACKUP_DEST" ] || die "backup dest $BACKUP_DEST not present (volume unmounted?)"
[ -w "$BACKUP_DEST" ] || die "backup dest $BACKUP_DEST not writable"
command -v docker >/dev/null 2>&1 || die "docker CLI not found"
dk info >/dev/null 2>&1 || die "docker daemon not reachable"

# lock (one backup at a time)
LOCK_DIR="$DRIVE_SUB/.lock"
mkdir -p "$DRIVE_SUB" 2>/dev/null || die "cannot create $DRIVE_SUB"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    # stale-lock takeover: dead recorded pid = stale; 2h mtime (GNU or BSD
    # stat) is the last-resort fallback (a live run is never cleared)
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
STAGE_NAME="$HOSTNAME_LBL-stage-minio"
cleanup() {
    if [ -d "$LOCK_DIR" ] && [ -f "$LOCK_DIR/pid" ] \
       && [ "$(cat "$LOCK_DIR/pid" 2>/dev/null)" = "$$" ]; then
        rm -rf "$LOCK_DIR"
    fi
    rm -rf "$DRIVE_SUB/$STAGE_NAME" 2>/dev/null || true
}
trap cleanup EXIT

TS="$(date '+%Y%m%d-%H%M%S')"
RUN_DIR="$DRIVE_SUB/$TS"
mkdir -p "$RUN_DIR/dumps"
chmod 700 "$RUN_DIR" 2>/dev/null || true

say "=== backup-fermi: run $TS starting (dest=$BACKUP_DEST, keep=$KEEP_RUNS) ==="
STARTED=$(date +%s)

# helper: live container env first (authoritative — the fermi env file has
# duplicate keys where tail -1 grabs the wrong one), env file as fallback.
envval() { # envval <KEY> <container>
    _k="$1"; _c="$2"; _v=""
    _v=$(dk exec "$_c" sh -c 'printenv "$1" 2>/dev/null || true' sh "$_k" || true)
    if [ -z "$_v" ] && [ -f "$ENV_FILE" ]; then
        # awk: LAST wins is wrong here; take the FIRST occurrence instead
        _v=$(awk -F= -v k="$_k" '$0 ~ "^" k "=" {print substr($0, length(k)+2); exit}' "$ENV_FILE" | tr -d '"')
    fi
    echo "$_v"
}

# --------------------------------------------------- 1. postgres dumps -------
say "step 1/4: postgres dumps (nas_postgres)"
if dk ps --format '{{.Names}}' | grep -qx nas_postgres; then
    PGU=$(envval POSTGRES_USER nas_postgres)
    [ -n "$PGU" ] || die "POSTGRES_USER unknown (env file + container both empty)"
    for db in grafana litellm; do
        # password expands INSIDE the container shell — never on any cmdline
        dk exec nas_postgres sh -c \
            'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -U "$POSTGRES_USER" -d '"$db"' --no-password' \
            2>>"$LOG_FILE" | gzip > "$RUN_DIR/dumps/$db.sql.gz"
        gzip -t "$RUN_DIR/dumps/$db.sql.gz" || die "$db dump failed gzip check"
        [ -s "$RUN_DIR/dumps/$db.sql.gz" ] || die "$db dump is empty"
        say "  $db.sql.gz OK ($(du -h "$RUN_DIR/dumps/$db.sql.gz" | cut -f1))"
    done
    dk exec nas_postgres sh -c \
        'PGPASSWORD="$POSTGRES_PASSWORD" pg_dumpall --globals-only -U "$POSTGRES_USER" --no-password' \
        2>>"$LOG_FILE" | gzip > "$RUN_DIR/dumps/postgres-globals.sql.gz"
    gzip -t "$RUN_DIR/dumps/postgres-globals.sql.gz"
    say "  postgres-globals.sql.gz OK"
else
    say "  WARN: nas_postgres not running — skipped postgres dumps"
fi

# --------------------------------------------------- 2. mariadb dump ----------
say "step 2/4: mariadb dump (npm_db)"
if dk ps --format '{{.Names}}' | grep -qx npm_db; then
    # Dump an EXPLICIT database list, never --all-databases: ADM's recycle bin
    # lives as "#Recycle" inside the mariadb datadir (admin:administrators
    # 0770); mariadb enumerates it as database "#mysql50##Recycle" and
    # mariadb-dump then dies with errno 13, emitting a stub dump that still
    # passes a gzip check (2027-01 incident — a 495-byte "backup" logged OK).
    # Enumerating real databases keeps ADM's directory out of scope.
    MY_DBS=$(dk exec npm_db sh -c \
        'mariadb -h127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD" -N -B -e "SHOW DATABASES"' \
        2>>"$LOG_FILE" | grep -vx -e information_schema -e performance_schema -e sys -e mysql)
    [ -n "$MY_DBS" ] || die "no user databases found in npm_db — refusing an empty backup"
    MY_DUMP_ERR="$RUN_DIR/dumps/.npm-mariadb.err"
    : > "$MY_DUMP_ERR"
    # shellcheck disable=SC2086  # MY_DBS newline list expands to --databases args
    dk exec npm_db sh -c \
        'mariadb-dump -h127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD" --databases '"$MY_DBS"' --single-transaction --routines --triggers --skip-lock-tables' \
        2>"$MY_DUMP_ERR" | gzip > "$RUN_DIR/dumps/npm-mariadb.sql.gz"
    gzip -t "$RUN_DIR/dumps/npm-mariadb.sql.gz" || die "mariadb dump failed gzip check"
    if grep -qiE "errno|denied" "$MY_DUMP_ERR"; then
        cat "$MY_DUMP_ERR" >&2
        die "mariadb dump reported errors — refusing to keep a partial dump"
    fi
    MY_DUMP_KB=$(du -k "$RUN_DIR/dumps/npm-mariadb.sql.gz" | cut -f1)
    [ "$MY_DUMP_KB" -ge 1 ] || die "mariadb dump implausibly small (${MY_DUMP_KB} KB)"
    rm -f "$MY_DUMP_ERR"
    say "  npm-mariadb.sql.gz OK ($(du -h "$RUN_DIR/dumps/npm-mariadb.sql.gz" | cut -f1), dbs: $(echo $MY_DBS | tr '\n' ' '))"
else
    say "  WARN: npm_db not running — skipped mariadb dump"
fi

# --------------------------------------------------- 3. minio objects --------
say "step 3/4: minio object data"
if dk ps --format '{{.Names}}' | grep -qx nas_minio; then
    MU=$(envval MINIO_ROOT_USER nas_minio)
    MP=$(envval MINIO_ROOT_PASSWORD nas_minio)
    [ -n "$MU" ] && [ -n "$MP" ] || die "MinIO credentials unavailable"
    # Throwaway mc client on host network mirrors every bucket through the S3
    # API into a staging dir under the dest share, then it moves into the run
    # dir. (mc lives IN the minio image; no second image needed.) --entrypoint
    # is required: the image's entrypoint otherwise consumes `sleep` as
    # server args and the container exits immediately.
    dk rm -f fermi-backup-mc-stage >/dev/null 2>&1 || true
    dk run -d --name fermi-backup-mc-stage --network host \
        --entrypoint sleep \
        -v "$BACKUP_DEST:/bkp" "$MC_IMG" 600 >/dev/null
    dk exec -e MU="$MU" -e MP="$MP" fermi-backup-mc-stage sh -c \
        'mkdir -p "/bkp/'"$STAGE_NAME"'" && mc alias set src http://127.0.0.1:9000 "$MU" "$MP" >/dev/null && mc mirror --overwrite src "/bkp/'"$STAGE_NAME"'"' \
        || die "mc mirror failed"
    dk rm -f fermi-backup-mc-stage >/dev/null 2>&1 || true
    mkdir -p "$RUN_DIR/minio"
    cp -a "$DRIVE_SUB/$STAGE_NAME/." "$RUN_DIR/minio/" 2>/dev/null || true
    rm -rf "$DRIVE_SUB/$STAGE_NAME"
    MINIO_BYTES=$(du -sk "$RUN_DIR/minio" | cut -f1)
    say "  minio objects OK ($MINIO_BYTES KB)"
else
    say "  WARN: nas_minio not running — skipped minio mirror"
fi

# --------------------------------------------------- 4. manifest/retain ------
say "step 4/4: checksums, manifest, retention"
( cd "$RUN_DIR" && { find . -type f ! -name SHA256SUMS -print0 \
    | xargs -0 shasum -a 256 > SHA256SUMS 2>/dev/null \
  || find . -type f ! -name SHA256SUMS -print0 \
    | xargs -0 sha256sum > SHA256SUMS; } )
[ -s "$RUN_DIR/SHA256SUMS" ] || die "run produced no artifacts — refusing an empty backup"
( cd "$RUN_DIR" && { shasum -a 256 -c SHA256SUMS >/dev/null 2>&1 \
  || sha256sum -c SHA256SUMS >/dev/null; } ) || die "checksum verification failed"

RUN_BYTES=$(du -sk "$RUN_DIR" | cut -f1)
# manifest + retention in pure POSIX sh (the postgres image has no python3):
# the runs list is rebuilt from the run directories themselves, newest first;
# anything past KEEP_RUNS is removed.
N=0
RUNS_JSON=""
for d in $(ls -1 "$DRIVE_SUB" | grep -E '^[0-9]{8}-[0-9]{6}$' | sort -r); do
    if [ -d "$DRIVE_SUB/$d" ]; then
        kb=$(du -sk "$DRIVE_SUB/$d" 2>/dev/null | cut -f1)
        [ -n "$kb" ] || kb=0
        if [ -n "$RUNS_JSON" ]; then RUNS_JSON="$RUNS_JSON,"; fi
        RUNS_JSON="$RUNS_JSON{\"ts\": \"$d\", \"kb\": $kb}"
        N=$((N + 1))
        if [ "$N" -gt "$KEEP_RUNS" ]; then
            rm -rf "$DRIVE_SUB/$d"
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
} > "$DRIVE_SUB/manifest.json.tmp"
mv "$DRIVE_SUB/manifest.json.tmp" "$DRIVE_SUB/manifest.json"

ELAPSED=$(( $(date +%s) - STARTED ))
say "=== backup-fermi: run $TS COMPLETE in ${ELAPSED}s (run dir: $RUN_DIR) ==="
exit 0