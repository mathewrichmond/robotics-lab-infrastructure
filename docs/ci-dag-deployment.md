# Deployment — merge ≠ deploy (main-by-default, pin-to-rollback model)

Status: **LIVE**. Merging to `main` deploys **nothing**. Every deploy is a
deliberate **promote** driven by the Promote workflow or
`scripts/ci-promote.sh`. Each node's **mode** decides what a promote deploys:

- **`main` mode (the default)** — the node follows `main`, but only at
  promote time: a promote with no sha deploys the `main` **tip at deploy
  time**. Merges alone still change nothing.
- **pin mode** — the node is pinned to a specific sha for rollback or
  recovery; a promote with no sha deploys that pinned sha, not `main`.

Why: the previous model hot-deployed every merge (instability during deploy
downtime), then the v1 peg model gave every node a `deploy/<node>` branch an
operator had to keep in sync by hand. Peg-model v2 removes the hand-sync:
nodes follow `main` by default, and a pin exists only as an escape hatch.

## The model

- **`main`** — review + merge only. No workflow deploys from it *on merge*.
  The PR gate (`ci-pr-validate.yml`) is the only CI that runs on merges.
- **`deployments/pegs.env`** (on `main`) — the record of truth. One
  `<NODE>=` line per node whose value is the node's **mode**:
  - `NODE=main` — follow main at deploy time.
  - `NODE=<sha>` — pinned; deploys that sha on every promote until unpinned.
- **`deploy/<node>` branches** — **bookkeeping only**, no longer the
  deployment target. A promote force-pushes the sha it actually deployed onto
  `deploy/<node>` so the branch tip always equals the last deployed state,
  and Portainer workflow artifacts reference these branches as before. Do not
  hand-edit them; the promote owns them.
- **GitOps source poll stays PAUSED** (`scripts/gitops-autoupdate.sh pause`).
  Deploys are forced redeploys (`scripts/ci-redeploy.sh <node>`) issued by the
  promote, not timer syncs. Do not resume polling — a merge would then
  re-clone stacks onto `deploy/<node>` tips and race the promote.
- **Mode inspection / switching:** `scripts/ci-node-mode.sh` —
  `--all` lists every node's mode; `<node>` shows one; `--pin <sha>` pins
  (with deploy); `<node> --mode main` unpins back to main (`--no-deploy` to
  only record the mode change).
- **Boot path**: Ansible `mgmt-stack` convergence (workstation
  `manage.sh converge`) resolves the node's mode from `origin/main`
  `pegs.env` at converge time and resets the clone to that (main tip or
  pinned sha) — a reboot never blindly follows `main` when the node is
  pinned. Shannon's stack convergence is Portainer-driven.

## The promote flow

```
GitHub Action "Promote" (workflow_dispatch) ─ or ─ scripts/ci-promote.sh <node> [<sha>]

sha empty (default)   → deploy the node's mode: main tip at deploy time, or its pin
sha = <sha>           → deploy that specific sha and record it as the mode (pin)
sha = refs/heads/main → deploy the main tip at deploy time and set mode = main

announce (ci-announce.sh open <node> — deploy-outage issue, best-effort)
   │
   v
validate (bash -n, compose config on the resolved tree; target sha must resolve
          against origin/main unless --any-sha)
   │
   v
build   (hash-gated ci-build-images.sh; near-free when nothing changed;
         with empty sha, builds the main tip — hash gating makes this safe)
   │
   v
promote (scripts/ci-promote.sh):
   - resolve target sha (explicit sha > --pin <sha> > node's recorded mode)
   - target must be on origin/main unless --any-sha
   - force-push the sha onto deploy/<node> (bookkeeping; tip = deployed state)
   - record the mode in deployments/pegs.env (the word "main", or the sha),
     commit + push to main (3x retry with fetch+rebase)
   - scripts/ci-redeploy.sh <node>          (forced Portainer redeploy)
   - scripts/ci-postdeploy-tests.sh --node <node>
   │
   success ──> close the outage issue (ci-announce.sh close <node>), done
   failure ──> REVERT: pin the node to its previous recorded state's sha,
               redeploy, close the outage issue once the node is back,
               file a ci-deployment-labeled GitHub issue
```

