# Lab Backup & Restore

Targeted nightly backup of **only the critical, non-recreatable user data** on
every lab host, into a single sink: fermi's `/volume1/lab-backups` NFS export.
Plus the restore runbook for every failure mode observed or possible.

**Origin**: on 2026-10-04 the shannon Mac system volume filled up (100%), the
I/O pressure corrupted the Colima VM's virtual disk, and every VM-local file
was destroyed (all NPM TLS material, certbot state, `/etc` customizations,
Portainer/UPSnap/etc. *VM-local* bind paths). Recovery required an Alpine-ISO
rescue VM + a 1.5-day rebuild. This document exists so the next incident is a
30-minute restore, not a project.

**2026-12-31 rearchitecture**: the old scheme backed shannon to a local
`/Volumes/shannon-backup` drive and nothing else was backed up automatically.
The new scheme (a) fixes shannon's broken destination — launchd processes
cannot write the `noowners` APFS volume, so the target moved to the fermi NFS
share at `/Users/labadmin/nas-backups` — and (b) extends the same contract to
fermi, spark, and oppy. Design principle: **back up actual user data only** —
container images, model weights, and datasets are either re-pullable or
already NAS-resident, so they are deliberately excluded to keep runs small
(~900 MB–11 GB per host) and fast.

---

## 1. Topology

```
                 ┌────────────────────────────────────────────┐
                 │  fermi NAS (192.168.0.148)                 │
                 │  /volume1/lab-backups   <- NFS export      │
                 │    shannon/   spark/   oppy/   fermi/      │
                 │    <each: manifest.json + 5 run dirs>      │
                 └───────▲────────▲────────▲────────▲─────────┘
        NFS (fstab)      │        │        │        │ local writes
   ┌─────────────────────┴────────┴────────┴────────┴─────────┐
   │ shannon (.15)       /Users/labadmin/nas-backups  03:30   │
   │ fermi    (.148)     /volume1/lab-backups         02:30   │
   │ spark    (.163/.166) /mnt/lab-backups            03:15   │
   │ oppy     (.17/.52)  /mnt/lab-backups             03:45   │
   └──────────────────────────────────────────────────────────┘
```

- The export is defined in
  [`provisioning/ansible/group_vars/storage.yml`](../provisioning/ansible/group_vars/storage.yml)
  (`fermi_directories: /volume1/lab-backups` mode 0770) and rendered into the
  ADM-managed exports file by the guarded block in
  [`templates/nfs-exports.j2`](../provisioning/ansible/templates/nfs-exports.j2)
  — ADM owns that file, so the block is guarded against being clobbered.
- Export options: `all_squash→labadmin(1000:1000)`. **Consequence:** root on
  a client cannot `chown` staged files — every client rsync to the sink
  drops ownership preservation. This bit us twice; keep it.
- Clients mount per the host convention: shannon via `/etc/fstab` NFS entry;
  spark/oppy via systemd automount (`x-systemd.automount`,
  `idle-timeout=300`) — the automount unit name escapes dashes as `\x2d`,
  e.g. `systemctl start 'mnt-lab\x2dbackups.automount'`.

### shannon reaches the sink through a TCC ssh broker (2027-01-01)

macOS system-domain LaunchDaemons for a NON-console user (labadmin on
shannon) run in an **unauthenticated audit session**. macOS TCC then denies
ALL data access on NFS mounts from that context — `ls`/`find`/`rsync`/reads
EPERM regardless of tool or user (even `sudo root` is denied; `stat`/`df`
succeed and writes *claim* to succeed but the bytes never land). It is
per-audit-session, not per-user or per-binary — any **sshd session** context
passes.

`backup-gateway.sh` therefore runs **broker mode** by default: the daemon
does everything it CAN do locally (docker dumps, local staging rsyncs), and
every sink operation — lock, publish rsync, path-list verify, checksum
verify, manifest/retention — is delegated over a loopback ssh to the same
host:

```
ssh -i ~/.ssh/labadmin-maintenance labadmin@192.168.0.15   # authenticated audit session
```

- `sink_exec '<script>' args...` pipes the script on **stdin** and passes
  args after a literal `--` (`bash -s -- "$@"`). Do NOT pass the script as
  an ssh argument: sshd concatenates all post-command argv into one string,
  so the stdin script's `$1` would become the script text itself (root-
  caused live; the lock `mkdir` silently received an empty path). Corollary:
  a remote script must NEVER spawn another stdin-consuming shell (e.g.
  `bash -s` as a wrapper) — the inner shell inherits the script's stdin pipe
  and eats the remaining script lines as its own input, silently skipping
  the rest of the script while exiting 0 (root-caused live: the sink-side
  manifest/retention update never ran for two consecutive "successful"
  runs). Remote functions read their arguments from positional params and
  the invocation ends with `</dev/null`.
- Provisioning requirement: `~/.ssh/labadmin-maintenance` authorized for
  labadmin in `~/.ssh/authorized_keys` on shannon, and `192.168.0.15` in
  `known_hosts`. The script preflights the broker and exits with a fix
  message if it's down.
- `TCC_SSH_BROKER=0` bypasses the broker — only valid from a context that
  already has TCC access (an interactive ssh shell); that's also the
  original direct-mount `mv` publish path.

## 2. What is backed up per host

One run per host = one timestamped directory under
`<sink>/<host>/<YYYYmmdd-HHMMSS>/` with a `SHA256SUMS` sidecar; a rolling
`<sink>/<host>/manifest.json` lists runs and `last_ok`; retention keeps the
last **5** runs. All scripts support `--check` (preconditions), `--run`, and
`--install` (schedule). Logs: `<sink>/<host>-backup.log`.

### shannon — `scripts/backup-gateway.sh` (LaunchDaemon, daily 03:30)

| Artifact | What |
|---|---|
| `macstate/gateway-data/` | **the most important artifact**: Vault raft + unseal keys, NPM config/data/letsencrypt, authentik pg/redis, homebridge |
| `macstate/gateway-stack/` | `.env` (all service secrets), compose, `boot-bringup.sh`, code-server workspaces, prometheus config |
| `macstate/mcp/`, `macstate/repo/` | lab-mcp-server source, this repo (insurance before push) |
| `macstate/colima/` | `colima.json` VM spec (4CPU/20G/100G) + template |
| `dumps/authentik.sql.gz`, `dumps/npm-mariadb.sql.gz` | live logical dumps (file copies of running DBs are unrestoreable) |
| `dumps/vault.snapshot` | `vault operator raft snapshot` (the only consistent vault copy) |

Dest: `BACKUP_DEST=/Users/labadmin/nas-backups` (fermi NFS via fstab).
Publish/verify/manifest run through the TCC ssh broker (see §1).
`volumes.tar.gz` is skipped since the 2026-12-21 durable-volume migration
(state lives in `gateway-data` host binds now).

Scheduling note: the nightly run is the **system-domain LaunchDaemon**
`com.shannon.gateway-backup` (`/Library/LaunchDaemons/`, UserName labadmin,
daily 03:30, logs `~/gateway-stack/logs/backup-launchd.{out,err}` +
`~/gateway-stack/logs/backup.log`). Manual runs over plain ssh die at the
docker step (sshd PATH lacks the colima docker dir) — kickstart the daemon
instead: `sudo -n launchctl kickstart -k system/com.shannon.gateway-backup`.

### fermi — `scripts/backup-fermi.sh` (root cron, daily 02:30)

