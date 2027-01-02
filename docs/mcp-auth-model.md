# MCP Server — Authentication & Role Model

**Last verified against live deployment on 2026-12-17** (P0–P1.2 complete: OAuth2 introspection, device-flow helper, static-token deprecation — all exercised end-to-end; LDAP login + role gating + admin-gated Vault reads verified 2026-09-18)
<!-- Sources checked: /Users/labadmin/mcp/mcp_server.py (~1040 lines), ~/gateway-stack/docker-compose.yml lab_mcp block, ~/gateway-stack/.env -->

The `lab-mcp-server` (`http://shannon.local:9100/mcp`) exposes the gateway's core services as MCP tools for AI agents and scripts on any LAN host. This document describes **how authentication works**, **what each role can do**, and **the setup steps an operator must complete once per environment**. Read this before wiring a new client or granting access to another person.

---

## Two-layer auth model

There are two independent layers; both must be satisfied in sequence for a tool call to succeed:

| Layer | What it checks | Where enforced |
|---|---|---|
| 1. Identity (who are you?) | A valid credential — either an authentik OAuth2 access token (machine client_credentials or human device_code; P1.1), a static bearer token, or a session minted via `POST /login` from real LDAP/authentik credentials | FastMCP's built-in auth middleware on the `/mcp` route + our custom `LabAuthProvider.verify_token()` |
| Layer 2. Authorization (what may you do?) | The caller's role tier (`mcp-user` ⊂ `mcp-developer` ⊂ `mcp-operator` ⊂ `mcp-admin`) is sufficient for each specific tool being called | Per-tool gate: `@mcp.tool(auth=_gate(ROLE_X))`, backed by FastMCP's `require_roles(...)` helper |

A request that fails Layer 1 gets HTTP **401** before any tool logic runs. A request that passes Layer 1 but whose token lacks a required role never even *sees* the tool — FastMCP hides tools gated above your tier from `tools/list` and returns **"Unknown tool"** if you try to call one directly (verified live). This means an operator-tier client cannot probe which admin-only tools exist, unlike a naive "forbidden" response.

---

## Roles matrix

Roles are **cumulative**: every higher tier implicitly carries all lower tiers' permissions (`mcp-admin` ⊃ `mcp-operator` ⊃ `mcp-developer` ⊃ `mcp-user`). The gate on each tool is set at exactly the highest tier it needs; there is no per-tool allowlist beyond that single check.

| Tool | Gate | mcp-user | mcp-developer | mcp-operator | mcp-admin |
|---|---|:--:|:--:|:--:|:--:|
| `whoami` | `ROLE_USER` | ✅ | ✅ | ✅ | ✅ |
| `deploy_group_status` | `ROLE_USER` (read-only; reads the `deployments/deploy-group.txt` allowlist from `main`) | ✅ | ✅ | ✅ | ✅ |
| `deploy_promote(node, sha?, confirm)` | **ROLE_DEVELOPER** + confirm + writes flag + `MCP_GITHUB_DEPLOY_TOKEN` | ❌ hidden | ✅* | ✅* | ✅* |
| `deploy_release(tag, scope, confirm)` | **ROLE_DEVELOPER** + confirm + writes flag + `MCP_GITHUB_DEPLOY_TOKEN` | ❌ hidden | ✅* | ✅* | ✅* |
| `vault_health`, `vault_list_secrets` | none (auth only, **intentionally** ungated so any authenticated caller can see what exists) | ✅ | ✅ | ✅ | ✅ |

> Note: listing secret *paths* at base tier is a deliberate design choice — it lets agents discover what's available while the actual values stay admin-only. If you'd rather hide paths from non-admins too, change both tools to `_gate(ROLE_ADMIN)`.
| `portainer_endpoints`, `portainer_containers`, `portainer_container_logs` | none | ✅ | ✅ | ✅ | ✅ |
| `authentik_users/apps/outposts` | none | ✅ | ✅ | ✅ | ✅ |
| `upsnap_devices`, `upsnap_ports` | none | ✅ | ✅ | ✅ | ✅ |
| `promql_query(_range)`, `prometheus_targets/rules` | none | ✅ | ✅ | ✅ | ✅ |
| `mgmt_converge(node, tags?, check?, confirm)` | **ROLE_OPERATOR** (raised from developer 2027-01) + confirm + writes flag + `MCP_GITHUB_DEPLOY_TOKEN` | ❌ hidden | ❌ hidden | ✅* | ✅* |
| `lab_http_get` (escape hatch, read-only GETs) | none | ✅ | ✅ | ✅ | ✅ |
| `vault_read_secret(path)` | **ROLE_ADMIN** | ❌ hidden | ❌ hidden | ❌ hidden | ✅ |
| `vault_write_secret(path, data_json)` | ROLE_ADMIN + writes flag | ❌ | ❌ | ❌ | ✅* |
| `portainer_container_action(...)` | **ROLE_OPERATOR** + confirm + writes flag | ❌ hidden | ❌ hidden | ✅* | ✅* |
| `upsnap_power_action(device_id, action, ...)` | **ROLE_OPERATOR** + confirm + writes flag | ❌ hidden | ❌ hidden | ✅* | ✅* |
| `npm_hosts`, `npm_proxies`, `npm_certificates`, `npm_redirections` | **ROLE_OPERATOR** (+ needs `NPM_API_TOKEN`) | ❌ hidden | ❌ hidden | ✅† | ✅† |

