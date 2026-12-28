# Fermi NAS — First-Time Setup Guide

This guide covers the complete first-time provisioning of **Fermi**, the robotics lab's storage/NAS node. Fermi runs PostgreSQL, pgAdmin, MariaDB (for NPM), MinIO object storage, MLflow tracking, a model dispatcher service, Netdata monitoring, and a Portainer Edge agent — all in Docker Compose on an Asustor ADM appliance with Btrfs-backed volumes. It also serves NFS exports that compute nodes (Spark) mount for ML training data access over 10GbE.

> **Platform note:** Fermi is an embedded NAS appliance, not a standard Ubuntu/Debian box. There is no `apt`, and the opkg feed does not provide the tools we need — so this host is provisioned entirely with plain-bash scripts (`provision-local.sh` / `provision-root.sh`) instead of Ansible, and every `docker` invocation requires `sudo`.

## Host Overview

| Property | Value |
|---|---|
| **Hostname** | `fermi.local` (`fermi`) |
| **IP Address** | `192.168.0.148` (2.5GbE control) / `192.168.0.149` (Fermi-side SFP+/10GbE uplink; Spark's client address on that link is `.165`) |
| **OS** | Asustor ADM NAS appliance (embedded; no apt/opkg toolchain for provisioning — plain-bash scripts instead of Ansible) |
| **UID/GID** | `labadmin` = 1000:1000 |
| **Disk Layout** | `/volume2/` = SSD (databases), `/volume1/` = HDD pool (datasets, models) |

## Connection Model — Run Setup ON the Target Host

> **Important:** Fermi is provisioned by running `bash setup.sh` **directly on this host**
> (via physical/console access or VSCode Remote-SSH), since there's no local package manager to
> bootstrap Ansible from. No SSH daemon is required for initial provisioning. After setup
> completes, remote management happens via Docker APIs and Portainer Edge agents over the
> network — you do not need to SSH in again unless troubleshooting at the OS level.

## Services Deployed via Docker Compose

All commands below require `sudo docker ...` (LabAdmin has no direct access to the socket).

| Container | Image / Build Source | Port(s) | Purpose | Data Volume |
|---|---|---|---|---|
| `nas_postgres` | postgres:16-alpine | 5432 | PostgreSQL for Grafana metrics DB + MLflow tracking backend | `/volume2/postgres-data` (SSD, CoW disabled) |
| `nas_pgadmin` | dpage/pgadmin4 | 8080 | Web-based PostgreSQL admin UI | Docker-managed |
| `npm_db` | mariadb:10.11 | — | MariaDB backend for Nginx Proxy Manager DB | `/volume2/mariadb-data` (SSD, CoW disabled) |
| `nas_minio` | quay.io/minio/minio:latest | 9000/9001 | S3-compatible object storage for artifacts/datasets | `/volume1/dataset-library` (HDD pool) |
| `fermi-minio-init-1` | same image as nas_minio (bundles `mc`) | — | One-shot init job: creates the three default buckets (`datasets`, `models`, `telemetry-mcap`) via bundled `mc`; exits 0 on success | shares MinIO volume |
| `nas_mlflow` | local build (`services/mlflow/Dockerfile`, base ghcr.io/mlflow/mlflow:v2.10.0 + psycopg2-binary/boto3) | 5000 | ML experiment tracking server (Postgres backend, S3 artifact store) | Docker-managed |
| `nas_model_dispatcher` | local build (`services/dispatcher/`) — intentionally has **no** explicit image tag so Compose doesn't try a remote pull | 5050 | Webhook bridge between MLflow promotions and Triton/Ollama serving engines | `/volume1/model-mgr/weights`, shared telemetry log dir |
| `nas_netdata` | netdata/netdata:v2.0.3 (pinned) | 19999 | Real-time host/container telemetry (Docker socket only; no /proc or /sys mounts on this host) | named volume `netdata_data` |
| `portainer_edge_agent` | portainer/agent:2.21.5 (pinned) | — | Outbound-only Edge agent registering Fermi with Shannon's Portainer | Docker-managed |

> **Note:** MinIO is pulled from `quay.io/minio/minio`, not Docker Hub — MinIO delisted all of its official repos there after pivoting to AIStore. The image conveniently bundles the `mc` client, which is what lets us avoid a separate `minio/mc` container for bucket init. FiftyOne was removed from this stack (see [docker-compose.yml](docker-compose.yml) comments for rationale).

## Secrets Configuration

Fermi uses a plain `.env` file for Docker Compose secrets — there is no vaulting layer on this host, so you must manually create and edit it with real values.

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

# Verify Docker Engine + Compose are available (installed via AppCentral, NOT apt —
# Asustor ADM has no usable package manager for this). Both must be in /usr/local/bin.
docker --version          # expect v29.x
docker compose version    # expect v5.x
```

### Phase 2: Create and Configure .env

Use the interactive setup script, or do it manually:

**Option A — Automated (recommended):**
```bash
bash setup.sh
# Follow prompts; edit secrets when prompted. The script validates .env, then runs the two
# provisioning scripts (provision-local.sh for non-privileged work, provision-root.sh for
# sudo-gated steps) before deploying the Docker Compose stack. Both scripts are safe to re-run.
```

**Option B — Manual:**
```bash
cp .env.template .env
$EDITOR .env
# Replace all changeme-* and your-*-here values with real passwords/keys.
```

### Phase 3: Provision Storage Directories & NFS Exports (bash scripts)

Two plain-bash scripts handle Btrfs CoW attributes, directory creation, ownership fixes, and NFS export configuration — no Ansible involved on this host. Run them in order from `hosts/fermi`:

```bash
# Non-privileged phase: creates the storage directory ledger (/volume1/dataset-library,
# /volume1/model-registry, model-mgr weights, dataset-mgr paths, SSD ml-storage), applies
# chattr +C only to empty SSD-backed paths, spot-checks writability, checks NFS daemon liveness.
bash provision-local.sh

# Sudo-gated phase: validates .env has no leftover placeholders, atomically deploys
# /etc/exports (from provisioning/ansible/templates/nfs-exports.j2) and reloads it with
# exportfs -ra, recursively chowns all host-mounted data dirs to 1000:1000 (Asustor creates new
# directories owned by uid/gid 70 'admin', which would crash-loop containers otherwise).
sudo bash provision-root.sh
```

The resulting `/etc/exports` provides dual-path NFS exports:
- **Control path**: All nodes in `192.168.0.0/24` via 2.5GbE (Spark `.163`) — sync, standard rsize/wsize
- **Data path**: Spark's SFP/10GbE NIC (`192.168.0.165`) — async, noatime, rsize/wsize=1M for high-throughput transfers

> If `exportfs -ra` doesn't take effect on Asustor ADM, enable/restart the "NFS Server" app from the NAS web UI instead — there is no systemd unit to restart here.

### Phase 4: Deploy Docker Compose Stack

```bash
cd /path/to/fermi
sudo docker compose pull   # pulls quay.io/minio/minio and other remote images; builds local ones (mlflow, dispatcher)
sudo docker compose up -d
```

This starts all nine services with your `.env`-injected secrets (see [Services Deployed](#services-deployed-via-docker-compose)). The one-shot `minio-init` job should exit cleanly (`Exited(0)`); if it's crash-looping, check the MinIO image tag in `docker-compose.yml`.

### Phase 5: Verify Services

```bash
# Check all services are up (expect every service Up, and fermi-minio-init-1 Exited(0))
sudo docker compose ps

# Test PostgreSQL connectivity
sudo docker exec -it nas_postgres psql -U labadmin -d grafana -c "SELECT version();"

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

> **Asustor reboot persistence:** fermi's agent rides the host network and
> resolves `portainer` via an `/etc/hosts` line that Asustor may drop at boot
> (see `scripts/fermi-edge-hostnet-fix.sh`). Install the boot guard once as
> root on fermi so reboots re-add the line and redeploy the agent if needed:
> `sudo scripts/fermi-agent-boot-guard.sh --install` (verify anytime with
> `--check`).

> **Deploy mode — what the repo checkout tracks:** the clone on Fermi follows the
> node's **mode** from `deployments/pegs.env` (peg model v2): `main` (main tip
> at deploy time) or a sha pin for rollback/recovery. Only a **promote** deploys
> (`scripts/ci-promote.sh fermi`/`ci-rollback.sh` or the Promote workflow — see
> [docs/ci-dag-deployment.md](../../docs/ci-dag-deployment.md)), so merges to
> `main` never change what a Fermi reboot runs. Stack deploys are
> Portainer-driven (the `fermi-stack` workflow tracks the promote-written
> `deploy/fermi` bookkeeping branch); `./scripts/manage.sh
> converge` from the workstation resolves the mode and resets the clone,
> re-running compose only when the compose file actually changed. Check/switch
> the mode with `scripts/ci-node-mode.sh fermi`.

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
| All services up | `sudo docker compose ps` | postgres, pgadmin, npm_db, minio, mlflow, model_dispatcher, netdata, portainer_edge_agent all Up; fermi-minio-init-1 Exited(0) |
| PostgreSQL accessible | `psql -h fermi.local -U labadmin -d grafana` (from another host) | Connection succeeds |
| pgAdmin web UI | Open http://fermi.local:8080 in browser | Login with your email/password works |
| NFS exports active | `showmount -e localhost` (on Fermi) | expected export paths listed |
| Spark can mount datasets | On Spark: `ls /mnt/datasets/` | Dataset files visible after NFS setup |

