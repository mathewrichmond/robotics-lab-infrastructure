# Shannon Gateway Node

**Node Type:** Gateway / Core Infrastructure  
**Hostname:** `shannon.local` (`shannon`)  
**Hardware:** Mac Mini Intel i3 (macOS)  
**UID/GID:** labadmin = 504:20  
**Primary Role:** Identity, Secrets, Reverse Proxy, Monitoring

---

## Table of Contents

1. [Overview](#overview)
2. [Prerequisites](#prerequisites)
3. [Quick Start — Automated Setup](#quick-start--automated-setup)
4. [Manual Setup Steps](#manual-setup-steps)
5. [Dev Host Connection](#dev-host-connection)
6. [Service Stack](#service-stack)
7. [Operating Instructions](#operating-instructions)
8. [Root-Aider Agent Workflows](#root-aider-agent-workflows)
9. [Post-Setup Verification](#post-setup-verification)
10. [Troubleshooting](#troubleshooting)

---

## Overview

Shannon is the central gateway node, hosting:
- **Colima** (Docker runtime with bridged networking for Wake-on-LAN support)
- **Vault** (secret management plane — requires manual unseal after reboot)
- **NGINX Proxy Manager** (reverse proxy + DB on Fermi NAS)
- **Prometheus** (monitoring engine, 512M memory limit)
- **Portainer** (container management + edge agent self-registration)
- **Authentik** (identity provider — LDAP, PostgreSQL, Redis)
- **LDAP Outpost** (bridges Authentik to compute node SSSD clients)
- **Upsnap** (Wake-on-LAN manager on host network)

### Architecture Notes

- **Service-Centric Model:** No GUI login is required for the infrastructure to start. Auto-login is disabled; all services run as `labadmin`.
- **File System Layout:** Stack config lives in `/Users/labadmin/gateway-stack/`; persistent data in `/var/gateway-data/`.
- **Colima Bridged Networking:** Colima runs with `--network-mode bridged --network-interface en0` so all gateway services are directly reachable at `shannon.local` (192.168.0.15) without port forwarding, and to support Wake-on-LAN broadcast traffic.

## Prerequisites

| Requirement | Status Check | Notes |
|---|---|---|
| Ansible installed locally | `ansible --version` | Install with `pip install ansible` if missing |
| SSH access to Shannon | `ssh labadmin@shannon.local` | Host key auto-added (host_key_checking=False) |
| Homebrew on Shannon | `/opt/homebrew/bin/brew --version` | Used by the playbook to install Colima |
| Fermi NAS provisioned | MariaDB at 192.168.0.148:3306 | NPM container needs this DB connection |
| Maintenance SSH key generated | `cat ~/.ssh/labadmin-maintenance.pub` | For break-glass access on compute nodes |

## Quick Start — Automated Setup

From your dev host (laptop), configure SSH key-based access first, then run the setup helper:

```bash
# On your dev host:
cd hosts/dev
sh ./setup.sh shannon.local   # generates keys + installs labadmin SSH key on Shannon

# SSH to Shannon and clone this repo as labadmin:
ssh labadmin@shannon.local
git clone git@github.com:mathewrichmond/robotics-lab-infrastructure.git ~/robotics-lab-infrastructure
cd ~/robotics-lab-infrastructure/hosts/shannon

# Run the automated setup helper (handles vault password, secrets editor, dry-run + live provisioning):
./setup.sh
```

The `setup.sh` script will:
1. Verify Ansible is installed and inventory exists (prerequisites)
2. Prompt for a vault passphrase if `.vault_pass.txt` isn't set up yet
3. Open your editor to fill in secrets in `vars/vault.yml` (placeholder detection)
4. Encrypt the file with Ansible Vault, verify encryption succeeded, then run dry-run + live provisioning

## Manual Setup Steps

**1. Set vault password:**
```bash
cd provisioning/ansible
echo "your-strong-vault-passphrase-here-min-32-chars" > .vault_pass.txt
chmod 600 .vault_pass.txt
# Excluded from git via root .gitignore (.vault_pass.txt entry)
```

**2. Fill in secrets (plaintext):**
```bash
nano vars/vault.yml
# Replace ALL changeme-* / your-* values with real secrets
```

| Variable | Purpose | Requirements |
|---|---|---|
| `vault_authentik_postgres_password` | Authentik PostgreSQL password | 32+ chars recommended |
| `vault_authentik_secret_key` | Authentik crypto key (sessions) | **Minimum 32 characters** — losing this invalidates all user sessions |
| `vault_authentik_ldap_token` | LDAP outpost authentication token | Can regenerate after first run via Authentik UI → Tokens |
| `vault_npm_db_password` | NPM ↔ MariaDB (Fermi NAS) password | Use the real DB password configured on Fermi |
| `vault_portainer_edge_key` | Portainer edge agent registration key | **Placeholder for now** — update after completing Portainer's first-run wizard (see Step 6 below) |
| `vault_breakglass_public_key` | Emergency SSH access public key | Your maintenance key, e.g. from `~/.ssh/labadmin-maintenance.pub` |

**3. Encrypt:**
```bash
ansible-vault encrypt vars/vault.yml --vault-password-file .vault_pass.txt
head -n 1 vars/vault.yml   # Should print: $ANSIBLE_VAULT;1.2;...
```

**4. Dry-run validation (optional but recommended):**
```bash
ansible-playbook -i inventory.ini onboard-gateway-node.yml \
  --vault-password-file .vault_pass.txt --check
```

**5. Run provisioning:**
```bash
ansible-playbook -i inventory.ini onboard-gateway-node.yml \
  --vault-password-file .vault_pass.txt
```

## Dev Host Connection

Before running this setup script, configure SSH key-based access from your dev host (laptop):

```bash
# On your dev host:
cd hosts/dev
sh ./setup.sh shannon.local   # generates keys + installs labadmin SSH key on Shannon
```

This bootstraps password-SSH into the fresh target and installs your dev host's public key as `labadmin`. After that, all access is key-based.

See [`hosts/dev/SETUP.md`](../dev/SETUP.md) for full details including VSCode Remote-SSH connection instructions and auto-mount setup.

## Service Stack

The onboarding playbook (`onboard-gateway-node.yml`) deploys the following containers via `docker-compose.yml`:

| Container | Image | Purpose | Default Port(s) |
|---|---|---|---|
| `core_vault` | hashicorp/vault:1.19.3 | Secret management plane | 8200, 8201 |
| `gateway_proxy` | jc21/nginx-proxy-manager:2.15.1 | Reverse proxy + NPM DB on Fermi | 80, 81, 443 |
| `core_prometheus` | prom/prometheus:v3.12.0 | Monitoring engine (512M limit) | 9090 |
| `portainer` | portainer/portainer-ce:2.21.5 | Container management UI | 9000, 9443 |
| `authentik_postgres` | postgres:16-alpine | Authentik DB (with healthcheck) | — |
| `authentik_redis` | redis:7-alpine | Authentik cache (with healthcheck) | — |
| `authentik_server` | ghcr.io/goauthentik/server:2026.5.3 | Identity provider engine | 9002→9000, 9445→9443 |
| `authentik_worker` | ghcr.io/goauthentik/server:2026.5.3 | Background tasks worker | — |
| `ldap_outpost` | ghcr.io/goauthentik/ldap:2026.5.3 | LDAP bridge for compute nodes | 389, 6636 |
| `upsnap` | ghcr.io/seriousm4x/upsnap:5 | Wake-on-LAN manager (host network) | — |
| `core_homebridge` | oznu/homebridge:1.3.0 | HomeKit bridge for local IoT devices | 8510 (configurable via HOMEBRIDGE_PORT env) |
| `portainer_edge_agent` | portainer/agent:2.21.5 | Self-registration agent | — |

### What the Playbook Does

1. **Verify macOS** — asserts `shannon.local` is running Darwin
2. **Install Root-Aider Management Agent** (`roles/root-aider/`) — platform-aware host management daemon (launchd on macOS), listens on `127.0.0.1:8765`, with diagnostics + container ops capabilities
3. **Create labadmin user/group** — UID 504, GID 20 (staff), `/bin/bash` shell
4. **Create service directories** under `/var/gateway-data/` with correct permissions
5. **Install Colima** via Homebrew at `/opt/homebrew/bin/brew`
6. **Deploy Colima LaunchDaemon** — auto-starts on boot with bridged networking (`--network-mode bridged --network-interface en0`) for Wake-on-LAN broadcast support
7. **Start Colima** and wait up to 60 seconds for the Docker socket at `~/.colima/default/docker.sock`
8. **Deploy configuration files** to `/Users/labadmin/gateway-stack/`: `vault.hcl`, `.env`, `docker-compose.yml`, `portainer-bootstrap.yml`
9. **Deploy Docker Compose stack** — runs `docker compose up -d` as labadmin user

## Operating Instructions

### Daily Operations

```bash
# SSH to Shannon and check everything is running
ssh labadmin@shannon.local
cd /Users/labadmin/gateway-stack

# Check all containers are up
docker compose ps

# Verify Colima status
colima status

# Quick health checks per service
curl -s http://localhost:8200/v1/sys/health   # Vault (expect 200)
curl -s http://localhost:9090/-/healthy        # Prometheus (expect "OK")
```

### Vault Unsealing After Reboot

Vault requires manual unseal after any reboot. You need at least 3 of the stored unseal keys:

```bash
# On Shannon, check if sealed:
vault status   # "Sealed: true" means it needs unsealing

# If using Docker exec (key shares in your secure password store):
docker exec -it core_vault vault operator unseal <unseal-key-1>
docker exec -it core_vault vault operator unseal <unseal-key-2>
docker exec -it core_vault vault operator unseal <unseal-key-3>

# Verify: "Sealed: false"
vault status
```

### Restarting the Docker Stack

```bash
cd /Users/labadmin/gateway-stack
docker compose restart   # or: docker compose stop && docker compose up -d
```

### Portainer Initial Setup & Edge Key Update

The Portainer edge agent needs a registration key from the Portainer UI, which only exists after initial setup:

1. Open https://shannon.local:9000 in a browser
2. Complete the first-run wizard (set admin password, etc.)
3. Navigate to **Endpoints → Add endpoint → Edge** and retrieve your edge key
4. Update `vars/vault.yml` with the real key:
   ```bash
   cd provisioning/ansible
   ansible-vault decrypt vars/vault.yml --vault-password-file .vault_pass.txt
   nano vars/vault.yml  # update vault_portainer_edge_key value
   ansible-vault encrypt vars/vault.yml --vault-password-file .vault_pass.txt
   ```
5. Re-run the playbook to redeploy `.env` with the updated key:
   ```bash
   ansible-playbook -i inventory.ini onboard-gateway-node.yml \
     --vault-password-file .vault_pass.txt
   ```

### Updating Services (Image Tags)

To update a service image tag, edit `docker-compose.yml`, then:
```bash
cd /Users/labadmin/gateway-stack
docker compose pull <service> && docker compose up -d <service>
```

## Root-Aider Agent Workflows

Shannon includes a root-aider management agent deployed by the Ansible `roles/root-aider/` role during provisioning. The daemon runs as a launchd service and provides diagnostics, remediation, container operations, file ops, and labadmin impersonation capabilities.

### Accessing Root-Aider from Shannon

```bash
# Create an SSH tunnel to access the agent API locally (from your dev host):
ssh -L 8765:127.0.0.1:8765 labadmin@shannon.local -N &

# Health check via curl:
curl http://127.0.0.1:8765/health \
  -H "Authorization: Bearer $(grep vault_root_aider_api_key vars/vault.yml | cut -d= -f2)"
```

### Root-Aider Configuration Variables

| Variable | Source | Description |
|---|---|---|
| `root_aider_api_port` | `group_vars/all.yml` | API listen port (default: 8765) |
| `vault_root_aider_api_key` | `vars/vault.yml` (encrypted) | Shared secret for orchestrator-to-agent auth (min 32 chars) |
| `root_aider_allow_container_ops` | `group_vars/all.yml` | Enables container start/stop/restart via API (true if host is in `container_ops` group) |
| `admin_user` | `group_vars/all.yml` | User root-aider impersonates for docker/git/file ops (default: labadmin) |

### Root-Aider Service Management

```bash
# Check status:
sudo launchctl list com.root-aider.agent  # macOS (Shannon)

# View logs:
sudo tail -f /var/log/root-aider.log

# Restart if needed:
sudo launchctl bootout system /Library/LaunchDaemons/com.root-aider.plist && \
sudo launchctl bootstrap system /Library/LaunchDaemons/com.root-aider.plist
```

### Root-Aider Acting-as-Labadmin Workflows

The root-aider agent runs as root but performs user-level operations (docker compose, git, file edits) as `labadmin` via sudoers-scoped impersonation. Common workflows:

**Restart a Docker container as labadmin:**
```bash
# Via the API — root-aider runs this as labadmin internally:
curl -X POST http://127.0.0.1:8765/api/v1/container/restart \
  -H "Authorization: Bearer $API_KEY" \
  -d '{"service": "core_vault"}'
```

**Fix a broken compose file (file ops):**
```bash
# Root-aider can edit files within the repo path as labadmin:
curl -X POST http://127.0.0.1:8765/api/v1/file/edit \
  -H "Authorization: Bearer $API_KEY" \
  -d '{"path": "/Users/labadmin/gateway-stack/docker-compose.yml", "content": "..."}'
```

**Pull latest repo changes (git ops):**
```bash
curl -X POST http://127.0.0.1:8765/api/v1/git/pull \
  -H "Authorization: Bearer $API_KEY" \
  -d '{"repo_path": "/Users/labadmin/gateway-stack"}'
```

## Post-Setup Verification

After the playbook completes:

| Check | Command / Action | Expected Result |
|---|---|---|
| Containers running | `docker compose ps` (in `/Users/labadmin/gateway-stack`) | All 12 containers listed above |
| Colima status | `colima status` | Running with Docker socket available |
| Vault health | `curl -s http://localhost:8200/v1/sys/health` | HTTP 200 (may be sealed — see unseal instructions) |
| Prometheus healthy | `curl -s http://localhost:9090/-/healthy` | "OK" |
| Root-Aider agent | `sudo launchctl list com.root-aider.agent` | Service loaded and running |

## Troubleshooting

### Colima fails to start
- Ensure Homebrew is installed at `/opt/homebrew/bin/brew` on Shannon
- Check available RAM — the playbook allocates 4GB; ensure Shannon has enough headroom
- Run `colima status` on the host for diagnostics
- If stuck, delete and recreate: `colima delete && colima start --cpu 2 --memory 4`

### Docker socket not found after timeout
- The playbook waits up to 60 seconds for `~/.colima/default/docker.sock`
- Colima may take longer on first startup (downloading images)
- Re-run the playbook — it is idempotent and will resume from where it left off

### Portainer Edge Agent won't connect
- You need a valid `vault_portainer_edge_key` from the Portainer UI (see [Portainer Initial Setup](#portainer-initial-setup--edge-key-update))
- A placeholder value causes registration to fail silently until updated
- Check logs: `docker compose logs portainer_edge_agent` in `/Users/labadmin/gateway-stack/`

### Authentik containers crash-looping
- Most common cause: `vault_authentik_secret_key` is less than 32 characters long
- Fix by updating the value in `vars/vault.yml`, re-encrypting, and re-running the playbook
- Check logs: `docker compose logs authentik_server`

### NGINX Proxy Manager can't connect to MariaDB on Fermi
- Verify fermi's MariaDB is running and accessible at 192.168.0.148:3306
- Confirm `vault_npm_db_password` matches the actual DB password on fermi
- Check logs: `docker compose logs gateway_proxy`

### Root-Aider agent not responding
- Verify it's running: `sudo launchctl list com.root-aider.agent`
- Check sudoers rule: `cat /private/etc/sudoers.d/90-root-aider-labadmin` (should allow labadmin impersonation)
- Restart the service and check logs for errors

## Files in This Directory

| File | Purpose |
|---|---|
| [`docker-compose.yml`](docker-compose.yml) | Full service stack definition (Vault, NPM, Prometheus, Portainer, Authentik, LDAP outpost, Upsnap, edge agent) |
| [`portainer-bootstrap.yml`](portainer-bootstrap.yml) | Minimal bootstrap compose file for initial Portainer deployment before full stack is ready |
| `.env.template` | Template showing all environment variables needed by docker-compose.yml (reference only — the playbook generates the real `.env`) |
| [`setup.sh`](setup.sh) | Automated helper script that walks through secret setup, vault encryption, and dry-run validation |
| [`README.md`](README.md) | This document |