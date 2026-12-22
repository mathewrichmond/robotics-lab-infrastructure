# Shannon Storage & Deployment Re-Architecture

**Status**: IN PROGRESS — Change 1 ✅ implemented + cut over 2026-12-22 (PR #29, shannon @ `4e82bef`); remainder proposed
**Origin**: 2026-12-21 lab checkup; triggered by three incidents:
1. **2026-10-04**: Colima VM disk filled → corruption → 1.5-day rebuild
2. **2026-12-20**: Disk-full cleanup wiped Portainer CE GitOps control plane
3. **2026-12-21**: Recovery attempt (qcow2 extraction) re-corrupted the VM

## Problem Statement

The shannon gateway runs 19 containers inside a Colima VM (macOS Virtualization.Framework,
4 CPU / 20 GB RAM / 100 GB disk). All docker named volumes live **inside** the VM's
single 100 GB raw disk file. This architecture has caused three catastrophic failures
in 3 months, all rooted in the same design flaw:

> **Critical state is trapped inside an ephemeral VM disk that shares capacity with
> all docker images, build cache, and temp files — and can fill silently.**

### Root Causes

| Cause | Impact |
|---|---|
| **Named volumes inside VM** | Portainer DB, NPM DB, Prometheus TSDB, UPSnap data — all lost on VM corruption or recreation. No host-side durable copy. |
| **Single 100 GB disk for everything** | Images (16 GB), build cache, container layers, AND persistent data compete for the same space. A single large file (like a 100 GB disk stash) fills it. |
| **No write-ahead or snapshot protection** | Database volumes (MariaDB, Postgres) have no logical backup running automatically. The LaunchDaemon backup (`com.shannon.gateway-backup.plist` at `/Library/LaunchDaemons/`) was installed but **never bootstrapped** — backups had not run since 2026-10-05 until the manual run on 2026-12-21 (run `20261221-194051`). |
| **Colima VM = single point of failure** | VM process corruption kills all 19 services simultaneously. No graceful degradation. |
| **GitOps deploy = full stack bounce** | Every redeploy force-recreates all containers → 30–60 s outage + Vault reseal. No zero-downtime path. |

### Current State (what IS durable)

| Location | Contents | Survives VM loss? |
|---|---|---|
| `~/gateway-data/` (7.5 GB) | Vault raft, authentik pg+redis, NPM data, registry blobs, unseal keys | ✅ Yes — host bind mount |
| `~/gateway-stack/` (634 MB) | .env, compose files, boot scripts, code-server | ✅ Yes — host bind mount |
| Docker named volumes (405 MB) | Portainer DB, NPM DB, Prometheus TSDB, UPSnap | ❌ NO — inside VM disk |
| Docker images (16 GB) | 23 images | ❌ Re-pullable but slow |

## Proposed Architecture

### Principle: "VM is cattle, state is sacred"

The Colima VM should be **disposable** — recreatable in < 10 minutes from
external state. All critical data lives on the host filesystem (or beyond).

### Change 1: Move ALL named volumes to host bind mounts

Replace every docker named volume with an explicit host path under `~/gateway-data/`:

```yaml
# BEFORE (inside VM, ephemeral):
volumes:
  - npm_db_data:/var/lib/mysql

# AFTER (host-side, durable):
volumes:
  - /Users/labadmin/gateway-data/npm-db:/var/lib/mysql
```

| Volume | New host path | Size | Notes |
|---|---|---|---|
| `gateway-stack_portainer_data` | `~/gateway-data/portainer/` | ~50 MB | **Critical** — GitOps config, users, endpoints |
| `gateway-stack_npm_db_data` | `~/gateway-data/npm-db/` | ~50 MB | Proxy host config, certs |
| `gateway-stack_prometheus_data` | `~/gateway-data/prometheus/` | ~200 MB | TSDB — lossy but valuable |
| `gateway-stack_upsnap_data` | `~/gateway-data/upsnap/` | ~30 MB | Device/port config |
| `gateway-stack_upsnap_keys` | `~/gateway-data/upsnap-keys/` | < 1 KB | SSH break-glass key |
| `gateway-stack_portainer_edge_data` | `~/gateway-data/portainer-edge/` | ~5 MB | Edge agent state |

**Migration path**: For each volume, `docker run --rm -v <volume>:/src -v ~/gateway-data/<dest>:/dst alpine cp -a /src/. /dst/` while the service is stopped, then update the compose and redeploy.

> **✅ IMPLEMENTED 2026-12-21** (branch `feat/shannon-durable-volumes`): all five
> live volumes (portainer, npm-db, prometheus, upsnap, upsnap-keys) migrated to
> `~/gateway-data/` host binds; `portainer_edge_data` did not survive the
> 2026-12-20 wipe (the controller re-registered the agent) and was not migrated.
> `hosts/shannon/docker-compose.yml` + `controller-compose.yml` carry absolute
> paths; `backup-gateway.sh` skips the volume tar when no `gateway-stack_*`
> volumes remain and the empty-run canary moved to the macstate step.
> Cutover completed 2026-12-22 (shannon promoted to `4e82bef`): probes 12/12,
> upsnap break-glass key reseeded at `~/gateway-data/upsnap-keys/maint`,
> backup run validated, and the six retired `gateway-stack_*` named volumes
> pruned. **Lesson:** cp-while-live corrupted the prometheus TSDB
> ("segments are not sequential") — always take the FINAL delta copy with the
> service stopped, and keep the old volume as rollback source until a backup
> confirms the new paths.

**Benefit**: A `colima delete && colima start` becomes a 10-minute recovery instead of a 1.5-day rebuild. The VM disk can fill without destroying state.

### Change 2: Registry already off-VM; VM-disk shrink is NOT applicable

The registry (16 GB of images) is already on a host bind (`~/gateway-data/registry`).
This is correct. The VM disk only holds the *running* container layers + overlayfs
upper dirs, which are ~2 GB for 19 containers. With volumes moved out, the VM disk
usage drops further, leaving headroom.

**Note (corrected 2026-12-21):** an earlier draft of this section proposed
shrinking the VM disk from 100 GB to 40 GB. That premise is invalid — the
rebuilt VM (post 2026-12-20 wipe) is a **single 100 GB vda** with no separate
datadisk to shrink, and Colima disk resizing requires VM recreation anyway.
The real levers are Change 1 (volumes to host paths) plus diskguard's
`docker system prune` + `fstrim /` (both fixed and verified live 2026-12-21).

### Change 3: Automated logical backups (bootstrap the LaunchDaemon)

The backup daemon plist lives at `/Library/LaunchDaemons/com.shannon.gateway-backup.plist`
(wrong name aside, it runs `scripts/backup-gateway.sh` daily at 03:30) but was
**never bootstrapped into launchd** — the last backup before the manual run of
2026-12-21 was 2026-10-05. Fix (requires operator sudo):

```bash
sudo launchctl bootstrap system /Library/LaunchDaemons/com.shannon.gateway-backup.plist
```

`backup-gateway.sh` already covers everything needed today: volume tar (docker
volumes), `pg_dump` (authentik), `mariadb-dump` (NPM), Vault operator snapshot,
rsync of the mac-state trees, SHA256SUMS + retention (KEEP_RUNS=5). It skips
cleanly (exit 0) when `/Volumes/shannon-backup` is not mounted. Since Change 1
landed (2026-12-22) there are no more `gateway-stack_*` named volumes: the
volume-tar step skips with a warning (the data is durable host binds under
`~/gateway-data/`, already covered by the mac-state rsync), and the script
refuses a run if BOTH the volume tar AND the `gateway-data` content are
missing. Validated live 2026-12-22: full run 20261222-073646 completed in
104 s (volumes.tar.gz 123M → now skip, authentik.sql.gz, npm-mariadb.sql.gz,
vault snapshot, macstate 8.9G rsync, checksums + retention).

**Pre-deploy snapshot gotcha (verified 2026-12-21):** `backup-gateway.sh` starts
with `FATAL: docker CLI not found` when run without `/usr/local/bin` on PATH
(docker lives there, not in the default non-login PATH). The LaunchDaemon plist
sets the correct PATH; any manual/CI invocation must `export PATH=/usr/local/bin:$PATH`
first.

**Add a pre-deploy snapshot hook**: Before any GitOps promote, run a quick
`vault operator snapshot` + `pg_dump` + `mariadb-dump` to a staging dir. If the
deploy fails, the operator has a 30-second rollback point.

### Change 4: Zero-downtime shannon deploys (blue-green or canary)

Current state: `ci-redeploy.sh shannon` does a forced `PUT /api/stacks/22/git/redeploy`
which force-recreates the ENTIRE stack. This causes:
- 30–60 s full gateway outage
- Vault reseal (requires auto_unseal.py)
- All connected edge agents briefly disconnect

**Proposed improvement** (two tiers):

**Tier 1 (immediate, low-risk)**: Split the shannon-stack compose into two
GitOps workflows:
- `shannon-core`: vault, npm_db, npm proxy, prometheus, authentik (the services
  that CANNOT go down without lab-wide impact)
- `shannon-apps`: upsnap, homebridge, dockge, litellm, openhands_outpost, lab_mcp
  (services that can tolerate a brief restart)

A promote to `shannon-apps` bounces only the apps tier. A promote to `shannon-core`
requires maintenance window awareness.

**Tier 2 (future, higher effort)**: Move shannon off Colima entirely. Options:
- **OrbStack** (drop-in Colima replacement, better VZ integration, lighter footprint)
- **Dedicated Linux VM** on a Proxmox/esxi host (if available) — eliminates the
  macOS→Linux translation layer entirely
- **Bare Docker on macOS** (requires Docker Desktop or colima anyway)

The Colima-on-macOS constraint is the root of most pain. A Linux host with native
Docker would eliminate the VM corruption class of failures entirely. But this is
a larger migration; Tier 1 + Change 1 provides 90% of the benefit immediately.

### Change 5: Deploy-state observability (the user's "outage announcement" ask)

Already partially implemented in PR #25 (`ci-announce.sh`). Enhancements:

1. **Promote workflow posts a GitHub issue** with `[deploy-outage]` label when
   starting a shannon-core deploy, and closes it on success. Prometheus Alertmanager
   can forward to the same issue tracker.

2. **UPS Nap port monitoring** already tracks service availability. Add a
   `pre-deploy-pause` webhook that suppresses UPSNap alerts during a known
   deploy window (5-minute TTL), then fires if services don't come back.

3. **Prometheus uptime recording rules**: Add `up{job="..."}` recording rules
   with a 5-minute `for` clause so transient blips don't page, but sustained
   outages (> 5 min) do. This catches "deploy left a service down" scenarios.

4. **GitHub Status page** (future): A simple `status.robotics-lab.org` static
   page generated from Prometheus `up` metrics + recent deploy events. Uses
   GitHub Pages, updated by a cron workflow.

## Implementation Priority

| # | Change | Effort | Risk | Benefit |
|---|---|---|---|---|
| 1 | Move named volumes to host binds | Medium | Low (copy + restart) | Eliminates data loss on VM failure |
| 2 | Load backup LaunchDaemon | Trivial | None | Backups actually run |
| 3 | Pre-deploy snapshot hook | Low | None | 30-second rollback point |
| 4a | Split shannon stack (core/apps) | Medium | Medium | Reduces deploy blast radius |
| 4b | Reduce VM disk to 40 GB | Low | Low | Faster disk-full detection |
| 5 | Deploy observability enhancements | Low | None | Visibility into deploy impact |
| 6 | Move off Colima (future) | High | High | Eliminates VM corruption class |

## Immediate Actions (before any architecture change)

1. **Reprovision Portainer** (the Dec 20 wipe left it fresh — no GitOps sources/workflows).
   Run `scripts/gitops-setup.sh` for each node. This requires the `GITOPS_GITHUB_TOKEN`
   fine-grained PAT (asked for in PR #26).

2. **Move portainer_data volume to host** BEFORE reprovisioning, so the new
   Portainer config survives future VM issues.

3. **Bootstrap the backup LaunchDaemon** (`sudo launchctl bootstrap system
   /Library/LaunchDaemons/com.shannon.gateway-backup.plist` — see Change 3) and
   verify the next scheduled run succeeds. A manual run already succeeded
   2026-12-21 (run `20261221-194051`, 105 s, ~8.3 GB to /Volumes/shannon-backup).

4. **Verify the stashed datadisk** on the backup drive is readable (it contains
   the pre-wipe Portainer DB from Dec 20 23:25 — might have edge endpoint keys
   or user config worth preserving).

## Risks & Mitigations

| Risk | Mitigation |
|---|---|
| Volume migration requires stopping services | Schedule during low-usage window; each service restarts in < 10 s with bind mount |
| Bind mount permissions (macOS → virtiofs → container UID) | Already proven working for vault, NPM, registry — same pattern |
| Split stack complicates promote workflow | Start with apps-only split; core stays monolithic until Tier 2 |
| Smaller VM disk might cause image pull failures | Monitor `docker system df`; 40 GB is 8× current usage |

## Open Questions for the User

1. **Portainer reprovision**: Do you have the fine-grained PAT (`GITOPS_GITHUB_TOKEN`)
   needed to re-register the GitOps source? Or should we use a different auth path?

2. **Stashed datadisk**: The 100 GB raw image on the backup drive contains the
   pre-wipe Portainer state. Worth extracting (requires a Linux host or USB-boot),
   or is a fresh reprovision acceptable?

3. **Colima vs OrbStack vs Linux VM**: Is there appetite to move shannon off
   Colima entirely? OrbStack is a drop-in replacement with better stability;
   a Linux VM eliminates the macOS virtualization layer.

4. **Stack split granularity**: Should the core/apps split be aggressive (e.g.,
   vault + authentik get their own workflow) or conservative (just peel off the
   optional services)?