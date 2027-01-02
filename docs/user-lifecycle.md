# User Lifecycle — Launch-Readiness Design

Status: **planning** (launch-readiness workstream). This is the design contract
for full user support at launch: invite-driven onboarding in authentik,
group-driven automatic provisioning and deprovisioning, and home-dir-centric
user data. It is the tracking document for the workstream; per-phase progress
is recorded at the bottom. Related: [security-auth.md](security-auth.md)
(directory + app SSO state), [mcp-auth-model.md](mcp-auth-model.md) (MCP tier
groups), [email-provisioning.md](email-provisioning.md) (mail),
[storage-architecture.md](storage-architecture.md) (where user data lives).

## Goals

1. A user gets an **invite**, completes an authentik **enrollment flow** (set
   password + profile), and lands in the app catalog with their entitlements.
2. Entitlements are **group-driven and automatic**: adding a user to a group
   provisions that service; removing them from the group deprovisions it.
3. User state lives in the user's **home directory** on fermi wherever
   possible, so the model context (which runs with home-dir access) can read
   files the user uploads, and the user can see everything the system stores
   about them. Webapp databases hold what they must, but user-facing state
   (uploads, chat exports, artifacts) is mirrored/stored home-dir-visible.
4. **Admins** are basic users plus elevated permissions and extra apps. They
   have **no native logins on any host or service** — authentik (via LDAP
   outpost) is their only identity plane.
5. `labadmin` (SSH superuser, host admin on all nodes) is **unchanged**: the
   break-glass/development account used for heavy lifting with SSH access. It
   is not part of the user lifecycle.

## Group taxonomy (the entitlement spine)

All groups live in authentik; membership is the only source of truth. The
taxonomy extends the existing MCP tier groups rather than replacing them.

| Group | Grants | Provisioning effect |
|---|---|---|
| `users-base` | authentik catalog page + OIDC baseline | Enrollment flow grants this automatically; every human user is a member |
| `homedir-users` | Home directory on fermi (Btrfs-backed, `/home/<user>` mount on spark/oppy via NFS) | Reconciler creates home dir + skeleton; quota applied |
| `mail-users` | MXroute mailbox + Lab Email catalog entry | Reconciler creates mailbox via MXroute API (suspend-not-delete on removal) |
| `openwebui-users` | Open WebUI app | Catalog visibility; homedir upload visibility via the home-dir mechanism below |
| `mcp-users` / `mcp-developers` / `mcp-operators` / `mcp-admins` | MCP tier access (unchanged semantics, [mcp-auth-model.md](mcp-auth-model.md)) | `mcp-users` granted to every onboarded user (LDAP bind gate) |
| `lab-admins` | Elevated MCP role + admin app set | No new provisioning; admins are `users-base` + tier groups + admin apps |

Rules:

- **No native accounts.** Users never get SSH keys, host accounts, or service-
  native passwords. Host-level access for humans runs through LDAP (SSSD/ADM)
  keyed to `homedir-users`; admin hosts stay labadmin-only over SSH.
- Group removal is **suspend, not delete** for stateful services (mailbox,
  Open WebUI history); hard deletion happens only via the explicit offboarding
  runbook after a retention window (default 90 days).
- The taxonomy is declared in-repo (see Phase 1) and applied to authentik by
  a declarative step, so drift is reviewable in git.

## Home directory architecture (Phase 2 target state)

Storage decision record lives here so the launch story is auditable.

- **Backing store**: fermi. Homes live on a dedicated Btrfs dataset so each
  user gets a **qgroup quota** independent of other volumes
  ([storage-architecture.md](storage-architecture.md) volume layout).
- **ADM integration**: Asustor ADM has a built-in home service
  (`/volume1/home/<user>`, "User Homes" share, LDAP "Create home directories"
  support). Research finding (2027-01): ADM has **no official user-management
  CLI/API**, and its UID/idmap behavior for LDAP users is **unverified** — the
  Phase 2 research task settles whether we ride ADM's home service or serve a
  lab-owned dataset ourselves (NFS export whitelisted to spark/oppy, SMB as
  fallback). Either way, quotas and reconciler ownership stay lab-side.
