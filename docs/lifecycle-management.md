# --- Lifecycle Management (labctl) ---

## Unified Lab Infrastructure Control Tool

`scripts/labctl.sh` provides consistent bringup, teardown, update, cleanup, and verification operations across all lab nodes to prevent stale container/volume issues.

### Commands Overview

| Command | Description | When To Use |
|---------|-------------|-------------|
| `bringup` | Clean deploy: wipes stale volumes → Ansible provision → Docker Compose start → health check | Fresh deployment or recovery from crash/corruption (e.g., Portainer "Unauthorized" after version upgrade) |
| `teardown` | Stop + remove containers/networks/volumes with confirmation prompts | Decommissioning, major migration, or full reset |
| `update` | Pull latest images → force recreate containers (preserves volumes) | Routine maintenance when image tags change but data should persist |
| `cleanup` | Remove stopped containers, dangling images, unused networks, **and all dangling Docker volumes** | Periodic maintenance to reclaim space and prevent stale volume accumulation |
| `status` | Show container status table + volume usage per node | Quick health check or troubleshooting starting point |
| `verify-auth` | Check API endpoints for Portainer/Vault/Authentik/MLflow/Triton responsiveness | Validate authentication is working after config changes |

### Usage Examples

```bash
# Full bringup across all nodes (gateway → storage → compute order)  
./scripts/labctl.sh bringup --node all --yes

# Target a single node for recovery  
./scripts/labctl.sh bringup --node shannon --yes

# Routine cleanup to prevent stale volume accumulation (recommended weekly)  
./scripts/labctl.sh cleanup

# Update images without destroying data  
./scripts/labctl.sh update --node fermi --yes

# Full teardown with persistent volume removal (IRREVERSIBLE — use for complete reset)  
./scripts/labctl.sh teardown --node spark-902f --yes  # Confirm the second prompt when asked about volumes!
```

### How It Prevents Stale Container Issues

1. **Always cleans dangling volumes before deployment** (`docker volume prune -f` with `--filter dangling=true`) — this removes unnamed Docker volumes that persist across `docker-compose down` and cause authentication failures like Portainer's "Unauthorized" error when old databases load stale credentials after version upgrades.

2. **Node-specific pre-flight cleanup** (e.g., wipes `/var/gateway-data/portainer/data/*` on shannon before Portainer restart) ensures no residual state from previous deployments interferes with fresh initialization.

3. **`--force-recreate` flag on all starts** guarantees containers are rebuilt from current configuration rather than reusing potentially stale instances — critical for picking up updated environment variables, mount paths, or image versions.

4. **Consistent volume management across bringup/teardown/update/cleanup** means there's exactly one code path for each operation rather than ad-hoc commands that miss volumes (which is what happened when Portainer was upgraded from CE:2.21.5 to 2.39.5 and the old `portainer.db` in an unnamed volume caused "Unauthorized" login errors despite multiple bind-mount wipes).

### Integration with Ansible Playbooks

The tool wraps existing Ansible provisioning (`provisioning/ansible/playbook.yml`) for each node group:
- `--limit gateway`: Shannon (shannon.local) — Colima VM, Vault on host port 8200 (`core_vault`), Portainer CE
- `--limit storage`: Fermi NAS (fermi.local) — PostgreSQL/pgAdmin/MariaDB on SSD volume2; MinIO/MLflow/FiftyOne/dispatcher on HDD volume1 with Btrfs CoW settings
- `--limit compute --tags compute`: Spark DGX (spark-902f.local) — vLLM with NVIDIA GPU runtime, Triton (opt-in), Open WebUI, Vector Shipper reading from Fermi NFS over 10GbE SFP+ data path *(OpenHands retired on spark 2026-10-06, then moved shannon → oppy 2026-12-21 as `oppy_openhands`)*

### Emergency Recovery Procedures

#### Portainer "Unauthorized" After Version Upgrade
```bash
# The root cause is stale portainer.db in unnamed Docker volumes — labctl bringup handles this automatically:  
./scripts/labctl.sh bringup --node shannon --yes
# If manual recovery needed outside the tool:  
docker-compose -f hosts/shannon/docker-compose.yml down --remove-orphans && \
rm -rf /var/gateway-data/portainer/data/* && mkdir -p /var/gateway-data/portainer/data && \
docker volume ls -q --filter dangling=true | xargs -r docker volume rm 2>/dev/null; \
docker-compose -f hosts/shannon/docker-compose.yml up -d --force-recreate portainer
```

#### Vault "bind: address already in use" (stale containerd socket state)
```bash
# Stale containerd socket state at Docker's internal networking layer (invisible to /proc/net/tcp) —  
# requires Colima VM restart with corrected memory config in lima.yaml, then full bringup:  
colima stop && limactl start colima --tty=false  # After fixing lima.yaml memory: 2GiB not 2TB  
./scripts/labctl.sh bringup --node shannon --yes  # Fresh VM = fresh network namespace = port truly free
```