| Artifact | What |
|---|---|
| `dumps/grafana.sql.gz` | live `pg_dump` (grafana db: mlflow tracking + pgadmin state) |
| `dumps/litellm.sql.gz` | live `pg_dump` (gateway keys, telemetry, spend) |
| `dumps/postgres-globals.sql.gz` | `pg_dumpall --globals-only` (roles — note the live superuser is `labadmin`, NOT `postgres`) |
| `dumps/npm-mariadb.sql.gz` | live `mariadb-dump --all-databases` (NPM) |
| `minio/` | `mc mirror` of MinIO buckets via the S3 API (raw file copies of a running MinIO data dir are unsafe) |

ADM has **no bash anywhere** — the script is strict POSIX sh and re-execs
itself into the `postgres:16-alpine` image for the `--run` steps (see the
script header for the mount/path details: `/usr/local` is a symlink into
`/volume1/.@plugins`, so the docker CLI is only reachable by mounting that
path into the container). `--install` self-copies to
`/var/backups/backup-fermi.sh` and writes the root cron.

### spark — `scripts/backup-spark.sh` (root cron, daily 03:15)

| Artifact | What |
|---|---|
| `open-webui.tar.gz` | `/var/infra-data/open-webui`: `webui.db` (SQLite: users, chats, keys — quiesced via `sqlite3 .backup`, container fallback), uploads, vector_db |
| `vector-checkpoints.tar.gz` | `/home/labadmin/.local/state/vector-checkpoints` |

`--install` self-copies to `/usr/local/sbin/backup-spark.sh`.

### oppy — `scripts/backup-oppy.sh` (root cron, daily 03:45)

| Artifact | What |
|---|---|
| `openhands.tar.gz` | the whole `/home/labadmin/gateway-stack/services/openhands` dir: `state/` (sessions, settings, `.jwt_secret`, `secrets.json`), `home/`, `mcpconfig/`, `git-credentials/`, `agent-tools/` |

Session logs are actively appended by openhands-runtime containers, so the
script rsyncs to **local** staging first and tars the stable copy (tarring a
changing tree can capture torn files). `--install` self-copies to
`/usr/local/sbin/backup-oppy.sh`.

### Deliberately NOT backed up

| Data | Why it's OK |
|---|---|
| fermi `/volume1/model-mgr/weights` (128G) | HF-cache re-downloadable (`hf download`) |
| All container images | Re-pull from the lab registry / rebuild (~10 min per host) |
| `/mnt/datasets`, `/mnt/nas` (spark), dataset-library | Already NAS-resident (fermi is the copy) |
| kalman (MacBook) | Not in the nightly system; covered by manual tarballs (see §6) |

### fermi share layer — ADM registration (unified single sharing system)

Every fermi directory that anything reaches over the network (NFS export, SMB
share, or local docker bind) must ALSO be registered as an **ADM shared
folder**. The lab deliberately runs ONE sharing system: ADM is the registry of
record and the operator UI; ansible never forks a parallel share registry.

Mechanics (verified on ADM 5.1.5 / AS5404T):

- `/share/<name>` is a loop-mounted ext4 image (names only); real data lives on
  md1/md2 and is bind-mounted into `/share/<name>` by ADM at boot. A plain
  directory under `/volumeN` with no `/share` mount is INVISIBLE to the ADM
  file app, SMB, and the export UI — which is why `lab-backups` and
  `model-registry` needed registration.
- The only supported creation path is the ADM web UI (or its authenticated
  API: `login.cgi` → sid → `POST portal/apis/accessControl/share.cgi?sid=<sid>
  &act=add` with the wizard's param shape — see
  `roles/mgmt-adm-shares` for the full contract). There is NO offline/CLI
  share-creation path: `shareroutines`/`shareprivilege` cannot create shares
  and hand-editing the registry layers is not offline-consistent.
- SMB stanzas (`/usr/builtin/etc/samba/smb.conf`) and NFS exports are
  managed/separate layers — an ADM share with "network recycle"/SMB disabled
  still gets the `/share` mount, which is what NFS + local binds need.
