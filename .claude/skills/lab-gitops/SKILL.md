---
name: lab-gitops
description: Use when a robotics-lab deployment didn't happen, a host's stack looks out of sync, or you need to verify/rollback what was deployed. Covers the peg model v2 (merge to main deploys NOTHING; nodes follow main by default or are sha-pinned for rollback; deploys are deliberate promotes via the Promote workflow, scripts/ci-promote.sh, or the MCP `deploy_promote` tool for developer-tier callers), the Portainer GitOps sources/workflows and their status model (source/artifact/target), debugging failed deploys without SSH, and the promote/rollback contract from docs/ci-dag-deployment.md.
---

# Lab GitOps (Portainer) — Deploy Pipeline Onboarding

**Merging to `main` deploys nothing.** The lab uses **peg model v2**
(main-by-default): `deployments/pegs.env` on `main` records each node's
**mode** — `NODE=main` (follow main, deploying the main tip **at deploy
time**) or `NODE=<sha>` (pinned, for rollback/recovery). Only a **promote**
deploys; `deploy/<node>` branches are promote-written bookkeeping (tip =
last deployed state), not the deployment target:

- **Promote (GitHub):** Action **Promote** (`.github/workflows/promote.yml`,
  workflow_dispatch — pick node; `sha` input OPTIONAL, empty = node mode) →
  validate → build (hash-gated) → force-push deployed sha onto
  `deploy/<node>` → record mode in `deployments/pegs.env` → forced redeploy →
  probe suite; failure files a `ci-deployment`-labeled alert issue. A
  **shannon fleet guard** refuses a shannon promote while another promote run
  is in progress.
- **Promote (script):** `scripts/ci-promote.sh <node> [<sha>]` from any
  checkout (`--dry-run` / `--no-deploy` / `--any-sha`). No sha → node's mode
  decides (main tip or pin).
