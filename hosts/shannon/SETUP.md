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

The AirPlay → Sonos/UPnP & Chromecast audio bridge (**AirConnect**) runs **natively on macOS**, not in this Docker stack — see "AirConnect" under Troubleshooting below.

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
- Check available RAM — the playbook allocates 4GB; ensure Shannon has enough headroom
- Run `colima status` on the host for diagnostics
- If stuck, delete and recreate: `colima delete && colima start --cpu 2 --memory 4`

### Docker socket not found after timeout
- The playbook waits up to 60 seconds for `~/.colima/default/docker.sock`
- Colima may take longer on first startup (downloading images)
- Re-run the playbook — it is idempotent and will resume from where it left off

### Portainer Edge Agent won't connect
- You need a valid `vault_portainer_edge_key` from the Portainer UI (see Step 6 above)
- A placeholder value causes registration to fail silently until updated
- Check logs: `docker compose logs portainer_edge_agent` in `/Users/labadmin/gateway-stack/`

### AirConnect (native macOS service — NOT a container)
- Bridges AirPlay clients to UPnP/Sonos (`airupnp`) and Chromecast (`aircast`) speakers; installed at `/Users/labadmin/lab-services/airconnect/bin/` (static x86_64 binaries from philippe44/AirConnect releases), logs in `/var/gateway-data/airconnect/logs/*.err.log`. It binds `en0` directly, so mDNS discovery + inbound RTP work without Colima NAT interference. The Docker variant was tried first but **cannot discover LAN players inside the Colima VM** — SSDP/mDNS multicast doesn't cross its network boundary in *either* shared-NAT mode or vz-bridge `--network-mode bridged` mode (both verified from inside the guest 2026-08-27 / 2026-08-29; an ad-hoc container ran 40h with zero discoveries before being removed).
- Check status: `pgrep -fl 'macos.*-static'`; check discovery: `tail /var/gateway-data/airconnect/logs/upnp.err.log` and `cast.err.log` — each discovered player is logged along with the virtual AirPlay device created for it. No entries = no UPnP/Sonos/Chromecast currently powered on in the lab (normal when speakers are off; clients may also show stale mDNS cache entries for a few minutes after power-off).
- Restart any time (idempotent): `/Users/labadmin/lab-services/airconnect/restart.sh`
- **First start requires a macOS privacy grant**: while `airupnp` is running, approve the one-time "Local Networks" popup (or System Settings → Privacy & Security → Local Networks: allow both binaries). Without this, discovery silently fails — see troubleshooting below. Re-grant after replacing/upgrading the binaries (the grant tracks code identity).
- **Supervised auto-start is Ansible-managed**: system LaunchDaemons `com.shannon.airconnect-upnp` / `com.shannon.airconnect-aircast` (sources in `hosts/shannon/launchd/*.plist`) start at EVERY boot with no GUI login and self-restart on crash (`KeepAlive`). They are deployed by `onboard-gateway-node.yml` / role `gateway` under tag `autostart`. To install them right now from any labadmin shell, run this single privileged command:
  ```sh
  sudo sh -c 'for l in com.shannon.airconnect-upnp com.shannon.airconnect-aircast; do cp /Users/labadmin/robotics-lab-infrastructure/hosts/shannon/launchd/$l.plist /Library/LaunchDaemons/ && chown root:wheel /Library/LaunchDaemons/$l.plist && chmod 644 /Library/LaunchDaemons/$l.plist && launchctl bootout system $l 2>/dev/null; launchctl bootstrap system /Library/LaunchDaemons/$l.plist; done'
  ```
  (Agent sessions cannot bootstrap the `system` or `gui` domains — that's why this one step needs a human shell.) Until it runs, `restart.sh` keeps the service alive for the current session. The old per-user LaunchAgents in `~/Library/LaunchAgents/com.labadmin.airconnect.*` are superseded and removed by Ansible on its next run.

### AirConnect runs but discovers zero speakers (silent SSDP failure)
- Symptom: both daemons up, `upnp.err.log` shows only bind/start lines then repeated search timeouts; no player entries ever appear — even though the same M-SEARCH works fine with Apple-signed tools (`curl`, `dns-sd`, ruby probes all get replies from every Sonos unit).
- Root cause (diagnosed 2026-08-27): macOS TCC **"Local Networks"** privacy enforcement silently drops *every* UDP flow of these unsigned static binaries at kernel level. Unified log evidence: `kernel ... cfil_hash_entry_log <CFIL: RECEIVED CFM_OP_DROP> [pid airupnp-macos-x86_64-static]` on both outbound SSDP and inbound speaker responses — issued **only** against the AirConnect binaries, never against system tools; persists across binary renames and ad-hoc re-signing (grant tracks code identity); `socketfilterfw --add/--unblockapp` has no effect here despite reporting success.
- Fix: with `airupnp` running, approve its one-time "Local Networks" permission popup (or System Settings → Privacy & Security → Local Networks). Discovery then succeeds within ~30s (`adding renderer ...`, `subscribe success` in upnp.err.log) and bridged speakers appear via `dns-sd -B _airplay._tcp .`.
- Ruled out during diagnosis: speaker/firmware issues, Colima NAT (separate real limitation — see above), Application Firewall allowlist, MDM profiles, system extensions, third-party kexts/EDR daemons.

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
| `SETUP.md` | This document