- Audit trail: `[Shared Folder] ...` entries in
  `/usr/builtin/etc/log/log.sqlite` (`share_history` table) record creation —
  `roles/mgmt-adm-shares` reads this for drift reporting.

Registration status (as of the 2027-01 backup work):

| Share | Volume | Purpose | Status |
|---|---|---|---|
| lab-backups | /volume1 | nightly backup sink (NFS export to all hosts) | registered via ADM UI (verified 2027-01-01) |
| model-registry | /volume1 | lab model registry | **PENDING** — register via ADM UI |

(The audit trail in ADM's `log.sqlite` shows an old `model-registry` share was
created and later REMOVED on this NAS — its backing dir survived but the
registration did not, which is exactly the drift the role now detects.)

The `mgmt-adm-shares` role (converge tag `shares`) enforces both directions on
every converge: expected share missing in ADM → fail with the exact UI
click-path (or, with `adm_shares_credentials` provided — Vault
`secret/lab/adm` — register it via the `share.cgi act=add` API); ADM share
whose backing directory is missing → warn (re-point or delete).

**While the PENDING row above stays unregistered, every `shares`-tagged
converge FAILS by design.** Toggle off with `-e mgmt_adm_shares_enabled=false`
if you must converge before registering. Once the share is registered the
role re-audits and passes green.

## 3. Running and verifying

```bash
# per-host manual runs
ssh shannon-labadmin 'sudo -n launchctl kickstart -k system/com.shannon.gateway-backup'
tail -f ~/gateway-stack/logs/backup-launchd.out                     # interactive-only fallback:
ssh shannon-labadmin 'TCC_SSH_BROKER=0 ~/robotics-lab-infrastructure/scripts/backup-gateway.sh --run'
ssh fermi-labadmin 'sudo sh /var/backups/backup-fermi.sh --run'
ssh spark-labadmin 'sudo sh /usr/local/sbin/backup-spark.sh --run'
ssh oppy-labadmin  'sudo sh /usr/local/sbin/backup-oppy.sh --run'

# health check (from fermi, which owns the sink)
ssh fermi-labadmin 'for h in shannon spark oppy fermi; do
  echo "== $h"; grep last_ok /volume1/lab-backups/$h/manifest.json
done'
```

- Each script is idempotent and lock-guarded (`<sink>/<host>/.lock`, stale
  after 2 h). Schedules are staggered (02:30 fermi → 03:15 spark → 03:30
  shannon → 03:45 oppy) so the sink is never hammered by four hosts at once.
- Logs: `<sink>/<host>-backup.log`. A failed run exits non-zero and the log
  catches the `FATAL:` line.
- **Restore confidence test** (do this periodically):

```bash
# verify checksums of the newest run
ssh spark-labadmin 'cd $(ls -1d /mnt/lab-backups/spark/[0-9]* | sort | tail -1) && sha256sum -c SHA256SUMS'
# spot-check a dump (note: fermi BusyBox sha256sum has no --quiet; use -c -s)
ssh fermi-labadmin 'cd /volume1/lab-backups/fermi && d=$(ls -1 [0-9]* | sort | tail -1) &&
  gzip -dc $d/dumps/litellm.sql.gz | head -5'
```

## 4. Restore runbooks (per host)

All restores start from the newest run: `LATEST=$(ls -1d <sink>/<host>/[0-9]* | sort | tail -1)`
and always verify `sha256sum -c SHA256SUMS` (or `shasum -a 256 -c` on macOS)
first.

### 4.1 shannon: Mac rebuilt, VM dead/corrupted

The full Colima-rebuild + restore procedure remains authoritative for VM
mechanics: recreate the VM with the EXACT spec from
`$LATEST/macstate/colima/colima.json` (`--cpu 4 --memory 20 --disk 100
--root-disk 20 --network-mode bridged --network-address` — a bare
`colima start` silently uses the 2CPU/2GiB template), then:

