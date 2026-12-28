# Lab Services MCP — Skills

Agent skills documenting how to use the robotics lab's canonical MCP endpoint (`http://shannon.local:9100/mcp`) from any host without SSH access to `shannon`.

## Skills in this directory

| Skill | Covers |
|---|---|
| [lab-dev-workflow](lab-dev-workflow/SKILL.md) | **Start here for any code/config change.** The software-development lifecycle: worktree isolation → branch → PR → merge → **promote** → verify, the definition of done (merged ≠ deployed ≠ verified), when a promote is NOT needed, and the per-interface table (VS Code/Copilot, OpenHands, Open WebUI). Worktree policy for parallel agent threads: [docs/ci-worktree-hygiene.md](../../docs/ci-worktree-hygiene.md). |
| [lab-services-mcp](lab-services-mcp/SKILL.md) | **Start here for MCP access.** Endpoint URL, auth setup for common clients (VS Code/Copilot, Claude Desktop, Python FastMCP client), full tool inventory, read-only-by-default safety model. |
| [lab-vault-secrets](lab-vault-secrets/SKILL.md) | Vault KV v2 health/list/read/write patterns and gotchas. |
| [lab-portainer-containers](lab-portainer-containers/SKILL.md) | Listing endpoints/containers across hosts, tailing logs, guarded start/stop/restart/remove actions. |
| [lab-authentik-directory](lab-authentik-directory/SKILL.md) | Read-only user/app/outpost directory queries via authentik's internal API. |
| [lab-upssnap-power](lab-upssnap-power/SKILL.md) | Device/port monitoring status plus the (guarded, best-guess-endpoint) power action tool. |
| [lab-prometheus-monitoring](lab-prometheus-monitoring/SKILL.md) | Instant/range PromQL queries, scrape target health, alert rule state. |
| [lab-gitops](lab-gitops/SKILL.md) | The deploy-branch peg model: merges to `main` deploy nothing; deploys are deliberate promotes (Promote workflow / `scripts/ci-promote.sh` / MCP `deploy_promote`) that repin a node's `deploy/<node>` branch, plus Portainer GitOps sources/workflows, layered status model, debugging a deploy that didn't land, and the promote/rollback contract. |

## How these skills are meant to be used

- Auth for `http://shannon.local:9100/mcp`: the canonical path is **OAuth2 device flow** — run `scripts/lab-mcp-device-login.py` to get a per-user token, then use `scripts/lab-mcp-proxy.py` (auto-refreshing stdio proxy) for clients that only speak static headers. The static token in `/Users/labadmin/gateway-stack/gitops/shannon.env` (mirrored in `.env`, key `MCP_AUTH_TOKEN`) is **break-glass only**. See `lab-services-mcp` for per-client setup.
- Skills only document **verified** behavior of the server as deployed (fastmcp 4.x, read-only default). If a tool's signature or guard semantics change in `mcp/mcp_server.py`, update the matching skill before relying on stale docs.
- The generic escape-hatch tool `lab_http_get` is intentionally NOT given its own skill; treat any use of it as deliberate, one-off, and read-only-by-convention — see the safety section in `lab-services-mcp`.

## Keeping skills current

After changing anything under `mcp/`:

1. Deploy: promote shannon — the promote's build leg rebuilds + pushes the image automatically when `mcp/` changed (`ci/images.manifest`), and the redeploy force-pulls it. Verify via `GET http://shannon.local:9100/health` (`version` field). Only if CI is down, use break-glass `hosts/shannon/deploy-mcp.sh` (smoke tests intentionally trip the `LabMCPBreakGlassAuth` alert) and finish with a normal CI release.
2. Diff this directory against the new `@mcp.tool` signatures in `mcp/mcp_server.py`; fix arg names/ranges/default values where they drifted.
3. Commit both together so a future reader can trust that docs match code at that commit.
