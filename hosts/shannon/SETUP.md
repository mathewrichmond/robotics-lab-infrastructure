# Shannon Gateway — First-Time Setup Guide

This document covers the complete process for provisioning Shannon (the gateway node) for the first time. Follow these steps in order before running any Ansible playbooks against the host.

## Overview

Shannon is a macOS Mac Mini that serves as the central gateway, hosting:
- **Colima** (Docker runtime with bridged networking for Wake-on-LAN support)
- **Vault** (secret management plane)
- **NGINX Proxy Manager** (reverse proxy with DB on Fermi NAS)
- **Prometheus** (monitoring engine)
- **Portainer** (container management + edge agent self-registration)
- **Authentik** (identity provider — LDAP, PostgreSQL, Redis)
- **LDAP Outpost** (bridges Authentik to compute node SSSD clients)
- **Upsnap** (Wake-on-LAN manager on host network)

## Connection Model — Run Setup ON the Target Host

> **Important:** Shannon is provisioned by running `./setup.sh` **directly on this host**
> (via physical/console access or VSCode Remote-SSH). The Ansible playbook uses
> `ansible_connection=local`, so no SSH daemon is required for initial provisioning. After
> setup completes, remote management of Shannon's services happens via Colima/Docker APIs and
> Portainer Edge agents over the network — you do not need to SSH in again unless troubleshooting
> at the OS level.

## Prerequisites

| Requirement | Status Check | Notes |
|---|---|---|
| Ansible installed locally | `ansible --version` | Install with `pip install ansible` if missing |
| SSH access to Shannon | `ssh labadmin@shannon.local` | Host key will be auto-added (host_key_checking=False) |
| Homebrew on Shannon | `/opt/homebrew/bin/brew --version` | Used by the playbook to install Colima |
| Fermi NAS provisioned | MariaDB at 192.168.0.148:3306 | NPM container needs this DB connection |
| Maintenance SSH key generated | `cat ~/.ssh/labadmin-maintenance.pub` | For break-glass access on compute nodes |

## Secrets Management (No Committed Secrets)

All secrets live in `provisioning/ansible/vars/vault.yml`, encrypted with **Ansible Vault**. The plaintext version is never committed — after encryption, the file contains only ciphertext and is safe for git.

### What You Need to Fill In

Edit `provisioning/ansible/vars/vault.yml` and replace every placeholder value:

| Variable | Purpose | Requirements |
|---|---|---|
| `vault_authentik_postgres_password` | Authentik PostgreSQL password | 32+ chars recommended |
| `vault_authentik_secret_key` | Authentik crypto key (sessions) | **Minimum 32 characters** — losing this invalidates all user sessions |
| `vault_authentik_ldap_token` | LDAP outpost authentication token | Can regenerate after first run via Authentik UI → Tokens |
| `vault_npm_db_password` | NPM ↔ MariaDB (Fermi NAS) password | Use the real DB password configured on Fermi |
| `vault_portainer_edge_key` | Portainer edge agent registration key | **Placeholder for now** — update after completing Portainer's first-run wizard (see Step 6 below) |
| `vault_breakglass_public_key` | Emergency SSH access public key | Your maintenance key, e.g. from `~/.ssh/labadmin-maintenance.pub` |
| `vault_homebridge_accessory_pin` | HomeKit pairing PIN for the Homebridge bridge service | 8-digit format: `XX-XX-XXX` (e.g. `123-45-678`) — required for iOS device pairing |

### Vault Password File

The file `provisioning/ansible/.vault_pass.txt` stores the vault passphrase so playbooks can auto-decrypt without prompting. Set it once:

```bash
cd provisioning/ansible
echo "your-strong-vault-passphrase-here-min-32-chars" > .vault_pass.txt
chmod 600 .vault_pass.txt
# This file is excluded from git via the root .gitignore (.vault_pass.txt entry)
```

## Step-by-Step Setup

### Option A: Use the Automated Helper Script (Recommended)

From this directory (`hosts/shannon/`):

```bash
./setup.sh
```

The script will:
1. Verify Ansible is installed and inventory exists (prerequisites)
2. Prompt for a vault passphrase if `.vault_pass.txt` isn't set up yet
3. Open your editor to fill in secrets in `vars/vault.yml` (placeholder detection)
4. Encrypt the file with Ansible Vault, verify encryption succeeded, then run dry-run + live provisioning

The script is intentionally minimal — all per-variable validation and service deployment is delegated to Ansible playbooks. No manual docker compose steps are needed.

```bash
cd provisioning/ansible
ansible-playbook -i inventory.ini onboard-gateway-node.yml \
  --vault-password-file .vault_pass.txt
```

### Option B: Manual Steps

**1. Set vault password:**
```bash
cd provisioning/ansible
echo "your-strong-vault-passphrase-here-min-32-chars" > .vault_pass.txt
chmod 600 .vault_pass.txt
```