The Promote workflow's `sha` input is **optional**: empty (default) means
node-mode (deploy whatever the peg says); a sha deploys that sha. The
workflow also runs a **shannon fleet guard** — it refuses to start a shannon
promote while another promote run is `in_progress` (a shannon redeploy bounces
the gateway, which would drop other legs' probes).

Shannon is promoted **last** when rolling a change fleet-wide: the gateway
bounce reseals Vault and briefly interrupts probed services; `ci-redeploy.sh`
runs the unseal as **one interleaved wait loop** (hardened 2026-12-25 after
the 20+ min failed promotes — runs 51469443482 / 51474139197 each burned two
sequential ~11 min dead-wait legs against a wedged stack): while it polls for
unsealed (900 s budget, `UNSEAL_TIMEOUT`), it also re-ensures the `core_vault`
container is running (`docker start`; a forced redeploy can leave it
state=created), re-runs `auto_unseal.py` every ~30 s (idempotent), and checks
expected container **states** against the redeploy trigger — any container
still missing/non-running/restarting more than `WEDGE_ABORT_SECONDS` (180 s)
after the trigger aborts the leg as a **wedged recreate** instead of burning
the remaining budgets. Portainer recreates containers sequentially and the
vault container can stay missing for minutes on the ~16-service stack (2026-12-24,
run 51474139197), so a missing vault container inside the grace window is not
treated as wedged. Either way the leg **fails loudly** if Vault does not come
back (a sealed gateway silently degrades every downstream service, so the
promote stops instead of probing a zombie). A failed promote's REVERT leg
reuses the same fast-fail logic, so a wedge costs ~3 min per leg instead of
~11.

Node ↔ stack ↔ endpoint mapping — **resolve by NAME**, not id: Portainer ids
are unstable across data wipes (2026-12-21 incident). List fresh via
`gitops_workflows()` / `portainer_endpoints()` or the scripts:

| Node | Workflow / stack name | Endpoint name |
|---|---|---|
| spark | `spark-stack` | `spark-edge-node-01` |
| fermi | `fermi-stack` | `fermi-edge-node-01` |
| oppy | `oppy-stack` | `oppy-edge-node-01` |
| shannon | `shannon-stack` | `shannon-local` (local endpoint) |

## Outage announcement (deploy-time visibility)

Every forced redeploy bounces the node's stack (~30–60 s on shannon; shorter on
Linux nodes) — an outage nobody announced looks identical to a real failure.
To keep deploy-time downtime observable, the promote pipeline files a
**`deploy-outage`-labeled GitHub issue per outage episode** (stdlib-only raw
REST in `scripts/ci-announce.sh`; no `gh` on the self-hosted runner):

- `ci-announce.sh open <node> "<reason>"` — runs **before** the redeploy in the
  promote job. Title = `DEPLOY OUTAGE: <node>`; if an open issue with that exact
  title exists it comments on it instead of filing a duplicate (one issue per
  episode, never one per retry).
- `ci-announce.sh close <node>` — comments a recovery line + closes the issue.
  Runs only when the node is actually back up: on promote success, in the
  revert job after its restore-redeploy, and after a successful
  `ci-rollback.sh`. A failed promote that was NOT reverted leaves the issue
  open on purpose — that's a node with an unresolved outage.
- Best-effort by design: all announce steps are `continue-on-error` and the
  script exits 0 when GitHub is unreachable or `GH_TOKEN`/`gh` is unavailable —
  an announcement hiccup never fails a deploy leg.

Closed issues are the uptime/deploy log: `is:issue label:deploy-outage` shows
when each node went down for deploys and when it came back.

## Operator runbook

