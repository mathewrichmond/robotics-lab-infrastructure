# Fermi NAS Node

**Node Type:** Storage / NAS  
**Hostname:** `fermi.local` (`fermi`)  
**Hardware:** Asustor ADM NAS appliance (embedded Linux; **not** a standard distro — no apt/opkg toolchain available for provisioning)  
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
8. [Post-Setup Verification](#post-setup-verification)
9. [Troubleshooting](#troubleshooting)
10. [Dependencies on Other Hosts](#dependencies-on-other-hosts)

---

## Overview

Fermi is the robotics lab's storage/NAS node, running PostgreSQL, pgAdmin, MariaDB (for NPM), and MinIO on an Asustor ADM system with Btrfs-backed volumes. It serves NFS exports that compute nodes (Spark) mount for ML training data access over 10GbE.

### Host Properties

| Property | Value |
|---|---|
| **Hostname** | `fermi.local` (`fermi`) |
| **IP Address** | `192.168.0.148` (2.5GbE control) / `192.168.0.149` (Fermi-side SFP+/10GbE uplink; Spark's client address on that link is `.165`) |
| **OS** | Asustor ADM NAS appliance (embedded; no apt/opkg toolchain for provisioning — use plain-bash scripts instead of Ansible) |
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

Fermi is an **Asustor ADM appliance**, not a standard Ubuntu/Debian box: there is no `apt`, and no local package manager of any kind available via the opkg feed. All provisioning in this repo therefore uses plain-bash scripts (`provision-local.sh`, `provision-root.sh`) rather than Ansible — see [SETUP.md](SETUP.md) for details.

| Requirement | Status Check | Notes |
|---|---|---|
| SSH access to Fermi | `ssh labadmin@fermi.local` | Host key auto-added (host_key_checking=False) |
| Docker installed on Fermi | `sudo docker --version` | Installed via AppCentral; **all** docker invocations require `sudo` (LabAdmin has no direct socket access) |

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

# Run the automated setup helper (handles .env template, secrets editor, provisioning scripts + Docker deploy):
bash setup.sh
```

The `setup.sh` script will:
1. Verify Docker is installed on Fermi (prerequisite)
2. Create `.env` from `.env.template` if missing (or offer to overwrite)
3. Open your editor for secrets configuration
4. Run Phase 1 (`provision-local.sh`, non-sudo): storage directories + Btrfs CoW attributes
5. Run Phase 2 (`provision-root.sh`, sudo-gated): NFS exports deployment, DB/data dir ownership fix-up
6. Deploy the Docker Compose stack with local builds where needed

## Manual Setup Steps

**1. Clone repo:**
```bash
git clone <repo-url> robotics-lab-infrastructure
cd robotics-lab-infrastructure/hosts/fermi
# NOTE: no package installation step — Fermi (Asustor ADM) has no apt/opkg-based toolchain for this.
# Docker must already be present via AppCentral; all docker commands below need `sudo`.
```

**2. Create `.env` from template:**
Fermi uses a plain `.env` file for Docker Compose secrets — there is no vaulting layer on this host, so you must manually create and edit it with real values.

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

**3. Provision storage directories & NFS exports (plain-bash scripts):**
```bash
# Non-privileged phase: creates the storage directory ledger, applies chattr +C to empty SSD-backed
# paths only, spot-checks writability, checks NFS daemon liveness.
bash provision-local.sh

# Sudo-gated phase: validates .env has no leftover placeholders, atomically deploys /etc/exports
# (from provisioning/ansible/templates/nfs-exports.j2) and reloads it with exportfs -ra, then
# recursively chowns all host-mounted data dirs to 1000:1000 (Asustor creates new directories owned
# by uid/gid 70 'admin', which would crash-loop containers otherwise).
sudo bash provision-root.sh
```

The resulting `/etc/exports` provides dual-path NFS exports — a control path for the whole `192.168.0.0/24` subnet over 2.5GbE, and an optimized async/noatime/high-buffer-size data path specifically for Spark's SFP+/10GbE NIC (`192.168.0.165`). If `exportfs -ra` doesn't take effect on Asustor ADM, enable/restart "NFS Server" from the NAS web UI instead (no systemd unit exists here).

**4. Deploy Docker Compose stack:**
```bash
cd /path/to/fermi
sudo docker compose pull   # pulls quay.io/minio/minio + other remote images; builds local ones (mlflow, dispatcher)
sudo docker compose up -d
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

All docker commands below require `sudo` (LabAdmin has no direct socket access to the daemon).

| Container | Image / Build Source | Port(s) | Purpose | Data Volume |
|---|---|---|---|---|
| `nas_postgres` | postgres:16-alpine | 5432 | PostgreSQL for Grafana metrics DB + MLflow backend store | `/volume2/postgres-data` (SSD, CoW disabled) |
| `nas_pgadmin` | dpage/pgadmin4 | 8080 | Web-based PostgreSQL admin UI | Docker-managed |
| `npm_db` | mariadb:10.11 | — | MariaDB backend for Nginx Proxy Manager DB | `/volume2/mariadb-data` (SSD, CoW disabled) |
| `nas_minio` | quay.io/minio/minio:latest | 9000/9001 | S3-compatible object storage for artifacts/datasets | `/volume1/dataset-library` (HDD pool) |
| `fermi-minio-init-1` | quay.io/minio/minio:latest (one-shot init container) | — | Creates default buckets (`datasets`, `models`, `telemetry-mcap`) on startup using the bundled `mc` client; exits 0 when done | Docker-managed |
| `nas_mlflow` | **local build** from `services/mlflow/Dockerfile` (base: ghcr.io/mlflow/mlflow:v2.10.0 + psycopg2-binary + boto3 baked in) | 5000 | MLflow model/artifact registry, backed by `nas_postgres` + MinIO S3 artifacts | Docker-managed |
| `nas_model_dispatcher` | **local build** from `./services/dispatcher/` context | 5050 | Webhook bridge between MLflow promotions and Triton/Ollama serving engines | `/volume1/model-mgr/weights`, `/var/log/telemetry` |
| `nas_netdata` | netdata/netdata:v2.0.3 | 19999 | Lightweight NAS/container telemetry (Docker socket only — no /proc or /sys mounts on this host) | named volume `netdata_data` |
| `portainer_edge_agent` | portainer/agent:2.21.5 | — | Registers Fermi as an Edge node with Shannon's Portainer CE instance | Docker-managed |

> **Note:** Fermi does not run a reverse proxy or Authentik — those live on Shannon. Fermi's containers are accessible directly via published ports and are registered with Shannon's Portainer as an Edge Agent. FiftyOne is intentionally NOT part of this stack — see the comment in [`docker-compose.yml`](docker-compose.yml) for rationale (its default command is an interactive IPython REPL, so it crash-loops headless; use it interactively on Spark/Oppy against MinIO's `datasets` bucket or the NFS export instead).

## Operating Instructions

### Daily Operations

```bash
# SSH to Fermi:
ssh labadmin@fermi.local

# Check all containers running:
sudo docker compose ps

# Test PostgreSQL connectivity:
sudo docker exec -it nas_postgres psql -U labadmin -d grafana -c "SELECT version();"

# Verify NFS exports are active (from Fermi itself):
showmount -e localhost

# Restart the Docker stack:
cd /path/to/fermi && sudo docker compose restart
```

### Managing NFS Exports

```bash
# View current exports:
cat /etc/exports   # or: showmount -e localhost

# After changing the template or .env, re-run root provisioning (copies template → /etc/exports + reloads):
bash provision-root.sh    # from hosts/fermi; uses sudo internally for cp/exportfs/chown

# Or just refresh after editing /etc/exports by hand:
sudo exportfs -ra         # Asustor has no systemd — do NOT use `systemctl restart nfs-server` here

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

> **Warning:** `chattr +C` only works reliably when the directory is empty. `provision-local.sh` handles this safely — it skips directories that already contain data and warns accordingly.

### Updating Services (Image Tags)

To update a service image tag, edit `docker-compose.yml`, then:
```bash
cd /path/to/fermi
sudo docker compose pull <service> && sudo docker compose up -d <service>
```

### Portainer Edge Registration

Fermi registers as an Edge Agent with Shannon's Portainer instance. The `PORTAINER_EDGE_KEY` in `.env` is used by the deployment script to establish an outbound TLS connection back to Shannon on port 8000/9443. No inbound ports are published for the edge agent — it connects outbound only.

Verify registration from Shannon:
```bash
# On Shannon, check Portainer UI or API for Fermi's edge node status
docker exec -it shannon_portainer portainer edge nodes ls  # if using CLI
```


## Post-Setup Verification

| Check | Command / Action | Expected Result |
|---|---|---|
| Containers running | `sudo docker compose ps` | All services Up: postgres, pgadmin, npm_db, minio, mlflow, model_dispatcher, netdata, portainer_edge_agent (+ minio-init Exited(0)) |
| PostgreSQL accessible | `psql -h fermi.local -U labadmin -d grafana` | Connection succeeds |
| pgAdmin web UI | Open http://fermi.local:8080 in browser | Login with your email/password works |
| NFS exports active | `showmount -e localhost` (on Fermi) | Multiple export paths listed (`/volume1/dataset-library`, `/volume1/model-registry`, `/volume1/model-mgr/weights`, `/volume1/dataset-mgr/s3_data`, `/volume1/dataset-mgr/master`) — see [`nfs-exports.j2`](../../provisioning/ansible/templates/nfs-exports.j2) for the authoritative list |
| Spark can mount datasets | On Spark: `ls /mnt/datasets/` | Dataset files visible after NFS setup |

## Troubleshooting

### CoW attribute not applied (`chattr +C`)
If `provision-local.sh` reports "Skipping chattr +C — NOT empty":
- This happens when directories already contain data (e.g., from a previous deployment).
- **Resolution:** The database will still work, but Btrfs copy-on-write may cause fragmentation over time. To fix: back up data, wipe the directory, re-run `bash provision-local.sh`, then restore data.

### NFS mount fails on Spark
- Ensure Fermi's NFS server is enabled in the NAS UI (Apps → NFS Server) and running: check for `rpc.nfsd` via `ps w | grep nfsd` (on Fermi; there is no systemd here)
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
- [`.env.template`](.env.template) — Reference for all environment variables (image overrides, auth settings)
- [`provision-local.sh`](provision-local.sh) / [`provision-root.sh`](provision-root.sh) — The two plain-bash provisioning scripts actually run on Fermi (no Ansible involved here)
- [`../../provisioning/ansible/group_vars/storage.yml`](../../provisioning/ansible/group_vars/storage.yml) — Source-of-truth directory ledger that `provision-local.sh` mirrors manually (kept in sync by hand; no local Ansible runtime exists on Asustor ADM)
- [`../../provisioning/ansible/templates/nfs-exports.j2`](../../provisioning/ansible/templates/nfs-exports.j2) — NFS export configuration template, copied verbatim to `/etc/exports` by `provision-root.sh`