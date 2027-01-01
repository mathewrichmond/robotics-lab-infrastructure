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
| Portainer | `portainer-oidc` | **Native OIDC** (Portainer OAuth settings) — 2026-12-31: the wave-1 outpost proxy app `portainer` + its proxy provider were deleted and the app converted to the native OAuth2 provider (pk 59); Portainer's `OAuthSettings` hold the authentik client | `portainer.robotics-lab.org` (NPM rule 3, raw to `:9443`) → Portainer's own login page with the **"Login with OAuth" (authentik)** button → authentik → Portainer mints its own session (`OAuthAutoCreateUsers` on, so any authentik user gets an auto-created Portainer account). Raw `:9443` IP access remains as break-glass. | Own Portainer session minted from the authentik token (native-OIDC class — no outpost cookie sharing). |
| Dockge | `dockge` | **Outpost proxy (forward-auth)** — wave 1, same outpost `:9302` | `dockge.robotics-lab.org` (NPM rule 5) → outpost → authentik → Dockge. Raw `:5001` stays as break-glass. ~~`docker.robotics-lab.org` (NPM rule 14) ungated raw alias~~ **deleted 2026-12-31** — the ungated domain bypass was closed (Dockge already has its gated domain); the direct IP port `:5001` remains the only break-glass path. | Shared cookie SSO. |
| Prometheus | `prometheus` | **Outpost proxy (forward-auth)** — wave 1, same outpost `:9302` | `prometheus.robotics-lab.org` → outpost → authentik login → Prometheus. Raw `:9090` stays as break-glass (scraping targets hit IPs directly, never the domain). **Gate is authentik-login-only** — no per-provider group binding exists (see the enforcement note below). | Shared cookie SSO. |
| Netdata | `netdata` | **Outpost proxy (forward-auth)** — wave 4 (2027-01-02), proxy provider pk 60, same outpost `:9302` | `netdata.robotics-lab.org` (NPM rule 12) → outpost → authentik login → Netdata dashboard on spark. Raw `:19999` on spark stays as break-glass; Prometheus scrape jobs (`spark`/`fermi`/`oppy`) hit IPs directly on `:19999`, never the domain, so scraping is unaffected by the gate. Gate is authentik-login-only (no per-provider group binding). | Shared cookie SSO. |
| Upsnap | `upsnap-oidc` | **Native OIDC** (PocketBase `oauth2` provider `oidc`) — wave 3 (2026-12-27), authentik app `upsnap-oidc`, provider pk 57; the old outpost proxy app `upsnap` + gate were **deleted 2026-12-31** and NPM rule 9 now routes **raw** to `:8090` | `upsnap.robotics-lab.org` (NPM rule 9, raw) → Upsnap SPA → "Log in with authentik (SSO)" (PocketBase sends PKCE `code_challenge_method=S256`; provider redirect URIs cover `/api/oauth2-redirect` + `/api/oauth2-redirect/confirm` variants) → authentik login flow → PB token exchange → PocketBase session. Raw `:8090` break-glass (MCP + `upsnap_devices`/`upsnap_ports`/`upsnap_power_action` hit `:8090` directly); Upsnap superuser account remains a local break-glass login. | Own PocketBase session minted from the authentik OIDC token (native-OIDC class). **Gotcha:** the upsnap container needs the `authentik.robotics-lab.org:192.168.0.15` `extra_hosts` split-horizon pin — without it PB's token exchange hangs (public DNS, no hairpin) and login fails with "Missing or invalid authentication." |
| Open WebUI | `open-webui` | **Native OIDC** (`oauth2` provider) | Built-in "Sign in with OIDC" button on the login screen → redirect to authentik. | Own app session, minted from the authentik OIDC token. |
| Vault | `vault-oidc` | **Native OIDC** (Vault `jwt` auth method → authentik `oauth2` provider) — **NOT** behind the outpost: `vault.robotics-lab.org` (NPM rule 1) routes **raw** to `:8200`; a native-OIDC domain has no proxy app for the outpost to match and 400s ("no app for hostname"), which is correct behavior. | Vault's own login form at `vault.robotics-lab.org` → OIDC via Vault's `jwt`/`oidc` auth method → authentik → Vault mints a Vault token from the OIDC id_token (CLI: `vault auth login -m oidc`; also `?method=oidc` on the UI login page). **See the Vault OIDC section below.** | Vault token per login (default role `lab-readonly` → policies `default`+`lab-admins`, group-gated — see the Vault OIDC section). |
| MinIO Console | `minio-console` | **Native OIDC** (STS/`mc` API) | `mc` CLI / S3 API clients authenticate via authentik tokens. | API/STS token per client. **See the console caveat below.** |
| lab-mcp | `lab-mcp` | **Native OAuth2** (MCP/CLI client) | `mcp-user`/`mcp-developer`/`mcp-operator`/`mcp-admin` roles backed by OAuth2 tokens. | Bearer token per client. |
| lab-mcp-openhands | `lab-mcp-openhands` | **Native OAuth2** (OpenHands agent) | The OpenHands sandbox reaches lab-mcp with its own OAuth2 client. **Downgraded to `mcp-developer` tier (2026-12-19 pilot)** — read + `deploy_promote`/`deploy_release` only; no Vault reads, container actions, power control, or `mgmt_converge` (operator tier since 2027-01). | Bearer token per agent run. |