| Situation | Action |
|---|---|
| Ship a merged change to a node | Promote workflow (Actions → Promote: pick node, **leave sha empty** for node mode) or `scripts/ci-promote.sh <node>` from the workstation. |
| Ship a fleet-wide change | Promote edge nodes (spark, fermi, oppy) first; shannon last (fleet guard enforces non-overlap on shannon). |
| Pin a node for rollback / recovery | `scripts/ci-node-mode.sh <node> --pin <sha>` (pins and deploys) — or the Promote workflow with an explicit sha, which records the pin. |
| Unpin a node back to main | `scripts/ci-node-mode.sh <node> --mode main`. |
| See what mode each node is in | `scripts/ci-node-mode.sh --all`. |
| Preview without touching the fleet | `scripts/ci-promote.sh <node> --dry-run` (or `--no-deploy` to change only the record). |
| Promote an off-main sha (experiment) | `scripts/ci-promote.sh <node> <sha> --any-sha`. |
| Roll a node back | `scripts/ci-rollback.sh <node> --dry-run` first, then without — the node becomes **pinned** at the previous recorded state. `--to <sha>` picks a specific one. |
| Warm the image cache / validate only | `gh workflow run "CI Validate (manual)"` — validate + build, deploys nothing. |
| Rebuild registry images | `gh workflow run build-images.yml`. |
| DAG/runner itself broken | Manual escape hatch from shannon: `scripts/ci-redeploy.sh <node>` + `scripts/ci-postdeploy-tests.sh --node <node>`. |
| Reconcile a node after drift | Workstation: `./scripts/manage.sh converge --limit <host>` — resolves the node's mode from `origin/main:pegs.env`, compose-up only when the compose file changed. |

