# Spark Compute Node (spark-902f) — First-Time Setup Guide

This guide covers the complete first-time provisioning of **Spark** (`spark-902f`), the robotics lab's compute node for AI/ML inference and training. Spark runs Ollama, Open WebUI, OpenHands agent runtime, and netdata monitoring, with 10GbE NFS mounts to Fermi's dataset library for ML training data access.

## Host Overview

| Property | Value |
|---|---|
| **Hostname** | `spark-902f.local` (`spark-902f`) |
| **IP Address** | `192.168.0.163` (2.5GbE control) / `192.168.0.165` (SFP/10GbE data) |
| **OS** | Ubuntu Server LTS |
| **UID/GID** | `labadmin` = 1001:1001 |
| **GPU** | NVIDIA GPU with toolkit support (`install_nvidia_toolkit=true` in inventory.ini) |

## Connection Model — Run Setup ON the Target Host

> **Important:** Spark is provisioned by running `./setup.sh` **directly on this host**
> (via physical/console access or VSCode Remote-SSH). The Ansible playbook uses
> `ansible_connection=local`, so no SSH daemon is required for initial provisioning. After
> setup completes, remote management happens via Docker APIs and Portainer Edge agents over the
> network — you do not need to SSH in again unless troubleshooting at the OS level.

## Services Deployed via Docker Compose

| Container | Image | Port(s) | Purpose | Data Volume |
|---|---|---|---|---|
| `spark_ollama` | ollama/ollama:0.6.7 | 11434 | Local LLM inference engine (CPU/GPU) | `/var/infra-data/ollama` |
| `spark_webui` | ghcr.io/open-webui/open-webui:v1.7.9 | 3000→8080 | Web UI for Ollama chat/completion | `/var/infra-data/open-web-ui` + NFS bind mount to `/datasets` |
| `spark_openhands` | ghcr.io/all-hands-ai/openhands:v0.21.3 | 3001 | AI agent runtime with autonomous coding | `/var/infra-data/openhands` + NFS bind mount to `/datasets` |
| `spark_netdata` | netdata/netdata:v2.0.3 | 19999 | Real-time system metrics & monitoring | Docker-managed |
| `spark_vector` | timberio/vector:0.36.0 | n/a | Telemetry shipper (filters high-loss/anomaly events and ships to MinIO) | system package / /etc/vector/vector.toml |

> **Note:** Open WebUI and OpenHands both access Fermi's dataset library via a read-only NFS bind mount at `/mnt/datasets`. This is mounted over Spark's SFP/10GbE data NIC for high-throughput ML training data transfers.

## Secrets Configuration

Spark uses two secret sources:
1. **`.env` file** — Docker Compose image overrides, web UI auth settings (local to `hosts/spark-902f/`)
2. **`vars/vault.yml`** — Ansible Vault-encrypted variables for Portainer edge agent registration and provisioning secrets

### .env File Variables

| Variable | Description | Default / Placeholder |
|---|---|---|
| `PGID` | Group ID for container processes (Spark labadmin) | 1001 |
| `OLLAMA_IMAGE` | Ollama image tag override | ollama/ollama:0.6.7 |
| `OPEN_WEBUI_IMAGE` | Open Web UI image tag override | ghcr.io/open-webui/open-webui:v1.7.9 |
| `NETDATA_IMAGE` | Netdata image tag override | netdata/netdata:v2.0.3 |
| `OPENHANDS_IMAGE` | OpenHands image tag override | ghcr.io/all-hands-ai/openhands:v0.21.3 |
| `WEBUI_AUTH` | Enable/disable web UI authentication | true |
| `OPEN_WEBUI_ADMIN_USERNAME` | Admin username (when auth enabled) | labadmin |
| `OPEN_WEBUI_ADMIN_PASSWORD` | Admin password (blank = random on first boot, printed to logs) | *(unset — generate or leave blank)* |

### Optional Cloud API Keys (.env)

These are **optional** — leave blank to use local Ollama only for cost-free inference:

| Variable | Description | When to set |
|---|---|---|
| `OPENHANDS_OPENAI_API_KEY` | OpenAI API key for cloud models in OpenHands | If you want GPT-4o/cloud models instead of local Ollama |
| `OPENHANDS_ANTHROPIC_API_KEY` | Anthropic API key for Claude models in OpenHands | If you want Claude models instead of local Ollama |

### Ansible Vault Secrets (vars/vault.yml)

The compute role in `playbook.yml` includes `vars_files: [vars/vault.yml]`. These variables are consumed by the common/compute roles during provisioning. Refer to `provisioning/ansible/SETUP.md` or your team's vault management procedure for these values. Key variables include Portainer edge agent credentials (`vault_portainer_edge_agent_id`, `vault_portainer_edge_key`).

