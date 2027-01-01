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
  `~/gateway-data/nginx/data/nginx/custom/`) with a lab-issued Let's
  Encrypt cert (`--cert-name mail-lab`, certbot inside `gateway_proxy`,
  dns-cloudflare challenge — covers `mail.` + `webmail.`). The webmail
  vhost now fronts the **authentik outpost SSO gate** (see
  [Webmail SSO gate](#webmail-sso-gate-live)); `mail.robotics-lab.org`
  still proxies to the MXroute origin (`https://109.236.88.143`, SNI
  `mail.robotics-lab.org`) for IMAP/SMTP clients. Renewal is currently
  **manual** (no certbot cron/service found in the NPM container); the
  cert expires 2027-03-31.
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
  shows the webmail URL + IMAP/SMTP connection info. There is deliberately
  **no NPM proxy host** for webmail — TLS at the gateway is served by the
  hand-written vhost above (the NPM REST API in 2.15.1 exposes almost no
  endpoints, so custom nginx conf is the sanctioned extension point; only
  `root_top`, `events`, `http_top`, `http`, `stream`, and `root` custom
  filenames are included by NPM's nginx.conf — anything else is silently
  ignored).

## Webmail SSO gate (live)

**MXroute has no SSO/OAuth capability** — mailbox auth is plain
email/password (IMAP/SMTP/Roundcube basic auth). Full SSO into Roundcube is
therefore **impossible**; what we built is an *outpost-protected gate* in
front of the Roundcube login: authentik decides who may reach webmail, then
the user still enters mailbox credentials (unavoidable).

### Request path

```
https://webmail.robotics-lab.org
  → gateway nginx vhost (custom http_top.conf on shannon)
  → authentik proxy outpost `core_sso_outpost` (172.19.0.4:9000)
      (host port 9302 maps to container port 9000; the vhost targets the
       container-network address 172.19.0.4:9000 directly)
  → 302 to authentik SSO, gated by the `mail-users` group policy
  → outpost proxies to Roundcube upstream https://sunfire.mxrouting.net
    with the original Host header preserved
```

Why `sunfire.mxrouting.net` works as the upstream even though the browser
asked for `webmail.robotics-lab.org`: MXroute's vhost accepts
`Host: webmail.robotics-lab.org` (it is the account's configured custom
hostname), and authentik source analysis of the 2026.8.2 Go proxy outpost
confirmed the **inbound Host header is forwarded unchanged to upstream** —
so the outpost can rewrite only the destination, not the Host.

### Live config (2026-12-31)

- **Provider 58** (authentik Proxy provider for `Lab Email`):
  `internal_host=https://sunfire.mxrouting.net`,
  `internal_host_ssl_validation=false`,
  `external_host=webmail.robotics-lab.org`, assigned to the
  **Admin Plane Outpost** (uuid `f1176d1f-8cb4-4a13-833e-08a755279885`).
- **`mail.robotics-lab.org`** continues to **bypass** the outpost and
  proxies directly to MXroute, so IMAP/SMTP clients are unaffected. The
  webmail TLS config also proxies straight to MXroute when the outpost is
  down (host-based fallthrough).

### Browser troubleshooting

The SSO gate was verified end-to-end from the server side (302 → outpost
→ authentik authorize) and a real browser session completed SSO and
reached Roundcube. If a browser still shows something unexpected:

- **`webserver is functioning normally`** — that is NPM's default fallback
  page, served only when TLS SNI/Host matches no configured server. It
  means the request left the gateway path entirely. Since 2026-12-31
  `webmail.robotics-lab.org` is a **Cloudflare A record → 192.168.0.15**
  (before that it was a public CNAME to MXroute, and a client resolving
  to MXroute's `109.236.88.143` bypassed the SSO gate entirely). If a
  device still sees the old target it has a stale resolver cache: check
  with `dig +short webmail.robotics-lab.org` (must be `192.168.0.15`),
  then hard-reload (⌘⇧R / clear cache). Note the A record is only
  reachable **on the LAN** — public visitors cannot use the webmail gate
  (accepted trade-off; use the MXroute panel for public webmail).
  Server-side test from anywhere on the LAN:
  `curl --resolve webmail.robotics-lab.org:443:192.168.0.15 https://webmail.robotics-lab.org/`.
- **Port 80 (`http://webmail.…`)** — only 443 is in the custom vhost;
  plain HTTP currently lands on NPM's default site. Use `https://`.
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
- **502 on `webmail.`** — the vhost's `location /` must send the webmail
  branch to the outpost over **plain http** (`http://172.19.0.4:9000`,
  the docker-network IP of the outpost; the outpost has no TLS), and
  nginx forbids `proxy_pass` inside `if {}` — the current block uses the
  `set $mail_upstream …` + variable `proxy_pass` pattern.
- **`mail-users` group empty** — a group's parent/child hierarchy does
  NOT auto-populate members; add users directly (authentik UI group or
  `PATCH /api/v3/core/groups/<id>/ {"users": [<pk>]}`). The provider
  entitlement policy (`mail-users-required`) only matches existing
  members.

### ⚠ Hand-maintained — NOT GitOps-managed

The vhost was edited **directly on shannon**; these live changes are
hand-maintained and are **not** covered by GitOps promote (a promote/rollback
of the gateway stack will not restore or overwrite them). Backup of the
pre-gate config: `~/gateway-data/nginx/data/nginx/custom/http_top.conf.bak-mail-direct`.

### Rollback

Restore the backup and reload nginx inside `gateway_proxy`:

```sh
cp ~/gateway-data/nginx/data/nginx/custom/http_top.conf.bak-mail-direct \
   ~/gateway-data/nginx/data/nginx/custom/http_top.conf
docker exec gateway_proxy nginx -s reload
```

This returns webmail to direct proxying to MXroute (no SSO gate).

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
| Webmail | `https://webmail.robotics-lab.org` (LAN only — gateway vhost + SSO gate) |
| IMAP | `robotics-lab.org`, port 993 (SSL) |
| SMTP | `robotics-lab.org`, port 465 (SSL/TLS) |
| Username | full email address |
| Password | mailbox password (set in step 1) |

### Deprovisioning checklist

1. Remove the user from `mail-users` (and any child groups) — this blocks
   the app immediately (policy + outpost cache may need a few minutes;
   force with **System → Policies → Clear cache** if needed).
2. In the MXroute panel: disable or delete the mailbox. **Decide policy
   before deleting** — deletion destroys mail; disabling preserves it.
3. Revoke/rotate any shared credentials that used the mailbox.

## Unified provisioning roadmap (design-only — NOT built)

Target state: entitlement groups as the single source of truth, with
mailbox creation (and eventually deletion) driven from group membership.

- **Entitlement as trigger:** a small lab service (candidate: an MCP tool or
  a scheduled reconciler on shannon) watches `mail-users` membership changes
  and reconciles MXroute mailboxes against it. MXroute has no public
  provisioning API in the free tier — feasibility (API availability,
  cPanel/WHM API on the MXroute backend) must be validated before building;
  the fallback is a semi-automated checklist that files the steps above.
- **Deletion stays a separate action:** group removal must NOT auto-delete
  mailboxes (data loss). Deprovision = group removal (access cut) + an
  explicit, separate mailbox-disable/delete action with a retention window.
- **Self-serve:** a request flow (issue template or catalog action) that
  creates the mailbox + group membership from one approval, instead of two
  manual steps.
- **Secrets:** mailbox initial passwords generated into Vault
  (`secret/email/<user>`), never chat/email plaintext.