```bash
rsync -a $LATEST/macstate/gateway-stack/ ~/gateway-stack/
rsync -a $LATEST/macstate/gateway-data/  ~/gateway-data/    # vault/NPM/authentik/homebridge + unseal keys
rsync -a $LATEST/macstate/mcp/           ~/mcp/
cp    $LATEST/macstate/colima/colima.json ~/.colima/_store/
bash ~/gateway-stack/boot-bringup.sh                        # unseals vault, brings up stack
# then re-install the LaunchDaemons from hosts/shannon/launchagents + homebridge plist
```

Surgical single-store restores: Vault ← `dumps/vault.snapshot` (copy into the
container with `docker cp`, then `vault operator raft snapshot restore` —
the Vault 2.x path); NPM/authentik ← the SQL dumps loaded into freshly
recreated containers. NPM's JWT keypair (`data/keys.json`) lives in
`macstate/gateway-data/` — after any restore, previously issued NPM API
tokens survive only if that tree was restored.

### 4.2 fermi: a database is corrupt

```bash
# restore = load the dump INSIDE the running container:
gzip -dc /volume1/lab-backups/fermi/<TS>/dumps/grafana.sql.gz \
  | sudo docker exec -i nas_postgres psql -U labadmin -d grafana
# (same pattern for litellm — substitute the db name)
```

Roles/ownership come from `dumps/postgres-globals.sql.gz`
(`psql -U labadmin -f -`). NPM: same pattern with
`mariadb -uroot -p...` (password from `/var/lab/gitops/fermi.env`). MinIO:
`mc mirror` the `minio/` dir back into a fresh server (buckets must be
pre-created).

### 4.3 spark: open-webui data loss

```bash
ssh spark-labadmin 'docker stop spark_webui &&
  sudo tar -xzf /mnt/lab-backups/spark/<TS>/open-webui.tar.gz \
    -C /var/infra-data/open-webui &&
  sudo chown -R 1000:1000 /var/infra-data/open-webui &&
  docker start spark_webui'
```

### 4.4 oppy: openhands state loss

```bash
ssh oppy-labadmin 'docker stop oppy_openhands &&
  sudo tar -xzf /mnt/lab-backups/oppy/<TS>/openhands.tar.gz \
    -C /home/labadmin/gateway-stack/services/openhands &&
  docker start oppy_openhands'
```

`secrets.json` / `.jwt_secret` are inside the archive — sessions re-encrypt
with the same keys after restore.

### 4.5 fermi total loss (NAS dead)

fermi is the sink for everything, so a total fermi loss also loses the
others' backups. Recovery order: (1) rebuild/replace the NAS, (2) restore
shannon from an offsite copy **if one exists** (see §5 — currently a
documented gap), (3) re-run every host's backup script immediately so fresh
state lands on the new sink, (4) hosts keep running from their live data —
only the *backups* are lost, not the primaries, except for fermi's own data
which must come from whatever the last external copy was (kalman tarballs,
or the offsite copy once it exists).

## 5. Offsite copy — GAP (blocked on destination choice)

