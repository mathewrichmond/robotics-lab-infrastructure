---
name: lab-authentik-directory
description: Query the robotics lab's authentik identity provider for users, applications, and outpost status via MCP tools authentik_users, authentik_apps, authentik_outposts — use when you need IdP directory info from any host without SSH access or an authentik admin session.
---

# Lab authentik Directory (via MCP)

Endpoint/auth setup is covered by the `lab-services-mcp` skill (`http://shannon.local:9100/mcp`, Bearer token). This skill covers authentik-specific usage. All three tools are read-only.

## Tools

| Tool | Purpose | Key args |
|---|---|---|
| `authentik_users(limit=50)` | List users: pk, username, name, email, is_active. Limit clamped 1–200 | none required |
| `authentik_apps()` | List applications: pk, name, slug, protocol, enabled — maps which app fronts each service | none |
| `authentik_outposts()` | List outposts: pk, name, type (component), mode | none |

All queries go through authentik's internal API using the server-side `AUTHENTIK_API_TOKEN` on shannon. The tools auto-adapt the API base: authentik 2026.x serves the internal API at `/api/v3` (users → `core/users/`, apps → `core/applications/`, outposts → `outposts/instances/`); older releases under `/if/v2`. The live token (2026-12-17) is an API-intent `Token` created for the akadmin user with a 90-day expiry — when it expires, the operator re-mints under Admin → Tokens (or via the API) and sets `AUTHENTIK_API_TOKEN` in `~/gateway-stack/.env` + recreates `lab_mcp`. If you get an auth error inside the tool result, that token is missing/expired — the token cannot be supplied from the client side for these tools.

## Patterns

- **Who can log in where**: `authentik_apps()` + `authentik_users(limit=100)` together give a quick directory overview without opening the authentik UI.
- **LDAP outpost health** (used by SSSD on compute hosts): find the LDAP outpost via `authentik_outposts()`, then cross-check with Prometheus targets (`prometheus_targets`) if monitoring exists.
