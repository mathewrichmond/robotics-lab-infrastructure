#!/usr/bin/env bash
# =============================================================================
# backup-gateway.sh — Targeted backup of the Shannon gateway stack to an
# external drive.
# -----------------------------------------------------------------------------
# WHY NOT TIME MACHINE (see docs/backup-restore.md for the full rationale):
#   * TM snapshots the whole system volume, including the ~100GB sparse Colima
#     VM disk — on a disk-constrained Mac that wastes most of the external
#     drive and adds slow APFS clone I/O to every backup.
#   * TM snapshots of a RUNNING database (authentik Postgres inside the VM)
#     are not consistent — we instead take live logical dumps + a Vault
#     operator snapshot, which are actually restorable.
#   * The durable state of this stack is small and well-known (~1GB);
#     a targeted backup is faster, verifiable (checksums), and restorable.
#
# WHAT IS BACKED UP (one run = one timestamped directory):
#   volumes.tar.gz        all named docker volumes — SKIPPED since the
#                         2026-12-21 durable-volume migration moved portainer/
#                         npm-db/prometheus/upsnap state to host binds under
#                         gateway-data (rsynced in macstate/ below)
#   dumps/authentik.sql.gz   LIVE pg_dump (goauthentik)
#   dumps/npm-mariadb.sql.gz LIVE mariadb-dump (NPM)
#   dumps/vault.snapshot     consistent `vault operator snapshot` (raft)
#   macstate/               rsync trees:
#     gateway-data/         Durable gateway state on the Mac (virtiofs into the VM):
#                           unseal keys (root token!), Vault raft, NPM config/data/
#                           letsencrypt, authentik pg/redis, homebridge. NOTE: Vault
#                           raft + authentik pg consistency come from the dedicated
#                           vault.snapshot / authentik.sql dumps above; this rsync is
#                           the canonical copy of the NPM/homebridge/keys data.
#                           EXCLUDES gateway-data/registry/ (the lab docker
#                           registry blob store, ~7.8G): content-addressed image
#                           blobs are recreatable by re-pushing from any build
#                           host, and staging them locally exhausts the free-space
#                           budget on this nearly-full Mac disk (~19G avail).
#     gateway-stack/        .env, compose, boot-bringup.sh, code-server
#                           config/workspaces, prometheus config, local backups
#     mcp/                  lab-mcp-server source (image build context)
#     repo/                 robotics-lab-infrastructure (also on GitHub)
#     colima/               colima.json VM spec (4CPU/20G/100G!) + template
#   SHA256SUMS            checksums of all artifacts
#
# LAYOUT on the drive (BACKUP_DEST default /Users/labadmin/nas-backups —
# the fermi NFS share, mounted via /etc/fstab; the old local drive
# /Volumes/shannon-backup is no longer used because launchd-spawned
# processes cannot write the noowners APFS volume):
#   shannon/
#     manifest.json         run history + last ok/error
#     20261005-103000/      ... one dir per run (see above)
#   Retention: last 5 runs kept (KEEP_RUNS), older runs deleted.
#
# USAGE:
#   scripts/backup-gateway.sh            # run now (shannon only)
#   BACKUP_DEST=/other/mount KEEP_RUNS=7 scripts/backup-gateway.sh
#
# Exit codes: 0 = success OR skipped (drive absent), 1 = failure.
# Safe to run from LaunchAgent: no interactivity, appends to
# ~/gateway-stack/logs/backup.log.
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# TCC SSH-BROKER MODE (root cause pinned down 2027-01-01 with purpose-built
# probe daemons on shannon):
#   * macOS system-domain LaunchDaemons for a NON-console user run in an
#     unauthenticated audit session. macOS TCC then refuses ALL data access
#     on NFS mounts from that context — readdir and file reads EPERM for
#     ls/find/python/dd/perl/rsync/cd alike, and even root (sudo) is denied
#     ("Platform Binary" deny in the tccd log; stat/df succeed and writes
#     "succeed" but the data never lands). It is per-AUDIT-SESSION, not
#     per-user or per-binary: the console user's own gui domain is denied
#     too, while any sshd session context works.
#   * Consequence for this script: local staging works fine from launchd,
#     but every sink operation (rsync publish, find verify, shasum through
#     sink paths, manifest read/write, retention listdir) is blocked.
#   * Fix: broker all sink I/O through a loopback ssh to this host. An sshd
#     session has an authenticated audit session and passes TCC. The daemon
#     keeps doing what it CAN do locally (docker, dumps, local rsync
#     staging), then delegates sink work via ssh. Requires labadmin's
#     loopback key (~/.ssh/labadmin-maintenance authorized for itself in
#     ~/.ssh/authorized_keys, 192.168.0.15 in known_hosts) — the backup
#     deploy script checks this.
#   * Also drop the daemon-supplied TMPDIR (/var/folders/...
#     DARWIN_USER_TEMP_DIR, unreliable in this context) so tools fall back
#     to world-readable /tmp.
# Set TCC_SSH_BROKER=0 only from a context that already has TCC access
# (e.g. an interactive ssh shell) to bypass the broker.
unset TMPDIR
TCC_SSH_BROKER="${TCC_SSH_BROKER:-1}"
TCC_SSH_TARGET="${TCC_SSH_TARGET:-labadmin@192.168.0.15}"
TCC_SSH_KEY="$HOME/.ssh/labadmin-maintenance"
if [ "$TCC_SSH_BROKER" = "1" ]; then
    if ! ssh -o BatchMode=yes -o ConnectTimeout=5 -i "$TCC_SSH_KEY" "$TCC_SSH_TARGET" true 2>/dev/null; then
        echo "FATAL: TCC ssh broker unavailable: ssh -i $TCC_SSH_KEY $TCC_SSH_TARGET true failed." >&2
        echo "The launchd context cannot reach the NFS sink without it (macOS TCC)." >&2
        echo "Fix: authorize $TCC_SSH_KEY in $HOME/.ssh/authorized_keys on this host," >&2
        echo "and add 192.168.0.15 to known_hosts (see scripts/backup-deploy)." >&2
        exit 1
    fi