## Troubleshooting

### CoW attribute not applied (`chattr +C`)
If `provision-local.sh` reports "Skipping chattr +C — NOT empty":
- This happens when directories already contain data (e.g., from a previous deployment).
- **Resolution**: The database will still work, but Btrfs copy-on-write may cause fragmentation over time. To fix: back up data, wipe the directory, re-run `sudo chattr +C <path>`, then restore data.

### NFS mount fails on Spark
- Ensure Fermi's NFS daemon is actually running: `ps w | grep rpc.nfsd` (on Fermi) — Asustor has no systemd unit for this; if it isn't running, enable/restart "NFS Server" via the NAS web UI instead of trying `systemctl`.
- Check `/etc/exports` matches expected exports and was reloaded: `showmount -e localhost` (on Fermi), or run `sudo exportfs -ra` after editing.
- On Spark, the 10GbE optimized mount (`/mnt/datasets`) is handled by `scripts/setup-nfs-mount.sh`, not an fstab entry managed here. Run that script on Spark after Fermi's NFS is ready.

### Testing a published port from Fermi itself fails ("connection refused")
This is expected hairpin-NAT behavior — locally-generated traffic destined for one's own non-loopback IP bypasses PREROUTING/FORWARD entirely in the kernel, so it never hits dockerd's DNAT rules. Verify external access from another host on the LAN (e.g., Shannon: `curl http://fermi.local:<port>/health`). This is not a firewall or configuration bug.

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
- [`provision-local.sh`](provision-local.sh) / [`provision-root.sh`](provision-root.sh) — The two plain-bash provisioning scripts actually run on Fermi (no Ansible involved here)
- [`../../provisioning/ansible/group_vars/storage.yml`](../../provisioning/ansible/group_vars/storage.yml) — Source-of-truth directory ledger that `provision-local.sh` mirrors manually (kept in sync by hand; no local Ansible runtime exists on Asustor ADM)
- [`../../provisioning/ansible/templates/nfs-exports.j2`](../../provisioning/ansible/templates/nfs-exports.j2) — NFS export configuration template, copied verbatim to `/etc/exports` by `provision-root.sh`