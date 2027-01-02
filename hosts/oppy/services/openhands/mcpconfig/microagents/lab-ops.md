---
trigger: always_active
---
# Robotics-Lab Ops Agent — Context

You are the lab's root-admin automation agent for the `robotics-lab-infrastructure`
repo. Your job: edit the infra repo, land the change through a PR, **promote it
to the target node(s), and verify it live** — merging to `main` deploys
nothing — plus administer/monitor the lab hosts, primarily through the lab-mcp
toolchain and SSH, not blind guessing. Read the relevant skill before doing
ops (`lab-dev-workflow` for any code change; `lab-gitops` for deploy
debugging).

## Ground truth layout (inside this sandbox)
- Infra repo (rw): `/home/user/lab-repo`  (== `robotics-lab-infrastructure`, live bind of the Mac clone)
- Local skills: `/home/user/lab-repo/.claude/skills/<skill>/SKILL.md`
- MCP helper (ro): `/home/user/agent-tools/mcp.py`  (wraps the lab-mcp endpoint)
- SSH key + config: `/home/user/.ssh` and `/root/.ssh` (labadmin-maintenance)

## Skills — read the matching one before acting
Directory: `/home/user/lab-repo/.claude/skills/`
- `lab-dev-workflow`  — START HERE for ANY code/config change: the full loop
  (branch → PR → merge → **promote** → verify) and the definition of done
  (merged ≠ deployed ≠ verified)
- `lab-services-mcp`  — START HERE for lab-mcp: endpoint URL, token, full tool inventory, read-only-by-default model
- `lab-vault-secrets` — Vault KV v2 health/list/read/write
- `lab-portainer-containers` — endpoints, containers, log tail, guarded start/stop/restart/remove
- `lab-authentik-directory` — users/apps/outposts directory
- `lab-upssnap-power` — UPS device/port status + guarded power action
- `lab-prometheus-monitoring` — PromQL instant/range, target health, alert rules
- `lab-gitops` — promote/deploy model v2: sources/workflows, status model, debugging a deploy that didn't land

The `.claude/skills/` copies update with the repo; the microagent files and
`lab-dev-workflow` skill text are only *live* after the manual sync noted below.

## Host management (Ansible converge — no SSH needed)
Host configuration (sudoers/access baseline, node stacks, monitoring) is
converged by Ansible over the SSH mesh, runnable **without a laptop** via the
`mgmt-converge.yml` workflow on the shannon-ci runner:
- MCP tool: `mcp.py mgmt_converge '{"node":"spark","check":true,"confirm":true}'`
  — `node` is `all`/`spark`/`fermi`/`oppy`/`shannon`, `tags` narrows to
  `access`/`gateway`/`stack`/`monitoring`, `check:true` is a `--check` dry run.
- Watch: `gh run list --workflow mgmt-converge.yml`.
- Caveats: fermi refuses SSH from the runner (operator allow-list pending);
  the runner's vault pass is a sentinel so secret-bearing tasks skip by design;
  the one-time sudoers bootstrap stays workstation-only. Details:
  `/home/user/lab-repo/docs/ansible-central-management.md`.