## Step-by-Step Setup Process

### Phase 1: Prerequisites & Repository

```bash
# Clone the repository (if not already present)
git clone <repo-url> robotics-lab-infrastructure
cd robotics-lab-infrastructure/hosts/spark-902f

# Install dependencies on Spark
sudo apt update && sudo apt install -y ansible docker.io
```

### Phase 2: Create and Configure .env

**Option A — Automated (recommended):**
```bash
./setup.sh
# Follow prompts; edit image overrides/auth settings when prompted. The script
# delegates all validation and deployment to Ansible playbooks (including the
# root-aider management agent). No manual per-variable bash validation is done —
# Ansible handles idempotency via its task system.
```

**Option B — Manual:**
```bash
cp .env.template .env
$EDITOR .env
# Review image override tags, set WEBUI_AUTH=true for production, etc.
```

### Phase 3: Provision Compute Node (Ansible)

The Ansible `compute` role handles SSSD/LDAP authentication setup, break-glass user configuration, NVIDIA toolkit installation, Portainer edge agent registration, and data directory creation. Run this from the provisioning directory:

```bash
cd ../../provisioning/ansible
ansible-playbook -i inventory.ini playbook.yml --limit compute
```

This will:
1. Install common packages (sssd, sssd-tools, libpam-sss, ethtool, curl, git)
2. Install Vector telemetry shipper and deploy `/etc/vector/vector.toml` (reads
  telemetry logs and ships high-loss/anomaly events to Fermi MinIO)
  - If a host-local config exists at `hosts/spark-902f/config/vector.toml` in
    the repository, Ansible will deploy that file in preference to the default
    template.
3. Configure SSSD + NSS switch for labadmin LDAP authentication from Shannon's Authentik
4. Enable Wake-on-LAN on the primary network interface (`ethtool -s <iface> wol g`)
5. Install NVIDIA Container Toolkit (if `install_nvidia_toolkit=true` in inventory.ini for spark-902f)
6. **Deploy Root-Aider Management Agent** — installs a systemd service running on `127.0.0.1:8765` with diagnostics + container ops capabilities, using the API key from `vault_root_aider_api_key` in vars/vault.yml (encrypted)
7. Register Portainer Edge Agent with Shannon's Portainer instance (uses vault.yml secrets)
8. Create compute data directories (`/var/infra-data/ollama`, `/var/infra-data/netdata`) owned by labadmin(1001:1001)

> **Vault requirement:** The `compute` role includes `vars_files: [vars/vault.yml]`, so you need either `.vault_pass.txt` in the ansible directory or pass `--ask-vault-pass`.

### Phase 4: Deploy Docker Compose Stack

```bash
cd /path/to/spark-902f
docker compose up -d
```

This starts Ollama, Open WebUI, OpenHands, and netdata containers.

### Phase 5: Configure NFS Mounts from Fermi

Spark mounts Fermi's dataset library over the SFP/10GbE data NIC for ML training data access. This is handled by a dedicated script (not Ansible fstab) to support tuned mount options:

```bash
cd /path/to/robotics-lab-infrastructure/scripts
./setup-nfs-mount.sh
# Or manually:
sudo mkdir -p /mnt/datasets /mnt/models
sudo mount -t nfs4 -o vers=4,rsize=1048576,wsize=1048576,noatime,hard,intr \
    192.168.0.165:/volume1/dataset-library /mnt/datasets
```

> **Important:** Fermi must be set up and its NFS server running before mounting on Spark. See [Fermi Setup Guide](../fermi/SETUP.md).

### Phase 6: Verify Services

```bash
# Check all containers are running
docker ps | grep spark_

# Test Ollama API (should return model list)
curl -s http://localhost:11434/api/ps | jq .

# Open Web UI — check logs for auto-generated admin password if WEBUI_AUTH=true and no password set
docker logs spark_webui 2>&1 | grep -i "password"

# Netdata dashboard (open in browser at http://spark-902f.local:19999)
echo "Netdata available at http://spark-902f.local:19999"
```

### Phase 7: Verify NFS Dataset Mount

```bash
# Confirm Fermi datasets are accessible (read-only bind mount in Open WebUI container)
ls /mnt/datasets/              # on Spark host — should show dataset files
docker exec spark_webui ls /datasets/   # inside the container
```

## Root-Aider Agent

Spark includes a root-aider management agent deployed by the Ansible `roles/root-aider/` role during compute provisioning. This daemon runs as a systemd service and provides:

- **Diagnostics API** — GPU utilization, Ollama model status, NFS mount health reporting
- **Remediation capabilities** — automated container restart on failure, log rotation
- **Container operations** — start/stop/restart Docker containers via the socket (enabled for all hosts in `container_ops` group)
- **Local-only binding** — listens on `127.0.0.1:8765`, accessible only via SSH tunnel from Shannon