\* "✅*" = passes the role gate; mutating tools are additionally subject to the server writes flag (`MCP_ALLOW_WRITES=1` in production) and/or a per-call `confirm=true`. See [Safety model](#safety-model).
† "✅†" = passes the role gate **and returns live data on shannon** — `NPM_API_TOKEN` is configured in `.env` (365-day token minted 2026-09-18, valid until ~2027-09-18; re-mint procedure below if it ever expires). Until such a token exists, these tools return setup instructions instead of data. All four verified end-to-end via MCP on 2026-09-18.

Role names are configurable via env vars (`MCP_ROLE_USER`, `MCP_ROLE_DEVELOPER`, `MCP_ROLE_OPERATOR`, `MCP_ROLE_ADMIN`) with defaults `mcp-user` / `mcp-developer` / `mcp-operator` / `mcp-admin`; changing them requires updating every client's expectations accordingly.

The **developer tier** (added 2026-12-19, the pilot for developer-only permissions) exists so a developer — human or agent — can *ship* (`deploy_promote`, `deploy_release`) without being able to touch Vault secrets, mutate containers, or cut over GitOps. Its deploy capability is bounded further by the GitHub credential it uses: `MCP_GITHUB_DEPLOY_TOKEN` is a fine-grained PAT scoped to this repo with **Actions: read/write only** — it can dispatch the Promote/Release-deploy workflows and nothing else (no contents, no admin, no secrets).

> **Two-gate deploy authorization (added 2027-01).** The MCP role tier is only the *first* gate. All three dispatch workflows (`promote.yml`, `release-deploy.yml`, `mgmt-converge.yml`) also run a `deploy-group-preflight` job that refuses the dispatch unless `github.actor` (the account the dispatch token belongs to — `mathewrichmond` when going through MCP) is listed in **`deployments/deploy-group.txt` on `main`**. The allowlist lives on the default branch so a dispatch can never self-authorize by editing the file in the same change. `mgmt_converge` sits at the **operator** tier (not developer): it can change host state fleet-wide, so it matches the operator tools (`portainer_container_action`, UPS power). Query both gates at once with `deploy_group_status()`. Policy + membership procedure: [docs/deploy-group.md](deploy-group.md).

---

## How credentials map to roles

### Option A: Static bearer tokens (break-glass only — deprecated for regular use)

Set in `~/gateway-stack/.env`:

```
MCP_AUTH_TOKEN=<token1>[,<token2>=<role>,...]
```

- An entry **without** an explicit role defaults to the highest tier (`mcp-admin`) — this is intentional backward-compatibility so existing clients keep working unchanged after auth was added.
- An entry with an explicit role gets exactly that tier (and everything below it).
- **Live layout on shannon (updated 2026-12-17, P1.2 complete):** `MCP_AUTH_TOKEN` carries exactly **one** entry — the break-glass admin token (explicit `=mcp-admin`). All migrated per-consumer entries were removed in P1.2 step 4; OpenHands uses its dedicated `lab-mcp-openhands` OAuth2 client and humans use device-flow tokens via `scripts/lab-mcp-device-login.py`. History: on 2026-12-17 the previous admin token was **rotated after it leaked publicly** through OpenHands' unauthenticated `GET /api/settings` (which echoes the MCP `api_key`); the OpenHands login gate (authentik OIDC outpost) that closes the leak vector was deployed and verified end-to-end the same day — see [P0.2 — OpenHands SSO gate](#2026-12-17-p02--openhands-sso-gate-authentik-oidc-outpost) below.
- Unknown/typo'd role names fail closed to base tier only and log a warning at startup rather than guessing admin.
- **Usage is not silent (P2, 2026-12-18):** every successful auth increments `lab_mcp_auth_total` exposed at `GET /metrics` (no auth); Prometheus alert `LabMCPBreakGlassAuth` fires on any static-token use in a 15m window — see the P2 step-1 section below.

### Option B: Real user/password login via LDAP/authentik (human fallback; canonical human path is the OAuth2 device flow — see below and the device-flow helper `scripts/lab-mcp-device-login.py`)

The server exposes **two extra HTTP routes** alongside `/mcp`:

| Route | Method | Purpose |
|---|---|---|
| `/login` | POST | Body: `{"username": "...", "password": "..."}` → verifies against the goauthentik LDAP outpost (`LDAP_BASE_URL`, default `http://localhost:389`) using simple bind + group search, then mints an opaque session token valid for `LAB_MCP_SESSION_TTL` seconds (default 28800 = 8h). Response includes `{token, subject, roles, expires_at}`. Bad credentials and unreachable-LDAP both return a uniform **401** to avoid user enumeration. |
| `/whoami` (HTTP route) / `whoami` (MCP tool) | GET / tools/call | Echoes the current caller's subject + granted roles — call this first after logging in to confirm what you got. |

Role assignment comes from **group membership**, not per-user config:

| authentik group name (env-overridable) | Grants tier |
|---|---|
| `mcp-users` (`MCP_GROUP_USER`) | mcp-user |
| `mcp-developers` (`MCP_GROUP_DEVELOPER`) | mcp-developer (+ user) — deploy-only tier |
| `mcp-operators` (`MCP_GROUP_OPERATOR`) | mcp-operator (+ developer + user) |
| `lab-admins`, `mcp-admins` (`MCP_GROUP_ADMIN`) | mcp-admin (+ operator + developer + user) |

**Current real state of the directory (updated 2026-12-19, developer-role pilot):** MCP-relevant groups in goauthentik are **`lab-admins`** (members `labadmin`, `akadmin` — `matr` moved out to `mcp-developers` as the pilot developer), **`mcp-developers`** (member `matr`), **`mcp-operators`** (member `mcp-tier-test2`), and the base/placeholder **`mcp-users`** (empty). `mcp-admins` is configured in `.env` (`MCP_GROUP_ADMIN=lab-admins,mcp-admins`) but is currently empty. Tier split today: `lab-admins` → full `mcp-admin`; `mcp-operators` → `mcp-operator`; `mcp-developers` → `mcp-developer` (read + `deploy_promote` only); everyone else who can bind → base `mcp-user`. Grant deploy ability by adding a user to `mcp-developers` (Directory → Groups) — no code change or rebuild needed. `labadmin`/`akadmin` are deliberately NOT in developer groups (admin is cumulative and already covers deploy).

> ⚠️ **LDAP outpost app-access gate (verified 2026-12-17, P1):** the goauthentik LDAP outpost does not just check the password — every bind is also gated on **access to the `ldap-service` application** (see the P1 section below). A user with a valid password but *no* `ldap-service` app access is denied with LDAP code 50 (`insufficientAccessRights`), which `lab_mcp` surfaces as a uniform 401 "LDAP bind failed". This is why "can log in but gets 50" is a *policy* problem, not a credential problem.

> ⚠️ **LDAP cache gotcha (verified 2026-09-18; superseded detail 2026-12):** goauthentik's LDAP provider runs with cached search mode; new group memberships do NOT appear via LDAP until the cache is refreshed. The fix that works is **`docker restart ldap_outpost`** — the Go outpost process holds the in-memory object cache, and restarting `authentik_server` alone does not clear it (the 2026-09-18 note suggesting `authentik_server` was the fix was wrong; restart the *outpost*). If a user "can log in but has no roles", check this first before suspecting the mapping code.

A user who is a member of none of these groups still gets the base `mcp-user` tier on successful login — this keeps "can authenticate" and "has any MCP access at all" decoupled, so you can grant read-only visibility broadly without accidentally granting write capability. If group lookup itself fails (e.g., wrong search base DN), the server logs a warning but still grants base tier rather than denying outright.

Matching details: membership is checked by reading each matched user entry's **`memberOf`** attribute and substring-matching it against every configured group name (case-insensitive). Note that in this environment the installed `ldap3` build has a broken high-level Entry API (`entry.dn`, `.attributes_for_read_only` raise errors); the code therefore reads raw results from `conn.response` directly — do not "simplify" this back to the Entry API without re-testing.

---

## NPM API & token setup (one-time operator step)

The four `npm_*` tools call Nginx Proxy Manager's REST API (`NPM_BASE_URL`, default in code is `http://shannon.local:81`; shannon's `.env` sets it to `http://localhost:81` — both resolve correctly from inside the Colima VM since `lab_mcp` runs with host networking there). Unlike Vault/Portainer/authentik, **no shared admin credential exists for NPM** — it uses per-user JWT tokens minted through its own API. A 365-day token was configured on 2026-09-18 and lives as `NPM_API_TOKEN=` in `~/gateway-stack/.env`.

### Real API shape (verified live against v2.15.1)

- All read endpoints are under `/api/...` and return a **bare JSON array** (not wrapped in `{results: [...]}`):
  - `GET /api/nginx/proxy-hosts`, `GET /api/nginx/redirection-hosts`, `GET /api/nginx/certificates`
- ⚠️ Hitting the same path *without* the `/api/` prefix returns HTTP 200 with NPM's HTML SPA page instead of an error — this was exactly how a missing-prefix bug silently produced "HTML instead of JSON" responses through MCP before being caught on 2026-09-18. If you ever see tool output that looks like `<html>...`, suspect URL construction, not auth.
- Field shapes used by the tools: host name is derived from the `domain_names` list (not a single `name` field); certificate expiry lives in `expires_on`; redirection targets may be either a plain string or a `{host, port}` object (both tolerated).

### Re-minting a token when it expires (~2027-09-18)

> ⚠️ **As of 2026-12-22 the API is returning errors again** — but this time the
> cause is NOT an expired token: NPM's MySQL `user` table lost its admin row in
> the 2026-12-21 control-plane wipe, so login and every authed read fail until
> the operator restores the row. Full diagnosis + recovery:
> [`remote-ops-runbook.md`](remote-ops-runbook.md) §"NPM API outage". The
> re-mint flow below only works once that's fixed (and if the restored user id
> matches, the existing token may simply start working again).

NPM has **no "Settings → Tokens" UI section** — tokens are minted via two API calls with your NPM account password (a separate credential store from authentik/LDAP):

```bash
# 1. Short-lived JWT for establishing identity
SHORT=$(curl -s http://localhost:81/api/tokens \
  -H 'Content-Type: application/json' \
  -d '{"identity":"you@robotics-lab.org","secret":"<npm-password>"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')

# 2. Exchange it for a long-lived token, then save into .env
LONG=$(curl -s "http://localhost:81/api/tokens?expiry=365d&scope=user" -H "Authorization: Bearer $SHORT" | python3 -c 'import sys,json;print(json.load(sys.stdin)[0]["token"])')
echo "NPM_API_TOKEN=$LONG"   # replace the existing line in ~/gateway-stack/.env (keep exactly one)
```

Then restart the container so it picks up the new env value: `cd ~/gateway-stack && export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"; docker-compose up -d --force-recreate lab_mcp`.

After this, operator-tier and admin-tier callers get live data; user-tier callers still can't see these tools at all (role gate).

---

## Safety model

- **Writes are enabled in production but triple-gated.** Since the 0.2.0 hardening pass, shannon runs with `MCP_ALLOW_WRITES=1`; every mutating tool (`vault_write_secret`, `portainer_container_action`, `upsnap_power_action`) still requires ALL of: sufficient role tier **AND** the server writes flag **AND** (for destructive actions) per-call `confirm=true`. Any missing condition raises a `PermissionError` naming the exact condition.
- **Dev mode is always read-only.** When `MCP_AUTH_TOKEN` is still the dev placeholder, writes are hard-refused regardless of the flag, and `/health` reports `writes_enabled: false` — a dev container can never advertise write capability it doesn't have.
- Role gating does not weaken this: passing the role check for a write tool only gets you to the next guardrail; it never bypasses `MCP_ALLOW_WRITES` or the confirm requirement.
- Secrets returned by any read tool may contain credentials; do not echo them into chat logs, commits, or other services.

---

## Client configuration examples (updated)

VS Code / Copilot MCP settings JSON (`~/.copilot/mcp.json`). Static bearer form is **deprecated** (static entries removed from `MCP_AUTH_TOKEN` in P1.2 step 4; only break-glass remains). The sanctioned form is headerless — humans mint a per-user OAuth2 token with `scripts/lab-mcp-device-login.py` (device flow, see step-5 section) and paste it into the header when needed:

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

(To re-attach a token for a given session, add `"headers": { "Authorization": "Bearer <device-flow token>" }`; access tokens are valid ~1h.)

Python fastmcp v4 client using a **logged-in session** instead of a static token:

```python
import httpx, json
from fastmcp import Client

# Step 1: log in with real credentials to get a scoped session token.
r = httpx.post("http://shannon.local:9100/login",
               json={"username": "you", "password": "..."}, timeout=30)
session_token = r.json()["token"]          # valid for LAB_MCP_SESSION_TTL seconds
print(r.json())                            # also shows subject + roles granted

# Step 2: use it exactly like any bearer token from here on out.
async with Client("http://shannon.local:9100/mcp", auth=session_token) as c:
    tools = await c.list_tools()           # only the tier-appropriate subset is visible
    result = await c.call_tool("whoami", {})
```

---

## Operational notes (unchanged, plus new items)

- Server runs as container `lab_mcp` inside shannon's Colima Docker stack (`~/gateway-stack/`). Redeploy after code or env changes: `cd ~/gateway-stack && export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"; docker-compose build lab_mcp && docker-compose up -d --force-recreate lab_mcp`.
- **Vault KV v2 path handling:** all secrets in this lab live under a KV v2 mount (`secret/`), whose API paths include a `/data/` segment. Both `vault_read_secret` and `vault_write_secret` accept either form: passing `secret/foo` (or `v1/secret/foo`) is transparently rewritten to `v1/secret/data/foo`, while an explicit `.../data/...` path is passed through unchanged. Verified live against `secret/mcp-selftest`.
- Backend credential wiring lives in `~/gateway-stack/.env` on shannon. New vars added for this feature set: `NPM_BASE_URL`, `NPM_API_TOKEN`, `LDAP_BASE_URL`, plus the group-mapping trio `MCP_GROUP_USER` / `MCP_GROUP_OPERATOR` / `MCP_GROUP_ADMIN` (all with sensible defaults already wired into the compose file — only need to be overridden if you move services or rename groups).
- The source of truth for user identity is authentik/LDAP, not a parallel credential store inside the MCP server itself — there are no per-user passwords stored or checked by `mcp_server.py`; it always defers to the LDAP outpost via simple bind + group search. Bind DN format that works against this goauthentik outpost: `cn=<local_part>,ou=users,dc=lab,dc=local`.

### 2026-12-17 (access-unification P0)

- **authentik tools live again.** `AUTHENTIK_API_TOKEN` was missing from `.env` (tools returned setup instructions). Reset the `akadmin` password via the authentik container's Django shell, stored the new one in Vault at `secret/authentik-admin`, and minted an API-intent `Token` (identifier `lab-mcp directory tools`, 90-day expiry, valid to 2027-03-17) — written to `.env`, never committed/printed.
- **Internal API moved.** authentik 2026.8.2 serves the internal API under `/api/v3/` (`core/users/`, `core/applications/`, `outposts/instances/`); `/if/v2` now 404s. `mcp_server.py` auto-adapts (probes the new base, falls back to the legacy prefix only on 404/405).
- **Build gotcha on shannon:** `docker-compose build` fails with `json: cannot unmarshal array into Go value of type string` (credential-helper protocol mismatch after the Docker.app deletion). Workaround: `cd /Users/labadmin/mcp && docker build -t lab-mcp-server:latest .` then `docker-compose up -d --force-recreate lab_mcp`. Root cause chain: `~/.docker/config.json` uses `credsStore=osxkeychain`, whose helper was a symlink into the deleted Docker.app; a no-op shim now sits at `/usr/local/bin/docker-credential-osxkeychain`.

### 2026-12-17 (P0.2) — OpenHands SSO gate (authentik OIDC outpost)

The leak vector (unauthenticated `GET /api/settings` on OpenHands echoing the MCP `api_key`) is closed by an authentik **proxy outpost** (`ghcr.io/goauthentik/proxy:2026.8.2`, compose service `openhands_outpost`, port `9301` on shannon, container `core_openhands_outpost`) fronting OpenHands; NPM routes `openhands.robotics-lab.org` / `hands.robotics-lab.org` to `:9301`. The object set on the authentik side:

| Object | Value |
| :--- | :--- |
| OAuth2 provider | "OpenHands Proxy" (pk 7) — **`issuer_mode: global`** (changed from `per_provider` on 2026-12-17; see root-cause below), strict redirect URIs `https://openhands.robotics-lab.org/...` |
| Application | "OpenHands" (slug `openhands`) — the browser-facing SSO app |
| Outpost instance | "OpenHands Outpost" (proxy type, providers: [7]) |
| Outpost token | `AK_OUTPOST_TOKEN` in `~/gateway-stack/.env` (raw copy: `~/gateway-data/ak-outpost-token.txt`) |
| Gate env | `AUTHENTIK_HOST: ${OUTPOST_AUTHENTIK_HOST:-https://authentik.robotics-lab.org}` (compose default; the IP fallback was retired in the 2026-12-17 domain cutover) |

Flow: browser → NPM `:443` → outpost `:9301`. No valid outpost session → 302 to `https://authentik.robotics-lab.org/application/o/authorize/` (domain form since the 2026-12-17 cutover; verified end-to-end that day with a fully clean browser cookie state — fresh login on the authentik side, UI loads, zero `InvalidIssuer`; the original 2026-12-17 verification used the then-current IP authority) → code callback to the outpost → token exchange → outpost session cookie → proxied to OpenHands.

**Root cause of the pre-fix `InvalidIssuer` redirect loop (2026.8.2 Rust outpost):**

1. authentik computes the token's `iss` claim from the **Host header of the token-exchange request** (scheme from `X-Forwarded-Proto` if present). The outpost validates `iss` against the issuer it fetched in the delivered `oidc_configuration` (optionally rewritten to `AUTHENTIK_HOST_BROWSER`).
2. The 2026.8.2 outpost also reads the **server-side outpost instance config** — `PATCH /api/v3/outposts/instances/<uuid>/` field `config.authentik_host` — which **defaults to `http://localhost:9002/`**. When that differs from the reachable token endpoint, the outpost tags its token-exchange POST with `Host: localhost:9002` + `X-Forwarded-Proto: http`, so the server mints `iss = http://localhost:9002/` while the outpost expects `http://192.168.0.15:9002/` → `InvalidIssuer` at `src/outpost/proxy/token.rs:22` → 302 loop → `ERR_TOO_MANY_REDIRECTS`.
3. **Fix (applied 2026-12-17):** set the instance config to match the environment: `PATCH /api/v3/outposts/instances/e2275401-…/ {"config":{"authentik_host":"http://192.168.0.15:9002/"}}`. The compose service now carries a comment documenting this dependency (`hosts/shannon/docker-compose.yml`).

Operational notes:

- **Switched to the domain authority 2026-12-17:** the browser-facing redirect now uses `https://authentik.robotics-lab.org` (NPM wildcard cert, no more "Not secure" warning). Applied via `scripts/authentik-domain-cutover.sh --apply` on shannon: sets `OUTPOST_AUTHENTIK_HOST` in `.env`, PATCHes the outpost instance config, recreates the service, and verifies the redirect. The IP form `http://192.168.0.15:9002` remains valid for break-glass/container-direct access but should no longer appear in browser flows.
- `AUTHENTIK_HOST` is dual-purpose in the 2026.x outpost: base for its backend API calls **and** base of the browser-facing OAuth login redirect, so it must be reachable from both the outpost container (via colima NAT) and user browsers (LAN). `http://192.168.0.15:9002` and `https://authentik.robotics-lab.org` both satisfy that; the bridge gateway `172.19.0.1` does not (browsers land on a colima-internal IP). `AUTHENTIK_HOST_BROWSER` (config key `host_browser`) splits the two when needed; it is **not** set in the current deployment.
- Provider `issuer_mode` is **global**: the token's `iss` is the scheme+host of the token request (trailing slash), not a per-application URL. If you ever switch back to `per_provider`, the issuer becomes `…/application/oauth2/<app-slug>/` and the instance-config `authentik_host` fix above no longer aligns — keep both settings in lockstep.
- **Recovery if the gate loops again:** check `docker logs core_openhands_outpost` for `InvalidIssuer`; if present, compare the delivered `oidc_configuration.issuer` (any `Host`-dependent endpoint, e.g. `curl -H "Host: 192.168.0.15:9002" http://192.168.0.15:9002/api/v3/outposts/proxy/`) against the instance config `authentik_host` and the `AUTHENTIK_HOST` env — all three must describe the same authority. Clear the browser's cookies for the outpost domain + `192.168.0.15:9002` before retesting.
- `akadmin` was added to the `lab-admins` authentik group on 2026-12-17 (directory users now [7, 8, 6]); its password lives in Vault at `secret/authentik-admin`.
- NPM admin credential (separate store from authentik): login **email `labadmin@robotics-lab.org`** (not `admin`), password in `~/gateway-data/npm-admin-pw.txt` (reset 2026-12-17, re-verified against the NPM 2.15.1 UI login the same day). The 365-day `NPM_API_TOKEN` was re-minted 2026-12-17 via the two-call flow below (`/api/tokens` short JWT → `?expiry=365d&scope=user` long token) and stored in `.env` + `~/gateway-data/npm-api-token.txt`.

### 2026-12-17 (P1) — LDAP login access gate + MCP tier groups

**Symptom.** `POST /login` on `lab_mcp` returned 401 ("LDAP bind failed") for every non-admin user, while `labadmin`/`matr`/`akadmin` (all in `lab-admins`) logged in fine. Raw `ldapsearch` binds against `:389` reproduced it: admin-tier users succeeded, others got LDAP result code **50 `insufficientAccessRights`** on every bind-DN candidate.