**2. Fill in secrets (plaintext):**
```bash
nano vars/vault.yml
# Replace ALL changeme-* / your-* values with real secrets
```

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

## What the Playbook Does (onboard-gateway-node.yml)

1. **Verify macOS** — asserts `shannon.local` is running Darwin
2. **Create labadmin user/group** — UID 504, GID 20 (staff), with `/bin/bash` shell
3. **Create service directories** under `/var/gateway-data/` with correct permissions:

   - Vault (`vault/file`, `vault/config`) — mode 0700/0750
   - NGINX Proxy Manager (`nginx/config`, `nginx/data`, `nginx/letsencrypt`)
   - Authentik (`authentik/postgres` 0700, `authentik/redis`, `authentik/media`)
   - Portainer (`portainer/data`, `portainer/edge-agent`)
   - Prometheus (`prometheus/config`, `prometheus/data`)
   - Upsnap (mode 0750)
4. **Install Colima** via Homebrew at `/opt/homebrew/bin/brew`
5. **Deploy Colima LaunchDaemon** — auto-starts on boot with bridged networking (`--network-mode bridged --network-interface en0`) for Wake-on-LAN broadcast support
6. **Start Colima** and wait up to 60 seconds for the Docker socket at `~/.colima/default/docker.sock`
7. **Deploy configuration files** to `/Users/labadmin/gateway-stack/`:
   - `config/vault.hcl` — Vault Raft storage config (rendered from template)
   - `.env` — decrypted secrets with mode 0600
   - `docker-compose.yml` — copied from this directory
   - `portainer-bootstrap.yml` — copied from this directory
8. **Deploy Docker Compose stack** — runs `docker compose up -d` as labadmin user
9. **Print summary** — shows running containers and connection info

## Dev Host Connection

Before running this setup script, configure SSH key-based access from your dev host (laptop):

```bash
# On your dev host:
cd hosts/dev
sh ./setup.sh shannon.local   # generates keys + installs labadmin SSH key on Shannon
```

This bootstraps password-SSH into the fresh target and installs your dev host's public key as `labadmin`. After that, all access is key-based.

See [`hosts/dev/SETUP.md`](../../hosts/dev/SETUP.md) for full details including VSCode Remote-SSH connection instructions and auto-mount setup.



After the playbook completes:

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

Expected containers in `docker compose ps`:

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
| `core_homebridge` | ghcr.io/homebridge/homebridge:latest | HomeKit bridge + Config UI X Web UI for local IoT devices | 8510 (configurable via HOMEBRIDGE_PORT env) |
| `portainer_edge_agent` | portainer/agent:2.21.5 | Self-registration agent | — |

The former AirPlay → Sonos/UPnP & Chromecast audio bridge (**AirConnect**) was **removed 2026-08-31** — see its entry under Troubleshooting for the decision record and historical diagnosis notes.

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

## Troubleshooting

