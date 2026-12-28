---
name: lab-portainer-containers
description: Inspect containers, endpoints, and logs across Portainer CE-managed Docker hosts in the robotics lab via MCP tools portainer_endpoints, portainer_containers, portainer_container_logs, portainer_container_action — use when debugging or restarting a container on shannon/fermi/spark without SSH access.
---

# Lab Portainer Containers (via MCP)

Endpoint/auth setup is covered by the `lab-services-mcp` skill (`http://shannon.local:9100/mcp`, Bearer token). This skill covers Portainer-specific usage.

## Tools

| Tool | Purpose | Key args |
|---|---|---|
| `portainer_endpoints` | List managed endpoints (hosts) with IDs and status | none |
| `portainer_containers` | List containers in an endpoint | `endpoint_id` — omit for the local Docker endpoint (shannon); find others via `portainer_endpoints` |
| `portainer_container_logs` | Tail container logs | `container_id` (ID from the list, not name), `tail_lines` (1–5000, default 80) |
| `portainer_container_action` | start / stop / restart / remove a container | guarded: needs `confirm=true` AND server started with `MCP_ALLOW_WRITES=1`, else raises PermissionError. `remove` is destructive — double-check the ID first. |

## Patterns

- **Find what's running where**: `portainer_endpoints` → note endpoint IDs → `portainer_containers(endpoint_id=N)` for each host of interest; omitting `endpoint_id` targets shannon itself.
- **Debug a misbehaving service**: find the container in the list, grab its ID → `portainer_container_logs(container_id=<id>, tail_lines=300)`. Logs may contain secrets; redact before sharing.
- **Restart to recover** (only if writes are enabled and you have explicit user approval): `portainer_container_action(container_id=<id>, action="restart", confirm=true)` then re-poll logs/health via other MCP tools (`vault_health`, prometheus targets).

## Gotchas

- Portainer CE auth on shannon works with an API key OR username/password login — whichever is configured server-side in `.env` (PORTAINER_API_KEY or PORTAINER_USERNAME+PASSWORD); a 401 payload inside the tool result means that credential isn't set for this endpoint's scope.
- Endpoint IDs are stable per deployment but not guaranteed across reinstalls; always resolve names → IDs from `portainer_endpoints` rather than assuming ID 2 = fermi etc.
