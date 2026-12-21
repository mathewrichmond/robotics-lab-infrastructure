# Security & Authentication

**Last verified against code on 2026-12-18**
<!-- Sources checked: hosts/shannon/docker-compose.yml, hosts/spark-902f/docker-compose.yml, hosts/fermi/docker-compose.yml, provisioning/ansible/templates/sssd.conf.j2, live authentik postgres (authentik_core_application / *_provider tables) -->

Local lab subdomains run behind trusted TLS encryption entirely within the private network perimeter. This keeps dashboards secure and prevents data exposure to the public wide area internet connection.

## Reverse Proxy Architecture

* **The Entrance Engine:** Nginx Proxy Manager runs inside the Colima runtime on shannon.local, listening on ports 80 and 443\. All internal system domains map to this single junction point.
* **Dashboard Abstraction:** Rather than accessing applications via awkward socket definitions (e.g., 192.168.0.15:8200 for Vault or 192.168.0.15:9000 for Portainer), Nginx absorbs the traffic at the TLS boundary and passes it securely to internal container bridges.

## Automated Certificate Management

* **DNS Wildcard Loopback:** A wildcard host record is set inside the UCG-Max network configuration application. This maps any lookup matching \*.robotics-lab.org straight back to shannon.local's static IP address (192.168.0.15).
* **ACME DNS-01 Challenge Configuration:** Nginx Proxy Manager functions as a secure automated Let's Encrypt client. Rather than using an HTTP-01 challenge (which requires opening inbound router port 80 to the public web), it uses the **DNS-01 challenge**.
* **The Challenge Execution:** Nginx interacts with your public domain registrar's API (e.g., Cloudflare, Route53) to write a temporary text verification string. Let's Encrypt verifies this string globally and generates a matching wildcard certificate (\*.robotics-lab.org). This provides trusted HTTPS lane enforcement for all lab assets natively, without exposing internal addresses to public networks.

## Centralized User Authentication & Identity Management

To prevent file permission errors or account synchronization bugs across matching network file systems, a single user directory layer synchronizes all machine credentials.

### Authentik & LDAP Outpost Integration

* **Identity Master Plane (Authentik):** Deployed inside the core container stack on shannon.local, Authentik serves as the central directory database for passwords, groups, and permissions. It supports linking your primary upstream account profiles (such as Google OIDC or GitHub Developer IDs) to handle your root authorization panel.
  * Host-mapped HTTP port: `${AUTHENTIK_PORT_HTTP:-9002}` (container internal:9000) — see [`hosts/shannon/docker-compose.yml`](../hosts/shannon/docker-compose.yml) lines 132–133.
* **Directory Server Engine (LDAP Outpost):** Authentik projects its directory database to an internal LDAP provider. This provider listens locally across the control network on standard ports (389 for standard directory checks, 636 for secure encrypted handshakes).
* **The Master User Profile (labadmin):** A uniform user profile is created with numeric attributes synchronized across all layers:
  * **Unified Identifiers:** The same `labadmin` username exists on every node, but numeric UIDs are per-host by design (see [`provisioning/ansible/inventory.ini`](../provisioning/ansible/inventory.ini)): Shannon = 504, Fermi = 1000, Spark & Oppy = 1001. NFS exports from Fermi use `all_squash → anonuid/anongid=1000`, so cross-node file ownership stays consistent regardless of the client's local UID.
  * **Attributes Passing:** Custom metadata arrays inside Authentik pass home execution shells, default login tracking target directories, and system public SSH keys directly down to connected machines.

### Multi-Node Authentication Mapping