### Colima fails to start
- Ensure Homebrew is installed at `/opt/homebrew/bin/brew` on Shannon
- Check available RAM — the VM now requests **20 GB** (~two-thirds of Shannon's 32 GiB); confirm macOS still keeps ~a third free
- Run `colima list` to confirm CPUS/MEMORY match `group_vars/gateway.yml` (`colima_cpus=4`, `colima_memory=20`)
- If stuck, delete and recreate: `colima delete && colima start --cpu 4 --memory 20`
  - **CRITICAL (learned 2026-10-04):** after `colima delete`, a bare `colima start` silently reverts to the 2CPU/2GiB template. ALWAYS pass the full spec: `colima start --cpu 4 --memory 20 --disk 100 --root-disk 20 --arch x86_64`. The spec is also backed up in `macstate/colima/colima.json` on the backup drive.
- Before deleting a corrupted VM, **rescue its data disk first** if you haven't backed up — see `docs/backup-restore.md` §5.5 (Alpine ISO + qemu; kit lives at `/Volumes/shannon-backup/rescue-kit/`).

### Disk full / VM disk corruption
- Symptom: Colima ssh/ports misbehave, Mac unresponsive, `df -h /` near 100% free. Root cause of the 2026-10-04 incident: system volume filled → I/O pressure corrupted the VM's virtual disk.
- `boot-bringup.sh` logs a WARN at every boot when free space is <10GB (critical <5GB) — check `~/gateway-stack/logs/boot.log`.
- Recovery and disk-hygiene rules: `docs/backup-restore.md` §4 + §5.3.

> **Deploy mode on Shannon:** Shannon runs two independent convergence paths, both driven by the node's **mode** in `deployments/pegs.env` (peg model v2):
> - **Gateway stack** (`~/gateway-stack`): the `gateway` Ansible role templates compose/config from the workstation checkout; the legacy in-place compose was retired (`.pre-gitops.bak`) after the GitOps cutover.
> - **Repo clone** (`~/robotics-lab-infrastructure`): tracks the node's mode — `main` (tip at deploy time) or a sha pin for rollback/recovery. If the `mgmt-stack` role is ever applied to Shannon, `group_vars/gateway.yml` pins `mgmt_deploy_node: shannon` so convergence resolves Shannon's own mode, never another node's.
> Promotes deploy (`scripts/ci-promote.sh shannon` — see [docs/ci-dag-deployment.md](../../docs/ci-dag-deployment.md)); a merge to `main` changes nothing running. Modes: `scripts/ci-node-mode.sh shannon`.

### Docker socket not found after timeout
- The playbook waits up to 60 seconds for `~/.colima/default/docker.sock`
- Colima may take longer on first startup (downloading images)
- Re-run the playbook — it is idempotent and will resume from where it left off

### Portainer Edge Agent won't connect
- You need a valid `vault_portainer_edge_key` from the Portainer UI (see Step 6 above)
- A placeholder value causes registration to fail silently until updated
- Check logs: `docker compose logs portainer_edge_agent` in `/Users/labadmin/gateway-stack/`

### AirConnect — REMOVED 2026-08-31 (historical record only)
The native macOS AirPlay→Sonos/Chromecast bridge (`airupnp` + `aircast`, formerly at `/Users/labadmin/lab-services/airconnect/bin/`) no longer runs on Shannon. **Decision rationale:** v1.11.2 presents targets with legacy-only AirPlay-1 TXT records (no `pk=` pairing key), which iOS 18+/macOS Sequoia clients reject — upstream philippe44/AirConnect issue #532 ("Doesn't seem to work with iOS 18 nor MacOS Sequoia", open since Jun 2024, unfixed in the Aug 2026 release; reporter confirmed it works on iOS ≤17). Server-side bridging was verified healthy before removal (full room discovery + "Sonos stream presented" x5, `_raop` target resolving via mDNS on shannon.local from an in-domain client), so this is a client-compatibility ceiling, not an infrastructure bug. `aircast` was additionally confirmed by official docs to be the Chromecast frontend only — zero value for our all-Sonos setup while each daemon burned ~90% CPU constantly. Sonos speakers remain fully usable through their own app / native AirPlay entries.
**Removal mechanics:** Ansible-managed and idempotent — `onboard-gateway-node.yml` / role `gateway` boot out both launchd labels (`com.shannon.airconnect-{upnp,aircast}`) and delete `/Library/LaunchDaemons/com.shannon.airconnect-*.plist`, stale per-user LaunchAgents, and newsyslog rotation rules on every run. One-time manual cleanup (needs a human shell with sudo): remove the binaries + data dir: `sudo rm -rf /Users/labadmin/lab-services/airconnect /var/gateway-data/airconnect`.
**Historical diagnosis notes retained for reference:** SSDP/mDNS multicast cannot cross the Colima VM boundary in *any* mode (shared-NAT and vz-bridge both verified failing 2026-08-27/29; an ad-hoc container ran 40h with zero discoveries) — which is why it was native to begin with; unsigned static binaries hit macOS TCC "Local Networks" CFIL kernel drops (`cfm_op_drop` on every UDP flow, only against these binaries) until granted via System Settings → Privacy & Security → Local Networks. Ruled out during that diagnosis: speaker/firmware issues, Application Firewall allowlist, MDM profiles, system extensions, third-party kexts/EDR daemons.

### Authentik containers crash-looping
- Most common cause: `vault_authentik_secret_key` is less than 32 characters long
- Fix by updating the value in `vars/vault.yml`, re-encrypting, and re-running the playbook
- Check logs: `docker compose logs authentik_server`

### NGINX Proxy Manager can't connect to MariaDB on Fermi
- Verify fermi's MariaDB is running and accessible at 192.168.0.148:3306
- Confirm `vault_npm_db_password` matches the actual DB password on fermi
- Check logs: `docker compose logs gateway_proxy`

## Files in This Directory

| File | Purpose |
|---|---|
| `docker-compose.yml` | Full service stack definition (Vault, NPM, Prometheus, Portainer, Authentik, LDAP outpost, Upsnap, edge agent) |
| `portainer-bootstrap.yml` | Minimal bootstrap compose file for initial Portainer deployment before full stack is ready |
| `.env.template` | Template showing all environment variables needed by docker-compose.yml (reference only — the playbook generates the real `.env`) |
| `setup.sh` | Automated helper script that walks through secret setup, vault encryption, and dry-run validation |
| `SETUP.md` | This document |
| `launchagents/com.shannon.gateway-backup.plist` | Daily 03:30 LaunchDaemon running `scripts/backup-gateway.sh` (targeted stack backup to `/Users/labadmin/nas-backups`, fermi NFS share) |