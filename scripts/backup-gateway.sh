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
if [[ ! -w "$BACKUP_DEST" ]]; then
    die "backup drive $BACKUP_DEST is not writable"
fi
command -v docker >/dev/null 2>&1 || die "docker CLI not found"
docker info >/dev/null 2>&1 || die "docker daemon not reachable (is Colima running?)"
[[ -d "$STACK_DIR" ]] || die "stack dir $STACK_DIR missing"
[[ -f "$KEYS_FILE" ]] || die "unseal keys file $KEYS_FILE missing — Vault restore would be impossible; aborting backup"

# lock (one backup at a time)
LOCK_DIR="$DRIVE_SUB/.lock"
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
cleanup() {
    # remove lock only if it's ours (stale-lock takeover may have cleared our marker)
    if [[ -d "$LOCK_DIR" && -f "$LOCK_DIR/pid" && "$(cat "$LOCK_DIR/pid" 2>/dev/null)" == "$$" ]]; then
        rm -rf "$LOCK_DIR"
    fi
    rm -rf "$STAGE_RUN" 2>/dev/null || true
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
RUN_DIR="$STAGE_RUN/run"
mkdir -p "$STAGE_RUN"
rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR/dumps"
chmod 700 "$RUN_DIR" 2>/dev/null || true

say "=== backup-gateway: run $TS starting (dest=$BACKUP_DEST, keep=$KEEP_RUNS) ==="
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
# docker registry blob store: content-addressed, recreatable by re-pushing —
# never back it up (7.8G, blows the free-space budget on a nearly-full disk).
RSYNC_FLAGS+=(--exclude 'gateway-data/registry/')
rsync_a() {
    local attempt=1
    # stderr is redirected into backup.log (not just the launchd err file) so
    # failed attempts leave a diagnosable trail — the 2027-01-01 publish
    # failures were invisible in backup.log without this.
    until rsync "${RSYNC_FLAGS[@]}" "$@" 2>>"$LOG_FILE"; do
        (( attempt >= 3 )) && return 1
        say "  rsync failed (attempt $attempt) — retrying in 3s: $*"
        sleep 3; (( attempt++ ))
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
# publish: rsync the finished tree onto the sink. mv is NOT usable here: it
# exits nonzero even when every byte lands (macOS cross-fs mv falls back to
# per-file cp; over all_squash NFS the ACL/utimes copy fails and cp exits 1),
# and under set -e a failed du/find after the doomed mv killed the run before
# any verification could happen (both observed live 2026-12-31). rsync keeps
# the staging tree in place, retries cleanly, and reports a precise rc.
DEST_RUN="$DRIVE_SUB/$TS"
if [ -e "$DEST_RUN" ]; then
    # A leftover partial dir from a failed run is all_squash-owned and NOT
    # removable by us on the share; refuse rather than risk clobbering a
    # good run. Operator cleanup: sudo rm -rf on fermi.
    die "run dir $DEST_RUN already exists on the sink — refusing to overwrite"
fi
# openrsync (macOS) quirks against this all_squash NFS share, all verified
# live 2026-12-31:
#   * -T (unique temp names) is broken on this build against NFS — dies with
#     "(l)stat: No such file or directory" on any dest not yet existing.
#   * rsync cannot CREATE the top destination dir itself ("open: Operation
#     not permitted" on the first file inside it — NFS client dir-metadata
#     cache); a dir that already exists is fine. So: pre-create with mkdir.
#   * openrsync renames temp files onto finals via a path that can fail
#     mid-tree; the retry then dies differently ("receiver has empty file
#     list"). A fresh destination per attempt sidesteps all of it: rsync
#     attempt N into its own dir, and on success rename the winner into place
#     (same-fs rename on NFS works). Failed attempts are left for the
#     operator to sweep — they are partial and all_squash-owned.
publish_rsync() {
    local attempt=1
    while (( attempt <= 3 )); do
        local cand="$DEST_RUN"
        (( attempt > 1 )) && cand="$DEST_RUN.part$attempt"
        mkdir -p "$cand" || { say "FATAL: mkdir -p $cand on the sink failed"; return 1; }
        if rsync -rltDpggo --no-owner --no-group "$RUN_DIR/" "$cand/" 2>>"$LOG_FILE"; then
            if [ "$cand" != "$DEST_RUN" ]; then
                mv "$cand" "$DEST_RUN" && return 0 || { say "FATAL: mv $cand -> $DEST_RUN failed"; return 1; }
            fi
            return 0
        fi
        say "  publish rsync failed (attempt $attempt) — retrying in 10s"
        sleep 10; (( attempt++ ))
    done
    return 1
}
publish_rsync || die "publish: rsync to sink failed (rc=$?)"
# verify completeness: path-for-path against the staging tree that rsync just
# read (checksums already verified contents pre-publish).
DST_LIST=$(mktemp)
( cd "$DEST_RUN" && find . | sort ) > "$DST_LIST"
SRC_LIST=$(mktemp)
( cd "$RUN_DIR" && find . | sort ) > "$SRC_LIST"
if ! cmp -s "$SRC_LIST" "$DST_LIST"; then
    die "publish: staged vs sink path lists differ — refusing to mark run ok"
fi
rm -f "$SRC_LIST" "$DST_LIST"
chmod -R go-rwx "$DEST_RUN" 2>/dev/null || true
RUN_DIR="$DEST_RUN"
RUN_BYTES=$SRC_KB
python3 - "$DRIVE_SUB" "$TS" "$RUN_BYTES" "$HOSTNAME_LBL" "$KEEP_RUNS" <<'PY'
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

ELAPSED=$(( $(date +%s) - STARTED ))
say "=== backup-gateway: run $TS COMPLETE in ${ELAPSED}s (run dir: $RUN_DIR) ==="
exit 0