> **Deploy authorization (2027-01):** triggering deploys requires BOTH an MCP deploy-capable tier (developer for `deploy_promote`/`deploy_release`, operator for `mgmt_converge`) AND the dispatching account being in the repo-level deploy group (`deployments/deploy-group.txt` on `main`, enforced by the `deploy-group-preflight` job in every dispatch workflow, fail-closed). Policy + membership procedure: [deploy-group.md](deploy-group.md).
| LDAP Service | `ldap-service` | **LDAP provider** (not OAuth2) | Bind auth for LDAP-protocol apps (SSSD/PAM clients, Asustor ADM). | Per-bind session. |
| pgAdmin (fermi) | `pgadmin-fermi` | **Outpost proxy (forward-auth)** — wave 5 (2027-01-02), proxy provider pk 61, same outpost `:9302` | `pgadmin.robotics-lab.org` (NPM rule 19) → outpost → authentik login → pgAdmin on fermi (`:8080`). pgAdmin has no native OAuth, so its own local login remains after the gate (same class as Dockge/NPM). Direct fermi `:8080` stays as break-glass. Gate is authentik-login-only (no per-provider group binding). | Shared cookie SSO for the gate; pgAdmin's own session for its UI. |
| Asustor NAS (ADM) | `nas-adm` | **Launch-page app** — ADM has no OIDC/SAML client, so this app links out to `https://nas.robotics-lab.org` | User opens the `nas-adm` app in the authentik catalog → launch page → ADM's own login (backed by authentik via the **LDAP outpost**, so lab accounts work — no separate NAS password needed). | Per-app ADM session; identity is authentik-backed through LDAP binds. |
| Lab Email (MXroute) | `email` | **Outpost proxy gate + entitlement group** (2026-12-28; webmail domain moved to NPM proxy host 18 → `:9302` outpost on 2027-01-02) — app launch page links to `https://webmail.robotics-lab.org` (Roundcube on MXroute, LAN A record → `192.168.0.15`); gated by expression policy `mail-users-required` (`ak_is_group_member(request.user, name="mail-users")`) | User opens the `email` app in the authentik catalog → outpost gate → policy check → launch page with webmail URL + IMAP/SMTP connection info → logs in to Roundcube with the **mailbox password**. MXroute has no SSO (no SAML/OIDC), so mailbox-level auto-login is impossible — gate ≠ auto-land, same class as Dockge/NPM above. | Two sessions: shared-cookie outpost SSO for the gate; separate Roundcube session for the mailbox. **Entitlement:** membership in authentik group `mail-users` (or a child of it — `lab-admins` is a child, so lab admins inherit email access) means "mailbox is provisioned." No group membership → the app is invisible/blocked. |

