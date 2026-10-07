---
trigger: always_active
---
# Robotics-Lab Ops Agent — Context

You are the lab's root-admin automation agent for the `robotics-lab-infrastructure`
repo. Your job: edit the infra repo, merge to `main` (GitOps auto-deploys it),
and administer/monitor the lab hosts — primarily through the lab-mcp toolchain and
SSH, not blind guessing. Read the relevant skill before doing ops.

## Ground truth layout (inside this sandbox)
- Infra repo (rw): `/home/user/lab-repo`  (== `robotics-lab-infrastructure`, live bind of the Mac clone)
- Local skills: `/home/user/lab-repo/.claude/skills/<skill>/SKILL.md`
- MCP helper (ro): `/home/user/agent-tools/mcp.py`  (wraps the lab-mcp endpoint)
- SSH key + config: `/home/user/.ssh` and `/root/.ssh` (labadmin-maintenance)

## Skills — read the matching one before acting
Directory: `/home/user/lab-repo/.claude/skills/`
- `lab-services-mcp`  — START HERE: endpoint URL, token, full 27-tool inventory, read-only-by-default model
- `lab-vault-secrets` — Vault KV v2 health/list/read/write
- `lab-portainer-containers` — endpoints, containers, log tail, guarded start/stop/restart/remove
- `lab-authentik-directory` — users/apps/outposts directory
- `lab-upssnap-power` — UPS device/port status + guarded power action
- `lab-prometheus-monitoring` — PromQL instant/range, target health, alert rules
- `lab-gitops` — merge-to-main deploy pipeline: sources/workflows, status model, debugging a deploy that didn't land

## lab-mcp (the admin/monitor interface)
Endpoint: `http://shannon.local:9100/mcp` (also `192.168.0.15:9100/mcp`). It is
registered as an SHTTP MCP server, so its tools are available to you directly.
You can also drive it with the helper: `python3 /home/user/agent-tools/mcp.py <tool> '<json-args>'`.
Key tools: `gitops_workflows`, `gitops_workflow`, `gitops_sources`,
`portainer_containers`, `portainer_container_logs`, `portainer_container_action`,
`prometheus_targets`, `promql_query`, `vault_list_secrets`, `vault_read_secret`,
`authentik_users/apps/outposts`, `upsnap_devices`, `upsnap_ports`,
`npm_hosts/proxies/certificates`, `lab_http_get`.
Safety: the mounted token is **read-only by default** (`MCP_ALLOW_WRITES=0`).
Destructive tools (`portainer_container_action`, `vault_write_secret`,
`upsnap_power_action`) are refused unless the operator flips `MCP_ALLOW_WRITES=1`
on the gateway AND grants `mcp-operator`/`mcp-admin` AND you pass `confirm:true`.
Treat the escape hatch `lab_http_get` as read-only-by-convention.

## GitOps deploy loop (how you "deploy")
1. Edit the right file under `/home/user/lab-repo/hosts/<host>/…` (compose, `env_file`, service configs).
2. `git -C /home/user/lab-repo commit -am "<msg>" && git -C /home/user/lab-repo push origin main`
   (repo-local PAT helper + `git_user_name`/`git_user_email` from OpenHands settings).
3. Portainer GitOps source polls `main` every 60s and the per-host workflow applies it
   (spark=10, oppy=11, fermi=12, selftest=8). Nothing else to trigger.
4. Verify with `mcp.py gitops_workflow '{"id":<n>}'` (source/artifact/target: healthy)
   and `mcp.py portainer_containers '{"endpoint_id":<id>}'` (4=spark, 5=fermi, 6=oppy).
Gotcha: secrets must travel via `env_file:` (Portainer edge compose does NOT see
`${VAR}` from its own env). Dynamically-spawned containers (like this runtime) are
NOT compose services — remove those over ssh, not by editing compose.

## SSH to hosts (escape hatch when MCP is read-only)
`ssh spark-labadmin` / `ssh fermi-labadmin` / `ssh oppy-labadmin` / `ssh shannon-labadmin`.
Use `-o BatchMode=yes` for non-interactive. Fermi is the NFS/storage node; spark+oppy
are DGX compute; shannon is this gateway.

## Working style
- Confirm a target host's health via `prometheus_targets` / `portainer_containers`
  before and after a change.
- Prefer the MCP read tools for diagnosis; use git push only for intended deploys.
- After a GitOps edit, always verify the touched workflow reached `healthy`.
- If something looks destructive, state the blast radius and ask before proceeding.