fi
# Run a snippet on the sink-side ssh context. All arguments are passed as
# positional params ($1, $2, ...) so quoting survives the ssh hop.
sink_exec() {
    # Remote command = one script string (single-quoted at every call site, so
    # ssh concatenation is safe here) + args after a `--` separator, with the
    # script on stdin via `< <(printf %s "$cmd")`. Verified live: passing the
    # script as an ssh ARGUMENT (bash -s -- "$cmd" args) does NOT work — sshd
    # joins script+args into one command line where $1 = the script itself.
    # The separator arg `--` keeps args away from $0/$1 of the remote script.
    local cmd="$1"; shift
    printf '%s' "$cmd" | ssh -o BatchMode=yes -o ConnectTimeout=10 -i "$TCC_SSH_KEY" \
        "$TCC_SSH_TARGET" bash -s -- "$@"
}
# Publish transport for broker mode: point openrsync's remote shell at the
# same broker key/target so rsync traffic rides the ssh session.
RSYNC_RSH_ARG="-e ssh -i $TCC_SSH_KEY"

# ---------------------------------------------------------------- config ----
HOSTNAME_LBL="shannon"
BACKUP_DEST="${BACKUP_DEST:-/Users/labadmin/nas-backups}"
KEEP_RUNS="${KEEP_RUNS:-5}"
LABADMIN_HOME="${HOME:-/Users/labadmin}"
STACK_DIR="$LABADMIN_HOME/gateway-stack"
REPO_DIR="$LABADMIN_HOME/robotics-lab-infrastructure"
MCP_DIR="$LABADMIN_HOME/mcp"
# Canonical unseal-key store on the durable Mac volume (virtiofs into the VM).
KEYS_FILE="$LABADMIN_HOME/gateway-data/vault-unseal-keys.json"
LOG_FILE="$STACK_DIR/logs/backup.log"
DRIVE_SUB="$BACKUP_DEST/$HOSTNAME_LBL"

