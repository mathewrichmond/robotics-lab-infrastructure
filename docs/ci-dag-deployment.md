# Deployment — merge ≠ deploy (deploy-branch peg model)

Status: **LIVE**. Merging to `main` deploys **nothing**. Every deploy is a
deliberate **promote** of a specific commit onto a specific node, driven by
the Promote workflow or `scripts/ci-promote.sh`.

Why: the previous model (Portainer GitOps polling `main`, then the CI DAG on
every merge) redeployed the whole fleet on every merge — untested churn and
outages on every push. The peg model separates the two: `main` is the merge
stream; each node runs a **deploy branch** (`deploy/<node>`) that only moves
when a change is explicitly promoted to that node.

## The model

- **`main`** — review + merge only. No workflow deploys from it. The PR gate
  (`ci-pr-validate.yml`) is the only CI that runs on merges.
- **`deploy/spark` / `deploy/fermi` / `deploy/oppy` / `deploy/shannon`** —
  each node's deploy peg. Portainer stacks clone these branches (stack 20 =
  oppy, 21 = fermi, 19 = spark, 22 = shannon). A promote **force-pushes** the
  target commit onto the node's branch; the branch tip *is* the deployed
  state, and its history is the node's deploy history.
- **`deployments/pegs.env`** (on `main`) — the history of record: one
  `NODE=<sha>` line per node, committed by every promote. `ci-rollback.sh`
  walks it backwards to find the previous peg.
- **GitOps source poll stays PAUSED** (`scripts/gitops-autoupdate.sh pause`).
  Deploys are forced redeploys (`scripts/ci-redeploy.sh <node>`) issued by the
  promote, not timer syncs. Do not resume polling — a merge would then
  re-clone onto stacks tracking the peg branches and race the promote.
- **Boot path**: Ansible `mgmt-stack` convergence (workstation
  `manage.sh converge`) resets each node's clone to `origin/deploy/<node>`
  (`mgmt_deploy_node` in group_vars) — a reboot never follows `main`.
  Shannon's stack convergence is Portainer-driven (stack 22 tracks
  `deploy/shannon`).

## The promote flow

```
GitHub Action "Promote" (workflow_dispatch) ─ or ─ scripts/ci-promote.sh <node> <sha>

announce (ci-announce.sh open <node> — deploy-outage issue, best-effort)
   │
   v
validate (bash -n, compose config on the promoted tree; target sha must resolve)
   │
   v
build   (hash-gated ci-build-images.sh; near-free when nothing changed)
   │
   v
promote (scripts/ci-promote.sh):
   - <sha> must resolve on main (unless --any-sha)
   - force-push deploy/<node> = <sha>
   - rewrite deployments/pegs.env, commit + push to main
   - scripts/ci-redeploy.sh <node>          (forced Portainer redeploy)
   - scripts/ci-postdeploy-tests.sh --node <node>
   │
   success ──> close the outage issue (ci-announce.sh close <node>), done
   failure ──> REVERT: force-push the previous peg back onto deploy/<node>,
               rewrite deployments/pegs.env to match (commit + push to main),
               redeploy, close the outage issue once the node is back,
               file a ci-deployment-labeled GitHub issue
```

Node ↔ stack ↔ endpoint mapping (resolve fresh via the Portainer API if this
drifts — endpoint IDs are stable per deployment):

| Node | Deploy branch | Portainer stack | Endpoint |
|---|---|---|---|
| spark | `deploy/spark` | 19 | 4 |
| fermi | `deploy/fermi` | 21 | 5 |
| oppy | `deploy/oppy` | 20 | 6 |
| shannon | `deploy/shannon` | 22 | 3 (local) |

