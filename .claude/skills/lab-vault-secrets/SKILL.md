---
name: lab-vault-secrets
description: Read or manage HashiCorp Vault KV v2 secrets (secret/ path) in the robotics lab via MCP tools vault_health, vault_list_secrets, vault_read_secret, vault_write_secret — use when a task needs credentials stored in Vault on shannon without SSH access to the gateway host.
---

# Lab Vault Secrets (via MCP)

Endpoint/auth setup is covered by the `lab-services-mcp` skill (`http://shannon.local:9100/mcp`, Bearer token). This skill covers Vault-specific usage.

## Tools

| Tool | Purpose | Key args |
|---|---|---|
| `vault_health` | Liveness + seal status; call first to confirm backend reachable and unsealed | none |
| `vault_list_secrets` | List keys under a KV v2 path | `path` (default `"secret/"`) — must end in `/` for listing |
| `vault_read_secret` | Read one secret's data map | `path` e.g. `"secret/fermi-minio"` — returned as `{request_id, data}` where `data.data` holds the actual values |
| `vault_write_secret` | Write a secret (`path`, `data_json`) | guarded: server must be started with `MCP_ALLOW_WRITES=1`, else raises PermissionError |

## Patterns

- **Discover then read**: `vault_list_secrets(path="secret/")` → pick key from the returned list (e.g. `"secret/mykey"`) → `vault_read_secret(path)`. Listing uses KV v2 `/metadata`; an empty or wrong mount returns an empty list rather than erroring.
- **Health check semantics**: response includes `initialized`, `sealed`, `standby`, `version`. If `sealed: true`, all other calls will fail — operator must unseal (`auto_unseal.py` exists in hosts/shannon/ for that purpose).
- **Secrets are sensitive**: never print secret values into chat output, logs, commits, or pass them to unrelated services. Use them only where needed and redact when summarizing.

## Gotchas

- Backend is KV v2 with raft storage; keys under `secret/...` return a `data.data` envelope which the server flattens for you.
- Missing backend credential (VAULT_TOKEN unset on shannon) surfaces as an HTTP 403 payload inside the tool's text result — ask the operator rather than retrying.
