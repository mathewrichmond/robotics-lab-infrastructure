# Deploy group — who may trigger deployments

**Policy:** only users in the **deploy group** may trigger deployments
(promote, release deploy, host-management converge). The deploy group is
enforced at **two independent gates**, both of which must pass:

| Gate | Where | Enforced against | Bypass? |
|---|---|---|---|
| **1. MCP role tier** | `mcp/mcp_server.py` (`_gate(...)`) | the *session* identity | No — `deploy_promote` / `deploy_release` require **mcp-developer**, `mgmt_converge` requires **mcp-operator**. Above-tier tools are invisible ("Unknown tool"). |
| **2. GitHub deploy-group preflight** | `deploy-group-preflight` job in `promote.yml`, `release-deploy.yml`, `mgmt-converge.yml` | the *dispatching account* (`github.actor` — the PAT owner when dispatched via MCP) | No — the check script exits non-zero and every downstream job `needs: deploy-group-preflight`, so the workflow cannot proceed. |

## The allowlist

**`deployments/deploy-group.txt`** (in this repo) is the source of truth for
gate 2. One GitHub login per line; `#` comments and blank lines are ignored;
matching is exact and case-insensitive.

- **Read from `main`, always.** The preflight job fetches `origin/main` and
  reads `git show origin/main:deployments/deploy-group.txt` — never the
  branch being dispatched. A change that adds itself to the allowlist cannot
  self-authorize: on a PR the allowlist still reads as `main`'s until merged,
  and a direct dispatch to a workflow file on any ref still evaluates
  `main`'s copy.
- **Fail-closed.** If the allowlist cannot be read (fetch failure, file
  missing on `main`), `scripts/ci-check-deploy-group.sh` exits 2 and the
  dispatch is refused. A broken allowlist stops deploys; it never opens them.
- **The MCP deploy token's account must be listed.** MCP dispatches use
  `MCP_GITHUB_DEPLOY_TOKEN` (fine-grained PAT, Actions-write-only) whose actor
  is the account that owns it (`mathewrichmond`). That login must be in the
  allowlist or every MCP-triggered deploy fails the preflight.

## Membership procedure (operator)

Adding or removing a member is a normal PR that touches only the allowlist:

1. Edit `deployments/deploy-group.txt` (add the GitHub login, e.g. `octocat`).
2. PR → checks → merge. Nothing else needed — no redeploy, no restart. The
   next dispatch re-reads `main` fresh.
3. Verify with the MCP tool `deploy_group_status()` (any tier — it's
   read-only): it reports both gates per capability, including whether the
   deploy token's account is in the group.

Removing a member takes effect the same way and immediately. For an *urgent*
revoke, remember gate 1 can be pulled independently by removing the user from
the authentik tier group (`mcp-developers` / `mcp-operators`) — see
[mcp-auth-model.md](mcp-auth-model.md).

## Current members

| Login | How added | Can also do (gate 1) |
|---|---|---|
| `matr` | 2027-01 initial policy | `mcp-developer` tier via authentik group `mcp-developers` |
| `mathewrichmond` | 2027-01 — required for MCP `deploy_promote`/`deploy_release`/`mgmt_converge` dispatches (the PAT owner) | MCP deploy token |

## Related

- Enforcement script: `scripts/ci-check-deploy-group.sh` (shellchecked in
  `lifecycle-validate.yml` when changed).
- Preflight jobs: `deploy-group-preflight` in all three dispatch workflows.
- MCP introspection tool: `deploy_group_status()` (`mcp/mcp_server.py`),
  documented in `mcp/README.md` and the `lab-services-mcp` skill.
- Deploy pipeline contract: [ci-dag-deployment.md](ci-dag-deployment.md).