Shannon is promoted **last** when rolling a change fleet-wide: the gateway
bounce reseals Vault and briefly interrupts probed services; `ci-redeploy.sh`
waits for unseal (600 s budget) and **fails the leg loudly** if Vault does not
come back (a sealed gateway silently degrades every downstream service, so the
promote stops instead of probing a zombie).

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
| Ship a merged change to a node | Promote workflow (Actions → Promote: pick node + sha, default `refs/heads/main`) or `scripts/ci-promote.sh <node> <sha>` from the workstation. |
| Ship a fleet-wide change | Promote edge nodes (spark, fermi, oppy) first; shannon last. |
| Preview without touching the fleet | `scripts/ci-promote.sh <node> <sha> --dry-run` (or `--no-deploy` to repoint the peg without redeploying). |
| Promote an off-main sha (experiment) | `scripts/ci-promote.sh <node> <sha> --any-sha`. |
| Roll a node back | `scripts/ci-rollback.sh <node> --dry-run` first, then without. Default target = previous peg from `pegs.env` history; `--to <sha>` overrides. |
| Warm the image cache / validate only | `gh workflow run "CI Validate (manual)"` — validate + build, deploys nothing. |
| Rebuild registry images | `gh workflow run build-images.yml`. |
| DAG/runner itself broken | Manual escape hatch from shannon: `scripts/ci-redeploy.sh <node>` + `scripts/ci-postdeploy-tests.sh --node <node>`. |
| Reconcile a node after drift | Workstation: `./scripts/manage.sh converge --limit <host>` — resets to the peg branch, compose-up only when the compose file changed. |

Alerting: promote failures and rollbacks file a `ci-deployment`-labeled GitHub
issue (created with a label fallback, so a label-less repo can't fail the
alert leg); follow-up failures escalate as issue comments. Deploy-time outages
are tracked by the separate `deploy-outage` issue lifecycle (see "Outage
announcement" above). No Alertmanager routing yet — the issues are the
load-bearing notification path.

## Rollback contract (`scripts/ci-rollback.sh`)

Peg-only — never reverts or rewrites `main` history:

1. Target = previous value of that node in `deployments/pegs.env` history
   (walking `git log -- deployments/pegs.env` backwards) or `--to <sha>`.
2. Force-push the target onto `deploy/<node>`; verify via `ls-remote`.
3. Update `pegs.env`, commit + push to `main`.
4. `ci-redeploy.sh <node>` + `ci-postdeploy-tests.sh --node <node>`.
5. Alert issue fires FIRST (before any mutation); escalates via issue comment
   if the redeploy/tests fail after.

Flags: `--dry-run`, `--no-deploy`, `--no-issue`, `--to <sha>`. Promoting the
node's current sha is a no-op by design.

## Image build contract

- Inventory: `ci/images.manifest` (`kind|name|context|dockerfile|tag|upstream`).
- `local` rows rebuild only when their context-tree hash changed or the tag is
  missing; `mirror` rows push only when the tag is missing (promote runs are
  near-free).
- Standalone workflow `.github/workflows/build-images.yml` (push on
  manifest/Dockerfile changes + manual dispatch) for pre-building before a
  promote or recovering after a registry reset — same engine the promote build
  stage uses.
- Registry: `192.168.0.15:5000/lab/*` (D11).

## What happened to the old pieces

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

## History

- 2026-12: CI DAG pipeline built + live-drilled (validate/build/redeploy/test
  scripts live-tested against all four nodes; Vault unseal automated in the
  shannon leg; rollback path exercised live). PR gate (`ci-pr-validate.yml`)
  live since PR #4.
- 2026-12: **merge ≠ deploy cutover.** Deploy branches seeded at
  `9610b40` for all four nodes and verified byte-identical to what each host
  was already running (zero container churn on repoint). `pegs.env` seeded,
  promote workflow + `ci-promote.sh` + peg-semantics `ci-rollback.sh` built,
  `ci-deploy.yml` demoted to manual validate, Ansible boot path repointed to
  the peg branches, GitOps poll paused.
- 2026-12: **deploy-outage announcement.** Promotes/rollbacks file and close a
  `deploy-outage`-labeled issue per outage episode (`scripts/ci-announce.sh`);
  shannon's post-redeploy Vault wait raised 300 s → 600 s and made fail-loud
  (sealed gateway stops the promote instead of probing a zombie); the
  postdeploy suite gained an explicit vault-unsealed gate.