- **Model access**: containers that need user context (vLLM/LiteLLM-adjacent
  tools, code assistants) mount the specific user's home read-write under
  `/home/<user>`; the mount point contract is `/home/<user>` on every node
  where it appears.
- **User data placement** (per user, inside home): `~/uploads/` (webapp
  uploads mirrored here), `~/chats/` (Open WebUI conversation exports),
  `~/mail/` is NOT stored home-side (MXroute is the system of record; mail is
  web/IMAP-native). Webapp databases keep their own state; the reconciler
  mirrors user-visible artifacts home-side.

## Open WebUI ↔ home-dir (Phase 4 decision record)

Research finding (2027-01): Open WebUI v0.14.3 (pinned on spark) stores
uploads **flat** under `DATA_DIR` with **no per-user upload path env var**.
Chats live in its SQLite DB and are not file-shaped.

Chosen approach (per plan approval):

- **Uploads**: a sync mechanism (sidecar container or cron on spark) mirrors
  new uploads from Open WebUI's `DATA_DIR` into the owning user's
  `~/uploads/openwebui/` on the homes dataset, so the user sees and the model
  can read them. Ownership mapping uses the chat UI user id → directory user.
- **Chats**: stay in the Open WebUI DB (decision). A future export job may
  write `~/chats/*.json` dumps, but it is not launch-blocking.
- No fork/patch of Open WebUI at launch — pinned stock image only.

## Mail (Phase 4)

Research finding (2027-01): MXroute is **DirectAdmin-backed with a real REST
API** (`api.mxroute.com`, key auth via `X-Server`/`X-Username`/`X-API-Key`);
mailbox CRUD is `POST/PATCH/DELETE /domains/{domain}/email-accounts`. The old
"free tier has no API" premise is outdated.

- **Provision**: reconciler creates mailbox on `mail-users` grant (credentials
  generated, stored in Vault `secret/mail-<user>`, delivered to user via
  authentik notification/email).
- **Suspend**: MXroute has **no per-mailbox suspend endpoint**. Poor-man's
  suspend on group removal: PATCH the mailbox password to a random lock value
  held only in Vault, and leave the mailbox in place. Document the tradeoff.
- **Delete**: only via offboarding runbook (`DELETE` is permanent).
- `mail-users` is also already an entitlement policy on the Lab Email
  outpost app ([security-auth.md](security-auth.md)) — catalog gating comes
  free with the group.

## Onboarding flow (Phase 4)

1. Operator invites the user in authentik (native invitation / enrollment
   flow — chosen over external IdP).
2. User opens the enrollment URL, sets password, completes profile fields.
3. Enrollment flow's role/stage bindings add the user to `users-base` +
   `mcp-users` (+ any groups pre-assigned by the inviter).
4. Reconciler (Phase 3) notices the group grants and provisions home dir,
   mailbox, etc. — no manual steps.
5. User's authentik "App passwords"/catalog page shows their entitled apps;
   all via OIDC where supported.

## Offboarding flow

1. Remove user from all groups (or deactivate the authentik user).
2. Reconciler suspends stateful services (mailbox password lock, Open WebUI
   login blocked at the outpost), home dir stays (retention).
3. After the retention window (90 days default), the offboarding runbook
   deletes the mailbox via MXroute API and archives/removes the home dir.
4. Deactivate the authentik account; delete only on explicit request.

## Reconciler (Phase 3)

Group-driven, runs on shannon (gateway plane), state in `~/gateway-data/`:

- Polls authentik group membership (or reacts via authentik webhook where
  available) and diffs against desired provisioning state.
- **Provision on grant**, **suspend on removal**, never deletes without the
  retention path.
- Exposes drift metrics for Prometheus (`user_provision_state`, etc.) so the
  launch alerting story covers provisioning failures.