**Root cause (verified against the `goauthentik/ldap:2026.8.2` outpost source + live `check_access`).** The direct-mode LDAP outpost does two things per bind:
1. runs the provider's `authorization_flow` (here `default-authentication-flow`) with the supplied username+password — a wrong password stops here (LDAP 49);
2. calls the server's `check_access` endpoint, which evaluates the **application-policy engine** for the bound user against the provider's application — the `ldap-service` app. If the user does not pass that app's access policies, the outpost returns **LDAP 50 `insufficientAccessRights`** *even with a correct password*.

The `ldap-service` application (uuid `b51538ed-eec6-4cc4-8981-2158a8e15011`) had a **single** policy binding — expression policy **"Allow Lab Admins"** (`return ak_is_group_member(request.user, name="lab-admins")`). Its `policy_engine_mode` is the default **`any`** (OR): a user passes iff *any* bound policy passes. With only that one binding, only `lab-admins` members could bind — which is exactly the observed split.

**Fix (applied 2026-12-17).** Added a second expression policy and bound it to the same app, so access is now the OR of "lab-admins" and "any MCP tier group":

| Object | Value |
| :--- | :--- |
| New policy | **"MCP LDAP Access — Allow MCP Tier Groups"** (uuid `38508275-cd3b-4b06-af2c-8cdc4430e5db`), expression `return (ak_is_group_member(request.user, name="mcp-users") or ak_is_group_member(request.user, name="mcp-operators") or ak_is_group_member(request.user, name="lab-admins") or ak_is_group_member(request.user, name="mcp-admins"))` |
| Binding | target = `ldap-service` app uuid `b51538ed-…`, `enabled=true`, `order=0`, `failure_result=false` (pk `073d3625-dbf3-419f-9dd8-c827f4633063`) |
| Kept | the original "Allow Lab Admins" binding (now redundant under the OR but harmless; kept for clarity) |

The policy group set deliberately mirrors the `.env` tier mapping (`MCP_GROUP_USER=mcp-users`, `MCP_GROUP_OPERATOR=mcp-operators`, `MCP_GROUP_ADMIN=lab-admins,mcp-admins`) so that *exactly the users who should use lab_mcp* can bind, and their **tier is still resolved from group membership after the bind** (the `memberOf` search in `ldap_verify`). This keeps access **managed and explicit** (you grant access by placing someone in a tier group) rather than opening the directory to every authenticated user.

**Verification (live, 2026-12-17).**
- `mcp-tier-test2` (in `mcp-operators`) → `/login` OK, roles `["mcp-operator","mcp-user"]` (correct: operator, *not* admin).
- `akadmin` (in `lab-admins`) → `/login` OK, roles `["mcp-admin","mcp-operator","mcp-user"]`.
- **Fail-closed check:** a throwaway user with a valid password but membership in *no* tier group → `/login` 401 (bind code 50 on every DN). Access is granted only via the four named groups.
- Test user `mcp-tier-test` (no group) was deleted; the working operator-tier test user **`mcp-tier-test2`** is retained. A stale, unused `return True` expression policy created during diagnosis was deleted.

**Operational notes.**
- *Granting access* = add the user to a tier group in authentik (Directory → Groups → `mcp-users` / `mcp-operators` / `lab-admins` / `mcp-admins`). Because the LDAP provider runs in **cached** search mode, new group memberships are not visible via LDAP until the outpost's cache is refreshed — `docker restart ldap_outpost` (the Go process holds the in-memory object cache; restarting `authentik_server` alone does not clear it).
- *Revoking / tightening* = remove the user from their tier group, or edit the "MCP LDAP Access" expression to drop a group name. To revert to admin-only, delete that binding (keep "Allow Lab Admins").
- The `mcp-users` group is the **base-tier** group: put any user who should get read-only MCP visibility (no elevated tools) in it. Users in no tier group at all cannot use `lab_mcp /login` — that is intentional fail-closed behaviour.
- Since the user-launch workstream (2027-01, [user-lifecycle.md](user-lifecycle.md) P1) these tier-group names are additionally pinned by the declarative blueprint [`identity/blueprints/group-taxonomy.yaml`](../identity/blueprints/group-taxonomy.yaml) — renaming a tier group requires updating that file and the policy expressions above in the same change.

### 2026-12-17 (P1.1, step 1) — authentik OAuth2 provider for lab_mcp (provisioned)

Goal: replace/augment the static per-role bearer tokens with **per-user/per-machine OAuth2 tokens issued by authentik**, verified by `lab_mcp` via RFC 7662 introspection. Human flows: `authorization_code` + `device_code`. Machine flows: `client_credentials` with per-consumer clients. Static tokens remain as a transition fallback. **This section covers the authentik-side provisioning (verified live); the `mcp_server.py` introspection branch landed in step 2, human flows in step 3 — P1.1 is complete.**

**Provisioned objects (all verified live 2026-12-17):**

| Object | Value |
| :--- | :--- |
| OAuth2 provider | **"lab-mcp"** (pk 8) — grants `authorization_code`, `refresh_token`, `client_credentials`, `device_code`; `sub_mode=user_username`; `issuer_mode=global` (matches OpenHands provider); access-token validity 8h, refresh 30d; standard redirect `http://localhost:8888/callback`; property mappings = the same 5 defaults as the OpenHands provider. ⚠️ **2026-12-24:** the live provider had drifted to only `[authorization_code, refresh_token, client_credentials]` — the `device_code` URN was missing, so every device-flow request 400'd at client auth before reaching the flow. Restored via `PATCH /api/v3/providers/oauth2/8/` (full-payload PUT semantics — send the complete `grant_types` list). If the MCP device login ever fails with an unhelpful client error, re-check `grant_types` on pk 8 first. |
| Application | **"lab-mcp"** (uuid `164a120e-c2a1-47de-adfd-5fd1e3376039`, slug `lab-mcp`, provider 8, `policy_engine_mode=any`) |
| App-access policies (OR) | (1) **"MCP LDAP Access — Allow MCP Tier Groups"** (pk `38508275-…`, the P1 policy reused, binding `0b12f356-…`); (2) **"MCP OAuth2 Access - Tier Groups or Machine Client"** (pk `ad86b067-74c2-4240-8dbd-c055837db549`, binding `92a6e31a-…`): allows the four tier groups **or** an unauthenticated request **or** authentik's per-app machine pseudo-user (`ak-<provider-name>-client_credentials`) |
| Client credentials | provider's own `client_id`/`client_secret` (GET `/api/v3/providers/oauth2/8/`); stored in Vault `secret/lab-mcp-oauth` + `~/gateway-stack/gitops/shannon.env` as `LAB_MCP_OAUTH_CLIENT_ID` / `LAB_MCP_OAUTH_CLIENT_SECRET` / `LAB_MCP_OAUTH_INTROSPECT_URL` |
| Machine identity | pseudo-user **`ak-lab-mcp-client_credentials`** (uid 15, service account, auto-created on first client_credentials mint) added to **`lab-admins`** → machine tokens carry `groups: ["lab-admins"]` → admin tier. Per-consumer clients: create one provider per machine consumer; each gets its own pseudo-user whose group membership defines its tier. |

**Verified behaviours (curl, live):**
- `POST /application/o/token/` with `grant_type=client_credentials&client_id=…&client_secret=…&scope=profile` → 200, JWT access token.
- `POST /application/o/introspect/` **requires client authentication** (`client_secret_post` or Basic): without it, `{"active": false}` — `lab_mcp` must always send its own client credentials when introspecting.
- With client auth: `{"active": true, "sub": "ak-lab-mcp-client_credentials", "groups": ["lab-admins"], …}`.

**Gotchas found (do not re-derive):**
1. **client_credentials fails `invalid_grant` ("User not authenticated for application") with only tier-group policies bound.** The grant evaluates the app policy engine against authentik's *pseudo-user* (`ak-…-client_credentials`, a real active User), not an anonymous user — so an expression must explicitly allow the pseudo-user (see policy `ad86b067` above). Source: `authentik/providers/oauth2/token/base.py::check_policy_access`.
2. **The `groups` claim requires `scope=profile` at mint time** — the built-in "OAuth Mapping: OpenID 'profile'" already emits `groups` from `request.user.groups.all()`. There is **no** separate groups property mapping; do not create one (a custom scope mapping appends duplicates — verified and removed).
3. REST API cannot create property mappings (`/propertymappings/all/` is GET/DELETE-only); scope mappings live at `/api/v3/propertymappings/provider/scope/`. Not needed here, but noted.
4. Group membership changes for the pseudo-user: use `POST /api/v3/core/groups/<uuid>/add_user/` with body `{"pk": <user_pk>}` (there is no `groups/<uuid>/users/` collection endpoint).

### 2026-12-17 (P1.1, step 2) — lab_mcp introspection branch live (verified)

`mcp/mcp_server.py` now accepts authentik OAuth2 access tokens alongside the static bearer tokens:

- **Verification flow:** bearer token that is not a static token → `POST /application/o/introspect/` with `lab_mcp`'s own client credentials (`client_secret_post`). `active: true` + a resolvable MCP tier group → token accepted (`/whoami` reports `token_type: "oauth2"`). Inactive, unresolvable, or group-less subjects are denied (fail closed); introspection errors are cached as failures for the TTL.
- **Tier mapping:** authentik groups → cumulative roles via the same `LDAP_GROUP_*` specs used by the LDAP path (`mcp-users` → mcp-user, `mcp-operators` → +mcp-operator, `lab-admins`/`mcp-admins` → full admin).
- **Revocation semantics (important):** the JWT `groups` claim is frozen at mint time, so tiers are resolved from a **live authentik group lookup** (`/api/v3/core/users/?username=…` + `/api/v3/core/groups/`, using `AUTHENTIK_API_TOKEN`) on each cache miss. Group removal therefore fails closed within the introspect cache TTL (default `LAB_MCP_OAUTH_CACHE_TTL=60`s), **not** after the 8h token TTL. The JWT `groups` claim is only a fallback if the authentik API is unreachable. Verified live: remove the machine user from `lab-admins` → 401 after ~TTL; re-add → 200.
- **Caching:** introspection results (positive and negative) cached by SHA-256 of the token for `LAB_MCP_OAUTH_CACHE_TTL` seconds.
- **Precedence during transition:** OAuth2 is tried only when the token is not a static token; static tokens and `/login` (LDAP) behave exactly as before.
- Env required: `LAB_MCP_OAUTH_CLIENT_ID`, `LAB_MCP_OAUTH_CLIENT_SECRET`, optionally `LAB_MCP_OAUTH_INTROSPECT_URL` (default `<AUTHENTIK_BASE_URL>/application/o/introspect/`) and `LAB_MCP_OAUTH_CACHE_TTL`. If client id/secret are unset the OAuth branch is disabled entirely.

### 2026-12-17 (P1.1, step 3) — human device_code flow live (verified)

Humans now get **per-user** OAuth2 tokens via the OAuth 2.0 Device Authorization Grant (RFC 8628). No lab_mcp changes were needed — a human token introspects like any other OAuth2 token; `sub` is the authentik username and tiers come from the step-2 live group lookup.

