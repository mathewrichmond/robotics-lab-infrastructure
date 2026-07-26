# Fermi NAS Node

**Node Type:** Storage / NAS  
**Hostname:** `fermi.local` (`fermi`)  
**Hardware:** Asustor ADM (Ubuntu/Debian-based Linux)  
**UID/GID:** labadmin = 1000:1000  
**Primary Role:** NFS Server, Database Backend, Object Storage

---

## Table of Contents

1. [Overview](#overview)
2. [Prerequisites](#prerequisites)
3. [Quick Start — Automated Setup](#quick-start--automated-setup)
4. [Manual Setup Steps](#manual-setup-steps)
5. [Dev Host Connection](#dev-host-connection)
6. [Services Deployed](#services-deployed)
7. [Operating Instructions](#operating-instructions)
8. [Root-Aider Agent Workflows](#root-aider-agent-workflows)
9. [Post-Setup Verification](#post-setup-verification)
10. [Troubleshooting](#troubleshooting)

---

## Overview

Fermi is the robotics lab's storage/NAS node, running PostgreSQL, pgAdmin, MariaDB (for NPM), and MinIO on an Asustor ADM system with Btrfs-backed volumes. It serves NFS exports that compute nodes (Spark) mount for ML training data access over 10GbE.

### Host Properties

| Property | Value |
|---|---|
| **Hostname** | `fermi.local` (`fermi`) |
| **IP Address** | `192.168.0.148` (2.5GbE control) / `192.168.0.165` (SFP/10GbE data) |
| **OS** | Asustor ADM (Ubuntu/Debian-based Linux) |
| **UID/GID** | labadmin = 1000:1000 |
| **Disk Layout** | `/volume2/` = SSD (databases), `/volume1/` = HDD pool (datasets, models) |

### NFS Architecture

Fermi uses a dual-NFS-export strategy for `dataset-library`:
- **Control path:** All nodes in `192.168.0.0/24` via 2.5GbE (Spark `.163`) — sync, standard rsize/wsize for control-plane traffic and small reads.
- **Data path:** Spark's SFP/10GbE NIC (`192.168.0.165`) — async + noatime + rsize/wsize=1M (1048576) for high-throughput bulk transfers.

Both exports use `all_squash` → labadmin(1000:1000), so dataset-library mode "0775" grants Spark full read-write access as the owning UID/GID without additional ACLs. Client-side local UIDs do NOT need to match across hosts — NFS all_squash maps all requests to UID 1000 on Fermi.

### Btrfs Safety Settings

- SSD-backed database paths (`/volume2/`) have CoW disabled (`chattr +C`) for PostgreSQL/MariaDB performance.
- HDD pool dataset/model paths (`/volume1/`) have CoW enabled for data integrity.

## Prerequisites

| Requirement | Status Check | Notes |
|---|---|---|
| SSH access to Fermi | `ssh labadmin@fermi.local` | Host key auto-added (host_key_checking=False) |
| Ansible installed on Fermi | `ansible --version` | Required for storage provisioning playbook |
| Docker installed on Fermi | `docker --version` | Used for PostgreSQL, pgAdmin, MariaDB, MinIO containers |

## Quick Start — Automated Setup

From your dev host (laptop), configure SSH key-based access first, then run the setup helper:

```bash
# On your dev host:
cd hosts/dev
sh ./setup.sh fermi.local   # generates keys + installs labadmin SSH key on Fermi

# SSH to Fermi and clone this repo as labadmin:
ssh labadmin@fermi.local
git clone git@github.com:mathewrichmond/robotics-lab-infrastructure.git ~/robotics-lab-infrastructure
cd ~/robotics-lab-infrastructure/hosts/fermi

# Run the automated setup helper (handles .env template, secrets editor, Ansible + Docker deploy):
./setup.sh
```

The `setup.sh` script will:
1. Verify Ansible and Docker are installed on Fermi (prerequisites)
2. Create `.env` from `.env.template` if missing (or offer to overwrite)
3. Open your editor for secrets configuration
4. Run the Ansible storage playbook (`--limit storage`) — handles Btrfs CoW, NFS exports, root-aider agent deployment
5. Deploy the Docker Compose stack

## Manual Setup Steps

**1. Clone repo and install dependencies:**
```bash
git clone <repo-url> robotics-lab-infrastructure
cd robotics-lab-infrastructure/hosts/fermi
sudo apt update && sudo apt install -y ansible docker.io
```

**2. Create `.env` from template:**
Fermi uses a `.env` file (not Ansible Vault) for Docker Compose secrets because the `storage` role in `playbook.yml` does **not** include `vars_files: [vars/vault.yml]`. You must manually create and edit `.env`.

```bash
cp .env.template .env
$EDITOR .env
# Replace all changeme-* / your-*-here values with real passwords/keys.
```

### Required Secret Variables

| Variable | Description | Placeholder to Replace |
|---|---|---|
| `POSTGRES_USER` | PostgreSQL login username (default: labadmin) | — (already set) |
| `POSTGRES_PASSWORD` | PostgreSQL password | `changeme_postgres_password` |
| `POSTGRES_DB` | Default database name (grafana) | — (already set) |
| `PGADMIN_DEFAULT_EMAIL` | pgAdmin login email | — (already set to admin@robotics-lab.org) |
| `PGADMIN_DEFAULT_PASSWORD` | pgAdmin web UI password | `changeme_pgadmin_password` |
| `MYSQL_ROOT_PASSWORD` | MariaDB root password for NPM DB | `changeme_mysql_root_password` |
| `MYSQL_DATABASE` | NPM database name (npm) | — (already set) |
| `MYSQL_USER` | NPM database user | — (already set to npm_user) |
| `MYSQL_PASSWORD` | NPM database user password | `changeme_mysql_password` |
| `MINIO_ROOT_USER` | Minio root username | — (already set to labadmin) |
| `MINIO_ROOT_PASSWORD` | Minio root password | `changeme_minio_password` |
| `PORTAINER_EDGE_AGENT_ID` | Edge agent registration ID | `fermi-edge-node-01` |
| `PORTAINER_EDGE_KEY` | Portainer edge registration key | `your-portainer-edge-registration-key-here` |

### UID/GID Settings (do NOT change)

| Variable | Value | Reason |
|---|---|---|
| `PUID` | 1000 | Fermi's labadmin user ID — NFS all_squash maps all client requests to this UID |
| `PGID` | 1000 | Fermi's labadmin group ID |

**3. Provision storage directories & NFS exports (Ansible):**
```bash
cd ../../provisioning/ansible
ansible-playbook -i inventory.ini playbook.yml --limit storage
```

This will:
1. Create `/volume1/dataset-library`, `/volume1/model-registry`, `/volume2/postgres-data` with correct permissions
2. Apply `chattr +C` to SSD-backed database paths (CoW disabled for PostgreSQL/MariaDB performance) — only if directories are empty
3. Deploy the root-aider management agent (`roles/root-aider/`) as a systemd service on Fermi, listening on `127.0.0.1:8765` with diagnostics + container ops capabilities
4. Deploy `/etc/exports` from `templates/nfs-exports.j2` with dual-path NFS exports (control + data paths)
5. Restart the NFS server via `exportfs -ra`

**4. Deploy Docker Compose stack:**
```bash
cd /path/to/fermi
docker compose up -d
```

## Dev Host Connection

Before running this setup script, configure SSH key-based access from your dev host (laptop):

```bash
# On your dev host:
cd hosts/dev
sh ./setup.sh fermi.local   # generates keys + installs labadmin SSH key on Fermi
```

This bootstraps password-SSH into the fresh target and installs your dev host's public key as `labadmin`. After that, all access is key-based.

See [`hosts/dev/SETUP.md`](../dev/SETUP.md) for full details including VSCode Remote-SSH connection instructions and auto-mount setup.

## Services Deployed

| Container | Image | Port(s) | Purpose | Data Volume |
|---|---|---|---|---|
| `nas_postgres` | postgres:16-alpine | 5432 | PostgreSQL for Grafana metrics DB | `/volume2/postgres-data` (SSD, CoW disabled) |
| `nas_pgadmin` | dpage/pgadmin4 | 8080 | Web-based PostgreSQL admin UI | Docker-managed |
| `npm_db` | mariadb:10.11 | — | MariaDB backend for Nginx Proxy Manager DB | `/volume2/npm-db` (SSD, CoW disabled) |
| `minio` | minio:latest | 9000/9001 | S3-compatible object storage for artifacts | Docker-managed |

> **Note:** Fermi does not run a reverse proxy or Authentik — those live on Shannon. Fermi's containers are accessible directly via port mappings and are registered with Shannon's Portainer as an Edge Agent.

## Operating Instructions

### Daily Operations

```bash
# SSH to Fermi:
ssh labadmin@fermi.local

# Check all containers running:
docker ps | grep nas_

# Test PostgreSQL connectivity:
docker exec -it nas_postgres psql -U labadmin -d grafana -c "SELECT version();"

# Verify NFS exports are active (from Fermi itself):
showmount -e localhost

# Restart the Docker stack:
cd /path/to/fermi && docker compose restart
```

### Managing NFS Exports

```bash
# View current exports:
cat /etc/exports   # or: showmount -e localhost

# After changing templates/nfs-exports.j2, redeploy via Ansible:
cd ../../provisioning/ansible
ansible-playbook -i inventory.ini playbook.yml --limit storage

# Or manually refresh (if you changed /etc/exports directly):
sudo exportfs -ra && sudo systemctl restart nfs-server

# Verify Spark can see exports (from Spark host):
showmount -e fermi.local   # should list 3+ exports
```

### Btrfs CoW Management

SSD-backed database paths have CoW disabled (`chattr +C`) for performance. To verify:

```bash
# Check if CoW is disabled on a path (look for the 'C' attribute):
lsattr -R /volume2/postgres-data   # should show 'C' in attributes

# If you need to manually disable CoW on an empty directory:
sudo chattr +C /path/to/directory
```

> **Warning:** `chattr +C` only works reliably when the directory is empty. The Ansible playbook handles this safely — it skips directories that already contain data and warns accordingly.

### Updating Services (Image Tags)

To update a service image tag, edit `docker-compose.yml`, then:
```bash
cd /path/to/fermi
docker compose pull <service> && docker compose up -d <service>
```

### Portainer Edge Registration

Fermi registers as an Edge Agent with Shannon's Portainer instance. The `PORTAINER_EDGE_KEY` in `.env` is used by the deployment script to establish an outbound TLS connection back to Shannon on port 8000/9443. No inbound ports are published for the edge agent — it connects outbound only.

Verify registration from Shannon:
```bash
# On Shannon, check Portainer UI or API for Fermi's edge node status
docker exec -it shannon_portainer portainer edge nodes ls  # if using CLI
```

## Root-Aider Agent Workflows

Fermi includes a root-aider management agent deployed by the Ansible `roles/root-aider/` role during storage provisioning. The daemon runs as a systemd service and provides diagnostics, remediation, container operations, file ops, and labadmin impersonation capabilities.

### Accessing Root-Aider from Shannon

```bash
# Create an SSH tunnel to access Fermi's agent API locally (from Shannon):
ssh -L 8765:127.0.0.1:8765 labadmin@fermi.local -N &

# Health check via curl:
curl http://127.0.0.1:8765/health \
  -H "Authorization: Bearer $(grep vault_root_aider_api_key ../../provisioning/ansible/vars/vault.yml | cut -d= -f2)"
```

### Root-Aider Configuration Variables

| Variable | Source | Description |
|---|---|---|
| `root_aider_api_port` | `group_vars/all.yml` | API listen port (default: 8765) |
| `vault_root_aider_api_key` | `vars/vault.yml` (encrypted) | Shared secret for orchestrator-to-agent auth (min 32 chars) |
| `root_aider_allow_container_ops` | `group_vars/all.yml` | Enables container start/stop/restart via API (true if host is in `container_ops` group) |
| `admin_user` | `group_vars/all.yml` | User root-aider impersonates for docker/git/file ops (default: labadmin) |

### Root-Aider Service Management (on Fermi)

```bash
# Check status:
sudo systemctl status root-aider-agent

# View logs:
sudo journalctl -u root-aider-agent -f

# Restart if needed:
sudo systemctl restart root-aider-agent
```

### Root-Aider Acting-as-Labadmin Workflows

The root-aider agent runs as root but performs user-level operations (docker compose, git, file edits) as `labadmin` via sudoers-scoped impersonation. Common workflows on Fermi:

**Check Btrfs scrub status:**
```bash
# Via the API — root-aider can run diagnostics and report back:
curl -X POST http://127.0.0.1:8765/api/v1/diagnostics/btrfs \
  -H "Authorization: Bearer $API_KEY" \
  -d '{"path": "/volume1/dataset-library"}'

# Manual equivalent (root-aider runs this as labadmin):
sudo btrfs scrub status /volume1/dataset-library
```

**Restart a Docker container as labadmin:**
```bash
curl -X POST http://127.0.0.1:8765/api/v1/container/restart \
  -H "Authorization: Bearer $API_KEY" \
  -d '{"service": "nas_postgres"}'
```

**Fix a broken compose file (file ops):**
```bash
curl -X POST http://127.0.0.1:8765/api/v1/file/edit \
  -H "Authorization: Bearer $API_KEY" \
  -d '{"path": "/volume2/docker-stacks/ml-storage/.env", "content": "..."}'
```

**Pull latest repo changes (git ops):**
```bash
curl -X POST http://127.0.0.1:8765/api/v1/git/pull \
  -H "Authorization: Bearer $API_KEY" \
  -d '{"repo_path": "/volume2/docker-stacks/ml-storage"}'
```

## Post-Setup Verification Checklist

| Check | Command / Action | Expected Result |
|---|---|---|
| Containers running | `docker ps \| grep nas_` | All 4 containers listed (postgres, pgadmin, mariadb, minio) |
| PostgreSQL accessible | `psql -h fermi.local -U labadmin -d grafana` | Connection succeeds |
| pgAdmin web UI | Open http://fermi.local:8080 in browser | Login with your email/password works |
| NFS exports active | `showmount -e localhost` (on Fermi) | 3+ exports listed (dataset-library, model-registry, ml-storage) |
| Spark can mount datasets | On Spark: `ls /mnt/datasets/` | Dataset files visible after NFS setup |
| Root-Aider agent running | `sudo systemctl status root-aider-agent` | Service active and listening on :8765 |

## Troubleshooting

### CoW attribute not applied (`chattr +C`)
If the Ansible playbook reports "WARNING: Path is not empty. Skipping chattr +C":
- This happens when directories already contain data (e.g., from a previous deployment).
- **Resolution:** The database will still work, but Btrfs copy-on-write may cause fragmentation over time. To fix: back up data, wipe the directory, re-run `chattr +C`, then restore data.

### NFS mount fails on Spark
- Ensure Fermi's NFS server is running: `systemctl status nfs-server` (on Fermi)
- Check `/etc/exports` matches expected exports: `showmount -e localhost` (on Fermi)
- On Spark, the 10GbE optimized mount (`/mnt/datasets`) is handled by `scripts/setup-nfs-mount.sh`, not Ansible fstab. Run that script on Spark after Fermi's NFS is ready.

### Minio web UI inaccessible
- Default port is 9001 for console (9000 is API). Open http://fermi.local:9001 in browser.
- Ensure `MINIO_ROOT_PASSWORD` in `.env` meets minimum length requirements (8+ characters).

### Root-Aider agent not responding
- Verify it's running: `sudo systemctl status root-aider-agent`
- Check sudoers rule: `cat /etc/sudoers.d/90-root-aider-labadmin` (should allow labadmin impersonation)
- Restart the service and check logs for errors: `sudo journalctl -u root-aider-agent --no-pager | tail -50`

## Dependencies on Other Hosts

| Host | Dependency Direction | Notes |
|---|---|---|
| **Shannon** | Fermi → Shannon | Portainer Edge registration; fermi-edge-key must match Shannon's Portainer endpoint config |
| **Spark-902f** | Spark → Fermi | Spark mounts `/volume1/dataset-library` via NFS from Fermi for ML training data over 10GbE. Set up Fermi first, then run `hosts/spark-902f/setup.sh`. |

## Related Files

- [`docker-compose.yml`](docker-compose.yml) — Service definitions with pinned image tags
- [`.env.template`](.env.template) — Reference for all environment variables (image overrides, auth settings)
- [`../../provisioning/ansible/playbook.yml`](../../provisioning/ansible/playbook.yml) — Ansible orchestration (storage role has no vault vars_files)
- [`../../provisioning/ansible/group_vars/storage.yml`](../../provisioning/ansible/group_vars/storage.yml) — Storage node variable definitions (directories, Btrfs settings)
- [`../../provisioning/ansible/templates/nfs-exports.j2`](../../provisioning/ansible/templates/nfs-exports.j2) — NFS export configuration template