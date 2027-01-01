# Gateway Backup & Restore (shannon)

Targeted daily backup of the shannon gateway stack to the fermi NFS share
(`/Users/labadmin/nas-backups`, mounted from `192.168.0.148:/volume1/lab-backups`
via `/etc/fstab`), plus the full restore runbook for every failure
mode observed or possible on this machine.

**Origin**: on 2026-10-04 the Mac system volume filled up (100%), the I/O
pressure corrupted the Colima VM's virtual disk, and every VM-local file was
destroyed (all NPM TLS material, certbot state, `/etc` customizations,
Portainer/UPSnap/etc. *VM-local* bind paths). Recovery required an Alpine-ISO
rescue VM + a 1.5-day rebuild. This document exists so the next incident is a
30-minute restore, not a project.

---

## 1. Why not Time Machine

The backup target (`nas-backups`, the fermi NFS share) is **dedicated to this
scheme, not Time Machine**, deliberately:

1. **TM snapshots the whole system volume**, including the ~100GB sparse
   Colima VM disk(s). On a disk-constrained Mac that fills the drive with
   data that is *worse than useless* (a snapshot of a corrupted VM disk is
   what happened to us).
2. **TM snapshots of running databases are inconsistent.** authentik's
   Postgres and NPM's MariaDB run *inside the VM*; a file-level snapshot of
   their data dirs can be unrestoreable. This scheme takes **live logical
   dumps** instead.
3. The durable state is small and well-known (~1GB). Targeted backups are
   fast (73s), checksummed, and each artifact has a known restore command.

> If Time Machine is ever configured on this machine (e.g. for the Mac's own
> system volume), **exclude the Colima state**:
> `sudo tmutil addexclusion /Users/labadmin/.colima`

## 2. What is backed up

One run = one timestamped directory under `/Users/labadmin/nas-backups/shannon/`:

| Artifact | What | Source | Why this form |
|---|---|---|---|
| `volumes.tar.gz` (~280MB) | **all 7 named docker volumes** (NPM MariaDB, Portainer, Portainer edge, Prometheus, UPSnap ×2) | `docker run` alpine tar over read-only volume mounts, same format as the 2026-10-04 rescue tar | Volumes are the real durable state; a raw tar restores them exactly |
| `dumps/authentik.sql.gz` | goauthentik **live `pg_dump`** | `docker exec authentik_postgres` | Consistent, restorable, smaller than the data volume |
| `dumps/npm-mariadb.sql.gz` | NPM **live `mariadb-dump --all-databases`** (proxy hosts, certs, users, tokens, setting) | `docker exec gateway_npm_db` | Same as above |
| `dumps/vault.snapshot` | **`vault operator raft snapshot`** (consistent) | `docker exec core_vault` | Raw vault.db copies while running are *not* safe; raft snapshots are |
| `macstate/gateway-data/` | **`~/gateway-data/`** (durable Mac virtiofs) — Vault raft, NPM config/data/letsencrypt, authentik pg/redis, homebridge, and `vault-unseal-keys.json` (root token + unseal shares) | rsync | The 2026-10-05 durable-storage move put ALL critical bind state here on the Mac system volume (survives VM recreate); this is the single most important artifact in the backup |
| `macstate/gateway-stack/` | **`~/gateway-stack`** — `.env` (all service secrets), `docker-compose.yml`, `boot-bringup.sh`, `auto_unseal.py`, code-server config/workspaces (584MB of user data), prometheus config, local backups | rsync | The stack dir is the bringup root |
| `macstate/mcp/` | `~/mcp` — lab-mcp-server source (build context) | rsync | Rebuildable but painful; cheap to keep |
| `macstate/repo/` | `~/robotics-lab-infrastructure` (also on GitHub) | rsync | Local insurance if disk dies before a push |
| `macstate/colima/` | `~/.colima/_store/colima.json` + `_templates/default.yaml` | cp | **The VM spec** (4CPU/20GiB/100GiB) — a bare `colima start` after `colima delete` silently uses the 2CPU/2GiB template |
| `SHA256SUMS` | checksums of all artifacts | shasum | verified at backup time and restorable-time |

