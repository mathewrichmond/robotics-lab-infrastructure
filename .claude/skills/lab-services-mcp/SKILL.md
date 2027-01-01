---
name: lab-services-mcp
description: Use when you need to inspect or operate robotics-lab gateway services (Vault secrets, Portainer containers, authentik users/apps/outposts, UPSNap power devices, Nginx Proxy Manager config, Prometheus metrics) or trigger a node deployment (deploy_promote) / Ansible host-management converge (mgmt_converge) from any host without SSH access. Provides one canonical MCP endpoint at http://shannon.local:9100/mcp with role-based bearer-token auth (mcp-user / mcp-developer / mcp-operator / mcp-admin), optional real user/password login via LDAP/authentik, and a read-only-by-default safety model.
---

# Lab Services via MCP — Onboarding

The robotics lab exposes **one canonical MCP server** for all gateway-plane services on `shannon` (the Mac Mini gateway). Any agent or human on any LAN host can use it over HTTP — no SSH, no per-service credentials in the client.

## Endpoint & Auth

- URL: `http://shannon.local:9100/mcp` (streamable-HTTP transport)
- Authentication methods; see [docs/mcp-auth-model.md](../../../docs/mcp-auth-model.md) for full role matrix and setup steps (P1.1 OAuth2 section covers the authentik-issued token layer):
  - **Static bearer token** (`Authorization: Bearer <token>`) — deprecated except for the single **break-glass admin token** (disaster recovery while authentik is down), stored as `MCP_AUTH_TOKEN` in `/Users/labadmin/gateway-stack/gitops/shannon.env` (mirrored in `/Users/labadmin/gateway-stack/.env`). Ask the operator; never hardcode or print it. Break-glass use is monitored: lab_mcp exposes auth counters at unauthenticated `GET http://shannon.local:9100/metrics` (`lab_mcp_auth_total{auth_type=static|session|oauth2}`) and Prometheus alert `LabMCPBreakGlassAuth` fires on any static use within 15m — note `deploy-mcp.sh`'s own smoke test uses this token, so the alert trips after every lab_mcp deploy by design (clears after 15m).
  - **Real user/password login** → `POST http://shannon.local:9100/login {"username","password"}` (verified against authentik's LDAP outpost), returns a scoped session token valid for ~8h plus your granted roles. Use this if you have a normal lab account rather than a dedicated API token. ⚠️ The LDAP outpost gates every bind on **access to the `ldap-service` app**, which is bound to the MCP tier groups (`mcp-users`, `mcp-developers`, `mcp-operators`, `lab-admins`, `mcp-admins`). A user with a valid password but membership in *none* of those groups gets a uniform 401 ("LDAP bind failed") — that's a group-access problem, not a bad password. Grant access by adding the user to a tier group in authentik; your resulting role tier still comes from that same membership. See the P1 section in [docs/mcp-auth-model.md](../../../docs/mcp-auth-model.md).
  - **authentik OAuth2 token** (canonical path since P1.2) — access tokens minted by the authentik `lab-mcp` OAuth2 provider, verified by lab_mcp via `/introspect` (requires lab_mcp's own client credentials, which it sends itself). Tier comes from a **live authentik group lookup** (not the frozen JWT claim), so group removal fails closed within ~60s. Machine tokens must mint with `scope=profile` (required for the groups claim in introspect responses). Humans mint **per-user** tokens via the device grant — use the helper: `python3 scripts/lab-mcp-device-login.py --out <file>` (repo root; stdlib-only; creds via `LAB_MCP_OAUTH_CLIENT_ID`/`LAB_MCP_OAUTH_CLIENT_SECRET` env, Vault `secret/lab-mcp-oauth`). It prints the verification URL immediately (60s code TTL) and calls `whoami` after minting so you see your subject + roles. Underlying flow: `POST /application/o/device/` → user approves `verification_uri_complete` in an authenticated browser → poll the token endpoint with `grant_type=urn:ietf:params:oauth:grant-type:device_code`; headless approval recipe in docs/mcp-auth-model.md (P1.1 gotchas, corrected; P1.2 step 5). Static tokens and `/login` remain as fallbacks. Each machine consumer gets a **dedicated OAuth2 client** (e.g. `lab-mcp-openhands` for the OpenHands `agent-tools/mcp.py` helper, creds in Vault `secret/lab-mcp-openhands-oauth`), so a leaked client credential is attributable and revocable independently.

### Client configuration examples

VS Code / Copilot MCP settings JSON (`~/.copilot/mcp.json`) — headerless form (what's in use on shannon since P1.2 step 5; static tokens were removed except break-glass). Mint a per-user token with `scripts/lab-mcp-device-login.py` and add a temporary `Authorization` header when a session needs it:

```json
{
  "mcpServers": {
    "lab-gateway": {
      "type": "http",
      "url": "http://shannon.local:9100/mcp"
    }
  }
}
```

⚠️ Stdio-only MCP clients (e.g. VS Code / Copilot `~/.copilot/mcp-config.json`, which can't attach an `Authorization` header) should use the **auto-refresh stdio proxy** instead of a direct `http` entry — a headerless direct connection just gets 401s. The proxy (`scripts/lab-mcp-proxy.py`, stdlib-only) bridges stdio↔streamable-HTTP, caches the OAuth2 token, and refreshes it silently (refresh_token for human device-grant tokens; client_credentials re-mint for machine tokens; device-approval URL on stderr as last resort). Register it as:

```json
"lab-gateway": {
  "type": "stdio",
  "command": "python3",
  "args": ["<repo>/scripts/lab-mcp-proxy.py"],
  "tools": ["*"]
}
```

Client creds live in `~/.copilot/lab-mcp-oauth.env` (chmod 600; Vault `secret/lab-mcp-oauth`). Quick health check: `python3 scripts/lab-mcp-proxy.py --self-test`. Full lifecycle + gotchas: [docs/mcp-auth-model.md](../../../docs/mcp-auth-model.md) (2026-12-18 proxy section; 2026-12-19 auth-challenge fix section).

Since 2026-12-19: access tokens live **24h** (authentik `access_token_validity = hours=24` on `lab-mcp` pk 8 + `lab-mcp-openhands` pk 41), the proxy **auto-opens the authentik approval page** in the default browser (`LAB_MCP_NO_BROWSER=1` to disable), and device-grant tokens still carry **no refresh_token** (authentik drops `offline_access`) — so after 24h expect exactly one auto-opened approval on the next proxy start, never a 60s race. If the cache is ever found without an `access_token` field ("husk"), the proxy now purges it automatically at load; the fix is simply to re-prime with `--self-test`.

Since 2026-12-25: the approval challenge opens on `https://authentik.robotics-lab.org`, not `http://192.168.0.15:9002`, so password managers match the saved credential (both proxy and device-login default the device/token URLs to the domain form and rewrite the `verification_uri_complete` origin authentik returns). An explicit IP-form `--device-url`/`LAB_MCP_DEVICE_URL` override keeps the IP form (break-glass).

Python (fastmcp v4) using a logged-in session instead of a static token:

```python
import httpx
from fastmcp import Client

r = httpx.post("http://shannon.local:9100/login", json={"username": "...", "password": "..."}, timeout=30)
session_token, roles = r.json()["token"], r.json()["roles"]   # check what you actually got!

async with Client("http://shannon.local:9100/mcp", auth=session_token) as c:
    tools = await c.list_tools()          # only the tier-appropriate subset is visible to your role
    result = await c.call_tool("whoami", {})  # always a good first call after connecting
```

## Tool inventory (by area)

| Area | Tools | Notes |
|---|---|---|
| Auth / self | `whoami` | Returns your current subject, client id, granted roles, and token expiry. Always call this first after connecting to learn what you're allowed to see/do. Requires at least `mcp-user`. |
| Deploy | `deploy_promote(node, sha?, confirm=true)` | Dispatches the Promote GitHub workflow to deploy node (`spark`/`fermi`/`oppy`/`shannon`). Requires **mcp-developer**-or-higher + `confirm=true` + server writes enabled + `MCP_GITHUB_DEPLOY_TOKEN` configured. Empty `sha` deploys the main tip per the node's mode; a 40-hex `sha` deploys that exact commit. It *starts* a deploy — watch `gh run list --workflow promote.yml` or the gitops tools for completion. The GitHub PAT behind it is Actions-write-only (can start deploys, cannot touch code). Humans should deploy via their own login (`/login` or device flow) for per-person audit; the OpenHands machine token is developer tier. Rollback/cutover stay operator-only. |
| Release deploy | `deploy_release(tag, scope, confirm=true)` | Dispatches the Release deploy workflow (`release-deploy.yml`) to roll a tagged GitHub Release out to hosts — `scope` is `all` (spark → fermi → oppy → shannon, fail-stop with per-node rollback) or a single node name. Tag must be `vX.Y.Z` (optional prerelease suffix), exist, and be an ancestor of `main`. Same auth requirements as `deploy_promote` (**mcp-developer**-or-higher + `confirm=true` + writes enabled + `MCP_GITHUB_DEPLOY_TOKEN`). It *starts* the rollout — watch `gh run list --workflow release-deploy.yml`. Roll back = re-run with an older tag. Contract: docs/ci-dag-deployment.md. |
| Host converge | `mgmt_converge(node, tags?, check?, confirm=true)` | Dispatches the `mgmt-converge.yml` workflow — the Ansible management converge (access baseline, gateway/node stacks, monitoring) runs on the shannon-ci runner over the SSH mesh. `node` is `all`/`spark`/`fermi`/`oppy`/`shannon`; `tags` narrows to `access`/`gateway`/`stack`/`monitoring`; `check=true` is a `--check` dry run. Requires **mcp-operator**-or-higher (raised from developer 2027-01 — host state changes are operator actions) + `confirm=true` + writes enabled + `MCP_GITHUB_DEPLOY_TOKEN`. Watch: `gh run list --workflow mgmt-converge.yml`. This is the web-only host-management path — no terminal access needed. Caveats: runner vault passphrase is a sentinel, so secret-bearing tasks (gateway `.env`) skip by design. All four mesh nodes pass check-mode converges from the runner (verified 2027-01-01); fermi is dialed over IPv4 (`192.168.0.148`, `AddressFamily inet`) because its ADM sshd refuses the link-local IPv6 path. Bootstrap (sudo-prompt) stays workstation-only. Details: docs/ansible-central-management.md. |
| Vault | `vault_health`, `vault_list_secrets(path="secret/")`, `vault_read_secret(path)`, `vault_write_secret(path, data_json)` | KV v2, raft backend. `vault_read_secret`/`vault_write_secret` require the **admin** tier; listing only needs operator-or-higher. Write tool additionally requires server-side writes enabled (no per-call confirm flag). |
| Portainer CE | `portainer_endpoints`, `portainer_containers(endpoint_id?)`, `portainer_container_logs(container_id, tail_lines)`, `portainer_container_action(container_id, action, confirm=true)` | Omit endpoint_id for shannon's local Docker; actions: start/stop/restart/remove — require **operator**-or-higher tier AND `confirm=true` AND server-side writes enabled. |
| Portainer GitOps | `gitops_sources()`, `gitops_workflows(name?)`, `gitops_workflow(id)` | Read-only view of the CI DAG deploy pipeline: repo sources (sync health), per-host workflows with layered source/artifact/target status + tracked ref/hash per file. Debugging order + cutover contract: see the `lab-gitops` skill. |
| authentik | `authentik_users(limit=50..200)`, `authentik_apps()`, `authentik_outposts()` | Read-only directory queries; internal API base auto-adapts (`/api/v3` on authentik 2026.x, `/if/v2` on older). Operator-or-higher. |
| UPSNap | `upsnap_devices()`, `upsnap_ports()`, `upsnap_power_action(device_id, action, confirm=true)` | Power actions guarded (writes flag + confirm); the execute-command API path is best-guess — verify against a real device before relying on it. Login quirk: PocketBase body field must be exactly `identity`. Requires **operator**-or-higher tier for all three tools. |
| Nginx Proxy Manager | `npm_hosts()`, `npm_proxies()`, `npm_certificates()`, `npm_redirections()` | Read-only views of the gateway's proxy config at :81/:443 via `/api/nginx/*` endpoints (bare JSON arrays). Requires **operator**-or-higher tier; on shannon `NPM_API_TOKEN` is already configured so all four return live data. If it ever needs re-minting: v2.15 has no tokens UI section — mint via API (`POST /api/tokens` then `GET /api/tokens?expiry=365d&scope=user`). ⚠️ A missing `/api/` prefix returns HTTP 200 with an HTML SPA page, not a real error — if output looks like `<html>`, suspect URL construction first. |
| Prometheus | `promql_query(promql, time_iso8601?)`, `promql_query_range(promql, start?, end?, step_seconds=300)`, `prometheus_targets()`, `prometheus_rules()` | v3 HTTP API at :9090; range query defaults to last hour UTC. Operator-or-higher. |
| Escape hatch | `lab_http_get(base_url, path, token_header_value?)` | Read-only GET to any LAN service (MinIO fermi .148:9000, MLflow :5000, FiftyOne :5151, vLLM spark .163:8000, Triton on spark — opt-in profile, usually not running). Server sends your header verbatim; you supply the credential value per call — nothing is stored server-side. Operator-or-higher. |

## Roles quick reference

- **mcp-user** — `whoami` and `deploy_group_status` (read-only view of both deploy gates). Granted as the base tier to everyone who can authenticate successfully (for LDAP login, that means membership in a tier group — see the gate note above).
- **mcp-developer** — adds `deploy_promote` and `deploy_release`: can trigger node deployments and fleet release rollouts (via a least-privilege Actions-only GitHub token) but has NO operator/admin powers. This is the developer/agent deploy tier (pilot 2026-12-19); group `mcp-developers`.
- **mcp-operator** — everything in the table above except Vault read/write secret tools, **including `mgmt_converge`** (raised from developer 2027-01 — Ansible converges change host state fleet-wide). This is the intended default for day-to-day service inspection and (when writes are enabled) container/power actions.
- **mcp-admin** — adds `vault_read_secret` / `vault_write_secret`. Treat this like root-equivalent access: use it sparingly, prefer operator-tier tokens wherever possible.

Tools you don't have permission for aren't listed or callable at all from your client's perspective ("Unknown tool") — there's no way to probe whether they exist by trying them. See [docs/mcp-auth-model.md](../../../docs/mcp-auth-model.md) for how roles get assigned (static token suffix vs. LDAP group membership).

> **Deploy authorization has a second, GitHub-side gate.** All three dispatch workflows (`promote.yml`, `release-deploy.yml`, `mgmt-converge.yml`) run a `deploy-group-preflight` job first that refuses the dispatch unless the dispatching account is in **`deployments/deploy-group.txt` on `main`** (the MCP deploy token's account must be listed). Membership changes are a PR touching only that file; `deploy_group_status()` reports both gates. Policy: [docs/deploy-group.md](../../../docs/deploy-group.md).

## Safety model

- **Read-only by default.** The container runs with `MCP_ALLOW_WRITES=0`. Every mutating tool raises a `PermissionError` whose message explains exactly what is missing, unless the required conditions hold:
  - All write tools need the operator to have started the server with `MCP_ALLOW_WRITES=1` (server-side policy), AND
  - Portainer actions and UPSNap power actions additionally require you to pass `confirm=true` in that call's arguments (per-call intent).
- Never assume writes are enabled — read the PermissionError text; it names the action and which condition failed. Ask the operator to flip the flag if genuinely needed.
- Secrets returned by `vault_read_secret` or Portainer logs may contain credentials; do not echo them into chat, commits, or other services.

## Operational notes

- Server runs as container `lab_mcp` inside shannon's Colima Docker stack (`~/gateway-stack/`, repo copy at `hosts/shannon/docker-compose.yml`). Redeploy path: CI — any shannon promote rebuilds the image when `mcp/` changed (`ci/images.manifest`) and force-pulls `:v1`. `hosts/shannon/deploy-mcp.sh` is break-glass only (builds on-host; its smoke tests intentionally trip the `LabMCPBreakGlassAuth` alert).
- Backend credential wiring lives in `~/gateway-stack/.env` on shannon (VAULT_TOKEN, PORTAINER_API_KEY / USERNAME+PASSWORD, AUTHENTIK_API_TOKEN, UPSNAP_SUPERUSER_EMAIL/PASSWORD). If a tool returns "missing backend credential", the operator must set that var and restart the container — you cannot fix it from the client side.
- Tools return HTTP status + parsed JSON (truncated to ~20 KB) as text; treat non-2xx payloads as error context, not data.