mkdir -p "$STACK_DIR/logs"
say() { echo "$*"; echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"; }

die() { say "FATAL: $*"; exit 1; }

# ------------------------------------------------------- preconditions ------
if [[ ! -d "$BACKUP_DEST" ]]; then
    say "SKIP: backup drive not found at $BACKUP_DEST — nothing to do."
    exit 0
fi
# Writability probe differs per context: on the noowners all_squash share a
# plain touch "succeeds" from an ssh context but EPERMs from launchd (TCC),
# and from launchd the broker check above already proved sink access works.
if [[ "$TCC_SSH_BROKER" != "1" ]]; then
    if ! [[ -w "$BACKUP_DEST" ]]; then
        die "backup drive $BACKUP_DEST is not writable"
    fi
fi
command -v docker >/dev/null 2>&1 || die "docker CLI not found"
docker info >/dev/null 2>&1 || die "docker daemon not reachable (is Colima running?)"
[[ -d "$STACK_DIR" ]] || die "stack dir $STACK_DIR missing"
[[ -f "$KEYS_FILE" ]] || die "unseal keys file $KEYS_FILE missing — Vault restore would be impossible; aborting backup"

# lock (one backup at a time)
LOCK_DIR="$DRIVE_SUB/.lock"
if [[ "$TCC_SSH_BROKER" = "1" ]]; then
    # lock lives on the sink (NFS) — unreachable directly from launchd, so
    # broker the mkdir through the ssh context
    sink_exec 'mkdir -p "$1" && mkdir "$1/.lock" 2>/dev/null' "$DRIVE_SUB" 2>/dev/null \
        || LOCK_BUSY=1 || true
    if [[ "${LOCK_BUSY:-0}" = "1" ]]; then
        LOCK_PID=""
        LOCK_MTIME_AGE=""
        LOCK_PID=$(sink_exec 'cat "$1/.lock/pid" 2>/dev/null' "$DRIVE_SUB" 2>/dev/null || true)
        LOCK_MTIME_AGE=$(sink_exec 'stat -f %m "$1/.lock" 2>/dev/null' "$DRIVE_SUB" 2>/dev/null | tr -d "[:space:]" || true)
        STALE=0
        if [[ -n "$LOCK_PID" ]] && ! kill -0 "$LOCK_PID" 2>/dev/null; then
            STALE=1; say "WARN: clearing stale lock (pid $LOCK_PID is dead)"
        elif [[ -n "$LOCK_MTIME_AGE" ]] && [ $(( $(date +%s) - LOCK_MTIME_AGE )) -gt 7200 ]; then
            STALE=1; say "WARN: clearing stale lock (older than 2h)"
        fi
        if [ "$STALE" = "1" ]; then
            sink_exec 'rm -rf "$1/.lock" && mkdir "$1/.lock"' "$DRIVE_SUB" \
                || die "another backup is running (stale-lock takeover failed: $LOCK_DIR)"
        else
            die "another backup is running (lock: $LOCK_DIR)"
        fi
    fi
    sink_exec 'echo $$ > "$1/.lock/pid"' "$DRIVE_SUB"
else
    mkdir -p "$DRIVE_SUB" 2>/dev/null || die "cannot create $DRIVE_SUB"
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        # stale lock from a crash? clear it when the recorded pid is dead —
        # mtime alone is not enough: a crashed run's lock dir keeps its mtime,
        # and on the 11 GB macstate rsync a real run can outlive any sane
        # timeout, so the 2h fallback stays as a last resort.
        LOCK_PID=""
        [[ -f "$LOCK_DIR/pid" ]] && LOCK_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
        STALE=0
        if [[ -n "$LOCK_PID" ]] && ! kill -0 "$LOCK_PID" 2>/dev/null; then
            STALE=1; say "WARN: clearing stale lock (pid $LOCK_PID is dead)"
        elif (( $(date +%s) - $(stat -f %m "$LOCK_DIR") > 7200 )); then
            STALE=1; say "WARN: clearing stale lock (older than 2h)"
        fi
        if (( STALE )); then
            rm -rf "$LOCK_DIR"
            mkdir "$LOCK_DIR" 2>/dev/null || die "another backup is running"
        else
            die "another backup is running (lock: $LOCK_DIR)"
        fi
    fi
    echo $$ > "$LOCK_DIR/pid"
fi
cleanup() {
    # set -e is DISABLED inside this trap: under `set -e` a command that
    # simply returns nonzero (e.g. the lock-ownership `[[ ]] && rm` test
    # evaluating false, or find hitting an unreadable entry) ABORTS the trap
    # mid-way — the remaining steps (sink lock release, staging cleanup) are
    # silently skipped (observed live 2027-01-01, runs 5158/6462).
    set +e
    # remove lock only if it's ours (stale-lock takeover may have cleared our marker)
    if [[ "$TCC_SSH_BROKER" = "1" ]]; then
        # broker: compare pid on the sink side to avoid a TOCTOU race
        sink_exec '[[ -d "$1/.lock" && -f "$1/.lock/pid" && "$(cat "$1/.lock/pid")" = "$2" ]] && rm -rf "$1/.lock"' "$DRIVE_SUB" "$$" 2>/dev/null || true
    elif [[ -d "$LOCK_DIR" && -f "$LOCK_DIR/pid" && "$(cat "$LOCK_DIR/pid" 2>/dev/null)" == "$$" ]]; then
        rm -rf "$LOCK_DIR"
    fi
    # Only remove THIS run's staging tree — never the shared .run-stage root,
    # which a second (takeover) run may already be using; the old
    # `rm -rf $STAGE_RUN` wiped a live concurrent run's tree and killed it
    # silently mid-rsync (observed live 2027-01-01).
    if [[ -n "${RUN_DIR:-}" && -d "$RUN_DIR" ]]; then
        rm -rf "$RUN_DIR" 2>/dev/null || true
    fi
    # Safety net: reap stale staging trees from earlier runs of THIS user.
    # Traps can miss (a SIGKILLed run leaves its tree; live 2027-01-01:
    # run-5158 survived a successful successor run holding 2.9G of a nearly
    # full disk). Only PID-suffixed run-* dirs older than 6h are touched —
    # a legitimately running sibling is younger than that, and the lock
    # guarantees at most one active run at a time. NOT under set -e: a
    # nonzero find/rm here would abort cleanup mid-way and skip the sink
    # lock release (observed live 2027-01-01: the `[[ ]] && rm` lock
    # test returned 1 on the happy path and killed the trap).
    if [[ -d "${STAGE_RUN:-}" ]]; then
        find "$STAGE_RUN" -maxdepth 1 -name 'run-*' -type d -mmin +360 \
            -exec rm -rf {} + 2>/dev/null || true
    fi
}
trap cleanup EXIT

TS="$(date '+%Y%m%d-%H%M%S')"
# Everything is staged LOCALLY first, then moved to the sink in one go at the
# end. The sink is all_squash NFS (fermi): any file CREATED directly on it is
# owned by the squashed nobody and is then NOT writable by labadmin — verified
# live 2026-12-31 ("gzip: can't open .../dumps/authentik.sql.gz: Operation not
# permitted" when a later run tried to rewrite a dump in-place). Writing to a
# local dir and rsync-ing the finished tree avoids every in-place write on NFS.
# The whole run tree stages on the durable Mac volume under ~/gateway-stack —
# colima's virtiofs only shares the Mac HOME into the VM, so a /tmp or
# /var/folders staging path is invisible to the volume-tar container (bug
# class: docker -v of a mktemp path resolves to a nonexistent path).
STAGE_RUN="$STACK_DIR/backups/.run-stage"
RUN_DIR="$STAGE_RUN/run-$$"
# Refuse to run if another backup owns the lock — the stale-lock takeover
# above guarantees the lock is MINE once we get past it. The staging tree is
# PID-suffixed so two runs can NEVER share or clobber each other's staging
# dir (live 2027-01-01: a killed run's trap deleted a kickstarted run's tree
# mid-rsync and it died silently). Never rm -rf a shared path.
mkdir -p "$STAGE_RUN"
mkdir -p "$RUN_DIR/dumps"
chmod 700 "$RUN_DIR" 2>/dev/null || true

echo "=== backup-gateway: run $TS starting (dest=$BACKUP_DEST, keep=$KEEP_RUNS, broker=$TCC_SSH_BROKER) ==="
STARTED=$(date +%s)

# ------------------------------------------------- 1. docker volumes --------
say "step 1/5: docker volumes -> volumes.tar.gz"
VOLUMES=$(docker volume ls --format '{{.Name}}' | grep -E '^(gateway-stack|gateway_stack)_' || true)
# 2026-12-21 re-architecture: portainer/npm-db/prometheus/upsnap state moved
# from in-VM named volumes to durable host binds under ~/gateway-data (step 4
# rsyncs those). An empty volume set is now EXPECTED post-migration, not an
# error — but it was previously the canary for "backups silently empty", so
# downgrade to a loud warning and require at least ONE state source.
if [[ -z "$VOLUMES" ]]; then
    say "WARN: no gateway-stack docker volumes remain — expected since the 2026-12-21"
    say "WARN: durable-volume migration; state lives in ~/gateway-data (macstate rsync)"
else
    VOL_COUNT=$(echo "$VOLUMES" | wc -l | tr -d ' ')
fi
if [[ -z "$VOLUMES" ]]; then
    say "  skipping volumes.tar.gz (no named volumes to back up)"
else
say "  volumes ($VOL_COUNT): $(echo $VOLUMES | tr '\n' ' ')"

# image for the tar container: prefer a local alpine, fall back to the
# alpine-based upsnap-sqlite helper, else pull a small alpine
TAR_IMG=""
for cand in alpine:3.21 alpine:3.20 alpine upsnap-sqlite:latest; do
    if docker image inspect "$cand" >/dev/null 2>&1; then TAR_IMG="$cand"; break; fi
done
[[ -n "$TAR_IMG" ]] || { say "  pulling alpine:3.21 for tar container..."; docker pull alpine:3.21; TAR_IMG="alpine:3.21"; }
say "  tar image: $TAR_IMG"

# colima's virtiofs only shares the Mac HOME into the VM; the tar output must
# stage there so the path is visible from inside the container AND local
# (plain mv, no NFS involved). $STAGE_RUN is already under $HOME.
STAGE_DIR="$STAGE_RUN/vol"
mkdir -p "$STAGE_DIR" || die "cannot create local staging dir $STAGE_DIR"
MOUNTS=()
for v in $VOLUMES; do MOUNTS+=(-v "$v:/v/$v:ro"); done
# the Mac home is virtiofs-mounted at the SAME path inside the Colima VM, so
# staging on the Mac is visible from the tar container (and local staging is
# only ~250MB, deleted before exit).
# user = the invoking uid so the output is NOT root-owned.
docker run --rm --init --user "$(id -u):$(id -g)" "${MOUNTS[@]}" -v "$STAGE_DIR:/host" \
    "$TAR_IMG" sh -c "tar czf /host/volumes.tar.gz -C /v ." \
    || { rm -f "$STAGE_DIR/volumes.tar.gz"; die "volume tar failed"; }

gzip -t "$STAGE_DIR/volumes.tar.gz" || die "volumes.tar.gz failed gzip integrity check"
# local -> local within $HOME: plain mv, no NFS involved
mv "$STAGE_DIR/volumes.tar.gz" "$RUN_DIR/volumes.tar.gz"
chmod 600 "$RUN_DIR/volumes.tar.gz" 2>/dev/null || true
VOL_SIZE=$(du -h "$RUN_DIR/volumes.tar.gz" | cut -f1)
say "  volumes.tar.gz OK ($VOL_SIZE)"
fi

# --------------------------------------------------- 2. live DB dumps -------
say "step 2/5: live database dumps"
if docker ps --format '{{.Names}}' | grep -qx 'authentik_postgres'; then
    docker exec -i authentik_postgres pg_dump -U authentik -d authentik 2>>"$LOG_FILE" \
        | gzip > "$RUN_DIR/dumps/authentik.sql.gz"
    gzip -t "$RUN_DIR/dumps/authentik.sql.gz"
    say "  authentik.sql.gz OK ($(du -h "$RUN_DIR/dumps/authentik.sql.gz" | cut -f1))"
else
    say "  WARN: authentik_postgres not running — skipped authentik dump"
fi

if docker ps --format '{{.Names}}' | grep -qx 'gateway_npm_db'; then
    NPM_ROOT_PW=$(awk -F= '/^NPM_DB_ROOT_PASSWORD=/ {print $2}' "$STACK_DIR/.env")
    [[ -n "${NPM_ROOT_PW:-}" ]] || die "NPM_DB_ROOT_PASSWORD missing from $STACK_DIR/.env"
    NPM_ROOT_PW="${NPM_ROOT_PW%\"}"; NPM_ROOT_PW="${NPM_ROOT_PW#\"}"
    docker exec -i gateway_npm_db sh -c \
        "mariadb-dump -uroot -p'$NPM_ROOT_PW' --all-databases --single-transaction --routines --triggers --skip-lock-tables" \
        2>>"$LOG_FILE" | gzip > "$RUN_DIR/dumps/npm-mariadb.sql.gz"
    gzip -t "$RUN_DIR/dumps/npm-mariadb.sql.gz"
    say "  npm-mariadb.sql.gz OK ($(du -h "$RUN_DIR/dumps/npm-mariadb.sql.gz" | cut -f1))"
else
    say "  WARN: gateway_npm_db not running — skipped NPM dump"
fi

# ------------------------------------------------------ 3. vault snapshot ---
say "step 3/5: vault operator snapshot"
if docker ps --format '{{.Names}}' | grep -qx 'core_vault'; then
    VAULT_ROOT=$(python3 -c "import json;print(json.load(open('$KEYS_FILE'))['root_token'])")
    # VAULT_ADDR required: vault CLI inside the container defaults to https://127.0.0.1:8200
    # (v2 CLI rejects -addr before the subcommand, so use the env var)
    docker exec -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="$VAULT_ROOT" core_vault \
        vault operator raft snapshot save /tmp/gateway.snapshot \
        2>>"$LOG_FILE" || die "vault snapshot save failed"
    docker cp core_vault:/tmp/gateway.snapshot "$RUN_DIR/dumps/vault.snapshot" >/dev/null
    docker exec core_vault rm -f /tmp/gateway.snapshot
    [[ -s "$RUN_DIR/dumps/vault.snapshot" ]] || die "vault.snapshot is empty"
    say "  vault.snapshot OK ($(du -h "$RUN_DIR/dumps/vault.snapshot" | cut -f1))"
else
    say "  WARN: core_vault not running — skipped vault snapshot"
fi

# ------------------------------------------------------ 4. macstate rsync ---
say "step 4/5: mac-state rsync"
# NOTE: openrsync (macOS) fails with "mkstempsock: Invalid argument" if the
# destination's parent dir does not exist — mkdir every dest first. It has also
# been observed to fail transiently; retry up to 3x per tree.
#
# Flag set: -rltDpggo (NOT -a). -a implies -o/-g (owner/group), and openrsync
# then copies ACLs via AppleDouble "._name" temp files, which fail
# nondeterministically ("mkstempat: ...: No such file or directory" + "unexpected
# end of file") on the fermi NFS dest — verified reproducible on deep
# node_modules trees (gateway-data/homebridge). Owner/group/ACL are not
# restorable across the NFS mount anyway (the share is the only copy path, and
# restore runs as labadmin), so we keep recursion, symlinks, times, dirs,
# perms, and group membership but skip the AppleDouble dance. Retries remain
# as a safety net.
RSYNC_FLAGS=(-rltDpggo --exclude '__pycache__' --exclude '.staging' --exclude '*.sock')
# the staging tree itself lives under gateway-stack/backups/.run-stage —
# excluding it prevents the run from backing itself up recursively (observed
# live 2027-01-01: macstate/gateway-stack/backups/.run-stage/run/... nested
# inside the staging tree and then published to the sink).
RSYNC_FLAGS+=(--exclude '/backups/.run-stage/')
# docker registry blob store: content-addressed, recreatable by re-pushing —
# never back it up (7.8G, blows the free-space budget on a nearly-full disk).
# openrsync (macOS /usr/bin/rsync) matches multi-component patterns like
# 'gateway-data/registry/' only at the transfer root — and the root here IS
# gateway-data/, so the transfer-relative path is 'registry/...', which the
# multi-component pattern never matches (live repro 2027-01-01: 7.8G staged).
# The anchored '/registry/' excludes the root-level dir only; nested dirs
# named registry (homebridge/backups etc.) stay backed up.
RSYNC_FLAGS+=(--exclude '/registry/')
# NPM proxy access/error logs: ~370M of per-request traffic logs, never
# restored, and rotation (.1.gz) only kicks in after they grow large.
RSYNC_FLAGS+=(--exclude 'logs/proxy-host-*')
rsync_a() {
    local attempt=1
    # stderr is redirected into backup.log (not just the launchd err file) so
    # failed attempts leave a diagnosable trail — the 2027-01-01 publish
    # failures were invisible in backup.log without this.
    #
    # set -e HAZARD (killed run 97459 live 2027-01-01): bare arithmetic
    # (( ... )) as the last/only command of a loop body returns the
    # arithmetic RESULT as the exit status — (( attempt++ )) with
    # attempt=1 evaluates to 1 (false) → nonzero exit → set -e terminates
    # the script mid-step. Never use bare (( )) arithmetic statements
    # under set -e; use (( )) || true or assignment form.
    until rsync "${RSYNC_FLAGS[@]}" "$@" 2>>"$LOG_FILE"; do
        if [ "$attempt" -ge 3 ]; then
            say "  rsync FAILED after 3 attempts: $*"
            return 1
        fi
        say "  rsync failed (attempt $attempt) — retrying in 3s: $*"
        sleep 3
        attempt=$(( attempt + 1 ))
    done
}
mkdir -p "$RUN_DIR/macstate/gateway-data" "$RUN_DIR/macstate/gateway-stack" \
         "$RUN_DIR/macstate/mcp" "$RUN_DIR/macstate/repo"
# *.sock excluded: code-server's IPC socket lives under gateway-stack/services/
# and openrsync fails with "mkstempsock: Invalid argument" on live socket files
# (sockets carry no restorable content).
rsync_a "$LABADMIN_HOME/gateway-data/" "$RUN_DIR/macstate/gateway-data/"
rsync_a "$STACK_DIR/" "$RUN_DIR/macstate/gateway-stack/"
[[ -d "$MCP_DIR" ]] && rsync_a "$MCP_DIR/" "$RUN_DIR/macstate/mcp/"
[[ -d "$REPO_DIR" ]] && rsync_a "$REPO_DIR/" "$RUN_DIR/macstate/repo/"
mkdir -p "$RUN_DIR/macstate/colima"
cp "$LABADMIN_HOME/.colima/_store/colima.json" "$RUN_DIR/macstate/colima/colima.json" 2>/dev/null \
    || say "  WARN: colima.json not found (VM spec!)"
cp "$LABADMIN_HOME/.colima/_templates/default.yaml" "$RUN_DIR/macstate/colima/default.yaml" 2>/dev/null || true
say "  macstate OK ($(du -sh "$RUN_DIR/macstate" | cut -f1))"

# ------------------------------------------------------ 5. publish/retain ----
say "step 5/5: checksums, publish to sink, manifest, retention"
( cd "$RUN_DIR" && shasum -a 256 volumes.tar.gz dumps/* 2>/dev/null | grep -v ': *$' > SHA256SUMS )
# post-migration guard: with zero named volumes, volumes.tar.gz is skipped —
# refuse a run that produced NEITHER a volume tar NOR any macstate content
[[ -s "$RUN_DIR/volumes.tar.gz" ]] || [[ -n "$(ls -A "$RUN_DIR/macstate/gateway-data" 2>/dev/null)" ]] \
    || die "run produced neither volumes.tar.gz nor gateway-data state — refusing an empty backup"
( cd "$RUN_DIR" && shasum -a 256 -c SHA256SUMS >/dev/null ) || die "checksum verification failed"

SRC_KB=$(du -sk "$RUN_DIR" | cut -f1)
# Snapshot the staging path list BEFORE publishing: post-publish we compare
# it against what actually landed on the sink.
# mktemp scratch pin: stable session-owned dir (TMPDIR is unset above, so
# no chance of a /var/folders temp dir sneaking back in via defaults).
SCRATCH="$HOME/.local/state/lab-backup"
mkdir -p "$SCRATCH"
SRC_LIST=$(mktemp "$SCRATCH/src-list.XXXXXX")
( cd "$RUN_DIR" && find . | sort ) > "$SRC_LIST"
# publish: broker mode has no direct access to the sink mount, so the run
# tree goes over the broker ssh session with rsync (openrsync, same flags as
# the local staging rsyncs). Direct-mount mode keeps the original cross-
# filesystem mv. Either way the result is verified path-for-path and by
# checksums read back THROUGH the sink.
DEST_RUN="$DRIVE_SUB/$TS"
PUBLISH_LOG="$SCRATCH/publish.$TS.log"
publish_a() { # attempt wrapper: 3 tries, 3s apart
    local attempt=1
    until publish_once >>"$LOG_FILE" 2>&1; do
        if [ "$attempt" -ge 3 ]; then
            say "  publish FAILED after 3 attempts — see $PUBLISH_LOG"
            return 1
        fi
        say "  publish failed (attempt $attempt) — retrying in 3s"
        attempt=$(( attempt + 1 ))
        sleep 3
    done
}
publish_once() {
    if [ -e "$DEST_RUN" ]; then
        # A leftover partial dir from a failed run is all_squash-owned and NOT
        # removable by us on the share; refuse rather than risk clobbering a
        # good run. Operator cleanup: sudo rm -rf on fermi.
        say "  publish: run dir $DEST_RUN already exists on the sink — refusing to overwrite"
        return 1
    fi
    if [ "$TCC_SSH_BROKER" = "1" ]; then
        # destination parent must exist; the run dir itself is created by rsync
        sink_exec 'mkdir -p "$1"' "$DRIVE_SUB" \
            || { echo "broker mkdir failed" >>"$PUBLISH_LOG"; return 1; }
        # Drop -g/-o AND the staging-tree excludes: openrsync copies ACLs via
        # AppleDouble "._name" temp files when -g/-o are present, and that
        # fails nondeterministically on the fermi NFS dest ("mkstempat: ...:
        # No such file or directory" then the connection drops — live repro
        # publish 20270101-060408, 429M in). Ownership/ACL are not restorable
        # across the all_squash share anyway, so -rltp keeps what matters
        # (content, perms, times, symlinks). The '/backups/.run-stage/' and
        # '/registry/' excludes are TRANSFER-ROOT-anchored: the source root
        # here is the finished RUN_DIR, which contains neither path, so they
        # would never match; the local staging rsyncs (which run from inside
        # gateway-data/ and gateway-stack/) keep their anchored excludes.
        rsync -rltp -e "ssh -i $TCC_SSH_KEY" \
            "$RUN_DIR/" "$TCC_SSH_TARGET:$DEST_RUN/" 2>>"$PUBLISH_LOG"
    else
        # mv is the proven path for the direct mount (see header history):
        # one atomic cross-filesystem mv of the finished run tree onto the
        # sink. "failed to preserve ownership" warnings are expected on the
        # all_squash share: tolerate the nonzero mv exit, then verify by
        # path-list comparison + re-checking checksums through the sink paths.
        mv "$RUN_DIR" "$DEST_RUN" 2>>"$LOG_FILE" || true
        [ -d "$DEST_RUN" ] || { echo "mv to sink failed — run dir absent at $DEST_RUN" >>"$PUBLISH_LOG"; return 1; }
    fi
}
publish_a || die "publish to sink failed"
# verify completeness: path-for-path against the staging snapshot, then
# re-verify checksums THROUGH the sink paths (catches truncated/partial
# copies, not just missing paths).
DST_LIST="$SCRATCH/dst-list.$TS"
if [ "$TCC_SSH_BROKER" = "1" ]; then
    # find on the sink side (the daemon cannot enumerate the NFS mount)
    sink_exec 'find "$1" | sed "s|^$1|.|" | sort' "$DEST_RUN" > "$DST_LIST"
else
    # find WITHOUT cd: a subshell cd into a freshly mv-copied NFS dir fails
    # with "Operation not permitted" in this environment (observed live run
    # 20270101-023510). Pass the dir as find's starting path and strip the
    # prefix instead.
    find "$DEST_RUN" | sed "s|^$DEST_RUN|.|" | sort > "$DST_LIST"
fi
if ! cmp -s "$SRC_LIST" "$DST_LIST"; then
    die "publish: staged vs sink path lists differ — refusing to mark run ok"
fi
if [ "$TCC_SSH_BROKER" = "1" ]; then
    sink_exec 'cd "$1" && shasum -a 256 -c SHA256SUMS >/dev/null' "$DEST_RUN" \
        || die "publish: checksum verification through sink paths failed"
    sink_exec 'chmod -R go-rwx "$1" 2>/dev/null || true' "$DEST_RUN"
else
    ( cd "$DEST_RUN" && shasum -a 256 -c SHA256SUMS >/dev/null ) \
        || die "publish: checksum verification through sink paths failed"
    chmod -R go-rwx "$DEST_RUN" 2>/dev/null || true
fi
rm -f "$SRC_LIST" "$DST_LIST"
RUN_DIR="$DEST_RUN"
RUN_BYTES=$SRC_KB
# The remote half: this function is sent over the broker ssh and executed
# there (python3 + the sink mount are only usable in that context). It MUST
# read its arguments from positional params ($1..$5) — the remote shell has
# no caller variables, and a `bash -s` wrapper inside a stdin-fed script
# would eat the rest of the script as stdin (see manifest_remote).
# args: $1=sink-subdir $2=ts $3=run-kb $4=hostname $5=keep-runs
update_manifest() {
python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import json, os, shutil, sys
root, ts, run_kb, host, keep = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
mf = os.path.join(root, "manifest.json")
try:
    m = json.load(open(mf))
except Exception:
    m = {"host": host, "keep": keep, "runs": []}
m["host"] = host
m["keep"] = keep
m["last_ok"] = ts
m.pop("last_error", None)
runs = [r for r in m.get("runs", []) if r.get("ts") != ts]
runs.append({"ts": ts, "kb": run_kb})
runs.sort(key=lambda r: r["ts"])
m["runs"] = runs[-(keep + 2):]
json.dump(m, open(mf, "w"), indent=2)
# retention: keep newest `keep` run dirs
keep_ts = {r["ts"] for r in runs[-keep:]}
for d in sorted(os.listdir(root)):
    p = os.path.join(root, d)
    if d[0].isdigit() and os.path.isdir(p) and d not in keep_ts:
        shutil.rmtree(p)
        print(f"  retention: removed old run {d}")
PY
}
manifest_remote() {
    # Build the remote command as a single string: the function body, the
    # invocation, and explicit </dev/null on the inner bash. The invocation
    # must NOT be a bare `bash -s -- ...` wrapper — that inner bash inherits
    # the script's stdin (the pipe carrying this very script text) and eats
    # the remaining script lines as its own input (verified live: manifest
    # silently never ran, run still exited 0). </dev/null makes any inner
    # consumption a no-op; the args carry everything the function needs.
    local script
    script=$(declare -f update_manifest)
    # Args travel after the literal `--` and land as the remote script's
    # $1..$5; update_manifest reads positionals directly. </dev/null on the
    # invocation is belt-and-braces so nothing can consume script stdin.
    script+=$'\n'"update_manifest \"\$1\" \"\$2\" \"\$3\" \"\$4\" \"\$5\" </dev/null"
    sink_exec "$script" \
        "$DRIVE_SUB" "$TS" "$RUN_BYTES" "$HOSTNAME_LBL" "$KEEP_RUNS" \
        2>>"$LOG_FILE" || say "WARN: sink-side manifest/retention update failed (see log)"
}
if [ "$TCC_SSH_BROKER" = "1" ]; then
    manifest_remote
else
    update_manifest >/dev/null 2>>"$LOG_FILE" || say "WARN: manifest/retention update failed (see log)"
fi

ELAPSED=$(( $(date +%s) - STARTED ))
say "=== backup-gateway: run $TS COMPLETE in ${ELAPSED}s (run dir: $RUN_DIR) ==="
exit 0
