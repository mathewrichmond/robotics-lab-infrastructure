# Fermi NAS — First-Time Setup Guide

This guide covers the complete first-time provisioning of **Fermi**, the robotics lab's storage/NAS node. Fermi runs PostgreSQL, pgAdmin, MariaDB (for NPM), and MinIO on an Asustor ADM system with Btrfs-backed volumes. It also serves NFS exports that compute nodes (Spark) mount for ML training data access over 10GbE.

## Host Overview

| Property | Value |
|---|---|
| **Hostname** | `fermi.local` (`fermi`) |
| **IP Address** | `192.168.0.148` (2.5GbE control) / `192.168.0.165` (SFP/10GbE data) |
| **OS** | Asustor ADM (Ubuntu/Debian-based Linux) |
| **UID/GID** | `labadmin` = 1000:1000 |
| **Disk Layout** | `/volume2/` = SSD (databases), `/volume1/` = HDD pool (datasets, models) |

## Connection Model — Run Setup ON the Target Host

> **Important:** Fermi is provisioned by running `./setup.sh` **directly on this host**
> (via physical/console access or VSCode Remote-SSH). The Ansible playbook uses
> `ansible_connection=local`, so no SSH daemon is required for initial provisioning. After
> setup completes, remote management happens via Docker APIs and Portainer Edge agents over the
> network — you do not need to SSH in again unless troubleshooting at the OS level.

## Services Deployed via Docker Compose

| Container | Image | Port(s) | Purpose | Data Volume |
|---|---|---|---|---|
| `nas_postgres` | postgres:16-alpine | 5432 | PostgreSQL for Grafana metrics DB | `/volume2/postgres-data` (SSD, CoW disabled) |
| `nas_pgadmin` | dpage/pgadmin4 | 8080 | Web-based PostgreSQL admin UI | Docker-managed |
| `npm_db` | mariadb:10.11 | — | MariaDB backend for Nginx Proxy Manager DB | `/volume2/npm-db` (SSD, CoW disabled) |
| `minio` | minio:latest | 9000/9001 | S3-compatible object storage for artifacts | Docker-managed |

> **Note:** Fermi does not run a reverse proxy or Authentik — those live on Shannon. Fermi's containers are accessible directly via port mappings and are registered with Shannon's Portainer as an Edge Agent.

## Secrets Configuration

Fermi uses a `.env` file (not Ansible Vault) for Docker Compose secrets because the `storage` role in `playbook.yml` does **not** include `vars_files: [vars/vault.yml]`. You must manually create and edit `.env`.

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

## Step-by-Step Setup Process

### Phase 1: Repository & Prerequisites

```bash
# Clone the repository (if not already present)
git clone <repo-url> robotics-lab-infrastructure
cd robotics-lab-infrastructure/hosts/fermi

# Ensure Docker is installed on Fermi
sudo apt update && sudo apt install -y docker.io

# Install Ansible if you plan to run the storage provisioning playbook
sudo apt install -y ansible
```

### Phase 2: Create and Configure .env

Use the interactive setup script, or do it manually:

**Option A — Automated (recommended):**
```bash
./setup.sh
# Follow prompts; edit secrets when prompted. The script delegates all validation
# and deployment to Ansible playbooks (including the root-aider management agent).
# No manual per-variable bash validation is performed — Ansible handles idempotency.
```

**Option B — Manual:**
```bash
cp .env.template .env
$EDITOR .env
# Replace all changeme-* and your-*-here values with real passwords/keys.
```

### Phase 3: Provision Storage Directories & NFS Exports (Ansible)

The Ansible `storage` role handles Btrfs CoW attributes, directory creation, and NFS export configuration. Run this from the provisioning directory:

```bash
cd ../../provisioning/ansible
ansible-playbook -i inventory.ini playbook.yml --limit storage
```

This will:
1. Create `/volume1/dataset-library`, `/volume1/model-registry`, `/volume2/postgres-data` with correct permissions
2. Apply `chattr +C` to SSD-backed database paths (CoW disabled for PostgreSQL/MariaDB performance) — only if directories are empty
3. Deploy the root-aider management agent (`roles/root-aider/`) as a systemd service on Fermi, listening on `127.0.0.1:8765` with diagnostics + container ops capabilities
4. Deploy `/etc/exports` from `templates/nfs-exports.j2` with dual-path NFS exports:
   - **Control path**: All nodes in `192.168.0.0/24` via 2.5GbE (Spark `.163`) — sync, standard rsize/wsize
   - **Data path**: Spark's SFP/10GbE NIC (`192.168.0.165`) — async, noatime, rsize/wsize=1M for high-throughput transfers
4. Restart the NFS server via `exportfs -ra`

### Phase 4: Deploy Docker Compose Stack

```bash
cd /path/to/fermi
docker compose up -d
```

This starts PostgreSQL, pgAdmin, MariaDB (NPM DB), and Minio containers with your `.env`-injected secrets.

### Phase 5: Verify Services

```bash
# Check all containers are running
docker ps | grep nas_

# Test PostgreSQL connectivity
docker exec -it nas_postgres psql -U labadmin -d grafana -c "SELECT version();"

# Test pgAdmin (open in browser at http://fermi.local:8080)
echo $PGADMIN_DEFAULT_PASSWORD  # should match what you set

# Verify NFS exports are active
showmount -e localhost         # from Fermi itself
```