Plus `manifest.json` (run history, `last_ok`) at `/Users/labadmin/nas-backups/shannon/`.

**Retention**: last **5** runs (≈5GB). Older runs are deleted automatically.
A run takes ~73s and ~1.1GB; local staging is only the ~280MB volume tar,
deleted before exit.

**NOT backed up** (and why that's OK):
- Docker *images* (13 registry pulls + 2 local builds) — re-pull/rebuild in ~10 min per `docs/gateway-manual.md`; the local build contexts *are* backed up (`mcp/`, `gateway-stack/code-server.Dockerfile`).
- VM-local bind dirs under `/var/gateway-data/*` *inside the VM* (UPSnap's old bind path, NPM's `/data` non-volume bits) — they are decoys; real state is in the named volumes (backed up) and Mac-side dirs (backed up).

## 3. Running backups

```bash
# any of these, from the shannon Mac:
/Users/labadmin/robotics-lab-infrastructure/scripts/backup-gateway.sh
~/robotics-lab-infrastructure/scripts/labctl.sh backup
```

- **Schedule**: daily 03:30 via LaunchDaemon `com.shannon.gateway-backup`
  (one-time install, needs sudo — see below).
- If the drive isn't mounted the script logs `SKIP` and exits 0.
- Log: `~/gateway-stack/logs/backup.log`. Manifest: `manifest.json`.
- Custom dest/retention: `BACKUP_DEST=/other/mount KEEP_RUNS=7 scripts/backup-gateway.sh`.

### One-time LaunchDaemon install (sudo required)

```bash
sudo cp ~/robotics-lab-infrastructure/hosts/shannon/launchagents/com.shannon.gateway-backup.plist /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/com.shannon.gateway-backup.plist
```

Verify: `launchctl print system/com.shannon.gateway-backup | grep -E 'state|last exit'`
Test now: `sudo launchctl kickstart system/com.shannon.gateway-backup`

**Resolved (2027-01-01):** the known `FATAL: backup drive ... is not writable`
issue (2026-12-31) was fixed by moving `BACKUP_DEST` off the local
`/Volumes` drive to the fermi NFS share `/Users/labadmin/nas-backups`
(mounted via `/etc/fstab`; the plist now pins `BACKUP_DEST` as an env var).
The old local drive `/Volumes/shannon-backup` is no longer used for backups —
it is kept only as the home of the rescue kit (`rescue-kit/vol-rescue/`, see
5.5). Root cause context: the backup volume (APFS, `noowners`, on the internal
boot-disk container) is write-blocked for ALL launchd-spawned processes by
macOS, as both root and `labadmin` (probe-verified), while interactive SSH
sessions write it fine. See the 2026-12-31 addendum in
docs/incidents/2026-12-21-portainer-control-plane-wipe.md for the probe
evidence. If a plist change is ever made, `sudo cp` it to `/Library/LaunchDaemons/`
again and `sudo launchctl bootout system/com.shannon.gateway-backup` before
re-`bootstrap` — a running daemon keeps the old definition until then.

## 4. Disk hygiene (the actual root cause)

The corruption was caused by the **Mac** system volume hitting 100% full
(free space was 356MiB). The Colima VM's virtual disk sits on that volume.

- `boot-bringup.sh` now logs a WARN at every boot when free space is <10GB
  (critical <5GB) — check `~/gateway-stack/logs/boot.log` after reboots.
- Usual local hogs: `~/gateway-stack/services/code-server/config`
  (584MB, growing workspaces), `~/.colima/_lima/**` (the VM disks — do NOT
  "clean" these; they *are* the stack's data disk), `~/Library/Caches`.
- The external drive is there so you can be aggressive: a backup run +
  `docker system prune -af` + image re-pull is a safe way to shed VM disk
  growth.
- If free space ever drops below ~5GB: stop non-essential containers, run a
  backup, then prune. **Never let the system volume fill up.**

## 5. Restore runbook

All restores are from the newest run: `LATEST=$(ls -1d /Users/labadmin/nas-backups/shannon/[0-9]* | tail -1)`
Always `cd "$LATEST" && shasum -a 256 -c SHA256SUMS` first.

### 5.1 A file/dir was lost or corrupted on the Mac (e.g. `.env`, code-server workspace)

```bash
cp -p $LATEST/macstate/gateway-stack/.env ~/gateway-stack/.env
# or a whole tree:
rsync -a $LATEST/macstate/gateway-stack/services/code-server/ ~/gateway-stack/services/code-server/
```

### 5.2 A database is corrupt or a rule was lost (NPM / authentik / Vault)

Start the stack normally (missing data dirs just get recreated), then load the dump into the *empty* store:

```bash
# NPM: stop the proxy, clear the db volume, load, restart
docker stop gateway_proxy
docker rm -f gateway_npm_db
docker volume rm gateway-stack_npm_db_data
gunzip -c $LATEST/dumps/npm-mariadb.sql.gz | docker exec -i gateway_npm_db mariadb -uroot -p'$(grep NPM_DB_ROOT_PASSWORD ~/gateway-stack/.env | cut -d= -f2)'
docker start gateway_proxy   # NPM recreates the db container? No — recreate via compose:
# (simpler) restore the volume instead (see 5.3); SQL restore is the fallback

# authentik: wipe the pg data volume, create db, psql the dump
# (only if the pg data volume itself is bad — prefer volume restore 5.3)

# Vault: only if vault.db is bad — restore from snapshot on a FRESH data dir:
#   docker stop core_vault; remove the vault data volume/dir;
#   start core_vault unsealed-init'd? NO — instead: start sealed, then
docker exec -e VAULT_ADDR=http://127.0.0.1:8200 core_vault vault operator raft snapshot restore /tmp/s.snap
# (copy the snapshot into the container first with docker cp; requires the
#  cluster to be in its initialized state — for total Vault loss, prefer the
#  raw data dir from the volume tar in 5.3, which contains vault.db + raft/)
```

In practice: **prefer the volume tar (5.3)**; SQL/snapshot restores are for
surgical single-store fixes.

### 5.3 The Colima VM is dead/corrupted, Mac is fine (the 2026-10-04 scenario)

```bash
# 0. If the VM still has live data you haven't backed up, RESCUE FIRST:
#    (Alpine ISO + qemu boot of the datadisk; the ISO lives on the old local
#    backup drive: /Volumes/shannon-backup/rescue-kit/vol-rescue/alpine.iso)
#    see 5.5 for the rescue procedure.

# 1. Nuke the broken VM
colima delete -f

# 2. Rebuild with the EXACT spec (bare `colima start` uses the 2CPU/2GiB
#    template — this is the #1 gotcha). Spec also backed up in
#    $LATEST/macstate/colima/colima.json
#    NOTE: `colima delete` (without --data) wipes the VM ROOT disk, which holds
#    /var/gateway-data/* (Vault raft store, NPM config/data/letsencrypt,
#    authentik pg data — all bind-mounted from the VM root). The 100GB DOCKER
#    DATA disk (named volumes, images, stopped containers) is PRESERVED.
#    Bridged networking requires the flags below at creation time; a post-hoc
#    edit of ~/.colima/default/colima.yaml does NOT stick (it is regenerated).
colima start --cpu 4 --memory 20 --disk 100 --root-disk 20 --arch x86_64 \
             --network-mode bridged --network-address --network-interface en0

# 3. Restore the volumes (all 7) into the fresh VM's docker
LIMA_HOME=$HOME/.colima/_lima limactl shell colima -- sudo sh -c '
  mkdir -p /var/lib/docker/volumes
  tar xzf /Users/labadmin/gateway-stack/backups/volumes-latest.tar.gz -C /var/lib/docker/volumes
  chown -R 0:0 /var/lib/docker/volumes'
# (copy $LATEST/volumes.tar.gz to ~/gateway-stack/backups/volumes-latest.tar.gz first;
#  the Mac home is virtiofs-mounted at the same path inside the VM)

# 4. Re-pull/rebuild images (see gateway-manual "Docker Infrastructure")

# 5. Bring the stack up
bash ~/gateway-stack/boot-bringup.sh

# 6. If any single store came up bad, do the surgical restore from 5.2.
```

### 5.3a Incident log: 2026-10-05 bridged-mode recreate wiped /var/gateway-data

The 2026-10-05 switch to bridged mode required recreating the Colima VM
instance, which **wiped the VM root disk** — every bind-mounted store under
`/var/gateway-data/*` was lost (Vault raft files, NPM `config`/`data`/
`letsencrypt`, authentik Postgres data (bind, NOT a named volume), NPM's JWT
keypair at `data/keys.json`). The docker data disk survived: named volumes
(NPM MariaDB `npm_db_data`, UPSNap SQLite `upsnap_data`), images, and stopped
containers.

Recovery performed (sources: `$LATEST=/Users/labadmin/nas-backups/shannon/20261005-133343`
plus the 2026-09-16 raw Vault capture in `~/gateway-stack/backups/`):

- **Vault:** restored the Sep-16 raw raft store (`vault.db` + `raft/raft.db`,
  byte-exact MD5-verified) into the fresh bind mount, then layered the Oct-5
  13:34 snapshot on top — **Vault 2.x CLI: `vault operator raft snapshot restore`**
  (the 1.x `vault operator snapshot restore` path no longer exists). Unseal via
  `auto_unseal.py` (3-of-5 shares from `vault-unseal-keys.json`).
- **Authentik:** recreated the Postgres container, loaded `dumps/authentik.sql.gz`
  into the empty DB (`6 users, 2 outposts` verified).
- **NPM:** MariaDB named volume survived (rules/certs/tokens rows intact), but:
  - `/data/keys.json` (the JWT keypair NPM signs API tokens with) was wiped →
    NPM regenerated it → **every previously issued NPM API token is dead** —
    re-issue `NPM_API_TOKEN` in `~/gateway-stack/.env` (admin login →
    `/tokens?expiry=365d` on the backend `:3000`).
  - Admin password hash was in the surviving DB, but the *plaintext* is
    single-use-recoverable; this time it was reset directly via SQL
    (argon2 hash of the new password into `user.password`, new password saved
    to a 0600 file on the Mac).
  - Wiped `/etc/letsencrypt` (ACME state + issued PEMs) → manually re-ran the
    letsencrypt DNS challenge for `npm-1` (Cloudflare provider, certbot inside
    the NPM container), `chown -R 1000:1000 /etc/letsencrypt`, then no-op PUTs
    on all proxy hosts to regenerate the 14 vhost confs.
- **Bridged WoL:** with the VM on the lab VLAN, in-VM UDP:9 magic packets were
  captured on the Mac's en0 — see `docs/upssnap-power-monitoring.md` update note.

> **RESOLVED (same night, 2026-10-05).** The root cause — critical bind state
> living on the **ephemeral 20GB VM root disk** (`/var/gateway-data/*`) — is
> fixed by moving ALL durable gateway data to **`/Users/labadmin/gateway-data/`
> on the Mac system volume** (shared into the VM via virtiofs). The VM is now
> fully disposable: `colima delete`/corruption/recreate no longer loses Vault,
> NPM, authentik, or homebridge state. Unseal keys consolidated to
> `~/gateway-data/vault-unseal-keys.json`; the colima LaunchDaemon + every
> `colima start` now passes the full spec (`--disk 100 --root-disk 20 --arch
> x86_64 --network-address`); `bringup-gateway` re-unseals after any bring-down.
> `/var/gateway-data` (Mac + VM) is deprecated and kept only as rollback.
> See `docs/gateway-manual.md` (Durable storage + Key Configurations).

### 5.4 Total Mac disk failure (new Mac, same account)

New Mac → same macOS user → install Colima (vz) → steps 2–6 of 5.3, then:

```bash
rsync -a $LATEST/macstate/gateway-stack/ ~/gateway-stack/
rsync -a $LATEST/macstate/gateway-data/ ~/gateway-data/   # durable Mac virtiofs data (Vault/NPM/authentik/homebridge + unseal keys)
rsync -a $LATEST/macstate/mcp/ ~/mcp/
rsync -a $LATEST/macstate/repo/ ~/robotics-lab-infrastructure/
cp $LATEST/macstate/colima/colima.json ~/.colima/_store/         # before `colima start` if you want colima to remember the spec
# rebuild the two local images (lab-mcp-server, lab-code-server), then boot-bringup
# re-install the LaunchDaemons from repo hosts/shannon/launchagents + the homebridge plist
```

### 5.5 Rescuing a still-live but corrupted VM disk (data not yet backed up)

The procedure that worked on 2026-10-04 (kit: `/Volumes/shannon-backup/rescue-kit/vol-rescue/` — the old local drive, kept ONLY for this kit; backups do not go there):

```bash
colima stop
# find the data disk: ~/.colima/_lima/colima/disk (root disk: disk-1)
qemu-system-x86_64 -m 4G -smp 2 -boot order=d \
  -cdrom /Volumes/shannon-backup/rescue-kit/vol-rescue/alpine.iso \
  -drive file=$HOME/.colima/_lima/colima/disk,if=virtio,format=raw \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 -nographic -no-reboot
# in the rescue VM:
ip addr add 10.0.2.15/24 dev eth0 && ip route add default via 10.0.2.2
echo "nameserver 10.0.2.3" > /etc/resolv.conf
mkdir /mnt/dd && mount /dev/vda1 /mnt/dd     # ext4, LABEL=lima-colima (NOT LVM)
# copy what you need: docker volumes at /mnt/dd/var/lib/docker/volumes/
tar czf /mnt/dd/volumes-rescue.tar.gz -C /mnt/dd/var/lib/docker/volumes .
# then exit, colima delete, and continue at 5.3 step 2 with this tar
```

## 6. Credential map after a restore

| Secret | After restore it lives in |
|---|---|
| Vault root token + unseal shares | `~/gateway-stack` → no: `~/gateway-data/vault-unseal-keys.json` (durable Mac virtiofs; macstate `macstate/gateway-data/`) → restored to `~/gateway-data/` |
| All service tokens/passwords (NPM, Portainer, authentik, UPSnap, code-server, MCP) | `~/gateway-stack/.env` (macstate) — **note**: Vault tokens are 720h — if a restore is >30 days old, mint a fresh one via root token (see repo memory note) |
| NPM admin password | `~/tmp-ops/npm_newpw.txt` pattern — if lost, reset via bcrypt UPDATE in the restored MariaDB (`/tmp/npm_pw_reset` pattern in repo memory) |
| Cloudflare DNS-01 token (NPM cert renewal) | Inside the NPM DB itself (`certificate.meta`) — covered by both the volume tar and the mariadb dump |
| Colima VM spec | `macstate/colima/colima.json` (or just the flags in 5.3) |

## 7. Maintenance

- Watch: `cat /Users/labadmin/nas-backups/shannon/manifest.json` (`last_ok` should be <24h old).
- Periodically test restore confidence: restore one dump into a scratch
  container, or at minimum `gunzip -c $LATEST/dumps/*.sql.gz | head`.
- The `alpine:3.21` image used for volume tars is pulled on demand if absent.
- If you add a new named volume to the gateway stack, it is picked up
  automatically (the script matches `gateway-stack_*` / `gateway_stack_*`).
- **Cloudflare DNS API token rotation** (cert renewal DNS-01): the live
  credential is the certbot creds file — host path
  `~/gateway-data/nginx/letsencrypt/credentials/credentials-1` on shannon,
  mounted `/etc/letsencrypt/credentials/credentials-1` in the gateway_proxy
  container (the NPM DB's `certificate.meta` copies are regenerated on each
  challenge). To rotate: mint a new zone-scoped DNS:Edit token in Cloudflare
  → overwrite the creds file with `dns_cloudflare_api_token=<new>` (chmod
  600) → renew a test cert (or no-op PUT a proxy host) to confirm → revoke
  the old token. No repo file ever contains the token value.
