---
name: lab-dev-workflow
description: Use for ANY code or configuration change to the robotics lab — this is the software-development lifecycle skill covering the full loop from branch to verified live change. Read it before starting any edit task in this repo. Enforces per-thread git-worktree isolation (dev-host agents) to prevent workspace collisions between parallel agent threads, and the definition of done — a change is NOT finished when the PR merges, because merging to main deploys nothing; the change must be promoted (agents via the MCP deploy_promote tool) and verified live before you report completion. Cross-links to lab-gitops (deploy internals), lab-services-mcp (MCP auth + deploy_promote), lab-portainer-containers and lab-prometheus-monitoring (post-deploy verification).
---

# Lab Development Workflow — Branch to Verified Live Change

**Definition of done for a code change: merged → promoted → verified.**
Merging a PR lands code on `main` and deploys **nothing**. Stopping at
"PR merged" (or at "task complete" after writing code) is the single most
common agent failure in this lab. A change is only done when it is either
(a) live on the target node and verified, or (b) provably a no-deploy change
(docs-only) — and you say which one it was.

## The full loop

0. **Isolate the workspace (worktree).** A checkout holds one branch at a
   time — parallel agent threads sharing the main checkout collide (one
   thread's checkout/stash breaks another's uncommitted work). On the dev
   host (VS Code/Copilot), create a worktree before editing:
   `scripts/git-worktree.sh create <topic-branch>` (lives at
   `../<repo>.worktrees/<slug>`), do ALL edits there, and run
   `scripts/git-worktree.sh cleanup <topic-branch>` immediately after
   `git push -u origin <branch>`. If `list` shows stale worktrees from
   crashed sessions, `prune` them. **OpenHands: do NOT create worktrees** —
   its repo is a bind mount on a different filesystem; it edits on a topic
   branch in place, checks `git worktree list` first, and keeps its
   edit→push window tight. Full policy:
   [docs/ci-worktree-hygiene.md](../../../docs/ci-worktree-hygiene.md).
1. **Branch + edit.** Work on a topic branch; never commit directly to
   `main`. Commit messages follow the repo's conventional style
   (`feat(...)`, `fix(ci)`, `docs(...)`) with the
   `Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>`
   trailer unless the user says otherwise.
2. **PR.** Open a pull request. Two checks gate every PR — fix red checks
   before requesting merge:
   - `.github/workflows/ci-pr-validate.yml` — bash syntax, compose parse,
     probes/manifest sanity. Deliberately has NO paths-ignore: it runs on
     docs-only PRs too (a required status check must never be skipped).
   - `.github/workflows/lifecycle-validate.yml` — when the PR touches
     `hosts/**/*compose*.yml`, `scripts/labctl.sh`,
     `scripts/validate-composes.sh`, or the ansible playbook: compose
     validation for every file in the repo, shellcheck on changed scripts
     (fatal; repo-wide is advisory), `labctl` syntax + ansible syntax check.
3. **Merge.** Landing the PR puts code on `main`. **Nothing deploys.** No
   timer, no poll, no auto-deploy exists — the Portainer GitOps source poll is
   deliberately paused. Two push-to-main workflows exist and neither deploys:
   `build-images.yml` (auto when `ci/images.manifest` or a tracked Dockerfile
   changes — pre-builds into the lab registry) and `lifecycle-validate.yml`
   (compose/script lint). Full workflow map below.
4. **Promote — pick the path for your interface:**
   - **Agents (VS Code/Copilot with lab-gateway MCP, OpenHands):** call the
     MCP tool `deploy_promote(node, sha?, confirm=true)` on
     `http://shannon.local:9100/mcp`. Requires the **mcp-developer** tier;
     empty `sha` deploys the node's current mode (main tip if
     `NODE=main` in `deployments/pegs.env`, the pin if pinned). It *starts*
     the Promote GitHub workflow via a least-privilege Actions-only token —
     it does not wait for it. Tool details + auth: see the `lab-services-mcp`
     skill.
   - **Humans / any shell with `gh`:** the **Promote** workflow
     (`.github/workflows/promote.yml`, workflow_dispatch) or
     `scripts/ci-promote.sh <node> [<sha>]` from a checkout.
   - **Node choice matters:** promote ONE node at a time, and promote
     **shannon LAST** when the change is fleet-wide. Each node is
     independent (`deployments/pegs.env` records mode: `main` or a sha pin).