### Phase 6: Register with Portainer Edge (Shannon)

Fermi registers as an Edge Agent with Shannon's Portainer instance. The `PORTAINER_EDGE_KEY` in `.env` is used by the deployment script to establish an outbound TLS connection back to Shannon on port 8000/9443. No inbound ports are published for the edge agent — it connects outbound only.

Verify registration from Shannon:
```bash
# On Shannon, check Portainer UI or API for Fermi's edge node status
docker exec -it shannon_portainer portainer edge nodes ls  # if using CLI
```

## Root-Aider Agent

Fermi includes a root-aider management agent deployed by the Ansible `roles/root-aider/` role during storage provisioning. This daemon runs as a systemd service and provides:

- **Diagnostics API** — disk health, Btrfs scrub status, NFS export state reporting
- **Remediation capabilities** — automated Btrfs balance triggering, log rotation
- **Container operations** — start/stop/restart Docker containers via the socket (enabled for all hosts in `container_ops` group)
- **Local-only binding** — listens on `127.0.0.1:8765`, accessible only via SSH tunnel from Shannon

### Accessing Root-Aider from Shannon

```bash
# Create an SSH tunnel to access Fermi's agent API locally (from Shannon):
ssh -L 8765:127.0.0.1:8765 labadmin@fermi.local -N &

# Health check via curl:
curl http://127.0.0.1:8765/health \
  -H "Authorization: Bearer $(grep vault_root_aider_api_key ../../provisioning/ansible/vars/vault.yml | cut -d= -f2)"
```

### Root-Aider Service Management (on Fermi)

```bash
# Check status:
sudo systemctl status root-aider-agent

# View logs:
sudo journalctl -u root-aider-agent -f

# Restart if needed:
sudo systemctl restart root-aider-agent
```

## Dev Host Connection

Before running this setup script, configure SSH key-based access from your dev host (laptop):

```bash
# On your dev host:
cd hosts/dev
sh ./setup.sh fermi.local   # generates keys + installs labadmin SSH key on Fermi
```

This bootstraps password-SSH into the fresh target and installs your dev host's public key as `labadmin`. After that, all access is key-based.

See [`hosts/dev/SETUP.md`](../../hosts/dev/SETUP.md) for full details including VSCode Remote-SSH connection instructions and auto-mount setup.

## Post-Setup Verification Checklist

| Check | Command / Action | Expected Result |
|---|---|---|
| Containers running | `docker ps \| grep nas_` | All 4 containers listed |
| PostgreSQL accessible | `psql -h fermi.local -U labadmin -d grafana` | Connection succeeds |
| pgAdmin web UI | Open http://fermi.local:8080 in browser | Login with your email/password works |
| NFS exports active | `showmount -e localhost` (on Fermi) | 3 exports listed |
| Spark can mount datasets | On Spark: `ls /mnt/datasets/` | Dataset files visible after NFS setup |

## Troubleshooting

### CoW attribute not applied (`chattr +C`)
If the Ansible playbook reports "WARNING: Path is not empty. Skipping chattr +C":
- This happens when directories already contain data (e.g., from a previous deployment).
- **Resolution**: The database will still work, but Btrfs copy-on-write may cause fragmentation over time. To fix: back up data, wipe the directory, re-run `chattr +C`, then restore data.

### NFS mount fails on Spark
- Ensure Fermi's NFS server is running: `systemctl status nfs-server` (on Fermi)
- Check `/etc/exports` matches expected exports: `showmount -e localhost` (on Fermi)
- On Spark, the 10GbE optimized mount (`/mnt/datasets`) is handled by `scripts/setup-nfs-mount.sh`, not Ansible fstab. Run that script on Spark after Fermi's NFS is ready.

### Minio web UI inaccessible
- Default port is 9001 for console (9000 is API). Open http://fermi.local:9001 in browser.
- Ensure `MINIO_ROOT_PASSWORD` in `.env` meets minimum length requirements (8+ characters).

## Dependencies on Other Hosts

| Host | Dependency Direction | Notes |
|---|---|---|
| **Shannon** | Fermi → Shannon | Portainer Edge registration; fermi-edge-key must match Shannon's Portainer endpoint config |
| **Spark-902f** | Spark → Fermi | Spark mounts `/volume1/dataset-library` via NFS from Fermi for ML training data over 10GbE. Set up Fermi first, then run `hosts/spark-902f/setup.sh`. |

## Related Files

- [`docker-compose.yml`](docker-compose.yml) — Service definitions with pinned image tags
- [`.env.template`](.env.template) — Reference for all environment variables
- [`../../provisioning/ansible/playbook.yml`](../../provisioning/ansible/playbook.yml) — Ansible orchestration (storage role has no vault vars_files)
- [`../../provisioning/ansible/group_vars/storage.yml`](../../provisioning/ansible/group_vars/storage.yml) — Storage node variable definitions (directories, Btrfs settings)
- [`../../provisioning/ansible/templates/nfs-exports.j2`](../../provisioning/ansible/templates/nfs-exports.j2) — NFS export configuration template