- **Promote (agent/MCP):** `deploy_promote(node, sha?, confirm=true)` on the
  lab MCP server — dispatches the same Promote workflow via a least-privilege
  GitHub token (Actions-write-only). Requires the `mcp-developer` tier; this
  is the sanctioned agent deploy path (2026-12-19 developer-role pilot).
  Rollback stays operator-only — not exposed over MCP.
  **Second gate:** the workflow's `deploy-group-preflight` job refuses the
  dispatch unless the dispatching account is in
  `deployments/deploy-group.txt` on `main` (fail-closed; the MCP deploy
  token's account must be listed). `deploy_group_status()` MCP tool reports
  both gates. Policy: docs/deploy-group.md.
- **Modes:** `scripts/ci-node-mode.sh --all | <node> | <node> --pin <sha> |
  <node> --mode main` — query, pin (with deploy), unpin back to main.
- **Rollback:** `scripts/ci-rollback.sh <node>` — pins the node at its
  previous `pegs.env` recorded state ("pin override", `--to <sha>` overrides),
  redeploys, alert issue FIRST. Never rewrites `main` history. The node stays
  pinned until `ci-node-mode.sh <node> --mode main` clears the pin.
- **Release deploy (fleet):** `release-deploy.yml` /
  `scripts/ci-release-deploy.sh <tag> <scope>` / MCP
  `deploy_release(tag, scope, confirm=true)` — rolls a tagged GitHub Release
  (must be an ancestor of `main`) to all nodes (spark → fermi → oppy →
  shannon) or one, per-node fail-stop: a failed node gets its peg and
  `deploy/<node>` branch restored and the sequence stops. Re-run with an
  older tag to roll back a release. Cutting a release tag alone deploys
  nothing. Contract: docs/ci-dag-deployment.md.

Changes to code still go through a PR (`ci-pr-validate.yml` gates every PR;
`lifecycle-validate.yml` additionally checks compose files, `labctl.sh`, and
the ansible playbook when those paths change — neither deploys);
merging lands the code, and a promote ships it to whichever nodes you choose
(shannon LAST fleet-wide). Portainer CE on shannon remains the deploy engine:
a **GitOps source** (`lab-infra`) + one **GitOps workflow per host** (artifact
= `hosts/<hostdir>/docker-compose.yml` @ that node's deploy branch, target =
that host's edge endpoint), but the source's 60 s poll is **PAUSED permanently**
(interval `""`; `scripts/gitops-autoupdate.sh pause`) — deploys are forced
redeploys issued by a promote. Do NOT resume the poll. Manual escape hatch:
`scripts/ci-redeploy.sh <node>` on shannon, then `scripts/ci-postdeploy-tests.sh
--node <node>`. Contract:
[docs/ci-dag-deployment.md](../../../docs/ci-dag-deployment.md);
original design + cutover history: [docs/gitops-central-ops-plan.md](../../../docs/gitops-central-ops-plan.md).

**Live state:** all five workflows LIVE: `spark-stack`, `fermi-stack`,
`oppy-stack`, `shannon-stack` (local endpoint, control plane split out to
`shannon-controller` — see below) + canary `gitops-selftest`. All four node
stacks track `deploy/<node>` branches (promote-written bookkeeping; the
record of truth is the mode in `pegs.env`). **Resolve stacks/endpoints by
NAME, not id** — ids changed after the 2026-12-21 Portainer data wipe and
again after the 2026-12-28 shannon-stack recovery
(current: shannon-stack id=9 / workflow 6, endpoint 9; spark/fermi/oppy
stacks 5/6/7 on endpoints 1/2/3) and change again on any wipe;
re-list via `gitops_workflows()` / `portainer_endpoints()`. Endpoint names:
`spark-edge-node-01`, `fermi-edge-node-01`, `oppy-edge-node-01`,
`shannon-local`. Fermi specifics: the edge
agent runs on host networking (AGENT_PORT 29001) because Asustor's bridge NAT
is broken; all 8 compose image refs are served by the gateway lab registry
`192.168.0.15:5000` (node daemon has `insecure-registries`); Asustor's embedded
bridge DNS is non-functional, so the compose pins IPAM IPs + uses `extra_hosts`
for inter-service names (documented in the `hosts/fermi/docker-compose.yml`
header); the ADM firewall blocks LAN inbound to published ports (host
loopback/bridge access works; GitOps is unaffected — the agent is outbound).

## Tools (all read-only, on the lab MCP endpoint)

| Tool | What it answers |
|---|---|
| `gitops_sources()` | Is the repo connection healthy? `status` should be `healthy`. Poll is PAUSED (`interval: ""`) — `lastSync` only moves when a forced redeploy checks out. A source that's not healthy is usually an expired GitHub token. |
| `gitops_workflows(name?)` | Per-workflow layered status: `source` / `artifact` / `target`. Also each artifact's `files[]` with `ref`, `hash` (short), `refStatus`, `pathStatus` — i.e. which commit of which ref at which path is currently tracked. |
| `gitops_workflow(id)` | Detail view of one workflow (same shape, single object). |
| `portainer_endpoints()` | Is the target host's edge agent connected? `status` must be `connected`. An endpoint that's not connected is the #1 cause of `target: error`. |
| `portainer_containers(endpoint_id)`, `portainer_container_logs(container_id, endpoint_id)` | Did the containers actually come up on the host, and what do they say? (Existing tools — pass the host's endpoint id from `portainer_endpoints`.) |

## Debugging a "my change didn't deploy" — in order

0. **Was there a promote?** Merging to `main` deploys nothing by design. Check `gh run list --workflow promote.yml` for the node's promote run — a failed stage names the host; a filed `ci-deployment` issue means the promote failed and the peg may be at the new sha (roll back with `scripts/ci-rollback.sh <node>`). If no promote was run, the merge is simply not deployed yet — that is correct behavior, not a bug.
1. **Did the commit actually land on `main`?** (A promote defaults to `refs/heads/main`; check the PR state.)
2. **`gitops_sources()`** — status `healthy`? If not: source auth (token) or repo reachability from shannon. (Only matters for forced redeploys' checkout — the poll is paused.)
3. **`gitops_workflows(name="<host>-stack")`** — read the three layers:
   - `artifact: error` → the file path/ref is wrong (`pathStatus`/`refStatus` in `files[]` say which). The workflow points at `hosts/<hostdir>/docker-compose.yml` on the node's `deploy/<node>` branch — a renamed path breaks it.
   - `source: error` → repo-level (see step 2).
   - `target: error` → endpoint side. `portainer_endpoints()`: is the host's edge endpoint `connected`? Then `portainer_containers(endpoint_id=...)` + `portainer_container_logs(...)` for the actual deploy error (image pull failure, bind mount missing, env file missing).
4. If the host edge endpoint is missing entirely (not just disconnected): the endpoint was lost (Portainer data volume issue) — operator re-runs `scripts/gitops-setup.sh <node>` on shannon, then refreshes the agent's `EDGE_KEY` (see cutover contract).

## Deployment facts (why things look the way they do)

- **Project naming:** each workload compose has a top-level `name:` (e.g. `spark-stack`). Local/ansible deploys and Portainer deploys must manage the SAME project because `container_name`s are pinned — a second project would collide on container names.
- **Env model (D3):** no `.env` travels with a GitOps deploy. Every `${VAR}` in a workload compose carries a git-safe default (`${VAR:-...}`); the production value IS the default. True secrets (e.g. spark's `MINIO_ROOT_PASSWORD`) come from a per-service `env_file:` at the canonical host path `/var/lab/gitops/<hostdir>.env` (seeded by `scripts/gitops-env-seed.sh`, Vault-rendered in Phase 4). A missing env file fails compose up fast — that's a deploy error you'll see in the workflow's `target` error text. **Resolution happens on the GATEWAY:** Portainer runs the node's compose inside its own container, so the env file must exist BOTH on the node (`/var/lab/gitops/<hostdir>.env`) AND in the portainer container — the gateway keeps byte-identical copies at `/Users/labadmin/gateway-stack/gitops/<hostdir>.env`, bind-mounted into the `portainer` container as `/var/lab/gitops:ro` (`hosts/shannon/docker-compose.yml`). If you add a host or rotate a secret, update BOTH copies.
- **No relative binds in node composes.** GitOps staging places only the compose file, so `./file` bind sources resolve against nonexistent paths: each 60 s sync then tears down the running project and fails to recreate it (2026-10-06 oppy incident: vLLM down for hours). Node composes use absolute `${LAB_REPO_DIR:-<host clone>}/hosts/<hostdir>/...` sources instead.
- **Every image ref must be pullable from the lab registry (D11).** Each auto-redeploy force-pulls every ref (`compose pull` is hard-coded into the deploy), so no GitOps compose may point at Docker Hub/quay.io — unauthenticated Hub quota (`toomanyrequests`) and the quay.io minio delisting both break deploys. The gateway `registry:2` container (`lab_registry`, `192.168.0.15:5000`, storage `/Users/labadmin/gateway-data/registry`) fronts them; node daemons carry `insecure-registries: ["192.168.0.15:5000"]` (HTTP, trusted LAN). Contract: build workload images on the host FIRST, tag+push to `192.168.0.15:5000/lab/*` (`scripts/fermi-gitops-cutover.sh` step 3, or `scripts/registry-push.py` as a one-shot over the edge API), and re-push after ANY Dockerfile change — before the next GitOps deploy. Verify the catalog with `curl http://127.0.0.1:5000/v2/_catalog` on shannon. An image-pull `target: error` mentioning `toomanyrequests`/registry = a ref escaped the lab registry.
- **Asustor (fermi) host deviations — read the compose header before debugging fermi.** Embedded bridge DNS (127.0.0.11:53) is non-functional: inter-container service names do NOT resolve, so `hosts/fermi/docker-compose.yml` pins fixed `ipv4_address` per service and maps names→IP via `extra_hosts` on the consuming services (this is intentional, not a bug — don't "fix" it away without re-verifying). The ADM firewall blocks LAN inbound to published ports (probe from the host itself, not across the LAN). Daemon restart is `/usr/local/AppCentral/docker-ce/CONTROL/start-stop.sh reload` — there is no systemctl/service on this OS. `nc -z`/`/dev/tcp` probes are unreliable on its busybox; use `wget`/`curl` from the host.
- **Boot-unit consistency.** Each node's boot systemd unit force-recreates its stack from the local clone. Keep that clone's compose in step with git (the clone tracks the node's mode — main tip or pin, resolved from `origin/main:pegs.env` by the `mgmt-stack` role at converge time) so the boot unit converges the SAME project GitOps owns — a stale clone starting a different project name-conflicts the GitOps deploy after every reboot (oppy clone synced 2026-10-06; spark host file already equals git; fermi clone pending).
- **The edge agent is never in a workload stack** (D4). It lives in `agent-compose.yml`, managed by Ansible (`roles/mgmt-stack`). If the agent is down, the endpoint shows disconnected and the workflow's `target` layer degrades. The shannon gateway exception: it lives in `hosts/shannon/controller-compose.yml` (control-plane split) — and the agent binary reads `EDGE_ID`/`EDGE_KEY`, so that service must map them from `PORTAINER_EDGE_AGENT_ID`/`PORTAINER_EDGE_KEY` (PR #124, 2026-12-28). **Compose `${...}` interpolation resolves from compose's own environment, NOT the service's `env_file`** — recreating the agent must use `docker compose --env-file ~/gateway-stack/gitops/shannon.env -f hosts/shannon/controller-compose.yml -p shannon-controller up -d` (PR #125 wired `--env-file` into `boot-bringup.sh` so it survives reboots). An agent started with empty EDGE_ID/EDGE_KEY shows `Status=1` but `Heartbeat=false, LastCheckIn=0` — the endpoint never checks in.
- **Canary:** workflow `gitops-selftest` → alpine container on shannon's local endpoint. It's the always-on end-to-end probe (git → portainer → deploy). If the real workflows are healthy but the canary is not, suspect Portainer itself.
- **Gateway (shannon) IS a GitOps workflow since 2026-12-17** — `shannon-stack` (local endpoint `shannon-local`; ids change post-wipe, resolve by name), 16 services from `hosts/shannon/docker-compose.yml`. The cutover ran via `scripts/shannon-gitops-cutover.sh` + `scripts/gitops-setup.sh shannon`; shannon is macOS + Colima (labadmin, no host root). **Control-plane split:** `portainer` + `portainer_edge_agent` do NOT live in the stack — they run as standalone project `shannon-controller` from `hosts/shannon/controller-compose.yml` (pinned `gateway-stack_portainer_*` volumes, host-side env_file at `~/gateway-stack/gitops`, external network `shannon-stack_lab_network`, started by `boot-bringup.sh` at boot). **Why (2026-12-17 incident):** with portainer inside the deployed stack, its in-process compose engine stopped + removed its own container mid-deploy ("Deployment interrupted by server restart"), taking most of the gateway down — reproduced 3x even after labels/image IDs were converged. Never add portainer back to the workload stack.
- **Shannon deploy semantics:** a FORCED redeploy (`PUT /api/stacks/22/git/redeploy`, or `scripts/ci-redeploy.sh shannon` — what the DAG runs) force-recreates the whole stack: ~30–60 s full gateway bounce and **Vault comes back sealed** — `ci-redeploy.sh` first waits for the `core_vault` container to be (re)created — Portainer recreates containers sequentially and it can stay missing for minutes on the 16-service stack (run 51474139197) — then makes sure it is RUNNING (`docker start`; a forced redeploy can leave it state=created, the 2026-12-23 run-51469443482 failure: auto_unseal polled a dead port), then runs `python3 ~/gateway-stack/auto_unseal.py` and waits for unsealed (budgets: 360 s container-appearance, then 900 s unseal; the leg FAILS LOUD — a sealed gateway must stop the promote, not probe a zombie); run it by hand after any forced redeploy outside CI (boot-bringup unseals at boot).

## Creating / operating workflows (operator, on shannon)

- **The GitOps workflows API is READ-ONLY in Portainer CE 2.45** (`GET /api/gitops/workflows*` only — POST/PUT → 405). A workflow IS a git-backed compose stack, created with `POST /api/stacks/create/standalone/repository?endpointId=<N>` using `composeStackFromGitRepositoryPayload`: `{Name, RepositoryURL, RepositoryReferenceName: "refs/heads/deploy/<node>", ComposeFile, AdditionalFiles: [], AutoUpdate: {"Interval": "60s"}, SourceID}`. **Portainer 2.45 rejects an empty `Interval` on create (400 "Webhook or Interval must be provided")** — send `60s` (matches all pre-existing workflows); it is deploy-inert because the source poll is paused, so a 60 s auto-update check never fires a redeploy on its own. `Name` becomes the workflow name (must equal the compose `name:` field); `SourceID` reuses source `lab-infra`'s stored credentials (no repo auth in the payload). `scripts/gitops-setup.sh <node>` does all of this idempotently and is the canonical path.
- **Un-stick a stuck target:** `PUT /api/stacks/<id>/git/redeploy?endpointId=<N>` (stack id from the workflow's `artifacts[].target`/stacks list), or `scripts/ci-redeploy.sh <node>` which does the same and runs the probe suite. With the poll paused, a failed target stays failed until a promote or forced redeploy runs.

## Cutover / rollback contract (operator actions — agents should NOT run these)

Cutover order matters (a workflow, once created, is live): refresh agent key → seed env file → stop the old project → let GitOps deploy. Rollback of a bad deploy: `scripts/ci-rollback.sh <node>` pins that node at its previous `deployments/pegs.env` recorded state (`--to <sha>` to pick a specific one), redeploys, runs the probe suite, and files an alert issue FIRST — `main` history is never rewritten, and a `git revert` on `main` does NOT undeploy anything. The node stays pinned until `scripts/ci-node-mode.sh <node> --mode main` clears the pin. Full runbook: [docs/ci-dag-deployment.md](../../../docs/ci-dag-deployment.md). Write-path tools for cutover are deliberately absent from the MCP server — humans do cutover; promote/rollback are scripted. **The one exception (2026-12-19):** *promote* is available to developer-tier agents via the MCP `deploy_promote` tool (least-privilege Actions-only GitHub token, `confirm=true` per call) — agents may deploy, but rollback, cutover, and mode changes remain operator-only.