* **Asustor NAS Client Integration:** Linked to the active directory via ADM **Access Control \> Domain/LDAP** on fermi.local. Shared folder access control lists inherit this user tree directly, assigning explicit storage read/write boundaries to user identities.
* **Linux Client Interception (spark-902f.local):** Bound to the central LDAP endpoint using the System Security Services Daemon (SSSD) and Pluggable Authentication Modules (PAM). The local kernel passes initial shell authentication requests to shannon.local to match users and handle permissions. SSSD configuration is managed via [`provisioning/ansible/templates/sssd.conf.j2`](../provisioning/ansible/templates/sssd.conf.j2). Fermi consumes identity through its ADM domain binding above instead of SSSD.
* **Ubuntu Inference Workstation (oppy.local):** Re-imaged from Windows (2026-10-01) — now has full Linux break-glass parity with the other nodes: local `labadmin` (UID 1001) plus the maintenance SSH key, public-key-only sshd (see BREAKGLASS.md model). It sits in the `[compute]` Ansible inventory group, so the same SSSD/Authentik LDAP integration + break-glass key injection as spark applies via the common/compute roles; [`hosts/oppy/setup.sh`](../hosts/oppy/setup.sh) handles the non-privileged bring-up (vLLM on the RTX 5090 + Netdata + Portainer Edge).

## Single Sign-On Application Matrix

Web apps and services are onboarded into authentik with one of **three integration mechanisms**. Pick the lightest one that the application supports; everything shares the same authentik user directory, so a single login covers the whole lab.

| Application | Slug | Mechanism | How the user logs in | Session model |
|---|---|---|---|---|
| OpenHands | `openhands` | **Outpost proxy (forward-auth)** | Browser hits the app → outpost calls authentik `/if/...` → redirect to the authentik login flow. | **Shared cookie SSO** — once you authenticate to authentik, every proxy-mode app reuses the `authentik_session` cookie; no re-prompt. |
| Open WebUI | `open-webui` | **Native OIDC** (`oauth2` provider) | Built-in "Sign in with OIDC" button on the login screen → redirect to authentik. | Own app session, minted from the authentik OIDC token. |
| MinIO Console | `minio-console` | **Native OIDC** (STS/`mc` API) | `mc` CLI / S3 API clients authenticate via authentik tokens. | API/STS token per client. **See the console caveat below.** |
| lab-mcp | `lab-mcp` | **Native OAuth2** (MCP/CLI client) | `mcp-user`/`mcp-operator`/`mcp-admin` roles backed by OAuth2 tokens. | Bearer token per client. |
| lab-mcp-openhands | `lab-mcp-openhands` | **Native OAuth2** (OpenHands agent) | The OpenHands sandbox reaches lab-mcp with its own OAuth2 client. | Bearer token per agent run. |
| LDAP Service | `ldap-service` | **LDAP provider** (not OAuth2) | Bind auth for LDAP-protocol apps (SSSD/PAM clients, Asustor ADM). | Per-bind session. |