fermi is RAID1 + btrfs snapshots, but it is still a single site. The plan
(unchanged from the 2026-12-31 design): an **encrypted** copy of the critical
set (<11 GB — the four hosts' run dirs) pushed to a cheap offsite target
(Backblaze B2 / S3-compatible / second NAS). Nothing is deployed yet: the
destination is an open user decision, and no cloud tooling (restic/rclone)
exists on any host yet. When chosen: install restic on fermi, init an
encrypted repo against the target, add a root cron that backs up
`/volume1/lab-backups` into it, store creds in Vault
(`secret/lab/backup-offsite`), and close this section.

## 6. kalman (user MacBook)

Not part of the nightly system by design (it is a laptop, not a server).
The 2026-12-31 pre-thermal-paste archive (`kalman-pre-thermal-20261231.tar.gz`,
12G: src, data, dotfiles, .ssh, keychain) is verified on shannon, fermi, and
the private `robo-world` GitHub repo. **Going forward: set up Time Machine**
(kalman has no server-side counterpart in this scheme).

## 7. Why not Time Machine (shannon) — retained rationale

1. **TM snapshots the whole system volume**, including the ~100GB sparse
   Colima VM disk(s) — a snapshot of a corrupted VM disk is worse than
   useless (that is exactly what happened on 2026-10-04).
2. **TM snapshots of running databases are inconsistent.** This scheme takes
   live logical dumps + a raft snapshot instead.
3. The durable state is small and well-known; targeted backups are fast,
   checksummed, and every artifact has a known restore command (§4).

> If Time Machine is ever configured on shannon, **exclude the Colima state**:
> `sudo tmutil addexclusion /Users/labadmin/.colima`

## 8. Disk hygiene (the actual root cause of 2026-10-04)

The corruption was caused by the **Mac** system volume hitting 100% full.
The Colima VM's virtual disk sits on that volume.

- `boot-bringup.sh` logs a WARN at every boot when free space is <10GB
  (critical <5GB) — check `~/gateway-stack/logs/boot.log` after reboots.
- Usual local hogs: code-server workspaces, `~/.colima/_lima/**` (the VM
  disks — do NOT "clean" these; they *are* the stack's data disk),
  `~/Library/Caches`.
- **Never let the shannon system volume fill up.**

## 9. Known-issues history (do not re-litigate)

- **`noowners` APFS volumes block launchd writes (2026-12-31, root-caused).**
  macOS TCC/SIP denies launchd-spawned processes writes to `noowners` volumes
  on the internal boot-disk container, while interactive sessions write fine.
  A `UserName` plist change cannot fix it. This is why shannon's backup dest
  moved off `/Volumes/shannon-backup` to the fermi NFS share. The old drive
  is still fine for *interactive* copies (rescue kit, kalman tarballs).
- **NFS all_squash breaks rsync `-a` from root.** Every client-side rsync to
  the sink must drop ownership preservation (`--no-owner --no-group` on
  spark/oppy/fermi; `-rltp` without `-g`/`-o` on shannon — see the
  AppleDouble entry below). Symptom: hundreds of
  `chown: Operation not permitted` + rsync exit 23.
- **fermi has no bash.** All fermi scripts are POSIX sh; validate with both
  `sh -n` and `bash -n` before shipping.
- **Files created directly on the all_squash sink are unwritable afterwards
  (2026-12-31).** anything CREATED in place on the NFS sink (as opposed to
  mv'd there) ends up owned by squashed nobody and later rewrites fail with
  `Operation not permitted` (symptom: `gzip: can't open .../foo.sql.gz`).
  All NFS-client scripts therefore stage the ENTIRE run tree under a local
  dir and publish it to the sink in one pass (shannon: broker rsync of the
  finished tree, or `rsync -a --no-owner --no-group` in direct-mount mode;
  spark/oppy: single cross-filesystem `mv` of the staged tree — verified
  live, rc tolerated + run-dir check). fermi is the exception — it runs on
  the NAS host and writes its own disk locally.
- **colima virtiofs only shares the Mac home into the VM (2026-12-31).** A
  `-v` mount of a path outside `$HOME` (e.g. a `/tmp` or `/var/folders`
  mktemp dir) resolves to a nonexistent path inside the tar container and
  the mount fails with `Permission denied`. ALL of shannon's staging (run
  tree + volume-tar output) lives under `~/gateway-stack/backups/.run-stage`
  for this reason — never `mktemp -d /tmp`.
- **`mv` onto the sink exits nonzero even when the bytes land (2026-12-31).**
  all_squash refuses owner/group/mode/times/ACL restoration after the copy, so
  `mv` prints `set owner/group ... Operation not permitted` and exits 1; on
  macOS mv even falls back to per-file `cp` across filesystems and exits 1
  after landing everything — and worse, the doomed `mv` deletes/leaves the
  staging tree in a state where the follow-up `du`/`find` verification can
  die under `set -e` before any completeness check runs. shannon publishes
  with rsync (keeps the staging tree, precise rc, clean retry) + a
  staged-vs-sink path-list comparison; the same rc-tolerance applies to
  `chmod` follow-ups. A publish FATAL with the run dir fully present on the
  sink is this known behavior, not data loss — re-verify with `du -sh` +
  `find | sort` diff before trusting or re-running. (Direct-mount mode only —
  broker mode uses the rsync publish and never `mv`s onto the sink.)
- **openrsync on shannon has several NFS bugs; publish uses a
  fresh-dest-per-attempt pattern (2026-12-31, all verified live).** Against
  the all_squash fermi sink: (1) `-T` (unique temp names) is broken on this
  build — it dies with `(l)stat: No such file or directory` on any dest that
  does not exist yet; (2) rsync cannot reliably CREATE the top destination
  dir itself — the first file inside a just-created dir fails with
  `open: Operation not permitted` (NFS client dir-metadata cache), while
  rsync into an EXISTING dir works; (3) retries into a partially-populated
  all_squash dest die with a different error (`receiver has empty file
  list`), so incremental retry-into-same-dir never converges.
  `publish_once()` therefore refuses to touch an existing dest run dir,
  mkdir's a fresh destination per attempt, and leaves partial dirs behind on
  failure — cleanup is `rm -rf` **over the broker ssh** (the dir is
  broker/all_squash-labadmin-owned, so labadmin can remove it there, but the
  launchd context cannot).

- **openrsync `-g`/`-o` pushes ACLs via AppleDouble files that fail on the
  NFS dest (2027-01-01, live repro).** With group/owner preservation, the
  transfer of deep trees (node_modules under homebridge) dies nondeterministically
  at a few hundred MB with `mkstempat: .../._<name>.<rand>: No such file or
  directory` + `utimensat: ...` + connection drop. The broker publish uses
  `-rltp` — ownership/ACL are not restorable across the all_squash share
  anyway. If a future LOCAL staging rsync ever dies the same way, drop
  `-g`/`-o` there too. Related: openrsync `--exclude` patterns anchored with
  a leading `/` match only at the transfer root — the anchored
  `.run-stage/`/`registry/` excludes are meaningful only for the staging
  rsyncs whose roots are inside those trees, and were dropped from publish.
- **shannon excludes the gateway registry blob store from staging
  (2026-12-31).** The internal data volume has only ~19 GiB free and
  `gateway-data/registry` is 7.8 GiB of content-addressed, fully recreatable
  blobs — it is excluded from the macstate rsync
  (`--exclude 'gateway-data/registry/'`). Do not re-include it without first
  checking `df -h /System/Volumes/Data`: staging + publish must fit.
- **`tar` rc=1 on a live snapshot is expected (2026-12-31).** Runtime
  containers append session logs while we tar the rsync snapshot; rc=1
  ("file changed as we read it") is a warning — a missing/empty archive is
  the real failure. Note the `set -e` trap: capture rc with
  `cmd && rc=0 || rc=$?` — a bare `cmd; rc=$?` never executes the second
  line, and `if ! cmd` swallows the status.
- **fermi container clocks are UTC, host is MST (cosmetic).** fermi run-dir
  timestamps come from the container the script's dump helper runs in; they
  can look ~7h ahead of wall-clock. Do not "fix" by pinning TZ until a real
  restore ordering problem appears.
- **fermi fail-fast only catches a dead daemon (2026-12-31).** The `dk info`
  probe aborts when the docker daemon is down, but a run with the daemon up
  and individual containers down still completes with degraded/empty dumps
  (each dump step prints a WARN and skips). If empty dumps matter, add a
  per-container precondition probe; accepted risk for now.