> **Proxy-mode apps share one cookie SSO**: OpenHands (outpost `:9301`) plus the admin plane — Dockge, Prometheus, the NPM UI, Lab Email (webmail gate) and Netdata behind the dedicated `core_sso_outpost` (`:9302`, separate container = separate blast radius; see the compose comments). One authentik login covers them in the browser. Portainer left the outpost in front of its native OAuth (2026-12-31). Native-OIDC apps (Open WebUI, Portainer, Upsnap) each open their *own* session from an authentik token, so you sign into each once per browser session — they do **not** share the outpost cookie. To reduce repeat prompts for native-OIDC apps, raise the global session lifetime under **authentik → System → Brands/Login flows** (the default flow's session duration), rather than proxying them.
>
> **Outpost gate ≠ app auto-login (verified 2026-12-21):** the outpost is the *access-control gate* — an unauthenticated visitor is bounced to the authentik login before ever reaching the app. That is the security boundary and it works for every proxy app. But "passed the gate" does **not** mean the app itself is logged in: an app only auto-lands if it *consumes* the `X-authentik-username` header (Prometheus, OpenHands do — they land logged in). Apps that don't consume the header still show their **own** login form after the gate:
> - **Dockge** (1.5.0) has no header-trust / shared-password / OAuth support in its backend — it always shows its own login (an `akadmin` user with a bcrypt hash exists in its SQLite `user` table). Cannot auto-land in v1.5.0. **Stale setup-wizard quirk (2026-12-25):** if the container is recreated while its data dir momentarily appears empty, 1.5.0 latches an in-memory `needSetup` flag at startup and never re-checks — every later page load then says "Redirect to setup page" even though the DB still has the `akadmin` user. Fix: `docker restart core_dockge` (clean startup shows no "No user, need setup" line). Do **not** complete the setup form — it would overwrite the existing admin user.
> - **NPM UI** (Nginx Proxy Manager) has no native OAuth — shows its own login after the gate.
> - **Upsnap** (PocketBase-based) ignores `X-authentik-username` — it now has **native OIDC** (wave 3): its SPA shows a "Log in with authentik (SSO)" button and mints its own PocketBase session from the authentik token. Since 2026-12-31 the outpost gate is **gone** — NPM rule 9 serves the raw app; the SSO button is the only login path for browser users (the local superuser remains break-glass).
>
> For both, the outpost gate is the access control and the app's own login is functional; this is intentional, not a regression. Do not "fix" it by forcing SSO — upgrade the app (if a version adds header trust) or leave as-is.
>
> **Wave-1 live state (verified 2026-12-31):** the repo side is landed (`sso_outpost` service, `sso_status` MCP tool, CI probes) and the authentik objects exist. NPM reroutes: rule 4 (prometheus), 5 (dockge), 6 (proxy/npm-ui) → `:9302` outpost gate; rule 3 (portainer) was rerouted to the outpost then **reverted to raw `:9443`** when Portainer moved to native OAuth (2026-12-31); rule 9 (upsnap) is raw `:8090` (native OIDC, gate deleted). Vault (rule 1) does **not** route through the outpost — it is a native-OIDC app served raw (see the Vault row above and the Vault OIDC section). `docker.robotics-lab.org` (rule 14) was **deleted 2026-12-31** — the ungated Dockge domain alias no longer exists (the gated path is `dockge.robotics-lab.org`); direct IP `:5001` remains break-glass. Issue #102 is resolved.
>
> **Proxy-gate enforcement level (verified 2026-12-31):** the outpost gate requires a **successful authentik login** — unauthenticated visitors are bounced to the login flow, so prometheus/upsnap/portainer/dockge cannot be accessed anonymously. However, **no policy bindings restrict the proxy providers to a group**: the bindings API targets applications (and flows), never providers, and the live bindings list contains none targeting the wave-1 providers — any authentik-authenticated user passes the gate. The "gated to `lab-admins`" wording that appeared in earlier revisions of this doc and in [remote-ops-runbook.md](remote-ops-runbook.md) step 6 was aspirational, not the live state. If a hard group gate is required, enforce it *inside* the app (Portainer/`lab-admins`-equivalent local group, Docker socket ACLs) or add an in-app authorization layer; do not assume the outpost gate is admin-only.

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

The MinIO **browser console** in the pinned release (`RELEASE.2025-09-07`, image `192.168.0.15:5000/lab/minio:latest`) only exposes a **form login** — there is no OIDC "Sign in" button in the web UI (re-verified from the served console bundle on 2026-12-18: the SPA renders only the credential form). The `minio-console` authentik app powers **STS / `mc` / S3-API** clients only, not the console login screen. This is a MinIO release limitation, not a misconfiguration.

**Root cause pinned to source (2026-12-22, supersedes the "pin an older/newer release" advice):** the OIDC console-login feature was *removed from the console module itself*, so **no current MinIO release can show the button**:

* The console SPA is a Go module pinned by the MinIO server build. Our release (`RELEASE.2025-09-07`) and the newest upstream release (`RELEASE.2025-10-15`) both pin console module `v1.7.7-0.20250905210349-2017f33b26e1`; at that tag `api/user_login.go` `getLoginDetailsResponse()` unconditionally returns `loginStrategy: "form"` with no provider logic (the live server confirms: `GET /api/v1/login` → `{"loginStrategy":"form"}`). The last console release that had the OIDC login path is `v1.7.6` (form → redirect when OIDC providers exist); everything after it has the feature deleted.
* Restoring the button would therefore require downgrading the *console module* below the feature removal — not available through any current server image.

**Where the OIDC config actually lives (env-only, and that's by design — do not "migrate" it blindly):** MinIO resolves env vars over the stored config (`ResolveConfigParam`: env > config store > default). The lab's authentik provider is configured exclusively through `MINIO_IDENTITY_OPENID_*_AUTHENTIK` env vars, and MinIO **never persists env config into its own config store** — verified live via `mc admin config get local identity_openid`: the stored `AUTHENTIK` target is present but empty, and the env values appear only as `#` comments. That is expected: env is the highest-precedence layer and the provider loads from it for STS/API role mapping (which works). Two operational consequences:

* If you ever move this config into the stored config via `mc admin config set`/the idp-cfg API, set `enable=on` explicitly on the `identity_openid:AUTHENTIK` target — `openid.LookupConfig` treats an explicitly-set `enable` as governing and would skip a provider whose `enable` parses false. A stored target with `enable` present but empty client id/secret would **break** the working env-based login, so the migration is a coordinated env-removal + config-write + restart, not a copy-paste.
* `identity_openid` is **not** in MinIO's dynamic-config subsystem set, so `mc admin config set` does not apply it live (no `x-minio-config-applied` header); it takes effect only after a server restart. `set-config-kv` also validates the config by fetching the discovery doc live, so the change fails fast if authentik is unreachable.

The OIDC wiring that WAS landed on 2026-12-18 (PR #5: `extra_hosts` pin for the authentik discovery doc in `hosts/fermi/docker-compose.yml`) stays in place for STS/`mc` clients.

## Vault OIDC (native OIDC via the `jwt` auth method)

Vault has no built-in OIDC *login* button of its own, but it authenticates
users through the **`jwt` auth method**, which accepts any OIDC provider's
id_token. We point that `jwt` method at an authentik OAuth2 provider, so a
user who logs in through authentik lands in Vault with a Vault token.

**Live config (must be reproduced on rebuild / re-seed):**

- **authentik app** `vault-oidc` (slug `vault-oidc`), policy mode `any`.
- **authentik OAuth2 provider** `vault-oidc` (live PK 55):
  - **Public client** (no client secret — Vault is a browser/CLI-side client).
  - `client_id` `sX3EfgNRS1cwvtiCk0SyIx81LL4Q235JQSXC4sXs`.
  - `sub_mode` = `user_username` (the id_token `sub` is the username, which
    Vault's `user_claim` maps directly).
  - `redirect_uris` (exact, all three required — Vault's UI and API paths differ):
    - `https://vault.robotics-lab.org/v1/auth/oidc/oidc/callback`
    - `https://vault.robotics-lab.org/ui/vault/auth/oidc/oidc/callback`
    - `http://127.0.0.1:8200/v1/auth/oidc/oidc/callback`
  - **Signing key** required on the provider (JWKS `{}` pitfall — without a
    signing key the id_token can't be verified by Vault's `jwt` method).
  - `response_mode` = `form_post` (Vault expects the id_token posted back, not
    a query-string code exchange).
- **Vault `auth/oidc/config`** (the `jwt` method configured for OIDC):
  - `issuer` `http://192.168.0.15:9002/application/o/vault-oidc/`
    (the authentik OAuth2 discovery base — LAN IP, because Vault runs on the
    gateway and must reach authentik without hairpin DNS).
  - `client_id` as above; `oidc_response_mode=form_post`.
- **Vault role `lab-readonly`** (default role) final state:
  - `groups_claim=""` (**explicitly empty** — authentik's group claim was the
    source of an earlier "entitlements claim not found" failure; leave blank).
  - `user_claim=sub`.
  - `token_policies=[default, lab-admins]`.
  - `bound_claims={"groups": "lab-admins"}` (2026-12-31) — group-gates the
    **default** role: authentik only emits a `groups` claim for the
    `lab-admins` scope, so a token from a non-`lab-admins` user fails the
    bound-claim check and the authorize call errors instead of minting a
    token. Without this binding the default role would mint tokens for ANY
    authenticated user (the `default` policy alone is near-useless but the
    token still lands).
  - `token_explicit_max_ttl` / bound redirect URIs as configured.
- **Vault role `lab-admins`** (secondary role, same mount):
  - `user_claim=preferred_username`, `groups_claim="groups"`,
    `policies=[lab-admins]`, single redirect URI
    `https://vault.robotics-lab.org/ui/callback`.
- **NPM rule 1** (`vault.robotics-lab.org`) routes **raw** to
  `192.168.0.15:8200` — NOT through the outpost. A native-OIDC app has no
  proxy provider, so the outpost correctly returns 400 "no app for hostname"
  for the domain; routing it through the outpost breaks the UI entirely
  (2026-12-31 regression + fix). OIDC happens *inside* Vault's login flow.
  Note the NPM container's `127.0.0.1` is the NPM container itself — Vault
  upstreams must use `192.168.0.15`.

**Gotchas (learned the hard way):**

- The Vault `jwt` plugin **retains omitted values on rewrite** — when you
  PATCH `auth/oidc/config` or a role, fields you don't send are *kept*, not
  cleared. To clear `groups_claim` you must send it explicitly as `""`.
- The Vault UI landing (postMessage handshake back to the UI after the OIDC
  redirect) can't be fully driven in a headless harness; **login is verified
  at the API level** (`vault auth login -m oidc` returns a valid token with
  the expected policies). The browser flow is the same exchange.
- The Vault OIDC **client_id/secret** should be persisted to Vault KV at
  `secret/authentik/oidc-vault` so a re-seed can reproduce the provider.

### Onboarding a new app (pattern)

1. **Proxy-mode app (recommended for web dashboards):** create an authentik **Application + Proxy provider + outpost service**, copy the OpenHands outpost wiring in [`hosts/shannon/docker-compose.yml`](../hosts/shannon/docker-compose.yml) (outpost block), and front the app with NPM. The app sees the `X-authentik-username` header and never asks for its own credentials.
2. **Native-OIDC app (has an "OIDC" login option):** create an **Application + OAuth2 provider**, set the provider's redirect URI to the app's callback, and feed the client id/secret + issuer URL through the app's env (D3 model: secrets in `/var/lab/gitops/<host>.env`, which lives on the gateway at `~/gateway-stack/gitops/<host>.env` and on the node — Portainer reads the **gateway-side** copy). **Important:** every OAuth2 provider must have a signing key configured or its JWKS endpoint returns `{}` (empty JSON), causing OIDC clients (e.g. Open WebUI) to fail with "Missing expected key 'keys' in OAuth response". In authentik admin, open the provider and set **Signing Key** to "authentik Internal JWT Certificate".
3. **CLI/API tool:** create an **Application + OAuth2 provider** and document the token fetch in [`docs/service-registry.md`](./service-registry.md).

> **Post-upgrade client-cache pitfall (2026-12-20):** Open WebUI serves the SPA from immutable, hash-named chunks, so any version bump invalidates every cached chunk reference. A browser still holding the previous build's shell (e.g. after the v0.11.4 → v0.14.3 bump) requests dead chunk hashes, gets 404s, and SvelteKit reload-loops forever — the UI hangs on the splash screen with a flickering favicon. This is purely client-side; the fix is a cache-bypassing hard reload (steps in the spark SETUP.md "Open WebUI stuck on the splash screen" troubleshooting entry).

After any provider change, redeploy the owning stack (see the `lab-gitops` skill) — and for shannon, run `python3 ~/gateway-stack/auto_unseal.py` after a forced redeploy (Vault re-seals).

## Integration coverage snapshot (2026-12-21 checkup)

Live-verified against authentik (`authentik_apps` / `authentik_users` MCP tools) and NPM (`npm_hosts`) on 2026-12-31.

### Integrated with unified auth (16 authentik applications)

| App | Mechanism | Status |
|---|---|---|
| Open WebUI | native OIDC | ✅ integrated |
| OpenHands | outpost proxy (forward-auth) | ✅ integrated — ⚠️ gateway path (`shannon.local:9301`) was timing on upstream at checkup while the container itself was healthy; see monitoring doc |
| Portainer | native OIDC via Portainer OAuth settings | ✅ integrated (2026-12-31) — outpost gate app/provider deleted, NPM rule 3 raw to `:9443`, "Login with OAuth" button on its native login page |
| Dockge | outpost proxy (forward-auth) | ✅ integrated via `dockge.robotics-lab.org` (NPM rule 5) — gate is authentik-login-only (no group binding); ungated `docker` alias (rule 14) deleted 2026-12-31 |
| Prometheus | outpost proxy (forward-auth) | ✅ integrated (NPM rule 4) — gate is authentik-login-only (no group binding) |
| Netdata | outpost proxy (forward-auth) | ✅ integrated (2027-01-02, wave 4) — `netdata.robotics-lab.org` (NPM rule 12) → `:9302` outpost → authentik login; raw spark `:19999` remains break-glass and Prometheus scrapes hit IPs directly, unaffected |
| NPM admin UI | outpost proxy gate | ✅ integrated (NPM rule 6) — gate only; NPM has no OAuth, its own login remains functional after the gate |
| Vault | native OIDC via Vault `jwt`/`oidc` auth method (raw route, NOT outpost) | ✅ integrated (2026-12-31) — OIDC inside Vault; default role group-gated via `bound_claims` |
| UPSNap | native OIDC (raw route, NOT outpost) | ✅ integrated since 2026-12-27; duplicate `upsnap` outpost app deleted 2026-12-31 — NPM rule 9 raw to `:8090`, "Log in with authentik (SSO)" button on the Upsnap login page; superuser account remains break-glass; power actions also MCP-gated |
| lab-mcp | native OAuth2 (device-grant for humans, per-client for machines) | ✅ integrated |
| lab-mcp-openhands | native OAuth2 (dedicated machine client) | ✅ integrated |
| MinIO Console | native OIDC — **STS/`mc`/S3-API clients only**, not the console login (release limitation, see caveat above) | ✅ partial by design — verified 2026-12-31: the deployed console build has no federated/social login path at all; the console keeps its native login (raw NPM rule 17). Server-side `MINIO_IDENTITY_OPENID` on the S3 API would be the remaining option |
| LDAP Service | LDAP provider (bind auth for SSSD/PAM/ADM) | ✅ integrated |
| pgAdmin (fermi) | outpost proxy (forward-auth) | ✅ integrated (2027-01-02, wave 5) — `pgadmin.robotics-lab.org` (NPM rule 19) → `:9302` outpost → authentik login; pgAdmin keeps its own local login after the gate; fermi `:8080` break-glass |
| Asustor NAS (ADM) | launch-page app (LDAP-backed identity) | ✅ integrated (2027-01-02, wave 5) — catalog entry links to `https://nas.robotics-lab.org`; ADM logins authenticate against authentik via the LDAP outpost |
| Lab Email (MXroute) | outpost proxy gate + `mail-users` entitlement policy | ✅ integrated (2026-12-28) — gate only; mailbox login is MXroute-native (no SSO possible) |

> Duplicate-app cleanup (2026-12-31): the old duplicate `vault-ui` app and its orphan proxy provider (pk 52, "Vault UI Proxy v2") were deleted. The upsnap duplicate (`upsnap` outpost-gate app) and the portainer duplicate (`portainer` proxy-gate app + orphan provider pk 45) were deleted the same day as each service moved to native OIDC — the catalog now shows exactly one entry per service.

### NOT integrated — retains its own auth (intentional for now)

These services still use their own credentials. Most are infrastructure planes where the app's own admin auth (or a master key) is the access boundary today; onboarding them is per-app work following the pattern in "Onboarding a new app" above:

| Service | Current auth | Integration note |
|---|---|---|
| LiteLLM router (`llm`, NPM rule 15) | master key | **do NOT proxy-gate** (decided 2027-01-02): Prometheus scrapes `192.168.0.15:4000/metrics/` with auth off and a gateway 302s the scrape; native OIDC requires LiteLLM's DB mode (out of scope). Revisit if DB mode is ever adopted |
| Homebridge | PIN | non-Lab service; leave |
| MLflow (fermi) | none | currently *broken* (probe/PGPASSWORD regression) — fix before considering SSO |
| FiftyOne | none | proxy-mode candidate |
| Open WebUI raw `ui` (NPM rule 13 → spark `:3000`) | none at raw route | the SSO path is the outpost/native-OIDC domain route; the raw LAN route bypasses it — consider firewalling |
| Triton (http/grpc) | none | inference server; no user-facing login concept |
| code-server (where present) | per-user VS Code auth | maps to LDAP users already via SSSD on Linux nodes |
| Dockge raw `docker` alias (former NPM rule 14 → `:5001`) | local account | ~~ungated break-glass alias~~ **deleted 2026-12-31** — the ungated domain bypass was closed; the only remaining raw path is direct IP access to `:5001` on shannon |

### Directory state at checkup

- **3 real human accounts** (akadmin, labadmin, matr) + 6 service accounts (3 `client_credentials` MCP clients + 3 outpost service-accounts). Service accounts are expected. The `mcp-tier-test2` test account and its Vault secret `secret/lab-test` were **deleted 2027-01-02** (wave 4 cleanup). A leftover `tier-basic-test` account remains as of the 2027-01 launch-readiness checkup and is tracked for deletion in [user-lifecycle.md](user-lifecycle.md) P0.

## User onboarding readiness checklist

Before adding real users:

1. **Tier-group hygiene (the #1 gotcha).** MCP login and LDAP binds are gated on membership in the tier groups bound to the `ldap-service` app: `mcp-users`, `mcp-operators`, `mcp-admins` (and `lab-admins` additionally gates OpenHands). A user with a valid password but **no** tier-group membership gets a uniform 401 ("LDAP bind failed") — it looks like a bad password but is a group-access problem. Define the groups first, then add users to them.
2. **Decide each new user's tier at creation time** — base tier (any tier-group member), operator (day-to-day inspection + container/power actions when writes enabled), admin (Vault read/write, root-equivalent; keep minimal).
3. **Remove or repurpose test accounts** so the directory has no ambiguous accounts once real users arrive — `mcp-tier-test2` was deleted 2027-01-02; the leftover `tier-basic-test` is the remaining one (tracked in [user-lifecycle.md](user-lifecycle.md) P0).
4. **Mint human MCP tokens via the device grant** (`scripts/lab-mcp-device-login.py`), not static tokens — static tokens are break-glass only and trip `LabMCPBreakGlassAuth` by design.
5. **Browser SSO expectations:** only the outpost-proxy app (OpenHands) shares cookie SSO; native-OIDC apps each open their own session (see logout semantics above).
6. **Do not proxy critical infrastructure through the outpost without a break-glass path** — if authentik or the outpost is down, proxy-mode apps are unreachable. Keep local admin accounts for Portainer, NPM, and Vault.
7. **Deploy access is a second, separate list.** An MCP tier group grants a deploy *capability*, but actually dispatching a deploy also requires the account to be in the repo-level deploy group (`deployments/deploy-group.txt` on `main`, fail-closed). Membership in `mcp-developers` does NOT imply deploy-group membership and vice versa — see [deploy-group.md](deploy-group.md).