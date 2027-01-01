# Email Provisioning (MXroute × authentik)

Runbook for provisioning lab email on MXroute and gating access through
authentik's unified user/permission management. Phase 1 is manual mailbox
creation with authentik-managed *entitlement*; the unified automation roadmap
is at the bottom (design-only, not built).

## Architecture

- **Mail platform:** MXroute (plain IMAP/SMTP/POP + cPanel-family panel).
  No SSO support — no SAML/OIDC — so mailbox-level auto-login via authentik
  is impossible. This is the same "gate ≠ auto-land" class as Dockge/NPM.
- **Webmail:** Roundcube at `https://webmail.robotics-lab.org`
  (Cloudflare A record `webmail` → `192.168.0.15`, the gateway — changed
  from a CNAME to `sunfire.mxrouting.net` on 2026-12-31; a public CNAME
  let LAN browsers bypass the SSO gate entirely by hitting MXroute
  directly). On the **LAN**, the gateway NPM container serves it from a
  custom nginx vhost (`/data/nginx/custom/http_top.conf` on shannon at
  `~/gateway-data/nginx/data/nginx/custom/`) — it now serves
  **`mail.robotics-lab.org` only**, proxying directly to the MXroute
  origin (`https://109.236.88.143`, SNI `mail.robotics-lab.org`) for
  IMAP/SMTP clients, with a lab-issued Let's Encrypt cert
  (`--cert-name mail-lab`, certbot inside `gateway_proxy`,
  dns-cloudflare challenge). **`webmail.robotics-lab.org` left the custom
  vhost on 2027-01-02** and is an NPM-managed proxy host (id 18) fronting
  the **authentik outpost SSO gate** (see [Webmail SSO gate](#webmail-sso-gate-live)).
  `mail-lab` renewal is currently **manual** (no certbot cron/service found
  in the NPM container); the cert expires 2027-03-31.
- **Entitlement model:** membership in the authentik group **`mail-users`**
  (or a *child* group of it) means "this user's mailbox is provisioned."
  The expression policy `mail-users-required`
  (`ak_is_group_member(request.user, name="mail-users")`) is bound to the
  `email` application, so non-entitled users never see/reach the app.
- **Hierarchy:** `mail-users` is the **parent** of `lab-admins` (and of
  `authentik Admins` indirectly). authentik group semantics: members of a
  child group inherit their *parents'* entitlements — **not** the reverse.
  So lab admins (members of `lab-admins`, a child of `mail-users`) pass the
  policy; a plain `lab-admins`-only group would NOT. When building new
  hierarchies, remember: *the entitled group must be the ancestor.*
- **App entry point:** the authentik app catalog (`Lab Email`, slug
  `email`) — the outpost proxy gate checks the policy, then the launch page
  shows the webmail URL + IMAP/SMTP connection info. Since 2027-01-02 the
  webmail domain is an **NPM-managed proxy host** (id 18:
  `webmail.robotics-lab.org` → `http://192.168.0.15:9302`, wildcard cert
  `*.robotics-lab.org`, ssl_forced) — the same restart-resistant pattern as
  every other outpost-fronted app (Dockge, Prometheus). The hand-written
  custom vhost (`http_top.conf`) remains only for `mail.` (direct to
  MXroute); note only `root_top`, `events`, `http_top`, `http`, `stream`,
  and `root` custom filenames are included by NPM's nginx.conf.

## Webmail SSO gate (live)

**MXroute has no SSO/OAuth capability** — mailbox auth is plain
email/password (IMAP/SMTP/Roundcube basic auth). Full SSO into Roundcube is
therefore **impossible**; what we built is an *outpost-protected gate* in
front of the Roundcube login: authentik decides who may reach webmail, then
the user still enters mailbox credentials (unavoidable).

### Request path

```
https://webmail.robotics-lab.org
  → NPM proxy host 18 (generated conf: proxy_host/18.conf on shannon)
      forward http://192.168.0.15:9302 (host LAN IP + published port —
       stable across container restarts, unlike docker-network IPs)
  → authentik proxy outpost `core_sso_outpost` (container port 9000 =
      host port 9302; plain HTTP only, no TLS on the outpost)
  → 302 to authentik SSO, gated by the `mail-users` group policy
  → outpost proxies to Roundcube upstream https://mail.robotics-lab.org
    (the outpost connects with Host: mail.robotics-lab.org)
```

⚠ **Upstream quirk — why the internal_host is `mail.robotics-lab.org`, not
`sunfire.mxrouting.net`:** MXroute's LiteSpeed (109.236.88.143) routes
webmail vhosts by HTTP `Host:` header **only** — not SNI, not connect IP.
A request whose Host is anything other than `mail.`/`webmail.`
(`sunfire.mxrouting.net`, a raw IP, …) falls through to LiteSpeed's
47-byte default page reading "webserver is functioning normally" — the
exact symptom that looked like an NPM fallback leak but was actually
MXroute's no-match response. The authentik proxy outpost sends the
upstream `Host:` derived from `internal_host`, so the internal_host must
be a hostname MXroute recognizes: `https://mail.robotics-lab.org`.
(`internal_host_ssl_validation=false` makes the cert name mismatch
irrelevant; `mail.` resolves to 109.236.88.143 from the outpost and is
**never** in NPM, so there is no proxy loop.)

`mail.robotics-lab.org` must therefore **never** be added as an NPM proxy
host or custom vhost on the gateway — that would create a loop
(gateway → outpost → gateway → …). It is deliberately a Cloudflare/DNS
record only.

### Live config (2027-01-02)

- **Provider 58** (authentik Proxy provider for `Lab Email`):
  `internal_host=https://mail.robotics-lab.org`
  (updated from `https://sunfire.mxrouting.net` on 2027-01-01 — the
  sunfire Host leaked MXroute's 47-byte "webserver is functioning
  normally" default page to authenticated users; see request path above),
  `internal_host_ssl_validation=false`,
  `external_host=webmail.robotics-lab.org`, assigned to the
  **Admin Plane Outpost** (uuid `f1176d1f-8cb4-4a13-833e-08a755279885`).
- **NPM proxy host 18** (created via `POST /api/nginx/proxy-hosts` with the
  `NPM_API_TOKEN` from `~/gateway-stack/.env` on shannon):
  `webmail.robotics-lab.org` → `http://192.168.0.15:9302`,
  `certificate_id=1` (the `*.robotics-lab.org` wildcard, DNS-01 via
  Cloudflare, managed by NPM/certbot), `ssl_forced=true`,
  `block_exploits=true`.
- **`mail.robotics-lab.org`** continues to **bypass** the outpost and is
  served by the custom vhost proxying directly to MXroute, so IMAP/SMTP
  clients are unaffected.

### Browser troubleshooting

The SSO gate was verified end-to-end from the server side (302 → outpost
→ authentik authorize) and a real browser session completed SSO and
reached Roundcube. If a browser still shows something unexpected:

- **`webserver is functioning normally`** — two different pages produce
  this text; distinguish by who serves it:
  - **NPM fallback** — served only when TLS SNI/Host matches no configured
    server on the gateway. It means the request left the gateway path
    entirely. Since 2026-12-31 `webmail.robotics-lab.org` is a
    **Cloudflare A record → 192.168.0.15** (before that it was a public
    CNAME to MXroute, and a client resolving to MXroute's
    `109.236.88.143` bypassed the SSO gate entirely). If a device still
    sees the old target it has a stale resolver cache: check with
    `dig +short webmail.robotics-lab.org` (must be `192.168.0.15`), then
    hard-reload (⌘⇧R / clear cache). Note the A record is only reachable
    **on the LAN** — public visitors cannot use the webmail gate
    (accepted trade-off; use the MXroute panel for public webmail).
    Server-side test from anywhere on the LAN:
    `curl --resolve webmail.robotics-lab.org:443:192.168.0.15 https://webmail.robotics-lab.org/`.
  - **MXroute LiteSpeed default page** (47 bytes) — served by MXroute when
    the request arrives with an unrecognized HTTP `Host:` header. If this
    appears **after a successful authentik login** (i.e. the SSO gate
    worked), the outpost's `internal_host` is wrong: it must be
    `https://mail.robotics-lab.org` (MXroute only routes by Host header —
    see request path above). Verify with
    `docker exec authentik_postgres psql …` SELECT on
    `authentik_providers_proxy_proxyprovider.internal_host` where
    `oauth2provider_ptr_id=58`, then wait for the outpost's 5-minute
    refresh (or watch `docker logs core_sso_outpost` for a
    `loaded application … Email` entry).
- **Port 80 (`http://webmail.…`)** — proxy host 18 is `ssl_forced`; NPM
  serves an HTTP→HTTPS redirect for port 80 automatically. Use `https://`.
- **Browser HTTP/3 (QUIC)** — the gateway vhost terminates HTTP/1.1;
  if a browser pins a stale QUIC session the behavior can differ from
  curl. Disable `Experimental QUIC Protocol` in
  `chrome://flags` (or wait for the session to age out) when comparing
  against curl results.
- **404 at `authentik…/application/o/authorize/`** — the proxy provider
  has an `authentication_flow` bound. Proxy providers must leave it
  empty; only `authorization_flow` may be set (a bound auth flow throws
  `FlowNonApplicableException` → 404). Fix:
  `PATCH /api/v3/providers/proxy/<id>/` with
  `{"authentication_flow": null, "internal_host": "<unchanged>"}` —
  PATCH replaces omitted serializer fields with null, so always include
  `internal_host`.
- **502 on `webmail.` after a gateway-stack restart** — this happened
  2027-01-02 when the hand-written vhost hardcoded the outpost's
  docker-network IP (`172.19.0.4:9000`): a shannon stack restart reassigns
  docker IPs (the outpost moved to `172.19.0.10`), and the stale target
  returns 502 (openresty). **Never target docker-network IPs in vhosts** —
  use the host LAN IP + published port (`192.168.0.15:9302`), which is what
  every NPM-managed outpost route does. webmail was migrated to NPM proxy
  host 18 for exactly this reason; if a 502 recurs, check the outpost is
  up (`docker ps` on shannon, or MCP `portainer_containers`) and that
  `proxy_host/18.conf` still forwards to `192.168.0.15:9302`. The outpost
  speaks **plain HTTP only** — TLS attempts against :9302/:9445 fail.
- **`webserver is functioning normally` again, but curl works** (2027-01-01
  recurrence) — the custom vhost's `webmail.` location had drifted back to
  a docker-network IP (`172.19.0.10:9000`), which a stack restart had
  reassigned to **`core_litellm`** — so `webmail.` traffic was being
  proxied to LiteLLM's port 9000, not the outpost. This variant does NOT
  502; it answers with whatever LiteLLM returns, which browsers surfacing
  the roundtrip as the MXroute fallback experience. Same root cause and
  same rule: **never target docker-network IPs in vhosts.** Fixed by
  pointing the location at the durable target `192.168.0.15:9302` (host
  LAN IP + published port); backup `.bak-docker-ip-fix`. Note the custom
  vhost still shadows NPM proxy host 18 for `webmail.` traffic (first
  matching server block wins), so the vhost location MUST stay in sync
  with host 18's target.
- **`mail-users` group empty** — a group's parent/child hierarchy does
  NOT auto-populate members; add users directly (authentik UI group or
  `PATCH /api/v3/core/groups/<id>/ {"users": [<pk>]}`). The provider
  entitlement policy (`mail-users-required`) only matches existing
  members.

### ⚠ Split ownership — NOT GitOps-managed

The `mail.` custom vhost (`http_top.conf`) was edited **directly on
shannon**; it is hand-maintained and **not** covered by GitOps promote (a
promote/rollback of the gateway stack will not restore or overwrite it).
The `webmail.` route is the opposite: NPM proxy host 18 is a DB-backed NPM
object, so it survives restarts and stack redeploys (its generated conf is
regenerated by NPM). Backups of the custom vhost:
`http_top.conf.bak-pre-npm` (state with both hostnames),
`.bak-ip`, `.bak-sso-gate`, `.bak-mail-direct`, `.bak-fallback-fix`.

### Fallback-page leak fix (2026-12-31)

Symptom: some browsers/tools hitting `https://webmail.robotics-lab.org/`
(or the gateway IP) saw a plain-text page reading "webserver is
functioning normally". That page is **MXroute's LiteSpeed default
response** (47 bytes) — MXroute serves its webmail vhosts by HTTP
`Host:` header only; requests whose Host doesn't match `mail.`/`webmail.`
fall through to that generic page. Because `http_top.conf` is included
before NPM's generated blocks, the `mail.` vhost was the implicit
`default_server` for :443 and leaked to any non-mail Host.

Fix: `http_top.conf` now marks the vhost `listen 443 ssl default_server`
and adds a guard `if ($host !~* ^(mail|webmail)\.robotics-lab\.org$) {
return 444; }` — non-mail hosts get a connection reset instead of being
proxied to MXroute. Verified: no-SNI → reset; `mail.` → Roundcube;
`webmail.` → 302 to the authentik outpost. Backup of the pre-fix file:
`http_top.conf.bak-fallback-fix`.

### Rollback

To take webmail offline from the SSO gate, delete NPM proxy host 18
(`DELETE /api/nginx/proxy-hosts/18`) — webmail then falls back to NPM's
default site. To restore the old custom-vhost routing instead, restore
`.bak-pre-npm` and reload nginx inside `gateway_proxy`:

```sh
cp ~/gateway-data/nginx/data/nginx/custom/http_top.conf.bak-pre-npm \
   ~/gateway-data/nginx/data/nginx/custom/http_top.conf
docker exec gateway_proxy nginx -s reload
```

⚠ That backup hardcodes the outpost docker IP and will 502 after any stack
restart — it is a stopgap only, not a rollback target to keep.
`mail.robotics-lab.org` is untouched by either rollback.

## Phase 1: manual mailbox provisioning checklist

For each new user who needs email:

1. **Create the mailbox** in the MXroute panel
   (`https://webmail.mxroute.com`, postmaster login):
   - Mailboxes → Add mailbox: `firstname.lastname@robotics-lab.org`
     (or the lab's chosen address), set quota within plan limits.
   - Set an initial mailbox password; deliver it to the user out-of-band
     (Vault `secret/` entry or in person) — it is *not* the authentik password.
2. **Grant entitlement:** add the user to the authentik group `mail-users`
   (UI: Directory → Groups → mail-users → Users), or put them in a child
   group of `mail-users` if a tiered structure is wanted.
3. **Verify:** the user can log in to authentik and sees the `Lab Email`
   app; the launch page loads; Roundcube login succeeds with the mailbox
   credentials.
4. **Record** the mailbox in the panel's mailbox list (single source of
   truth for what exists) and optionally a Vault note.

### Mail client settings (give to users)

| Setting | Value |
|---|---|
| Webmail | `https://webmail.robotics-lab.org` (LAN only — NPM proxy + SSO gate) |
| IMAP | `robotics-lab.org`, port 993 (SSL) |
| SMTP | `robotics-lab.org`, port 465 (SSL/TLS) |
| Username | full email address |
| Password | mailbox password (set in step 1) |

### Deprovisioning checklist

1. Remove the user from `mail-users` (and any child groups) — this blocks
   the app immediately (policy + outpost cache may need a few minutes;
   force with **System → Policies → Clear cache** if needed).
2. In the MXroute panel (or `DELETE /domains/robotics-lab.org/email-accounts/{user}`
   via the API): disable or delete the mailbox. **Decide policy
   before deleting** — deletion destroys mail; disabling preserves it.
3. Revoke/rotate any shared credentials that used the mailbox.
4. Delete or archive the Vault secret `secret/email/<user>` once the
   retention decision is made (the Vault entry survives mailbox deletion).

> **Roundcube login is mailbox auth, not authentik.** MXroute has no SSO/
> OIDC — the authentik outpost gate controls *who can reach* the webmail
> login page, but the Roundcube form itself is plain IMAP basic auth. The
> password users type there is the **mailbox password** (set at
> provisioning), never their authentik password. "SSO gate ≠ auto-login"
> is a hard limit of the MXroute backend; see the roadmap's API notes for
> what automation *can* do (create/disable mailboxes, reset passwords).

## Unified provisioning roadmap (design-only — NOT built)

Target state: entitlement groups as the single source of truth, with
mailbox creation (and eventually deletion) driven from group membership.

- **Entitlement as trigger:** a small lab service (candidate: an MCP tool or
  a scheduled reconciler on shannon) watches `mail-users` membership changes
  and reconciles MXroute mailboxes against it. **Feasibility validated
  2027-01-01** — MXroute *does* have a public REST API available to all
  regular customers (not reseller-only):
  - Base `https://api.mxroute.com` (OpenAPI spec at `/openapi.yaml`,
    interactive docs at `/docs`). Backend is **DirectAdmin** (earlier notes
    assuming cPanel/WHM were wrong).
  - Auth via headers: `X-Server` (your mail server hostname, e.g.
    `*.mxrouting.net` — shown on the panel's API Keys page), `X-Username`
    (DirectAdmin username), `X-API-Key` (key created under Management
    Panel → Control Panel → Advanced → **API Keys**; the secret is shown
    only once). No per-key permissions or expiry.
  - Mailbox CRUD: `GET/POST /domains/{domain}/email-accounts`
    (create body: `username`, `password` 8–64 chars with upper+lower+digit,
    `quota` in MB / `limit` daily sends), plus
    `GET/PATCH/DELETE /domains/{domain}/email-accounts/{user}` (PATCH can
    reset passwords; create → 201, conflict → 409, delete → 204).
  - Rate limits: 200 GET/min, 60 writes/min; `429` + `Retry-After` on
    exceed. Errors: `{success:false, error:{code,message,field}}`.
  The remaining unknown is only the `mail-users` group-watch mechanism
  (authentik API polling vs. webhook); the provisioning API itself is a
  solved problem. The semi-automated checklist above remains the fallback
  until the reconciler is built.
- **Deletion stays a separate action:** group removal must NOT auto-delete
  mailboxes (data loss). Deprovision = group removal (access cut) + an
  explicit, separate mailbox-disable/delete action with a retention window.
- **Self-serve:** a request flow (issue template or catalog action) that
  creates the mailbox + group membership from one approval, instead of two
  manual steps.
- **Secrets:** mailbox initial passwords generated into Vault
  (`secret/email/<user>`), never chat/email plaintext.