**One-time authentik setup (done, recorded here so it isn't re-derived):**
- The brand must have a `flow_device_code` flow or `GET /device` 404s. The default brand ships without one. Created flow **`default-device-code-verification`** (designation `authorization`, no stages — the code validation and consent happen elsewhere) and set it as `flow_device_code` on the default brand (UI: Tenants → Brands → Default, or Django shell).
- The OAuth2 provider's grant types must include the full URN `urn:ietf:params:oauth:grant-type:device_code` (the literal `device_code` value is rejected as `unsupported_grant_type`). The `lab-mcp` provider had it as of 2026-12-17 — but **verify, don't assume**: on 2026-12-24 the live pk 8 was missing it again (cause not determined) and the device flow was broken until re-added via API.

**Flow:**
1. `POST /application/o/device/` with `client_id` (and `scope=openid profile` if you want the groups claim) → `device_code`, `user_code`, `verification_uri_complete`, `expires_in` (**60s** — approval must be fast), `interval`.
2. User opens `verification_uri_complete` in a browser (or HTTP client) with an authenticated authentik session → the code is validated → the provider's authorization flow (`default-provider-authorization-implicit-consent`) runs → the device token is bound to the session user.
3. Client polls `POST /application/o/token/` with `grant_type=urn:ietf:params:oauth:grant-type:device_code&device_code=…&client_id=…&client_secret=…` — gets `authorization_pending` until approval, then the token.

**Verified live (headless, curl only):** `akadmin` → `/whoami` 200 with `roles: [mcp-user, mcp-operator, mcp-admin]`, `token_type: oauth2`; `mcp-tier-test2` → `[mcp-user, mcp-operator]`. MCP `initialize` succeeds with an operator human token.

**Gotchas:**
1. The device-approval page (`/device?code=…`) is a JS flow-executor shell; headless approval is fully scripted (verified 2026-12-17, P1.2 step 5 — see the step-5 section for the exact recipe). Summary: authenticate via the flow-executor API (initial `GET` on the executor URL saves the **server-set** `authentik_csrf` cookie into the jar; `POST` `{"component":"ak-stage-identification","uid_field":"<user>"}`; `POST` `{"component":"ak-stage-password",…,"password":…}`; then **one more `GET`** — the authenticated `authentik_session` cookie only lands after following the post-login redirect). CSRF is double-submit: send `X-Authentik-CSRF` with the value of the server-set `authentik_csrf` cookie. Then approve: `GET /device?code=<code>` with the session jar (302s to the provider authorization flow, `default-provider-authorization-implicit-consent`), `GET` that flow's executor (component `ak-provider-oauth2-device-code-finish`), `POST` the same URL with that component — the finish stage binds the device token to the session user. The client's polling loop then receives the token. Note the login flow includes an `ak-stage-authenticator-validate` (MFA) stage that auto-completes for users without devices — a password POST can return that stage's challenge body without meaning failure.
2. Establish the login session **before** initiating the device flow — the 60s code TTL is too tight for interactive login.
3. `PATCH /api/v3/core/users/<pk>/` with `{"password": …}` returns 200 but the password does **not** take effect for flow logins (observed on 2026.8.2). Set passwords via the authentik UI or Django shell `user.set_password(); user.save()` (verified working).
4. The `authorization_code` grant also works but needs redirect-URI/browser handling; **device_code is the verified human path** for CLI/headless use.

## Credential precedence & static-token deprecation path (P1.1 wrap-up, 2026-12-17)

All three identity paths now coexist; `verify_token()` tries them in this order:

1. **authentik OAuth2 access token** — introspected (`/application/o/introspect/`), tier from live group lookup. The canonical path going forward: machines use client_credentials, humans use the device grant.
2. **Static bearer tokens** (`MCP_AUTH_TOKEN` entries) — exact match, fixed tier per token. Fallback during transition.
3. **`/login` LDAP sessions** — real user/password via the goauthentik LDAP outpost; same tier-group policy that gates LDAP binds.

**Deprecation plan for static tokens (executed 2026-12-17 — P1.2 steps 1–5; the bullets below are the plan as written):**
- Migrate each consumer to an OAuth2 credential: scripts/agents → machine client_credentials token (mint with `scope=profile`); humans → device flow.
- Consumers today: OpenHands service token (admin tier, read-only), any local scripts using `MCP_AUTH_TOKEN` role entries.
- Once every consumer is OAuth2 (or confirmed idle), remove per-role entries from `MCP_AUTH_TOKEN` but **keep the first (break-glass admin) entry** for disaster recovery if authentik itself is down — the OAuth2 path is unavailable when authentik is.
- `/login` LDAP stays indefinitely as the authentik-independent human fallback... note: it actually depends on the authentik LDAP outpost, so its true fallback role is limited to "credentials without static token storage"; document accordingly when deprecating.

### 2026-12-17 (P1.2, step 1) — static-token consumer audit

Full enumeration of every consumer of a `MCP_AUTH_TOKEN` static token (hash-matched against the entries in shannon `~/gateway-stack/.env`; token values never printed).

**Static entries in `MCP_AUTH_TOKEN` (comma-separated `token=role` list):**

| # | Tier | Identity / consumer | Status |
| :--- | :--- | :--- | :--- |
| 1 | mcp-admin | **Break-glass** — no client holds it; also the token `hosts/shannon/deploy-mcp.sh` uses for its post-deploy smoke test (it reads the *first* entry) | Keep permanently (disaster recovery while authentik is down) |
| 2 | mcp-admin | **OpenHands on shannon** — `~/gateway-stack/services/openhands/agent-tools/mcp-token` (mounted read-only into the sandbox as `/home/user/agent-tools/mcp-token`, used by the `mcp.py` helper) | Valid; migrating to OAuth2 in step 2/3 |
| 3 | mcp-operator | **Unknown** — not present in any client config on shannon/fermi/spark/oppy or the operator Mac, and not recorded in Vault (`secret/` holds only `authentik-admin`, `lab-mcp-oauth`, `lab-test`) | Treat as orphaned; remove after confirming no consumer surfaces |

**Consumers found broken (holding a stale, pre-rotation token `ba0dc87c…`):**

| Consumer | Location | How it's wired |
| :--- | :--- | :--- |
| OpenHands **built-in MCP client** on oppy | `~/gateway-stack/services/openhands/home/config.toml` — `shttp_servers` entry with `api_key = "ba0dc87c…"` | Static header; token rotated away in P0 → every call 401s today |
| `mcp.py` helper on **oppy** OpenHands | `~/gateway-stack/services/openhands/agent-tools/mcp-token` (same stale value) | Mounted into sandbox |
| Copilot CLI on **shannon** | `~/.copilot/mcp.json` — `Authorization: Bearer ba0dc87c…` | Static header |

**Clean:** spark/fermi have no MCP client configs; the operator Mac has none either (only session logs mention the endpoint). `mcp/healthcheck.py` is unauthenticated by design (liveness probe).

**Migration plan (this phase):**
1. Provision a per-consumer machine client `lab-mcp-openhands` (OAuth2 provider + app, `client_credentials`; pseudo-user `ak-lab-mcp-openhands-client_credentials` in `lab-admins` → admin tier). The existing policy **"MCP OAuth2 Access - Tier Groups or Machine Client"** (`ad86b067…`) already matches *any* `ak-*-client_credentials` pseudo-user, so no new policy is needed.
2. Upgrade `agent-tools/mcp.py` to mint its own token via client_credentials (`scope=profile`) using `MCP_OAUTH_CLIENT_ID`/`MCP_OAUTH_CLIENT_SECRET`/`MCP_TOKEN_URL` env or an adjacent `mcp-oauth.env` file, with the `mcp-token` file kept only as a break-glass fallback. Deploy to both shannon and oppy `agent-tools` dirs; repair the oppy `config.toml` api_key.
3. Remove static entries 2 and 3 from `MCP_AUTH_TOKEN` once verified; entry 1 stays.
4. Humans (Copilot CLI etc.) get device-flow tokens via a helper script — see the step-3/P1.1 section for the flow details.

### 2026-12-17 (P1.2, step 2) — `lab-mcp-openhands` machine client provisioned and verified

Dedicated machine client for the OpenHands `mcp.py` helper, replacing the shannon OpenHands service token (static entry 2).

**What exists in authentik (2026.8.2):**
- OAuth2 provider **`lab-mcp-openhands`** (pk **41**): `client_type=confidential`, grants `[client_credentials, urn:ietf:params:oauth:grant-type:device_code, refresh_token]`, access-token validity **1h**, refresh 30d, same property mappings as the `lab-mcp` provider (pk 8), `sub_mode=user_username`, same authorization/invalidation flows as provider 8, `issuer_mode=global`.
- Application **`lab-mcp-openhands`** (pk `2e160cee-5607-439e-ae84-09370230cffb`), `policy_engine_mode=any`, both MCP policies bound: "MCP OAuth2 Access - Tier Groups or Machine Client" and "MCP LDAP Access - Allow MCP Tier Groups".
- Pseudo-user **`ak-lab-mcp-openhands-client_credentials`** (auto-created on first mint, pk 16) added to **`lab-admins`** → admin tier via the live group lookup.

**JWT federation (required for cross-client introspection):** authentik's `/application/o/introspect/` only returns `active: true` for tokens issued by the introspecting client's *own* provider (or providers federated to it) — `provider__jwt_federation_providers__in=[provider]` in `providers/oauth2/views/introspection.py`. So provider 41's `jwt_federation_providers` was set to **`lab-mcp` (provider 8)**, which lets the lab_mcp server (authenticated as the lab-mcp client) introspect tokens minted by the openhands client. Without this, introspection of openhands tokens returns `{"active": false}` even for valid tokens.

**Credentials storage:**
- Vault KV v2: `secret/lab-mcp-openhands-oauth` → `client_id`, `client_secret` (on shannon).
- `~/gateway-stack/gitops/shannon.env` → `LAB_MCP_OPENHANDS_OAUTH_CLIENT_ID`, `LAB_MCP_OPENHANDS_OAUTH_CLIENT_SECRET` (backup taken before edit).

**Verified live:** client_credentials mint with `scope=profile` (groups claim requires it) → introspection by the lab-mcp client returns `active: true`, `sub`/`preferred_username: ak-lab-mcp-openhands-client_credentials`, `groups: ["lab-admins"]`, `scope: profile`.

**authentik REST API gotchas (2026.8.2, learned building this):**
- `authorization_grant_type` is silently ignored on POST/PUT (not a serializer field). Set `grant_types` (a list) via a PUT with the full payload (`name`, `authorization_flow`, `invalidation_flow`, `redirect_uris`). POST creates the provider but with empty `grant_types`.
- The provider serializer does not expose `sub_mode` (or `subject_mode`); POST a cloned provider and it defaults to `hashed_user_id`. Fix via direct DB update (`authentik_providers_oauth2_oauth2provider.sub_mode`) or Django shell.
- `client_secret` is readable via `GET /api/v3/providers/oauth2/<pk>/` when `hash_client_secret` is unset.
- There is **no REST endpoint for policy bindings** — bind via Django shell in the `authentik_server` container: `from authentik.policies.models import PolicyBinding` (not `authentik.core.models`), `PolicyBinding.objects.get_or_create(target=app, policy=pol, ...)`.
- Django shell scripts in the container need `PYTHONPATH=/` (the `authentik` package lives at `/authentik`, and the default exec cwd doesn't put it on `sys.path`).
- App detail `GET /api/v3/core/applications/<pk>/` 404s ("No Application matches") even though the listing works; group detail `users` returns pk UUIDs (or a count), not usernames — verify membership with `GET /api/v3/core/users/?search=<name>` and inspect `groups`.
- `POST /api/v3/core/groups/<uuid>/add_user/` with `{"pk": <user_pk>}` → 204.

### 2026-12-17 (P1.2, step 3) — `mcp.py` helper migrated to OAuth2 (shannon + oppy, verified)

The OpenHands `agent-tools/mcp.py` helper now authenticates via OAuth2 client_credentials instead of the static shannon OpenHands service token (static entry 2).

**Token precedence in `mcp.py`** (stdlib-only preserved):
1. `MCP_TOKEN` env override (static) — testing only.
2. **OAuth2 mint (canonical):** `MCP_OAUTH_CLIENT_ID` / `MCP_OAUTH_CLIENT_SECRET` from env or an adjacent `mcp-oauth.env` file (`KEY=VALUE` lines, `#` comments allowed), minted with `scope=profile` against `MCP_TOKEN_URL` (default `http://192.168.0.15:9002/application/o/token/`). Minted per run — access tokens are only valid 1h and minting is cheap, so no caching.
3. Static fallback `./mcp-token` — break-glass while authentik is down. Mint failures print `oauth2 mint failed (...); falling back to static token` to stderr and never hard-fail.

**Deployed:**
- Repo: `hosts/shannon/services/openhands/agent-tools/mcp.py` (updated) + `mcp-oauth.env.example` (template; real `*.env` files are gitignored).
- shannon: `~/gateway-stack/services/openhands/agent-tools/` — `mcp.py` + `mcp-oauth.env` (600, creds from `~/gateway-stack/gitops/shannon.env` `LAB_MCP_OPENHANDS_OAUTH_*`). The whole dir is mounted read-only into sandboxes as `/home/user/agent-tools`, so `mcp-oauth.env` is visible in sandboxes with no compose change.
- oppy: same dir — `mcp.py` + `mcp-oauth.env` (same creds, copied shannon→oppy without printing).

**Built-in MCP client (`config.toml`) repaired on both hosts:** the stale static `shttp_servers` `api_key` was removed (`shttp_servers = []`, backups `config.toml.bak-20261217` alongside). Rationale: a static header cannot carry 1h OAuth2 access tokens, and the oppy key was already rotated-invalid (401s). The `mcp.py` helper is the sanctioned OpenHands auth path.

**Verified live:**
- shannon + oppy host-run `mcp.py whoami` → `subject: ak-lab-mcp-openhands-client_credentials`, roles `[mcp-user, mcp-operator, mcp-admin]` (OAuth2 path, no fallback message).
- Fallback paths on shannon: `mcp-oauth.env` removed → static `mcp-token` used; bogus creds → stderr message + static fallback. Both return `subject: static:e793993f…` as expected.
- oppy reaches authentik + the gateway across hosts (mint succeeds from oppy).

### 2026-12-17 (P1.2, step 4) — static entries 2 & 3 removed from `MCP_AUTH_TOKEN`

After step 3 verification, both migrated static tokens were removed. `MCP_AUTH_TOKEN` now holds **one entry: the break-glass admin token** (entry 1, also the token `deploy-mcp.sh`'s smoke test uses).

**Where the token actually lives (gotcha):** the running `lab_mcp` container is Portainer/GitOps-managed (`name: shannon-stack`) and reads its env from `~/gateway-stack/gitops/shannon.env` (per-service `env_file`), **not** `~/gateway-stack/.env` (that file only feeds the legacy local compose). Both files were trimmed; keep them in sync. Backups: `<file>.bak-20261217-p12s4` on shannon.

**Recreate procedure (GitOps path, no rebuild needed for env-only changes):**
`sed "s|/var/lab/gitops/|$HOME/gateway-stack/gitops/|g" hosts/shannon/docker-compose.yml` into a temp dir, then `docker compose up -d --force-recreate --no-deps lab_mcp` from there (same as `deploy-mcp.sh` does for code changes).

**Verified live after recreate:**
- Kept break-glass entry → HTTP 200 on `/mcp` initialize.
- Removed entry 2 (former OpenHands service token) → **401**.
- Removed entry 3 (orphaned operator token) → **401**.
- OAuth2 path unaffected: `mcp.py whoami` still returns `ak-lab-mcp-openhands-client_credentials` with admin roles on shannon (and oppy).

**Residual notes:** `agent-tools/mcp-token` on shannon/oppy now contains a rotated-invalid value — harmless dead fallback weight; the `mcp.py` OAuth2 path is canonical. Shannon `~/.copilot/mcp.json` still holds a stale pre-rotation Bearer (rotated-invalid, 401s) — replaced by the human device-flow helper in step 5. *(Step 5 completed the same day — see below.)*

### 2026-12-17 (P1.2, step 5) — human device-flow helper + shannon Copilot config de-staticized

The last static-token consumer (Copilot CLI on shannon) is migrated. Humans mint per-user OAuth2 tokens with the new helper.

**Helper: `scripts/lab-mcp-device-login.py`** (stdlib-only, no dependencies)
- Runs the RFC 8628 device grant against the `lab-mcp` confidential client (`LAB_MCP_OAUTH_CLIENT_ID`/`LAB_MCP_OAUTH_CLIENT_SECRET` env or `--client-id`/`--client-secret`; creds in Vault `secret/lab-mcp-oauth` and `~/gateway-stack/gitops/shannon.env`), default scope `openid profile`.
- Prints the verification URL to stderr immediately (60s code TTL), polls the token endpoint, and on success calls the `whoami` MCP tool so the operator sees their subject + tier roles before using the token.
- `--out FILE` writes the raw access token chmod 600 (else stdout); `--timeout` caps the poll window; `--no-verify` skips whoami.
- Usage: `python3 scripts/lab-mcp-device-login.py --out ~/mcp-token.txt`, then approve the printed URL in a browser (or headlessly via the recipe in the P1.1 gotchas, corrected in step 5).

**Headless approval recipe (curl, verified end-to-end with mcp-tier-test2):** full working sequence in the corrected P1.1 gotcha #1 above. The two things that previously broke it: (a) the authenticated `authentik_session` cookie is only set after a `GET` following the post-password redirect (reading cookies right after the POST shows the anonymous session); (b) the `authentik_csrf` cookie must come from the **server** (first executor `GET` with `-c jar`), not be invented client-side.

**Verified live:** helper on shannon → device code issued → headless login as `mcp-tier-test2` + consent-flow finish POST → token minted → `whoami` returns `subject: mcp-tier-test2`, `roles: [mcp-user, mcp-operator]` (operator tier via live groups — **not** admin). akadmin was verified the same way in P1.1 (admin tier).

**shannon `~/.copilot/mcp.json`:** stale pre-rotation Bearer `ba0dc87c…` removed; config is now headerless (backup: `~/.copilot/mcp.json.bak-20261217-p12s5`). Operators who need an authenticated session run the helper and paste the token into a temporary `Authorization` header (or use the break-glass token from Vault for disaster recovery — the only remaining `MCP_AUTH_TOKEN` entry).

**Static-token deprecation path: complete.** `MCP_AUTH_TOKEN` holds only the break-glass admin entry; every consumer (OpenHands `mcp.py`, humans) now uses OAuth2. `/login` LDAP and static-token fallback remain in `verify_token()` purely as authentik-down safety valves.

### 2026-12-18 (P2, step 1) — break-glass usage telemetry + Prometheus alert (verified)

Break-glass is kept permanently as disaster recovery, so its use must never be silent. lab_mcp now counts every successful authentication by credential type and exposes them in Prometheus text format.

**What shipped**
- **`GET http://shannon.local:9100/metrics`** (no auth, totals only — no sensitive data): counter `lab_mcp_auth_total{auth_type="static"|"session"|"oauth2"}`, incremented in `verify_token()` per branch. Hand-rolled text rendering — no `prometheus_client` dependency.
- **Prometheus scrape job `lab-mcp`** (`192.168.0.15:9100/metrics`, target `up` on core_prometheus) — added to `provisioning/ansible/templates/prometheus.yml.j2` along with the first-ever `rule_files:` block (`/etc/prometheus/rules/*.yml`).
- **Alert rule `LabMCPBreakGlassAuth`** (`hosts/shannon/services/prometheus/lab-mcp-rules.yml`, Ansible-deployed to `~/gateway-stack/prometheus-config/rules/`, bind-mounted read-only into core_prometheus via the compose change in `hosts/shannon/docker-compose.yml`): fires on `increase(lab_mcp_auth_total{auth_type="static"}[15m]) > 0`, severity warning. Any break-glass use within 15 minutes means either intentional DR or a silently-leaked/deprecated-credential consumer — act on it.
- **No Alertmanager yet:** alerts evaluate and are visible at `http://192.168.0.15:9090/alerts` (or `GET /api/v1/alerts`). Routing (email/ntfy) is a P2 follow-up.

**Verified live (2026-12-18):** deployed via `hosts/shannon/deploy-mcp.sh`; `core_prometheus` recreated by GitOps with the rules mount; `/metrics` served; one controlled break-glass initialize (HTTP 200) bumped `auth_type="static"` 1→2 and `LabMCPBreakGlassAuth` flipped `inactive` → `firing` within one 15s evaluation cycle. (Note: the deploy script's own post-deploy smoke test authenticates with the break-glass token, so **every lab_mcp deploy trips this alert by design** — a firing alert right after a deploy is expected; it clears after the 15m window.)

**Check usage manually:** `curl -s http://127.0.0.1:9100/metrics` on shannon, or PromQL `lab_mcp_auth_total` in the Prometheus UI.

### 2026-12-18 — operator-Mac auto-refresh stdio proxy (`scripts/lab-mcp-proxy.py`) (verified)

Copilot on the operator Mac speaks stdio MCP, which can't attach an `Authorization` header per call — so a plain `"type": "http"` entry to `http://shannon.local:9100/mcp` just gets 401s. `scripts/lab-mcp-proxy.py` (stdlib-only, no venv needed) bridges the gap: it runs as a stdio MCP server, forwards every JSON-RPC message to the streamable-HTTP endpoint with a cached authentik OAuth2 bearer, and manages the token lifecycle itself. All proxy traffic counts as `oauth2` in `lab_mcp_auth_total` — no static or break-glass token involved.

**Token lifecycle (in order):**
1. Cached token at `~/.copilot/lab-mcp-tokens.json` (chmod 600) used while valid (60s skew).
2. Human tokens (device grant) refresh silently via `refresh_token` grant (~30d lifetime; one device approval per ~30 days at most).
3. If the cached token is a **machine** credential (no refresh token — e.g. minted with `grant_type=client_credentials`), the proxy re-mints silently via `client_credentials`.
4. If the cached token is a stale **human** token with no refresh token, the proxy serves it as-is rather than blocking (VS Code/Copilot can't complete an interactive approval during the MCP handshake); the first real call 401s, at which point the next proxy start does the approval.
5. With no usable cached token, the proxy prints a device-approval URL on stderr (60s TTL) and polls — same flow as `lab-mcp-device-login.py`, plus a human-readable status line in `~/.copilot/lab-mcp-auth-status.txt`. To avoid blocking an MCP client's startup, **prime the token first**: run `python3 scripts/lab-mcp-proxy.py --self-test` in a terminal, approve the URL it prints, and only then connect the client.

**Setup (operator Mac):** creds file `~/.copilot/lab-mcp-oauth.env` (`LAB_MCP_OAUTH_CLIENT_ID`/`LAB_MCP_OAUTH_CLIENT_SECRET`, chmod 600; values from Vault `secret/lab-mcp-oauth`) and `~/.copilot/mcp-config.json`:

```json
"lab-gateway": { "type": "stdio", "command": "python3",
  "args": ["<repo>/scripts/lab-mcp-proxy.py"], "tools": ["*"] }
```

`python3 scripts/lab-mcp-proxy.py --self-test` mints/refreshes a token, then runs initialize + tools/list + whoami — the quickest end-to-end check.

**Verified live (2026-12-18):** admin-tier machine token → 27 tools, `whoami` roles `[mcp-user, mcp-operator, mcp-admin]`; operator-tier device-flow token (`mcp-tier-test2`) → 25 tools (vault read/write correctly hidden), roles `[mcp-user, mcp-operator]`; forced expiry with a machine-flagged cache → silent `client_credentials` re-mint, no approval needed.

**Gotchas found while building it:**
- The `/device` verification URL redirects to the HTML shell at `/if/flow/<slug>/`; headless approval must follow it to the **JSON** executor at `/api/v3/flows/executor/<slug>/` and POST `{"component":"ak-provider-oauth2-device-code-finish"}` there (the `/if/flow/` path answers 403 to JSON POSTs).
- **No refresh_token from device grants** — see the 2026-12-19 note above for what this means for refresh behavior.
- Device-grant (human) responses do carry a refresh_token when authentik is configured to return one, so the silent-refresh path (#2) is the normal human experience after the first approval.
- Device authorization endpoint does not authenticate the client secret; to verify `lab-mcp-oauth` creds, probe the **token** endpoint (bogus `refresh_token` → `invalid_grant` means client auth passed). A bogus `authorization_code` grant misleadingly returns `invalid_client` even with a correct secret.

### 2026-12-19 — VS Code auth-challenge fix: husk cache purge, browser auto-open, 24h tokens (verified)

Symptom: VS Code Copilot agents repeatedly failed against `lab-gateway` with auth errors and "open this link to grant access" prompts.

**Root cause:** the proxy's token cache (`~/.copilot/lab-mcp-tokens.json`) held a "husk" entry — subject/scope metadata only, no actual tokens. Every proxy start therefore fell through to the device-approval path, whose code TTL is 60s; VS Code's MCP handshake could not complete an interactive approval within that window, so every session start died on the same 60s race. The "open this link" prompt was the proxy's last-resort approval path firing on *every* start, not a normal first-time login.

**Fixes (all live/verified 2026-12-19):**
1. **Proxy hardening** (`scripts/lab-mcp-proxy.py`):
   - `_load` purges husk entries (missing `access_token`); `_usable()` validates shape instead of presence-only.
   - `invalidate()` now deletes the cache file instead of leaving a husk behind.
   - Approval URL is **auto-opened in the default browser** (`_open_browser`; opt out with `LAB_MCP_NO_BROWSER=1`) — one auth challenge, no copy-paste.
   - Prints an explicit WARNING when the token endpoint returns no refresh_token, so the silent-refresh assumption is never invisible.
2. **Token TTLs extended to 24h**: authentik providers `lab-mcp` (pk 8) and `lab-mcp-openhands` (pk 41) now carry `access_token_validity = hours=24` **and** `access_code_validity = hours=24` (was: access 8h / code 1h; `refresh_token_validity = days=30` unchanged). Note: authentik's internal API accepts only Bearer `AUTHENTIK_API_TOKEN` (basic auth / password-login API endpoints are unavailable from LAN clients), and duration fields are format strings (`hours=24`), not integers. **`access_token_validity` is the field that governs the minted JWT lifetime — `access_code_validity` alone does not change it.**
3. **One-time re-prime**: `python3 scripts/lab-mcp-proxy.py --self-test` → browser opens the approval page → approve as the intended user → token cached for 24h, no prompts afterwards.

**Verified live (2026-12-19):** fresh self-test minted a token with `exp - iat = 24.0h`; subsequent self-tests used the cached token silently (initialize + 27 tools + `whoami`, no approval page).

**Known limitation — no refresh_token from device grants:** authentik 2026.8.2's device-code grant returns **no `refresh_token`** even when `offline_access` is requested — the scope is silently dropped (the granted JWT scope stays `profile openid`), and the property-mapping/flow internals that control this are not reachable via the internal API from LAN clients (would need the authentik admin UI to change). Consequence: when the 24h access token expires, the *next proxy start* shows one approval challenge (now auto-opened, and the approval code TTL is 24h so there is no more 60s race), rather than a fully silent refresh. The proxy's no-refresh-token WARNING makes this visible.

**Identity note:** approvals during 2026-12-19 priming went through as `akadmin` (the browser's authenticated authentik session), not the intended lower-privilege account — fine for the operator's own machine, but remember the cached subject determines the visible tool tier.

### 2026-12-25 — device-approval challenges use the hostname, not the IP (browser-facing only)

Symptom: the VS Code proxy's auto-opened authentik approval page landed on `http://192.168.0.15:9002/...`, so password managers couldn't match a saved credential (they key entries by origin/IP, and the entry was stored as `https://authentik.robotics-lab.org`).

**Root cause:** `scripts/lab-mcp-proxy.py` and `scripts/lab-mcp-device-login.py` defaulted `LAB_MCP_DEVICE_URL`/`LAB_MCP_TOKEN_URL` to the raw-IP form. Changing those defaults alone is not sufficient: authentik builds `verification_uri_complete` from **its own request metadata**, so a call made to the hostname can still hand back an IP-based approval URL.

**Fix (client-side, both scripts):**
1. `DEFAULT_DEVICE_URL`/`DEFAULT_TOKEN_URL` are now `https://authentik.robotics-lab.org/application/o/{device,token}/`.
2. Both scripts rewrite the origin of the returned `verification_uri_complete` to the origin of the configured device URL before logging / opening the browser / writing the status file (`rewrite_verify_url()`). The rewrite is **fail-open** (unparseable input passes through) and is a **no-op when the configured URL is an IP literal** — so `--device-url http://192.168.0.15:9002/...` (break-glass) keeps the IP form end-to-end.

**Deliberately NOT changed (IP is correct there):**
- `scripts/authentik-domain-cutover.sh` preflight probe and `scripts/manage.sh` health check — container-direct/LAN probes that must work when DNS is down.
- Machine-token `TOKEN_URL` defaults in `hosts/shannon/services/openhands/agent-tools/mcp.py` and `mcp/mcp_server.py` — non-browser paths; no password manager involved.
- Vault `auth/oidc/config` issuer (`docs/security-auth.md`) — intentionally the LAN-IP form (recorded there).
- Historical log entries above that quote the IP form — they describe the state at the time.

**Durable authentik-side fix (not applied):** setting `AUTHENTIK_HOST_BROWSER`/brand `host_browser` (or the app root) would make authentik itself emit domain-form approval URLs for every client, removing the need for client-side rewriting. Left as a follow-up because it changes the outpost issuer contract (see the 2026-12-17 `InvalidIssuer` post-mortem) and needs a careful change window.

---

## Deploy permissions for developers (2026-12-19 pilot)

The first non-admin *capability* tier. Motivation: agents (OpenHands, Copilot) and human developers need to **ship** (`deploy_promote`) but must never touch Vault secret values, mutate containers, cut over GitOps, or power-cycle hardware.

### The tool: `deploy_promote(node, sha?, confirm)`

- **Gate:** `ROLE_DEVELOPER` + per-call `confirm=true` + server `MCP_ALLOW_WRITES=1` + `MCP_GITHUB_DEPLOY_TOKEN` configured. Four independent checks; any one failing denies.
- **What it does:** POSTs `workflow_dispatch` to `.github/workflows/promote.yml` (`{ref: "main", inputs: {node, sha}}`). Empty `sha` = deploy the `main` tip per the node's mode (main-by-default or pinned — promote.yml resolves the sha). It **starts** a deploy; it does not wait for completion. Watch: `gh run list --workflow promote.yml` or the MCP gitops/portainer tools after the fact.
- **Node allowlist:** `spark | fermi | oppy | shannon` — anything else is rejected before any network call. shannon gets a fleet-last warning in the response text.
- **Audit:** every dispatch prints an `AUDIT` line (subject, node, sha, confirm) to the server log.

### The credential: `MCP_GITHUB_DEPLOY_TOKEN` (least privilege)

Fine-grained PAT scoped to **this repo only**, permissions **Actions: read/write — nothing else** (no contents, no metadata beyond required, no admin, no secrets). It can *start deploys* and cannot read or modify code. Storage: Vault `secret/lab-mcp-github-deploy` → rendered into `~/gateway-stack/.env` on shannon. Rotation: mint a new PAT, update Vault + `.env`, redeploy the mcp service. If the token leaks, the blast radius is "someone can kick off promotes" — annoying, not a compromise (promote itself validates and probes).

### Per-user delegation (humans) — recommended pattern

The machine token is *not* how developers should deploy. Each developer logs in as **themselves** so the AUDIT line names a person, not a service account:

1. `POST http://shannon.local:9100/login` with LDAP credentials → short-lived session JWT carrying the user's tier (from `mcp-developers` membership).
2. Call `deploy_promote` with that session token.

Or, for interactive/agent clients already using the device flow: `scripts/lab-mcp-device-login.py` (authenticates as the logged-in user; tier = their groups). The device-flow proxy caches the subject for 24h — that cached subject is what `deploy_promote` audits as.

### OpenHands machine token (service account)

`lab-mcp-openhands` was **downgraded from admin to `mcp-developer` tier** as part of this pilot: the shared OpenHands sandbox token can read observability data and run `deploy_promote`, but Vault reads, container actions, UPS power, and npm config are all denied. Rationale: OpenHands sessions run unattended agent loops; a leaked sandbox token should not be an admin credential. Developers acting *through* OpenHands get personal attribution by using the login/device-flow path above rather than the mounted sandbox token.

### Rollout / verification checklist

- [ ] Fine-grained PAT minted (repo-scoped, Actions rw only) → Vault `secret/lab-mcp-github-deploy` → `~/gateway-stack/.env` (`MCP_GITHUB_DEPLOY_TOKEN=…`)
- [ ] `MCP_GROUP_DEVELOPER=mcp-developers` added to `~/gateway-stack/.env`; group appended to the "MCP LDAP Access — Allow MCP Tier Groups" policy (uuid `38508275-cd3b-4b06-af2c-8cdc4430e5db`)
- [ ] authentik group `mcp-developers` created; `matr` added (removed from `lab-admins`); `docker restart ldap_outpost`
- [ ] `lab-mcp-openhands` OAuth client roles restricted to developer tier
- [ ] Redeploy mcp (`hosts/shannon/deploy-mcp.sh`), then drills: `whoami` per tier; developer denied `vault_read_secret`/`portainer_container_action` (Unknown tool); `deploy_promote` on spark with `confirm=true` dispatches and the run goes green
