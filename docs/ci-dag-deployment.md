# CI DAG Deployment — the integrated build/test/deploy pipeline

Status: **LIVE** (workflow `.github/workflows/ci-deploy.yml`). This supersedes
"merge to main → Portainer auto-deploys within 60 s" as the *primary* deploy
path. Portainer native GitOps remains the checkout/deploy engine (D1), but its
60 s polling is **paused** on the host workflows — every deploy is now a
*forced* redeploy driven by CI, with tests and automatic rollback.

Why: polling deploys unvalidated code on a timer, gives no test gate, no image
build step, and no rollback. The DAG adds validate → build → deploy → test →
record-good, with revert-only rollback on failure.

**Change flow (2026-12-18):** every change goes through a **pull request** —
`ci-pr-validate.yml` gates the PR, and the merge's push to `main` triggers the
deploy DAG. Direct pushes to `main` (dev plane, hotfixes) also trigger the DAG
but skip the PR-time gate; enforcing the PR route via branch protection is a
pending operator action (see below).

## The DAG

```
validate ──> build ──> deploy-edge (spark ∥ fermi ∥ oppy) ──> deploy-gateway (shannon, LAST)
                                                                      │
                                                                      v
                                                                  test (all probes)
                                                                     │
                                              success ──> record-good (deployments/last-good.sha)
                                              failure ──> ROLLBACK (ci-rollback.sh + alert issue)
```

- **validate** (ubuntu-latest): bash syntax, `docker compose config` parse of
  every `hosts/*/docker-compose.yml` (env_file host paths stubbed), probes +
  manifest sanity.
- **build** (shannon-ci runner): `scripts/ci-build-images.sh` — hash-gated
  rebuilds of repo-Dockerfile images (`ci/images.manifest`), missing-tag-only
  mirror pushes. Registry: `192.168.0.15:5000/lab/*` (D11).
- **deploy-edge**: `scripts/ci-redeploy.sh <node>` per host, in parallel.
- **deploy-gateway**: shannon deploys LAST — the gateway bounce reseals Vault
  and briefly interrupts probed services; `ci-redeploy.sh shannon` waits for
  Vault unsealed, then the workflow sleeps 30 s to let services settle.
- **test**: `scripts/ci-postdeploy-tests.sh` — the full `ci/probes.yml` suite
  (gateway HTTP probes + node-local probes via the Portainer edge exec API).
- **record-good**: green runs commit `deployments/last-good.sha = <sha>`.
  That path is `paths-ignore`d by the workflow trigger, so recording never
  re-triggers the DAG.
- **ROLLBACK**: fires only when a deploy/test stage failed (validate/build
  failures roll back nothing — nothing was deployed). Runs
  `scripts/ci-rollback.sh` (below) and files a `ci-deployment`-labeled issue.
  The revert push re-enters the DAG, which redeploys + tests the reverted
  state and records it green.

`concurrency: ci-deploy` (no cancel): a push during a deploy queues a full run
after it — no half-deployed interleave.

## AutoUpdate pause model

`scripts/gitops-autoupdate.sh {status|pause|resume} [nodes...]`:

- Pause sets the `lab-infra` GitOps source's poll interval to `""` — the
  source scheduler never jobs a source without an interval (verified against
  Portainer 2.45.1 source). All host stacks KEEP source `lab-infra` (which
  holds the repo credentials), so forced redeploys via `ci-redeploy.sh` / the
  DAG still clone fine; only the 60 s auto-poll disappears.
- Resume restores interval `60s`.
- While paused, the ONLY deploy paths are `ci-redeploy.sh` (forced) and the
  DAG. Note the canary `gitops-selftest` also stops syncing while paused —
  while the DAG is the deploy path that is intended; its probe still exercises
  forced redeploys of the real host stacks.
- An earlier design repointed stacks to a second unpolled source; that needs
  duplicate repo credentials in Portainer and breaks forced redeploys on a
  private repo — do not reintroduce it.
- The stack→source mapping is verified before pause/resume and after every
  change (GitSourceId only appears in the stack DETAIL record, not the list
  endpoint).

Manual escape hatch (lab is paused, DAG is down): redeploy any host by hand
from shannon: `scripts/ci-redeploy.sh <node>` (credentials from
`~/gateway-stack/.env`); then `scripts/ci-postdeploy-tests.sh` to verify.