### Accessing Root-Aider from Shannon

```bash
# Create an SSH tunnel to access Spark's agent API locally (from Shannon):
ssh -L 8765:127.0.0.1:8765 labadmin@spark-902f.local -N &

# Health check via curl:
curl http://127.0.0.1:8765/health \
  -H "Authorization: Bearer $(grep vault_root_aider_api_key ../../provisioning/ansible/vars/vault.yml | cut -d= -f2)"
```

### Root-Aider Service Management (on Spark)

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
sh ./setup.sh spark-902f.local   # generates keys + installs labadmin SSH key on Spark
```

This bootstraps password-SSH into the fresh target and installs your dev host's public key as `labadmin`. After that, all access is key-based.

See [`hosts/dev/SETUP.md`](../../hosts/dev/SETUP.md) for full details including VSCode Remote-SSH connection instructions and auto-mount setup.

## Post-Setup Verification Checklist

| Check | Command / Action | Expected Result |
|---|---|---|
| Containers running | `docker ps \| grep spark_` | All 4 containers listed (ollama, webui, openhands, netdata) |
| Ollama API responding | `curl http://localhost:11434/api/ps` | JSON with model list returned |
| Open Web UI accessible | Open http://spark-902f.local:3000 in browser | Login page or chat interface loads |
| Netdata monitoring | Open http://spark-902f.local:19999 in browser | System metrics dashboard renders |
| NFS datasets mounted | `ls /mnt/datasets/` on Spark host | Dataset files from Fermi visible |
| Portainer edge registered | Check Shannon's Portainer UI for spark node | Spark appears as connected edge node |

## Troubleshooting

### Open Web UI login password unknown
If you left `OPEN_WEBUI_ADMIN_PASSWORD` unset and authentication is enabled (`WEBUI_AUTH=true`):
```bash
# The random password is printed to container logs on first boot:
docker logs spark_webui 2>&1 | grep -i "initial\|password"

# Or reset by setting the env var and recreating:
echo 'OPEN_WEBUI_ADMIN_PASSWORD=newpass123' >> .env
docker compose down && docker compose up -d
```

### Ollama not using GPU
- Verify NVIDIA toolkit is installed on Spark host: `nvidia-smi` should show your GPU.
- Check that the Ansible inventory has `install_nvidia_toolkit=true` for spark-902f.local.
- Ensure Docker Compose runs with `--gpus all`: add to compose service or run `docker compose --compatibility up -d`.

### NFS mount fails from Fermi
- Confirm Fermi's NFS server is running: `showmount -e fermi.local` (from Spark)
- Check 10GbE interface connectivity on `.165` network segment.
- Verify `/mnt/datasets` bind mount in docker-compose.yml points to the correct host path.

### OpenHands can't reach local Ollama
- In OpenHands settings, set LLM provider to "Ollama" and base URL to `http://host.docker.internal:11434` (Mac/Windows) or `http://<gateway-ip>:11434`.
- Ensure the container has network access — by default it uses bridge networking.

### SSSD authentication failing for labadmin user
- This is configured via Ansible during compute provisioning. If the LDAP bind fails:
  - Verify Shannon's Authentik LDAP service is reachable from Spark on port 389/636.
  - Check `/etc/sssd/sssd.conf` permissions (must be `0600`, owned by root).
  - The break-glass user (local account) should still work even if LDAP is down — see `BREAKGLASS.md`.

## Dependencies on Other Hosts

| Host | Dependency Direction | Notes |
|---|---|---|
| **Shannon** | Spark → Shannon | SSSD/LDAP authentication; Portainer edge agent registration outbound to Shannon's Portainer (port 8000/9443) |
| **Fermi** | Spark → Fermi | NFS mounts of `/volume1/dataset-library` and `/volume1/model-registry` over 10GbE. Set up Fermi first, then run this setup script. |

## Related Files

- [`docker-compose.yml`](docker-compose.yml) — Service definitions with pinned image tags and NFS bind mounts
- [`.env.template`](.env.template) — Reference for all environment variables (image overrides, auth settings)
- [`../../provisioning/ansible/playbook.yml`](../../provisioning/ansible/playbook.yml) — Ansible orchestration (compute role includes vars_files: [vars/vault.yml])
- [`../../provisioning/ansible/group_vars/compute.yml`](../../provisioning/ansible/group_vars/compute.yml) — Compute node variable definitions (packages, edge agent config, GPU toolkit flag)
- [`../../scripts/setup-nfs-mount.sh`](../../scripts/setup-nfs-mount.sh) — 10GbE optimized NFS mount script for Fermi datasets
- [`../fermi/SETUP.md`](../fermi/SETUP.md) — Fermi NAS setup guide (must be completed before Spark)