5. **Verify — the promote is not the proof:**
   - A promote runs the probe suite (`scripts/ci-postdeploy-tests.sh`,
     `ci/probes.yml`) automatically; a failed promote files a
     `ci-deployment`-labeled alert issue and the node may sit at the new
     (bad) sha — roll it back before anything else.
   - As an agent, confirm the promote run finished green:
     `gh run list --workflow promote.yml`, then check the deploy pipeline:
     MCP `gitops_workflow(id)` for the node's `<host>-stack` reaches healthy
     across source/artifact/target (debugging order: `lab-gitops` skill), and
     spot-check liveness with `portainer_containers(endpoint_id)` (containers
     Running/Healthy) and/or `prometheus_targets()` for the affected host.
   - Only after that: report the task done.
6. **Roll back if a deploy is bad:** `scripts/ci-rollback.sh <node>`
   (operator-only — NOT available over MCP; ask the user). A `git revert` on
   `main` does NOT undeploy anything. Full contract:
   [docs/ci-dag-deployment.md](../../../docs/ci-dag-deployment.md).

## GitHub Actions workflow map

| Workflow | Trigger | What it does | Deploys? |
|---|---|---|---|
| `ci-pr-validate.yml` | every PR to `main` | validate/build-sanity gate (bash, compose parse, probes/manifest). No paths-ignore — runs even on docs-only PRs. | No |
| `lifecycle-validate.yml` | PRs + push to `main` touching composes/`labctl.sh`/ansible | compose validation repo-wide, shellcheck (changed=fatal, repo-wide=advisory), ansible syntax check | No |
| `build-images.yml` | push to `main` touching `ci/images.manifest`, `scripts/ci-build-images.sh`, `mcp/**`, `hosts/fermi/services/mlflow/**`, `hosts/fermi/services/dispatcher/**`; + manual dispatch | hash-gated pre-build/push of images to the lab registry `192.168.0.15:5000/lab/*` (warm cache before a promote, recover after a registry reset) | No — images only |
| `promote.yml` | workflow_dispatch only (humans via `gh`/UI; MCP `deploy_promote` starts it) | **the per-node deploy path**: validate → build → repin `deploy/<node>` + redeploy → probe → record mode (pin back on failure) | **YES** |
| `release-deploy.yml` | workflow_dispatch only (humans via `gh`/UI; MCP `deploy_release` starts it) | **the fleet release-deploy path**: rolls a tagged GitHub Release (`vX.Y.Z` that is an ancestor of `main`) to nodes spark → fermi → oppy → shannon (or one node), per-node fail-stop with peg + deploy-branch rollback; re-run with an older tag to roll back | **YES** |
| `ci-deploy.yml` | workflow_dispatch only (DEPRECATED) | manual validate+build escape hatch over `main`; kept for sanity checks / warming the image cache. Does NOT deploy. | No |
| `mgmt-converge.yml` | workflow_dispatch only (humans via `gh`/UI; MCP `mgmt_converge` starts it — **mcp-operator** tier) | **the web-only host-management path**: runs the Ansible management converge (`provisioning/ansible/mgmt-converge.yml`) on the shannon-ci runner over the SSH mesh — access baseline, gateway/node stacks, monitoring. `check=true` dry run; runner vault pass is a sentinel so secret tasks skip by design; fermi refuses the runner until an operator allow-lists it. Does NOT deploy app code. | No (host setup only) |

Rules of thumb: a promote failing or a node out of sync → `lab-gitops`.
**All three dispatch workflows** (`promote.yml`, `release-deploy.yml`,
`mgmt-converge.yml`) start with a `deploy-group-preflight` job that refuses
the dispatch unless `github.actor` is in `deployments/deploy-group.txt` on
`main` (fail-closed). If a dispatch fails instantly at preflight, the account
isn't in the deploy group — fix with a PR touching only that file; policy:
`docs/deploy-group.md`.
Image gotcha: `build-images.yml` only auto-fires on its trigger paths — the
auto-build rows today are `mcp/`, `hosts/fermi/services/mlflow/`, and
`hosts/fermi/services/dispatcher/` (plus manifest/script changes). Changing
any other local-build context on `main` does NOT auto-rebuild; force it with
`gh workflow run build-images.yml` (hash-gated, near-free when unchanged)
before the next promote, or the host will keep running the old image.