> **OpenHands is the only proxy-mode app today**, so it is the only one that benefits from cross-app cookie SSO in the browser. Native-OIDC apps (Open WebUI, MinIO) each open their *own* session from an authentik token, so you sign into each once per browser session — they do **not** share the outpost cookie. To reduce repeat prompts for native-OIDC apps, raise the global session lifetime under **authentik → System → Brands/Login flows** (the default flow's session duration), rather than proxying them.

### Browser-facing authority: the domain, never the IP (2026-12-18)

All browser-facing auth redirects use `https://authentik.robotics-lab.org` — the raw-IP form `http://192.168.0.15:9002` triggers a "Not secure" warning and must not appear in flows. Three pieces keep this true; keep them in sync:

1. **Compose default** — `AUTHENTIK_HOST: ${OUTPOST_AUTHENTIK_HOST:-https://authentik.robotics-lab.org}` on `core_openhands_outpost` in [`hosts/shannon/docker-compose.yml`](../hosts/shannon/docker-compose.yml) (D3: the git-safe default IS the production value). `OUTPOST_AUTHENTIK_HOST` is set in both gateway env copies (`~/gateway-stack/.env` and `~/gateway-stack/gitops/shannon.env`).
2. **Embedded-outpost DB config** — the outpost instance `_config` must carry `authentik_host` + `authentik_host_browser` = the domain (PATCH `/api/v3/outposts/instances/<uuid>/`); the 2026.8.2 outpost validates the OAuth token's `iss` claim against this value and loops on mismatch.
3. **Split-horizon DNS pin** — `robotics-lab.org` now has a PUBLIC DNS record; the public IP does not hairpin from inside shannon's Colima VM, so any container using the domain as `AUTHENTIK_HOST` also carries `extra_hosts: authentik.robotics-lab.org:192.168.0.15` (same pattern as `nas_minio` on fermi).

The cutover script `scripts/authentik-domain-cutover.sh --apply <url>` on shannon handles 1–2 together and verifies the redirect chain.

### Logout semantics (what "log out" does and doesn't clear)

There is no single global logout across all apps today; each layer has its own session:

* **Authentik session** — the SSO anchor. Ending it at `https://authentik.robotics-lab.org/logout/` (or via the authentik user menu) stops *new* proxy/OIDC authentications. Apps' existing sessions are NOT revoked — neither the outpost proxy nor Open WebUI's OIDC session tracks RP-initiated/back-channel logout end (verified 2026-12-18: WebUI's `/oauth/oidc/logout` returns 200 but has no back-channel wiring).
* **Open WebUI session** — clearing it happens via WebUI's own sign-out or by restarting `spark_webui`; there is no OIDC-driven forced logout with the pinned WebUI release.
* **Practical effect** — after an authentik logout, already-authenticated apps stay usable until their own sessions expire (Open WebUI: `OAUTH_TOKEN_*`/session lifetime; outpost proxy: `authentik_session` cookie lifetime). If a hard kill-switch is ever needed, raising session lifetimes DOWN and restarting the affected containers is the current mechanism; a true single-logout requires proxying every app through the outpost (cookie SSO) or waiting for back-channel logout support in the pinned releases.

### MinIO console caveat (do not "fix" by forcing SSO)

The MinIO **browser console** in the pinned release (`RELEASE.2025-09-07`, image `192.168.0.15:5000/lab/minio:latest`) only exposes a **form login** — there is no OIDC "Sign in" button in the web UI (re-verified from the served console bundle on 2026-12-18: the SPA renders only the credential form). The `minio-console` authentik app powers **STS / `mc` / S3-API** clients only, not the console login screen. This is a MinIO release limitation, not a misconfiguration. If a single-identity MinIO console login is ever required, the fix is to pin an older/newer MinIO release that renders the OIDC button and add it to the lab registry — not to change authentik. The OIDC wiring that WAS landed on 2026-12-18 (PR #5: `extra_hosts` pin for the authentik discovery doc in `hosts/fermi/docker-compose.yml`) stays in place for STS/`mc` clients.

### Onboarding a new app (pattern)

1. **Proxy-mode app (recommended for web dashboards):** create an authentik **Application + Proxy provider + outpost service**, copy the OpenHands outpost wiring in [`hosts/shannon/docker-compose.yml`](../hosts/shannon/docker-compose.yml) (outpost block), and front the app with NPM. The app sees the `X-authentik-username` header and never asks for its own credentials.
2. **Native-OIDC app (has an "OIDC" login option):** create an **Application + OAuth2 provider**, set the provider's redirect URI to the app's callback, and feed the client id/secret + issuer URL through the app's env (D3 model: secrets in `/var/lab/gitops/<host>.env`, which lives on the gateway at `~/gateway-stack/gitops/<host>.env` and on the node — Portainer reads the **gateway-side** copy). **Important:** every OAuth2 provider must have a signing key configured or its JWKS endpoint returns `{}` (empty JSON), causing OIDC clients (e.g. Open WebUI) to fail with "Missing expected key 'keys' in OAuth response". In authentik admin, open the provider and set **Signing Key** to "authentik Internal JWT Certificate".
3. **CLI/API tool:** create an **Application + OAuth2 provider** and document the token fetch in [`docs/service-registry.md`](./service-registry.md).

> **Post-upgrade client-cache pitfall (2026-12-20):** Open WebUI serves the SPA from immutable, hash-named chunks, so any version bump invalidates every cached chunk reference. A browser still holding the previous build's shell (e.g. after the v0.11.4 → v0.14.3 bump) requests dead chunk hashes, gets 404s, and SvelteKit reload-loops forever — the UI hangs on the splash screen with a flickering favicon. This is purely client-side; the fix is a cache-bypassing hard reload (steps in the spark SETUP.md "Open WebUI stuck on the splash screen" troubleshooting entry).

After any provider change, redeploy the owning stack (see the `lab-gitops` skill) — and for shannon, run `python3 ~/gateway-stack/auto_unseal.py` after a forced redeploy (Vault re-seals).

## Integration coverage snapshot (2026-12-21 checkup)

Live-verified against authentik (`authentik_apps` / `authentik_users` MCP tools) and NPM (`npm_hosts`) on 2026-12-21.

### Integrated with unified auth (6 authentik applications)

| App | Mechanism | Status |
|---|---|---|
| Open WebUI | native OIDC | ✅ integrated |
| OpenHands | outpost proxy (forward-auth) | ✅ integrated — ⚠️ gateway path (`shannon.local:9301`) was timing on upstream at checkup while the container itself was healthy; see monitoring doc |
| lab-mcp | native OAuth2 (device-grant for humans, per-client for machines) | ✅ integrated |
| lab-mcp-openhands | native OAuth2 (dedicated machine client) | ✅ integrated |
| MinIO Console | native OIDC — **STS/`mc`/S3-API clients only**, not the console login (release limitation, see caveat above) | ✅ partial by design |
| LDAP Service | LDAP provider (bind auth for SSSD/PAM/ADM) | ✅ integrated |

### NOT integrated — retains its own auth (intentional for now)

These 14 NPM-fronted or node-local services still use their own credentials. Most are infrastructure planes where the app's own admin auth (or a master key) is the access boundary today; onboarding them is per-app work following the pattern in "Onboarding a new app" above:

| Service | Current auth | Integration note |
|---|---|---|
| LiteLLM router | master key | has OIDC support in upstream; good proxy-mode candidate |
| Portainer CE | local user/API key | no SSO in CE; outpost-proxy candidate (break-glass local admin must be kept) |
| Prometheus | none (LAN-trust) | low value — read-only metrics; proxy-mode if exposure grows |
| NPM admin UI | local account | keep local (bootstrapping dependency for the proxy plane itself) |
| Vault UI | token-based | keep token-based; Vault's own auth method is the boundary |
| UPSNap | PocketBase account | not on unified auth yet; power actions are MCP-gated in the meantime |
| Dockge | local account | compose editor — proxy-mode candidate |
| Homebridge | PIN | non-Lab service; leave |
| pgAdmin | local account | DBA tool; proxy-mode candidate |
| MLflow (fermi) | none | currently *broken* (probe/PGPASSWORD regression) — fix before considering SSO |
| FiftyOne | none | proxy-mode candidate |
| netdata | local/dashboard token | per-node daemon; low value |
| Triton (http/grpc) | none | inference server; no user-facing login concept |
| code-server (where present) | per-user VS Code auth | maps to LDAP users already via SSSD on Linux nodes |

### Directory state at checkup

- **3 real human accounts** (akadmin, labadmin, matr) + 1 test account (`mcp-tier-test2`) + 6 service accounts (3 `client_credentials` MCP clients + 3 outpost service-accounts). Service accounts are expected; the test account should be removed or clearly marked before real onboarding.

## User onboarding readiness checklist

Before adding real users:

1. **Tier-group hygiene (the #1 gotcha).** MCP login and LDAP binds are gated on membership in the tier groups bound to the `ldap-service` app: `mcp-users`, `mcp-operators`, `mcp-admins` (and `lab-admins` additionally gates OpenHands). A user with a valid password but **no** tier-group membership gets a uniform 401 ("LDAP bind failed") — it looks like a bad password but is a group-access problem. Define the groups first, then add users to them.
2. **Decide each new user's tier at creation time** — base tier (any tier-group member), operator (day-to-day inspection + container/power actions when writes enabled), admin (Vault read/write, root-equivalent; keep minimal).
3. **Remove or repurpose `mcp-tier-test2`** so the directory has no ambiguous accounts once real users arrive.
4. **Mint human MCP tokens via the device grant** (`scripts/lab-mcp-device-login.py`), not static tokens — static tokens are break-glass only and trip `LabMCPBreakGlassAuth` by design.
5. **Browser SSO expectations:** only the outpost-proxy app (OpenHands) shares cookie SSO; native-OIDC apps each open their own session (see logout semantics above).
6. **Do not proxy critical infrastructure through the outpost without a break-glass path** — if authentik or the outpost is down, proxy-mode apps are unreachable. Keep local admin accounts for Portainer, NPM, and Vault.