Alerting: promote failures and rollbacks file a `ci-deployment`-labeled GitHub
issue (created with a label fallback, so a label-less repo can't fail the
alert leg); follow-up failures escalate as issue comments. Deploy-time outages
are tracked by the separate `deploy-outage` issue lifecycle (see "Outage
announcement" above). No Alertmanager routing yet — the issues are the
load-bearing notification path.

## Rollback contract (`scripts/ci-rollback.sh`)

Pin-override semantics — never reverts or rewrites `main` history:

1. Current mode read from `origin/main:deployments/pegs.env` (not the local
   working tree, which may be stale).
2. Target = the node's **previous** recorded value, walking
   `git log -- deployments/pegs.env` backwards and excluding the current
   record. When the node currently follows `main` and no older pin exists in
   history, falls back to the `deploy/<node>` branch tip (the last deployed
   state).
3. The rollback **records a pin** (the target sha) — `pegs.env` says
   `<NODE>=<sha>` with a "(pin override)" commit message. The node is now
   pinned at the rollback target.
4. Force-push the target onto `deploy/<node>`; verify via `ls-remote`.
5. `ci-redeploy.sh <node>` + `ci-postdeploy-tests.sh --node <node>`.
6. Alert issue fires FIRST (before any mutation); escalates via issue comment
   if the redeploy/tests fail after.

**Clearing a pin:** after a rollback, the node stays pinned until an operator
runs `scripts/ci-node-mode.sh <node> --mode main` (the rollback's alert issue
body says this explicitly). A second rollback pins the node one step further
back in history.

Flags: `--dry-run`, `--no-deploy`, `--no-issue`, `--to <sha>`.

## Release deploy contract (`scripts/ci-release-deploy.sh`)

Rolling a tagged GitHub Release out to hosts — the fleet-wide counterpart of
the per-node promote:

1. **Trigger is deliberate.** Dispatch
   `.github/workflows/release-deploy.yml` (`workflow_dispatch` with `tag` +
   `scope`), run the script from a checkout, or call the MCP tool
   `deploy_release(tag, scope, confirm=true)` (developer tier). Cutting a
   release tag alone deploys nothing.
2. **The tag must exist and be an ancestor of `main`.** The script deploys the
   tagged commit itself, not `main`'s tip.
3. **Scope.** `all` walks spark → fermi → oppy → **shannon last** (gateway
   bounce budget); a single node name rolls just that node.
4. **Per node:** record the previous peg → set `NODE=<tag-sha>` in
   `deployments/pegs.env` on `main` → force-push the tag onto `deploy/<node>`
   → `ci-redeploy.sh <node>` → post-deploy probes.
5. **Fail-stop with per-node rollback.** If any node's redeploy or probes
   fail, that node's `deploy/<node>` branch is restored to its pre-run tip and
   its peg to the previous value; the sequence stops (later nodes are untouched
   and keep the previous release). Announce issues bracket each node.
6. **Rolling back to an older release** = re-run the same pipeline with the
   older tag. Per-node emergency rollback remains
   `scripts/ci-rollback.sh <node>`.

Flags: `--dry-run`, `--no-deploy`.

## Image build contract

- Inventory: `ci/images.manifest` (`kind|name|context|dockerfile|tag|upstream`).
- `local` rows rebuild only when their context-tree hash changed or the tag is
  missing; `mirror` rows push only when the tag is missing (promote runs are
  near-free).
- Standalone workflow `.github/workflows/build-images.yml` (push on
  `ci/images.manifest`, `scripts/ci-build-images.sh`, `mcp/**`,
  `hosts/fermi/services/mlflow/**`, `hosts/fermi/services/dispatcher/**`
  + manual dispatch) for pre-building before
  a promote or recovering after a registry reset — same engine the promote
  build stage uses. A change to any other `local` context
  does NOT auto-rebuild — force it with `gh workflow run build-images.yml`.
- Registry: `192.168.0.15:5000/lab/*` (D11).

## What happened to the old pieces

- **v1 deploy-branch peg model (2026-12, first iteration)** — every node
  tracked a `deploy/<node>` branch the operator hand-pinned. Replaced by
  peg-model v2: `deploy/<node>` is now written only by the promote as
  bookkeeping; the record of truth is the mode in `pegs.env`.
- **`ci-deploy.yml`** (the merge-triggered DAG) — demoted to *"CI Validate
  (manual)"*: `workflow_dispatch` only, validate + build jobs, no deploy
  jobs. It's the escape hatch for cache-warming and dry validation; promote
  is the only deploy path.
- **Portainer 60 s poll** — stays paused (see above). An earlier design
  repointed stacks to a second unpolled source; that needs duplicate repo
  credentials in Portainer and breaks forced redeploys on a private repo — do
  not reintroduce it.
- **`deployments/last-good.sha`** — deleted. `pegs.env` replaced it: it is
  per-node (the DAG recorded one fleet-wide sha) and is the rollback locator.

- 2026-12: **developer-role pilot / agent deploys.** `mcp-developer` tier +
  `deploy_promote` MCP tool (least-privilege Actions-only PAT dispatches this
  workflow); OpenHands machine token downgraded to developer; `mcp-developers`
  authentik group created with `matr` as pilot developer.

## Agent deploys (MCP `deploy_promote`, 2026-12-19)

Deploys are no longer operator-only. The lab MCP server exposes a
`deploy_promote(node, sha?, confirm)` tool that dispatches this exact promote
workflow via GitHub `workflow_dispatch`:

- **Who:** any caller with the `mcp-developer` tier (cumulative ladder:
  developer ⊂ operator ⊂ admin), plus per-call `confirm=true`, plus
  `MCP_ALLOW_WRITES=1`, plus `MCP_GITHUB_DEPLOY_TOKEN` configured.
- **Credential:** a fine-grained GitHub PAT scoped to this repo with
  **Actions: read/write only** — it can start promotes and nothing else
  (cannot read/modify code). Stored in Vault `secret/lab-mcp-github-deploy`
  and rendered into `~/gateway-stack/.env` on shannon.
- **Attribution:** humans deploy with their own login (`POST /login` or the
  device flow), so every dispatch audits to a person; the shared OpenHands
  machine token is downgraded to developer tier and remains the fallback for
  unattended agent loops.
- **What agents may NOT do over MCP:** cutover, rollback (`ci-rollback.sh`
  stays operator-side), workflow (re)creation, or anything touching Vault
  secret values. `deploy_promote` starts a deploy; it cannot alter what
  ships (code moves only via PRs) or bypass validation.

Full gate/credential/delegation details: [mcp-auth-model.md](mcp-auth-model.md).

## History

- 2026-12: CI DAG pipeline built + live-drilled (validate/build/redeploy/test
  scripts live-tested against all four nodes; Vault unseal automated in the
  shannon leg; rollback path exercised live). PR gate (`ci-pr-validate.yml`)
  live since PR #4.
- 2026-12: **merge ≠ deploy cutover (v1).** Deploy branches seeded, `pegs.env`
  seeded, promote workflow + `ci-promote.sh` + peg-semantics `ci-rollback.sh`
  built, GitOps poll paused. Deploy-outage announcement lifecycle added;
  shannon Vault wait raised to 600 s fail-loud.
- 2026-12: **peg-model v2.** `pegs.env` records switched from sha-pins to
  modes: `main` (follow main at deploy time) or a sha (pin for rollback /
  recovery). Promote accepts an empty sha (node mode); `ci-node-mode.sh` added
  for mode query/pin/unpin; `ci-rollback.sh` records pins ("pin override");
  shannon fleet guard added to the promote workflow; Ansible `mgmt-stack`
  resolves the node's mode at converge time instead of pinning a deploy
  branch. All four nodes' records transitioned to `main` and verified live
  (promotes + pin/unpin drills on spark; fleet-guard refusal drilled; all
  deploys probe-green).
- 2027-01: **spark edge-agent credential loss (incident + hardening).**
  Spark's live `.env` was created from a template that lacked the
  `PORTAINER_EDGE_*` keys, so a bare `docker compose up` (Ansible converge /
  boot unit) in `hosts/spark-902f/` recreated the edge agent with an empty
  EDGE_ID/EDGE_KEY — endpoint tunnel dead ("missing Edge identifier"), promote
  health checks failing with HTTP 500s. Repaired live (agent recreated from
  the real keys; `.env` re-seeded with them, 0600) and hardened: the spark
  `.env.template` now carries the edge keys; Ansible `mgmt-stack` FAILS the
  converge when the host `.env` lacks `PORTAINER_EDGE_AGENT_ID` /
  `PORTAINER_EDGE_KEY` instead of recreating a zombie agent; the promote
  REVERT leg no longer hard-errors ("no previous peg") when the node was in
  main mode before the failed promote — that state is already at the
  pre-promote tip, so it no-ops instead (alert issue still filed).
- 2027-01: **fermi edge-tunnel blip (false-failed promote + revert bug).**
  Fermi promote run 53217618073 false-failed: Portainer's edge tunnel to
  fermi dropped mid-deploy and container listings returned
  `HTTP 500: Unable to get the active tunnel` for 60 consecutive polls, so
  the settle loop burned fermi's full 300 s budget on dead requests while the
  stack was actually recreating healthy (verified live: all nas_* containers
  Up/healthy). `ci-redeploy.sh` now treats that specific 500 as transient
  (api exit 2): settle-loop ticks reporting `api-unreachable` don't burn the
  settle budget, capped at 6 consecutive blips (~30 s) so a genuinely dead
  endpoint still fails loud. The REVERT leg's MODE_BEFORE walk also false-
  failed when pegs.env history was uniformly `main` (no value differing from
  CURRENT to latch onto) — it now no-ops in that case too, since a main-mode
  run deploys the main tip which IS the pre-promote state.
- 2027-01: **oppy edge-agent stale key (promote timeout + fix).** Oppy's
  edge agent container had been recreated with a literal placeholder
  `EDGE_KEY` (`your-portainer-edge-registration-key-here`) — it crash-looped
  on `illegal base64 data`, the endpoint's "connected" status was stale, and
  oppy promote run 53227695291 hung ~40 min on `Unable to get the active
  tunnel` before the job timeout cancelled it. Note the workflow's REVERT leg
  is `if: failure()` — a CANCELLED run skips revert entirely, so no alert
  issue is filed and no peg is touched (the `deploy/oppy` branch may be left
  repointed at the new sha; the workload stack is not recreated until the
  next promote). Root cause of the wrong key: oppy's agent env predated the
  endpoint re-registration — its key decoded to the deleted endpoint id 6,
  while the live endpoint is id 3. Repaired by re-fetching the CURRENT server
  EdgeKey from Portainer (`GET /api/endpoints?unrestricted=true`, admin auth
  from `~/gateway-stack/.env` on shannon) into `~/oppy-agent/.env` and
  force-recreating the agent from that compose file. Takeaway: oppy's agent
  deployment is out-of-git (Ansible-managed elsewhere; oppy is outside the
  SSH mesh) — after any endpoint wipe/recreate, refresh the key from the API
  rather than trusting the local `.env`. Agents self-trust on first poll with
  the server's key; a key naming a deleted endpoint id manifests as
  "The device has not been trusted yet ... Environment ID: <old id>".

## See also

- [deploy-monitoring-integration.md](deploy-monitoring-integration.md) —
  Phase 4 (proposed): deploy episode metrics, deploy-aware alerts, and
  health-gated deploys on top of this contract.
