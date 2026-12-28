---
name: lab-upssnap-power
description: Monitor UPS-protected devices and service ports via MCP tools upsnap_devices, upsnap_ports, and trigger stored power commands (shutdown/wake) with upsnap_power_action — use when checking which hosts/services are online on battery/UPS paths or recovering a powered-off machine without SSH access to shannon.
---

# Lab UPSNap Power Monitoring (via MCP)

Endpoint/auth setup is covered by the `lab-services-mcp` skill (`http://shannon.local:9100/mcp`, Bearer token). This skill covers UPSNap-specific usage.

## Tools

| Tool | Purpose | Key args |
|---|---|---|
| `upsnap_devices()` | List monitored devices: id, name, ip, mac, description, whether shutdown_cmd/wake_cmd/ping_cmd exist | none |
| `upsnap_ports()` | List monitored service ports with current online/offline status | none |
| `upsnap_power_action(device_id, action, confirm=true)` | Execute a device's stored command (e.g. wake-on-LAN) — guarded | see safety below |

All calls authenticate to UPSNap (`http://shannon.local:8090`, PocketBase-based) using the server-side superuser credentials; the token is cached after first login per container lifetime. If you get a "UPSnap login failed" error, the email/password env on shannon are wrong or missing — ask the operator.

## Patterns

- **Is host X reachable / what powered it off?**: `upsnap_devices()` → find by name/IP → note which commands exist for that device before attempting anything.
- **Service availability sweep**: `upsnap_ports()` gives port-level online/offline across all monitored services in one call — cheaper than pinging each service individually.
- **Wake a machine** (only with explicit user approval AND server-side writes enabled): confirm the device ID from `upsnap_devices()`, then `upsnap_power_action(device_id=<id>, action="wake", confirm=true)`. Re-check reachability via `prometheus_targets` or a follow-up `upsnap_ports` after ~30s rather than assuming success.

## Safety & gotchas

- `upsnap_power_action` raises PermissionError unless BOTH: the operator started the container with `MCP_ALLOW_WRITES=1` and you passed `confirm=true`. A wrong guess here is harmless — it just refuses.
- The execute-command API path (`api/collections/devices/actions/execute-command`) was not verified against a live UPSNap instance; if it 404s, fall back to asking the operator to run the command from the UPSNap UI on shannon. Do NOT try to work around it via `lab_http_get` (that tool only does GET).
- Known quirk baked into the server code: PocketBase login body field must be exactly `identity`, not `email` or `username`.