## Rollback contract (`scripts/ci-rollback.sh`)

Revert-only — never reset/force-push:

1. Target = `deployments/last-good.sha` (or `--to <sha>`).
2. `git revert` every commit since the target, newest first; **conflicts fail
   loud** and leave main untouched (a half-rolled-back lab is worse than a
   broken one).
3. Push the revert; force-redeploy + re-test every host whose `hosts/<node>/`
   tree the reverted range touched.
4. Fires the alert FIRST (GitHub issue, survives even if the revert later
   fails); escalates via issue comment if redeploy/test fails after push.

Flags: `--dry-run`, `--no-redeploy`, `--no-issue`, `--to <sha>`.

Alerting today = the GitHub issue (no Alertmanager/pushgateway in the lab yet;
Prometheus alerts are UI-only until routing lands). A pushgateway-backed
`LabCIDeployFailed` rule is a documented future step — the issue is the
load-bearing notification path.

## Image build contract

- Inventory: `ci/images.manifest` (`kind|name|context|dockerfile|tag|upstream`).
- `local` rows rebuild only when their context-tree hash changed or the tag is
  missing; `mirror` rows push only when the tag is missing (normal runs are
  near-free).
- Standalone workflow `.github/workflows/build-images.yml` (push on
  manifest/Dockerfile changes + manual dispatch) for pre-building before a
  merge or recovering after a registry reset — same engine as the DAG build
  stage.

## Operator runbook

| Situation | Action |
|---|---|
| Merge didn't deploy | Check the `CI Deploy DAG` run; failed stages name the host. Re-run manually if transient. |
| DAG itself broken / runner offline | `scripts/ci-redeploy.sh <node>` from shannon, then `ci-postdeploy-tests.sh`. |
| Bad state on a host after green DAG | `scripts/ci-rollback.sh --dry-run` → `scripts/ci-rollback.sh`. |
| Pause auto-updates entirely (maintenance) | `scripts/gitops-autoupdate.sh pause` (all nodes). |
| Resume polling (temporarily disable the DAG model) | `scripts/gitops-autoupdate.sh resume` — restores 60 s auto-deploy; do NOT merge while both are live (double-deploy race). |
| Registry lost its tags | `gh workflow run build-images.yml` (mirrors re-push missing tags). |

## PR gate & branch protection

`.github/workflows/ci-pr-validate.yml` runs the same `validate` job on every
pull request to main (no paths-ignore, so it fires on docs-only PRs too —
a required check that silently skips would wedge PRs). Verified live: PR #7
(docs-only) ran the check green, PR #4 passed both this gate and
`lifecycle-validate.yml` before merge. The deploy DAG never runs on PR
branches — deploys happen only on push to main after merge.

Current state: direct pushes to `main` still deploy (the DAG cannot tell a
merge from a raw push), so the PR route is **convention**, not enforcement,
until branch protection is enabled. To enforce it, protect `main` in
**Settings → Branches** (GitHub Free private repos have no API for branch
protection/rulesets — UI only):

- Pattern `main`; **Require a pull request before merging**.
- **Require status checks to pass before merging** → add `validate`
  (from *CI PR Validate*).
- ⚠️ The dev plane (OpenHands) currently commits directly to main — either
  add its account under *"Allow specified actors to bypass required pull
  requests"* or switch it to PR flow, or protection will reject its pushes.

## History

- 2026-12: pipeline built + live-drilled (validate/build/redeploy/test scripts
  all live-tested against shannon/fermi/oppy/spark; Vault unseal automated in
  the shannon leg; `ci-redeploy.sh` UNSEAL_TIMEOUT 300 s because gateway
  Vault can take >3 min to unseal after a forced redeploy under load).
  Runs 1–3 surfaced and fixed env-stub/runner-PATH/build-state and
  source-auth bugs; run 4 exercised the full rollback path live (revert +
  push, no hosts affected); runs 5–6 fully green incl. 15/15 probes after
  probe-robustness fixes (runner PATH in the probes step, container-probe
  retries). PR gate (`ci-pr-validate.yml`) live and smoke-tested; first
  change merged through the PR flow: PR #4 (lifecycle-validate fix +
  re-audit docs), post-merge DAG run green.