## When a promote is NOT needed

- **Docs-only changes** (this repo's `docs/`, `README.md`, `.claude/skills/`,
  `*.md` anywhere): no running service consumes them; merging is the finish
  line. State this explicitly in your completion report.
- **Exception — agent-facing knowledge that is mounted, not deployed:**
  - `hosts/oppy/services/openhands/mcpconfig/microagents/lab-ops.md` is the
    OpenHands always-active context (OpenHands runs on **oppy**, not shannon —
    it moved there 2026-12-21; only the SSO outpost remains on shannon).
    Editing the repo copy does NOT update the running agent — the file must be
    synced to `~/gateway-stack/services/openhands/mcpconfig/microagents/` on
    oppy from oppy's repo clone before the next OpenHands session sees it.
  - VS Code/Copilot skills load straight from the working tree — an edit is
    live immediately, no deploy.
- **The shannon gateway stack IS a GitOps workflow** (`shannon-stack`), but a
  shannon promote bounces the whole gateway ~30–60 s and Vault comes back
  sealed (auto-unsealed by the redeploy script — budget up to ~15 min).
  Shannon always promotes last and only after spark/fermi/oppy are verified.

## Per-interface notes

| Interface | How to run the loop |
|---|---|
| **VS Code / Copilot (dev host or gateway)** | Full tool access: edit, `gh` for PRs, lab-gateway MCP for `deploy_promote` + verification tools. Stdio MCP clients use the auto-refresh proxy (`scripts/lab-mcp-proxy.py`) — see `lab-services-mcp`. **Always edit in a per-thread worktree** (`scripts/git-worktree.sh create` → push → `cleanup`); never checkout in the shared main checkout. See `docs/ci-worktree-hygiene.md`. |
| **OpenHands (root-admin agent on oppy)** | Repo bind-mounted rw at `/home/user/lab-repo` (pushes via repo-local PAT helper). **No worktrees** — the bind and its `.git` peer are on different filesystems (oppy vs dev host); edit on a topic branch in place, check `git worktree list` first, never checkout over another session's branch, push quickly, return the bind to `main` when done. Deploy with `deploy_promote` (its token is developer tier) or `python3 /home/user/agent-tools/mcp.py deploy_promote '{"node":"spark","confirm":true}'`. Always confirm destructive/blast-radius actions with a human first — its lab-ops microagent restates this. |
| **Open WebUI (chat)** | Chat/analysis surface only — it cannot push or deploy. Any code-change request originating here should be handed to OpenHands or done in an IDE session. Worktree policy is N/A here. |

## Related skills and docs

- [`docs/ci-worktree-hygiene.md`](../../../docs/ci-worktree-hygiene.md) — the
  worktree policy: why parallel agent threads must not share the main
  checkout, `scripts/git-worktree.sh` lifecycle, and the per-interface rules
  (VS Code/Copilot worktrees, OpenHands no-worktrees bind-mount caveat).
- [`lab-gitops`](../lab-gitops/SKILL.md) — the deploy pipeline's internals:
  peg model, Portainer sources/workflows, layered status model, and the
  "my change didn't deploy" debugging order. Read it when a promote fails or
  a node looks out of sync.
- [`lab-services-mcp`](../lab-services-mcp/SKILL.md) — endpoint/auth setup for
  every client, full tool inventory, `deploy_promote` semantics, safety model.
- [`lab-portainer-containers`](../lab-portainer-containers/SKILL.md) +
  [`lab-prometheus-monitoring`](../lab-prometheus-monitoring/SKILL.md) — the
  post-deploy verification tools.
- [docs/ci-dag-deployment.md](../../../docs/ci-dag-deployment.md) — the live
  deployment contract (operator runbook, failure semantics, image build
  contract). [docs/gitops-central-ops-plan.md](../../../docs/gitops-central-ops-plan.md)
  is historical (superseded deploy model) — design context only.
- Image changes: every compose image ref must be served by the lab registry
  (`192.168.0.15:5000`) and re-pushed after any Dockerfile change BEFORE the
  next promote — see `lab-gitops` "Deployment facts" and the image build
  contract in `docs/ci-dag-deployment.md`.
