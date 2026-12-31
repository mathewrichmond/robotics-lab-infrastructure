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
  (Cloudflare CNAME `webmail` → `sunfire.mxrouting.net`, DNS-only).
  MXroute manages TLS for the custom hostname publicly. On the **LAN**,
  the router pins `webmail.robotics-lab.org` to the gateway
  (192.168.0.15), so the gateway NPM container serves it from a custom
  nginx vhost (`/data/nginx/custom/http_top.conf` on shannon at
  `~/gateway-data/nginx/data/nginx/custom/`) with a lab-issued Let's
  Encrypt cert (`--cert-name mail-lab`, certbot inside `gateway_proxy`,
  dns-cloudflare challenge — covers `mail.` + `webmail.`). The vhost
  proxies to the MXroute origin (`https://109.236.88.143`, SNI
  `mail.robotics-lab.org`). Renewal is currently **manual** (no certbot
  cron/service found in the NPM container); the cert expires
  2027-03-31.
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
| Webmail | `https://webmail.robotics-lab.org` (LAN: gateway vhost; public: MXroute directly) |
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