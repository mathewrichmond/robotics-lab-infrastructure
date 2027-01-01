# lab-mcp-server

Canonical MCP (Model Context Protocol) endpoint for the robotics-lab gateway on **shannon** (`192.168.0.15`).
One server exposes every LAN service as MCP tools so any host — VS Code Copilot, Claude Desktop, OpenHands, robots — can use Vault / Portainer CE / authentik / UPSnap / Prometheus over HTTP without SSH-ing into shannon.

- Endpoint: `http://shannon.local:9100/mcp` (streamable-HTTP transport)
- Liveness: `http://shannon.local:9100/health` (unauthenticated JSON — status, version, auth mode, writes_enabled, uptime) and Prometheus scrape at `http://shannon.local:9100/metrics` (includes `lab_mcp_up` / `lab_mcp_info{version=...}`).
- Auth: role-based bearer tokens (`mcp-user` / `mcp-developer` / `mcp-operator` / `mcp-admin`, cumulative ladder) — either a static per-role token from `MCP_AUTH_TOKEN`, a real user/password login against authentik's LDAP outpost via `POST http://shannon.local:9100/login`, or an authentik OAuth2 access token (introspection, when `LAB_MCP_OAUTH_CLIENT_ID/SECRET` are set). See [../docs/mcp-auth-model.md](../docs/mcp-auth-model.md) for the full matrix.
- Writes: **enabled in production** (`MCP_ALLOW_WRITES=1` in shannon's env). Destructive tools still require BOTH a sufficient role tier AND per-call `confirm=true`; the server refuses writes in dev mode (default placeholder token) regardless of the flag.

## Tools (role shown is the minimum required; higher tiers always include lower ones' access)

| Area | Tools | Min role |
|---|---|---|
| Auth / self | `whoami` — current subject, roles, token expiry | mcp-user |
| Auth / self | `deploy_group_status` — read-only view of BOTH deploy authorization gates (your MCP tier grants per capability + whether the GitHub deploy-token account is in `deployments/deploy-group.txt` on `main`) | mcp-user |
| Deploy | `deploy_promote(node, sha?, confirm)` — dispatches the Promote workflow (GitHub `workflow_dispatch`) to deploy a node; guarded: developer+ AND `confirm=true` AND writes enabled AND `MCP_GITHUB_DEPLOY_TOKEN` set. `sha` = optional 40-hex target; empty = deploy the `main` tip per the node's mode. | mcp-developer |
| Deploy | `deploy_release(tag, scope, confirm)` — dispatches the Release deploy workflow; `scope` = `all` (spark → fermi → oppy → shannon) or one node; guarded same as `deploy_promote`. | mcp-developer |
| Host management | `mgmt_converge(node, tags?, check?, confirm)` — dispatches the `mgmt-converge.yml` Ansible management converge; guarded: **operator+** AND `confirm=true` AND writes enabled AND `MCP_GITHUB_DEPLOY_TOKEN` set (raised from developer 2027-01 — it changes host state fleet-wide). | mcp-operator |
| Vault | `vault_health`, `vault_list_secrets` | mcp-operator |
| Vault | `vault_read_secret`, `vault_write_secret` (write also needs writes enabled) | **mcp-admin** |
| Portainer CE | `portainer_endpoints`, `portainer_containers`, `portainer_container_logs`; `portainer_container_action` (guarded: operator+ AND `confirm=true` AND writes enabled) | mcp-operator |
| GitOps | `gitops_sources`, `gitops_workflows`, `gitops_workflow` — Portainer stack sources + workflow run state (secrets never included) | mcp-operator |
| authentik | `authentik_users`, `authentik_apps`, `authentik_outposts` | mcp-operator |
| UPSNap | `upsnap_devices`, `upsnap_ports`, `upsnap_power_action` (guarded) | mcp-operator |
| Nginx Proxy Manager | `npm_hosts`, `npm_proxies`, `npm_certificates`, `npm_redirections` — read-only via `/api/nginx/*`; also needs server-side `NPM_API_TOKEN` set by the operator, otherwise returns a setup-instructions error object (on shannon it's already configured) | mcp-operator |
| Prometheus | `promql_query`, `promql_query_range`, `prometheus_targets`, `prometheus_rules` | mcp-operator |
| Escape hatch | `lab_http_get` — GET any JSON endpoint on the lab LAN with an optional auth header | mcp-operator |

Tools above your tier are invisible to you entirely (reported as "Unknown tool"), so there's no way to probe for their existence.

## Configuration (env vars, all optional unless noted)

| Var | Default | Purpose |
|---|---|---|
| `MCP_AUTH_TOKEN` | dev placeholder | Static bearer token(s), comma-separated; each entry is either a bare token (defaults to `MCP_STATIC_ROLE` tier) or `<token>=<role>` where role ∈ {mcp-user, mcp-developer, mcp-operator, mcp-admin}. **Must be set in production.** |
| `MCP_STATIC_ROLE` | `mcp-admin` | Role assigned to bare tokens without an explicit `=<role>` suffix. |
| `MCP_ALLOW_WRITES` | unset (=off) | `"1"` enables guarded write tools (role tier AND per-call `confirm=true` still required; always off in dev mode). Set in production. |
| `VAULT_BASE_URL` / `VAULT_TOKEN` | `http://shannon.local:8200` | Vault API + KV read token |
| `PORTAINER_BASE_URL`, `PORTAINER_API_KEY` or `PORTAINER_USERNAME`/`PORTAINER_PASSWORD` | `http://shannon.local:9000` | Portainer CE (API key preferred; user/pass → JWT fallback via `/api/auth`) |
| `AUTHENTIK_BASE_URL` / `AUTHENTIK_API_TOKEN` | `http://shannon.local:9002` | authentik internal API v2 bearer token |
| `UPSNAP_BASE_URL`, `UPSNAP_SUPERUSER_EMAIL`/`_PASSWORD` | `http://192.168.0.15:8090` | UPSnap PocketBase login (`identity`+`password`) then records API |
| `NPM_BASE_URL` / `NPM_API_TOKEN` | `http://shannon.local:81` | Nginx Proxy Manager read-only config tools (`/api/nginx/*`). Token is minted via API (v2.15 has no tokens UI section): `POST /api/tokens {identity,secret}` → short JWT, then `GET /api/tokens?expiry=365d&scope=user`. Until set, npm_* tools return a setup-instructions error object instead of live data. ⚠️ A missing `/api/` prefix returns HTTP 200 with an HTML SPA page rather than an error — if output looks like `<html>`, suspect URL construction first. |
| `PROMETHEUS_BASE_URL` | `http://shannon.local:9090` | Prometheus HTTP API |
| `LDAP_BASE_URL`, `AUTHENTIK_LDAP_TOKEN` | unset (=login disabled) | Enables real user/password login via authentik's LDAP outpost (`POST /login`). Without these, only static tokens work. Group→role mapping via `MCP_GROUP_USER`/`MCP_GROUP_DEVELOPER`/`MCP_GROUP_OPERATOR`/`MCP_GROUP_ADMIN` (tier is cumulative: admin ⊃ operator ⊃ developer ⊃ user). |
| `MCP_ROLE_DEVELOPER` | `mcp-developer` | Name of the developer tier (deploy-only, pilot for developer permissions). |
| `MCP_GROUP_DEVELOPER` | `mcp-developers` | authentik/LDAP group granting the developer tier (must also be added to the "MCP LDAP Access — Allow MCP Tier Groups" policy). |
| `MCP_GITHUB_DEPLOY_TOKEN` | unset (=deploy disabled) | Fine-grained PAT scoped to this repo with **Actions: read/write only** (can dispatch workflows; no contents/admin). Vault: `secret/lab-mcp-github-deploy`. `deploy_promote` refuses without it. |
| `LAB_MCP_GITHUB_REPO` | `mathewrichmond/robotics-lab-infrastructure` | Repo whose Promote workflow `deploy_promote` dispatches. |
| `LAB_MCP_GITHUB_WORKFLOW` | `promote.yml` | Workflow file name to dispatch. |
| `LAB_MCP_GITHUB_API` | `https://api.github.com` | GitHub API base (override for testing). |
| `LAB_MCP_DEPLOY_GROUP_PATH` | `deployments/deploy-group.txt` | Repo path of the deploy-group allowlist that `deploy_group_status` reads from `main` (same file the workflow preflight enforces — see `../docs/deploy-group.md`). |
| `LAB_MCP_OAUTH_CLIENT_ID` / `LAB_MCP_OAUTH_CLIENT_SECRET` | unset (=introspection disabled) | authentik OAuth2 client credentials for introspecting client-supplied access tokens (roles from token groups). |
| `LAB_MCP_SESSION_TTL` | `28800` (~8h) | Lifetime of session tokens issued by `/login`. |
| `LAB_MCP_HOST` / `LAB_MCP_PORT` | `0.0.0.0` / `9100` | Bind address (host networking on shannon) |
| `LAB_MCP_TLS_VERIFY` | `false` | Verify TLS certs when calling HTTPS backends. Only relevant if a backend moves to `https://` with a public cert; lab backends are LAN HTTP. |
| `LAB_MCP_VAULT_TOKEN_RENEW` (+`_EVERY`/`_LEASE`) | `1` / 3d / 30d | Background thread renews the Vault token before its TTL expires. |
| `LAB_MCP_HTTP_TIMEOUT` | `20` | Per-request timeout (seconds) to backend services. |

## Run locally (dev)

```bash
python3 -m venv .venv && . .venv/bin/activate
pip install -e ".[test]"
MCP_AUTH_TOKEN=dev-token lab-mcp-server   # listens on :9100/mcp, no auth if token left at placeholder
```

Run the test suite (unit + auth + tool integration tests against mocked backends — no lab services needed):

```bash
pip install -e ".[test]"
pytest        # from this directory (config lives in pyproject.toml); or: pytest mcp/tests from repo root
```

CI runs the same suite on every PR (`.github/workflows/ci-pr-validate.yml` → `mcp-tests` job). See [../docs/mcp-release.md](../docs/mcp-release.md) for the versioning/release flow.

Smoke test from any host with the fastmcp CLI:

```bash
fastmcp list http://shannon.local:9100/mcp --auth "<token>"
fastmcp call http://shannon.local:9100/mcp vault_health --auth "<token>"
```

## Docker / compose

Built by `Dockerfile` (python 3.12-slim, multi-arch). Wired into shannon's Colima stack as service `lab_mcp` in [`../hosts/shannon/docker-compose.yml`](../hosts/shannon/docker-compose.yml) — see that file for the full env block and the note about keeping `/Users/labadmin/gateway-stack/` in sync with this repo copy.