- Dry-run mode is the default for new group types until reviewed.

## Phases

| Phase | Deliverable | State |
|---|---|---|
| P0 — Directory hygiene & baseline | Remove test accounts, verify SSO baseline green, capture current directory state | done (2027-01-01) |
| P1 — Group taxonomy | Declarative in-repo group definitions + application step | blueprint committed; apply via UI |
| P2 — Homes on fermi | ADM research conclusion (research task), homes dataset, quotas, exports, `/home/<user>` mounts | pending |
| P3 — Reconciler | Group-driven provision/suspend loop on shannon + drift metrics | pending |
| P4 — User services | Mail API provisioning, Open WebUI upload mirroring, homedisk catalog entry, MCP device-grant docs, enrollment flow | pending |
| P5 — Launch rehearsal + docs | End-to-end invite→provision→offboard rehearsal with a test user; finalize this doc | pending |

## P0 baseline notes

- SSO status check (2027-01): `portainer`, `dockge`, `prometheus`, `upsnap`,
  `vault`, `netdata` all report `all_ok: true` — the proxy/OIDC wiring is a
  known-good baseline before user work starts.
- Directory at checkup: 3 human accounts (akadmin, labadmin, matr) + 7
  `ak-*` service accounts. The leftover test account `tier-basic-test`
  (the earlier `mcp-tier-test2` was deleted 2027-01-02) was **deleted
  2027-01-01** via the authentik UI; the directory is now clean of ambiguous
  accounts and ready for real users.
- Note for future directory writes: authentik 2026.8.2's REST API
  (`/api/v3/`) does **not accept HTTP basic auth** — it requires a Bearer
  token (e.g. the `AUTHENTIK_API_TOKEN` in shannon's `~/gateway-stack/.env`).
  The MCP authentik tools are read-only by design, so write actions go
  through the UI or a tokened API call. **Exception — Blueprints:** applying
  a blueprint in the UI (Admin Interface → Blueprints & Syncs) runs against
  the session's own credentials, so blueprints are the sanctioned
  in-repo-declarative write path (see P1).

## P1 group taxonomy notes

- The taxonomy is now defined declaratively in
  [`identity/blueprints/group-taxonomy.yaml`](../identity/blueprints/group-taxonomy.yaml)
  as an authentik blueprint — the in-repo source of truth for the group set.
  All entries use `state: created` (create-if-missing, never clobbers later
  manual edits), so the blueprint is safe to re-apply and never deletes or
  re-parents an existing group.
- Group **names are load-bearing**, not just labels: `mcp-users` /
  `mcp-developers` / `mcp-operators` / `mcp-admins` / `lab-admins` are
  matched by the `ldap-service` access policy expressions, the lab_mcp
  role mapping (`MCP_GROUP_*` env), and the OAuth2 access policy — do not
  rename them. The new groups (`users-base`, `homedir-users`, `mail-users`,
  `openwebui-users`) are additive and consumed by the P3 reconciler and P4
  services.
- **Apply step** (UI, no token needed): Admin Interface → Blueprints &
  Syncs → *Create via YAML*, paste the file, activate. The blueprint is
  idempotent; existing groups are matched by `identifiers.name` and left
  untouched. After applying, membership changes made through the UI take
  effect for LDAP consumers only after the outpost cache refreshes —
  `docker restart ldap_outpost` on shannon (known gotcha, see
  [mcp-auth-model.md](mcp-auth-model.md)).
- Known live-directory state the blueprint must not disturb: `lab-admins`
  currently parents `mail-users` (preserves admin mail); the blueprint sets
  no parents either way and `state: created` leaves the existing hierarchy
  alone. Parenting decisions for the new groups are deferred to the P3
  reconciler design.
- Enrollment-time auto-membership (`users-base` + `mcp-users`) is configured
  on the enrollment flow's user-write stage in P4 — authentik's
  user-write stage has a `create_users_group` field that adds every newly
  created user to one group (UUID) at enrollment time.