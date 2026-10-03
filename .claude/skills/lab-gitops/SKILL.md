---
name: lab-gitops
description: Use when a robotics-lab deployment didn't happen after a merge to main, a host's stack looks out of sync, or you need to verify/rollback what Portainer GitOps deployed. Covers the merge-to-main pipeline (Portainer native GitOps sources + per-host workflows), the status model (source/artifact/target), debugging failed deploys without SSH, and the cutover/rollback contract from docs/gitops-central-ops-plan.md.
---

# Lab GitOps (Portainer) — Deploy Pipeline Onboarding

The lab deploys from `main` automatically: Portainer CE on shannon runs a **GitOps source**
(`lab-infra`, 60 s poll of the repo) and one **GitOps workflow per host** (artifact =
`hosts/<hostdir>/docker-compose.yml` @ `main`, target = that host's edge endpoint).
Merged code deploys within ~1 minute with no SSH and no webhook plumbing.
Design + cutover contract: [docs/gitops-central-ops-plan.md](../../docs/gitops-central-ops-plan.md).

## Tools (all read-only, on the lab MCP endpoint)

| Tool | What it answers |
|---|---|
| `gitops_sources()` | Is the repo connection healthy? `status` should be `healthy`; `lastSync` moves every `interval` (60 s). A source that's not healthy is usually an expired GitHub token. |
| `gitops_workflows(name?)` | Per-workflow layered status: `source` / `artifact` / `target`. Also each artifact's `files[]` with `ref`, `hash` (short), `refStatus`, `pathStatus` — i.e. which commit of which ref at which path is currently tracked. |
| `gitops_workflow(id)` | Detail view of one workflow (same shape, single object). |
| `portainer_endpoints()` | Is the target host's edge agent connected? `status` must be `connected`. An endpoint that's not connected is the #1 cause of `target: error`. |
| `portainer_containers(endpoint_id)`, `portainer_container_logs(container_id, endpoint_id)` | Did the containers actually come up on the host, and what do they say? (Existing tools — pass the host's endpoint id from `portainer_endpoints`.) |

## Debugging a "my merge didn't deploy" — in order

1. **Did the commit actually land on `main`?** (Check the PR/branch; the workflow only tracks `main`.)
2. **`gitops_sources()`** — status `healthy`? If not: source auth (token) or repo reachability from shannon.
3. **`gitops_workflows(name="<host>-stack")`** — read the three layers:
   - `artifact: error` → the file path/ref is wrong (`pathStatus`/`refStatus` in `files[]` say which). The workflow points at `hosts/<hostdir>/docker-compose.yml` — a renamed path breaks it.
   - `source: error` → repo-level (see step 2).
   - `target: error` → endpoint side. `portainer_endpoints()`: is the host's edge endpoint `connected`? Then `portainer_containers(endpoint_id=...)` + `portainer_container_logs(...)` for the actual deploy error (image pull failure, bind mount missing, env file missing).
4. **Wait for a sync** — the source polls every 60 s. A deploy can lag a merge by up to ~1 min; check `lastSync`/`lastSyncDate` before declaring failure.
5. If the host edge endpoint is missing entirely (not just disconnected): the endpoint was lost (Portainer data volume issue) — operator re-runs `scripts/gitops-setup.sh <node>` on shannon, then refreshes the agent's `EDGE_KEY` (see cutover contract).

## Deployment facts (why things look the way they do)

- **Project naming:** each workload compose has a top-level `name:` (e.g. `spark-stack`). Local/ansible deploys and Portainer deploys must manage the SAME project because `container_name`s are pinned — a second project would collide on container names.
- **Env model (D3):** no `.env` travels with a GitOps deploy. Every `${VAR}` in a workload compose carries a git-safe default (`${VAR:-...}`); the production value IS the default. True secrets (e.g. spark's `MINIO_ROOT_PASSWORD`) come from a per-service `env_file:` at the canonical host path `/var/lab/gitops/<hostname>.env` (seeded by `scripts/gitops-env-seed.sh`, Vault-rendered in Phase 4). A missing env file fails compose up fast — that's a deploy error you'll see via container logs.
- **The edge agent is never in a workload stack** (D4). It lives in `agent-compose.yml`, managed by Ansible (`roles/mgmt-stack`). If the agent is down, the endpoint shows disconnected and the workflow's `target` layer degrades.
- **Canary:** workflow `gitops-selftest` → alpine container on shannon's local endpoint. It's the always-on end-to-end probe (git → portainer → deploy). If the real workflows are healthy but the canary is not, suspect Portainer itself.
- **Gateway (shannon) stack is NOT a GitOps workflow** (Colima/Mac path quirks) — it stays on the ansible-driven path (`manage.sh converge`). Don't expect a `shannon-stack` workflow to exist (yet).

## Cutover / rollback contract (operator actions — agents should NOT run these)

Cutover order matters (a workflow, once created, is live): refresh agent key → seed env file → stop the old project → let GitOps deploy. Rollback of a bad merge: `git revert` on `main` (next sync redeploys the revert), or pause the workflow in the Portainer UI and redeploy the pre-merge compose from the host's clone. Full runbook: plan doc §6. Write-path tools for all of this are deliberately absent from the MCP server — deploys happen by merging to `main`, humans do cutover/rollback.
