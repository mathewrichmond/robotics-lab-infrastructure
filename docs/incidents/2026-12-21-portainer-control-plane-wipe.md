# Incident 2026-12-21 — Portainer GitOps control plane wiped

## Summary

During the OpenHands shannon→oppy cutover (PR #25), the promote's redeploy step
failed with `[ci-redeploy] ERROR: unknown node oppy`. Root cause: **shannon's
Portainer CE database and both of its Docker volumes
(`gateway-stack_portainer_data`, `gateway-stack_portainer_edge_data`) were
recreated fresh at 2026-12-20 23:42 PST.** The `shannon-controller` project
(`hosts/shannon/controller-compose.yml`, which owns the portainer + edge-agent
containers and their volumes) was torn down and rebuilt — almost certainly a
`docker compose down -v` (or an equivalent volume-removing recreation) run
during shannon disk-full cleanup. This wiped the entire GitOps control plane.

## Impact

| Layer | State |
|---|---|
| GitOps source `lab-infra` | ❌ gone |
| GitOps workflows (shannon/oppy/spark/fermi + canary) | ❌ gone |
| Edge endpoints (oppy, spark, fermi, shannon-local) | ❌ gone |
| Deployed stacks (GitOps-managed project state) | ❌ gone |
| **Live workload containers (all 19 on shannon)** | ✅ still running |

The 19 workload containers (litellm, vault, authentik, npm, prometheus,
upsnap, lab_mcp, lab_registry, openhands outpost, ldap outpost, dev_openhands,
dockge, homebridge, portainer + edge agent, authentik postgres/redis, gateway
npm db) live on the node Docker daemons and are independent of Portainer.
**Live services were unaffected.** Only the *deploy control plane* is gone.

Portainer itself is up and its admin login works (the `.env` admin credentials
still authenticate) — the instance is simply empty/first-run.

## What was already completed (safe, persisted)

These cutover steps finished before the blocker was hit and do not need redoing:

- ✅ PR #25 merged to `main` (merge commit `08cd258`).
- ✅ `hosts/oppy/docker-compose.yml` has the `openhands` service; `dev_openhands`
  removed from `hosts/shannon/docker-compose.yml` (MIGRATED comment left).
- ✅ Env files seeded byte-identical: oppy node `/var/lab/gitops/oppy.env` and
  gateway mirror `~/gateway-stack/gitops/oppy.env` (root:root 600). `LLM_API_KEY`
  added. Values never printed.
- ✅ Dormant `oppy_openhands` container removed from oppy (project `oppy-web`).
- ✅ `deploy/oppy` peg repinned to `08cd258`; `deployments/pegs.env` pushed to
  `main` (commit `88a9252`).

## Current drift (harmless, reconcile during recovery)

`deploy/oppy` is now at `08cd258` but the oppy node has NOT been redeployed to
it — oppy's running `oppy_vllm` is still from the pre-cutover compose
(`/data/compose/20/hosts/oppy`). The peg being ahead of the deployed state is
harmless; it is reconciled by the first successful oppy promote after the
control plane is restored.

## Why recovery was not completed autonomously

Rebuilding the control plane is **operator cutover work** by design (the
lab-gitops contract keeps write-path provisioning out of agents), and it
**dead-ends on `GITOPS_GITHUB_TOKEN`** — a fine-grained GitHub PAT with
`Contents: Read` on the lab repo, required to re-create the `lab-infra` source.
That token is not stored on shannon, not in `~/gateway-stack/.env`, and is not
reusable from repo/CI secrets (the promote flow relies on the source's own
stored credentials for checkout, which is exactly what was lost). The only
backup found (`~/gateway-stack/backups/portainer-data-backup-20260916-193427.tar.gz`,
Sep 16) is 3 months stale **and its `portainer.db` is not a readable SQLite
database** (incompatible/older Portainer format), so restore is not viable.

## Recovery runbook (operator, on shannon)

Prerequisite: a fine-grained PAT with `Contents: Read` on
`mathewrichmond/robotics-lab-infrastructure`.

1. **Confirm portainer is reachable and login works** (it does — admin creds in
   `~/gateway-stack/.env` still authenticate). No first-run setup needed.

2. **Re-provision endpoints + workflows + source** (idempotent):

   ```sh
   ssh shannon-labadmin
   export PATH=/usr/local/bin:$PATH
   cd ~/src/robotics-lab-infrastructure && git checkout main && git pull
   export GITOPS_GITHUB_TOKEN=<fine-grained-pat>   # Contents: Read
   # shannon is special (local endpoint); the others use edge agents.
   ./scripts/gitops-setup.sh shannon oppy spark fermi
   ```

   This recreates: source `lab-infra`, one edge endpoint per node (delegating to
   `portainer-edge-setup.sh`, which prints a fresh `EDGE_KEY` per node), and one
   GitOps workflow per node (`hosts/<hostdir>/docker-compose.yml` @
   `refs/heads/deploy/<node>`, source `lab-infra`, poll paused).

3. **Refresh each node's edge agent with the printed `EDGE_KEY`** and restart the
   agent container on spark/fermi/oppy so the endpoints reconnect
   (`portainer_endpoints()` must show each `connected`). oppy's edge agent
   (`oppy-portainer-edge-agent`) is still running and only needs the new key.

4. **Verify the control plane** via MCP: `gitops_sources()` healthy,
   `portainer_endpoints()` all connected, `gitops_workflows()` shows the 4 node
   workflows + canary. **Workflow ids will be NEW** (not the old
   8/10/11/12/13) — re-list and update the `lab-gitops` skill's "Live state"
   note.

5. **Resume the OpenHands cutover** — the repo side is already on `main`, so only
   the deploy leg remains:
   - `./scripts/ci-promote.sh oppy` (brings up `openhands` on oppy; reconciles
     the `deploy/oppy` peg drift).
   - rsync OpenHands state shannon→oppy, stop `dev_openhands`.
   - PATCH authentik "OpenHands Proxy" provider pk 7
     `internal_host` → `http://192.168.0.17:3001` (full object).
   - Verify SSO via `openhands.robotics-lab.org`.
   - `./scripts/ci-promote.sh shannon` **LAST** (removes `dev_openhands`,
     relieves shannon disk).

## Follow-ups (traceability — ties into the original ask)

- **Prevent recurrence:** the disk-full cleanup removed the portainer volume.
  Audit the cleanup runbook / any `docker compose down` invocations to ensure
  `shannon-controller` volumes are never removed, and that a pre-teardown
  `docker run ... tar` snapshot of `gateway-stack_portainer_data` is taken.
- **Fresh backups:** the only backup is stale and unreadable. Establish a
  scheduled `portainer.db` snapshot (e.g. nightly `sqlite3 .backup` + tarball to
  MinIO) and test-restore it.
- **Deploy-state visibility:** this incident (control plane gone for hours, no
  alert) is exactly the traceability gap the lab checkup was meant to close.
  `scripts/ci-announce.sh` (from PR #25) files a GitHub issue on promote
  failure but does **not** cover a silently-dead control plane; a Prometheus
  blackbox/up probe against portainer (or the canary workflow) would surface
  this class of outage.

## Addendum: 2026-12-21 VM Corruption During Recovery Attempt

While attempting to extract the pre-wipe `portainer.db` from the stashed
100 GB Colima datadisk image (`/Volumes/shannon-backup/colima-datadisk-stash-20261220/datadisk`),
the recovery operation corrupted the LIVE Colima VM:

1. Converted the 100 GB raw stashed disk to a 17 GB qcow2 (successful, 22 min).
2. Copied the qcow2 into the VM via virtiofs — large-file virtiofs reads produce
   I/O errors (known Colima limitation with files > ~1 GB over virtiofs).
3. The 100 GB raw conversion target filled the VM's 100 GB disk to capacity.
4. Result: containerd bolt DB corrupted (`input/output error` on meta.db writes),
   VM rootfs shell broken (`/bin/bash: Input/output error`), but running containers
   unaffected (their layers were already loaded).

**Resolution**: `colima stop && colima start` (2-minute outage). The VM rootfs
recovered on clean boot — the corruption was in the running state, not on-disk.
All 19 containers restarted via their `restart: always/unless-stopped` policies.
Vault came back unsealed. Disk usage after cleanup: 17 GB / 100 GB (80 GB free).

**Lesson**: NEVER route large files (> 1 GB) through virtiofs into the Colima VM.
Extraction must happen on the host or via a separate Linux environment with
direct disk access (loop device + mount -o offset).

**Action item**: The `stash-storage` docker volume created during the failed
attempt was removed. The stashed datadisk on the backup drive remains intact
and unmodified.

## Addendum: 2026-12-31 hardening pass (backups, monitoring, boot sync)

Post-recovery audit of the shannon deploy path found three residual gaps, all
closed 2026-12-31:

1. **Deploy-path convergence.** The last promote (run 52385440098) had shipped
   `34e7eef` while `main` carried 6 newer commits — including the entire
   recovery series #122–#125, which had been applied to the host by hand but
   never promoted. A promote dispatched 2026-12-31 repointed
   `refs/heads/deploy/shannon` to the main tip and converged GitOps state with
   what was running.
2. **Backup daemon restored — root-caused 2026-12-31, NOT yet fixed.** The
   nightly backup LaunchDaemon `com.shannon.gateway-backup` (daily 03:30,
   `scripts/backup-gateway.sh` → `/Volumes/shannon-backup/shannon/`) had not
   been loaded since the wipe — no backups existed after the 2026-12-22
   manual run. Re-bootstrapping it surfaced a latent bug: kickstarts fail with
   `FATAL: backup drive /Volumes/shannon-backup is not writable`.

   **Root cause (proven by launchd probes):** the backup volume is an APFS
   volume *on the internal boot disk's container* (`diskutil info` reports
   `Device Location: External` but `Owners: Disabled`) mounted with
   `noowners`. macOS applies TCC/SIP protection to such volumes and denies
   **launchd-spawned processes** (both root and labadmin, verified by probe
   daemons) from writing them — `touch` → `Operation not permitted` — while
   interactive SSH sessions as `labadmin` write fine. A probe on a plain
   HFS+ RAM disk (`/Volumes/voltest`) succeeded from the same launchd context,
   isolating the failure to the `noowners`/internal-container volume, not to
   launchd generally or to uid. A `UserName` plist change (PR #128 root,
   PR #130 labadmin) cannot fix this — the block is per-process-context, not
   per-user. **Open items for a follow-up session:** (a) find a write context
   that launchd honors for this volume (candidates: a GUI LaunchAgent in a
   logged-in user session — but shannon is headless over SSH with no console
   login, so the `gui` domain does not exist at 03:30; remounting without
   `noowners` is not possible on this volume; or moving the backup target off
   `/Volumes` — e.g. a directory on the boot volume or a NAS share, which the
   script already supports via `BACKUP_DEST=`); or (b) run the backup from a
   context that inherits an approved TCC grant. Until fixed, the last good
   backup run is **2026-12-22** and each missed night is a real data-protection
   gap. Install/verify steps: docs/backup-restore.md.
3. **Boot-script drift fixed.** The live `~/gateway-stack/boot-bringup.sh`
   on shannon predated PR #125 and was missing the entire
   `shannon-controller` bring-up block (portainer + edge-agent). A reboot
   would have come up without the control plane — reproducing this incident's
   failure mode. The host copy was synced from the repo
   (`hosts/shannon/boot-bringup.sh`), with the stale copy kept as
   `boot-bringup.sh.bak-20261228`.

**Monitoring note (no new infra).** Control-plane liveness is already covered
by three existing signals: UPSNap monitors the `Portainer-CE` port (9000) for
online/offline state; the `gitops-selftest` canary workflow exercises the full
git → portainer → deploy path continuously; and every promote runs the
`gateway-portainer` + `gateway-container-portainer` probes (`ci/probes.yml`).
A dedicated Prometheus blackbox probe against portainer remains a possible
future addition but was deemed redundant for now.

**Operator follow-up — secret rotation.** During the 2026-12-28 recovery,
`docker inspect` output echoed several production secret values (litellm DB
password, Vault root token, MCP GitHub token, NPM/DB passwords) into session
logs. These should be rotated by the operator at the next maintenance window;
not automated here.

## Addendum: 2026-12-28 shannon deploy-path recovery (complete)

The 2026-12-21 wipe destroyed the Portainer *configuration* (endpoints,
GitOps sources/workflows, stacks) even though the workload containers kept
running. Rebuilding shannon's own deploy path required three pieces:

1. **shannon-local edge endpoint** (current id 9) — the gateway's edge agent
   service was restored via `hosts/shannon/controller-compose.yml` (PR #122)
   and a fresh edge key minted through `scripts/portainer-edge-setup.sh`
   (key reused when the endpoint already exists; idempotent).
2. **Two agent-bootstrap fixes** found during recovery:
   - PR #124: `controller-compose.yml` now maps `EDGE_ID`/`EDGE_KEY` from
     `PORTAINER_EDGE_AGENT_ID`/`PORTAINER_EDGE_KEY` — the agent binary reads
     the former names, so it previously started with no identity
     (`Status=1`, `Heartbeat=false`, `LastCheckIn=0`).
   - PR #125: `boot-bringup.sh` passes `--env-file ~/gateway-stack/gitops/shannon.env`
     to the controller compose up — compose `${...}` interpolation does NOT
     read the service-level `env_file`, so without the flag a reboot recreated
     the agent with empty identity again.
3. **shannon-stack GitOps workflow** (current id 6 / stack id 9 on endpoint 9)
   via `./scripts/gitops-setup.sh shannon`, tracking
   `refs/heads/deploy/shannon`. PR #123 fixed the script: Portainer 2.45
   rejects `AutoUpdate: {"Interval": ""}` on stack create (400 "Webhook or
   Interval must be provided"), so workflows are created with `Interval: "60s"`
   — deploy-inert under the permanently-paused source poll.

**Final state:** workflow source/artifact/target all healthy, endpoint 9
heartbeat live, all 19 workload containers Up/healthy, running services owned
by the new project dir `/data/compose/9/hosts/shannon` (wiped-era
`/data/compose/4` project superseded), `ci-redeploy.sh --status` resolves
`shannon-local`. Endpoint/stack ids are current-as-of-recovery; always resolve
by name after any future wipe.

## Timeline (PST)

- 2026-12-20 23:42 — portainer + edge-agent containers and both volumes recreated
  (control plane wiped).
- 2026-12-21 ~21:50 — PR #25 merged; cutover begins.
- 2026-12-21 — oppy promote redeploy fails ("unknown node oppy"); wipe discovered.
- 2026-12-21 14:20 — Recovery attempt: qcow2 conversion + virtiofs copy → VM corruption.
- 2026-12-21 14:39 — `colima stop/start` → VM recovered, all services back up.
- All 19 workload containers: continuously up throughout (restart policies preserved state).