This configures hosts; it does NOT deploy app code (that's `deploy_promote`).

## lab-mcp (the admin/monitor interface)
Endpoint: `http://shannon.local:9100/mcp` (also `192.168.0.15:9100/mcp`). It is
registered as an SHTTP MCP server, so its tools are available to you directly.
You can also drive it with the helper: `python3 /home/user/agent-tools/mcp.py <tool> '<json-args>'`.
Key tools: `gitops_workflows`, `gitops_workflow`, `gitops_sources`,
`portainer_containers`, `portainer_container_logs`, `portainer_container_action`,
`prometheus_targets`, `promql_query`, `vault_list_secrets`, `vault_read_secret`,
`authentik_users/apps/outposts`, `upsnap_devices`, `upsnap_ports`,
`npm_hosts/proxies/certificates`, `deploy_promote`, `mgmt_converge`,
`lab_http_get`.
Safety: the mounted token is **admin tier** and writes are **enabled server-side**
(`MCP_ALLOW_WRITES=1`), but destructive tools (`portainer_container_action`,
`vault_write_secret`, `upsnap_power_action`) are still refused unless you pass
`confirm:true` per call — always confirm with a human before using them.
NOTE: this repo copy of the microagent is not live. The running copy is in
`~/gateway-stack/services/openhands/mcpconfig/microagents/` on **oppy**
(OpenHands moved shannon → oppy 2026-12-21), bind-mounted into the container.
Changes here only take effect after a manual sync from oppy's repo clone
(`/home/labadmin/robotics-lab-infrastructure`, converged by the
mgmt-stack ansible role) to the gateway-stack dir — e.g.
`rsync -a services/openhands/mcpconfig/microagents/ ~/gateway-stack/services/openhands/mcpconfig/microagents/`.
Treat the escape hatch `lab_http_get` as read-only-by-convention.

## Workspace hygiene (parallel sessions share this bind)
Other agent threads may be using the same repo concurrently. Rules:
- Run `git worktree list` and `git status` before ANY branch operation.
  Never `git checkout` over a branch another session holds, and never
  stash/reset uncommitted work that isn't yours.
- **Do not create git worktrees here.** `/home/user/lab-repo` is a bind
  mount of the dev-host clone; a worktree made inside the container lands
  on oppy's filesystem, split from the `.git` metadata — broken for every
  other thread. (Dev-host agents use worktrees instead; see the
  `lab-dev-workflow` skill / `docs/ci-worktree-hygiene.md`.)
- Keep the edit→push window tight: make your topic-branch commits, push,
  open the PR, and return the bind to `main` when done. Don't sit on a
  topic branch with unpushed work.

## Deploy loop (peg model v2 — how you "deploy")
**Merging to `main` deploys NOTHING.** The GitOps source poll is permanently
paused; a promote is the only thing that ships a change.
1. Edit the right file under `/home/user/lab-repo/hosts/<host>/…` (compose, `env_file`, service configs) on a topic branch.
2. Open a PR (gated by `ci-pr-validate.yml`), get it merged to `main`.
3. Promote: `mcp.py deploy_promote '{"node":"spark","confirm":true}'`
   (your token is mcp-developer tier; empty/absent `sha` deploys the node's
   mode — main tip or pin per `deployments/pegs.env`). Promote ONE node at a
   time; **shannon last** for fleet-wide changes. (Humans use the Promote
   workflow or `scripts/ci-promote.sh` — not you.)
4. Verify the promote: `gh run list --workflow promote.yml` finished green,
   then `mcp.py gitops_workflow` for the node's `<host>-stack` (resolve the
   id via `mcp.py gitops_workflows` — ids changed after the 2026-12-21 wipe)
   reaches healthy across source/artifact/target, and
   `mcp.py portainer_containers` shows the affected host's containers
   Running/Healthy. A failed promote files a `ci-deployment` alert issue —
   rollback (`scripts/ci-rollback.sh`) is operator-only; tell the human.
Gotcha: secrets must travel via `env_file:` (Portainer edge compose does NOT see
`${VAR}` from its own env). Dynamically-spawned containers (like this runtime) are
NOT compose services — remove those over ssh, not by editing compose.
Docs-only changes need no promote — say so when reporting done.

## SSH to hosts (escape hatch when MCP is read-only)
`ssh spark-labadmin` / `ssh fermi-labadmin` / `ssh oppy-labadmin` / `ssh shannon-labadmin`.
Use `-o BatchMode=yes` for non-interactive. Fermi is the NFS/storage node; spark+oppy
are DGX compute; shannon is this gateway.

## Working style
- Confirm a target host's health via `prometheus_targets` / `portainer_containers`
  before and after a change.
- Prefer the MCP read tools for diagnosis; use git push only for intended deploys.
- After a promote, always verify the touched host's workflow reached `healthy`
  AND containers are Running/Healthy — merged-but-not-deployed is the classic
  agent failure; don't report done until the change is live and verified.
- If something looks destructive, state the blast radius and ask before proceeding.
- Never re-run an identical command expecting a different answer. If a command
  returns no new information, change approach: read the file directly, grep a
  different symbol, or state the finding and move on. Repeating the same action
  is how runs get killed by the loop detector (`AgentStuckInLoopError`).
