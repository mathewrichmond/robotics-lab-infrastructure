# Robotics Lab Infrastructure

This repository contains the declarative configuration, orchestration stacks, and provisioning playbooks for the robotics lab core infrastructure.

Shannon (`shannon.local`) acts as our central control gateway, managing identity, secrets, status monitoring, and power routing, while resource-intensive tasks are run-on-demand on edge compute nodes.

## Dev Host Workflow

Your laptop or development machine is a **dev host** — used to provision target nodes via SSH key-based access, browse filesystems in VSCode Remote-SSH, and run setup scripts remotely. See [`hosts/dev/SETUP.md`](hosts/dev/SETUP.md) for the complete workflow: generating maintenance SSH keys, bootstrapping labadmin access on targets, configuring auto-mounts, and connecting via VSCode.

---

## Core Architecture Overview

### 1. The Gateway Stack (Shannon)
Shannon runs headless Docker via Colima, hosting:
* **Nginx Proxy Manager:** Reverse proxy and automatic Let's Encrypt DNS-01 wildcard certificates.
* **HashiCorp Vault:** Secure credential and API token engine.
* **Authentik:** Master identity provider exposing an LDAP outpost on ports `389` and `6636`.
* **UpSnap:** Green power control plane broadcasting Wake-on-LAN packets and orchestrating target suspensions.
* **Uptime Kuma:** Centralized health and uptime alerting.

### 2. Identity Mastery (SSSD & LDAP)
Instead of hardcoding local users or authorized SSH keys, all target compute nodes run SSSD.
* **User Authentication:** Handled against Authentik's LDAP outpost.
* **SSH Keys:** Pulled dynamically from the `sshPublicKey` user attribute in Authentik.
* **Sudo Rights:** Managed by membership in the Authentik `infra_admins` group.

### 3. Observability
* **Netdata:** Runs as a lightweight local container on port `19999` on compute hosts (Spark, Isaac) for real-time hardware, thermal, and VRAM monitoring without Grafana configuration overhead.
* **Uptime Kuma:** Actively queries internal endpoints from Shannon and pushes alerts to notification channels.

### 4. Infrastructure Services
* **Portainer Edge Agent:** Installed on all compute nodes for remote management and orchestration.
* **SSSD:** System Security Services Daemon for centralized identity and authentication.
* **LDAP Outpost:** Authentik's LDAP service for authentication integration.

---

## Storage Architecture

### Core Principles

To ensure stability across your infrastructure, the deployment follows these fundamental storage paradigms:

#### Rule 1: Separate Code and State (No Relative Mounts)
The Git repository folder `~/robotics-lab-infrastructure` must be treated as completely read-only for Docker. All container storage parameters use absolute system paths mapping directly to a dedicated local directory structure, such as `/var/gateway-data/` on Shannon and `/var/infra-data/` on compute nodes.

#### Rule 2: Keep Database Engines Local to Flash Storage
Relational databases (PostgreSQL for Authentik, MySQL for Nginx Proxy Manager, SQLite for UpSnap) write their transactional logs directly to local flash storage (SSD/NVMe) on the host executing the container. Network attached mounts (NFS/SMB) are used strictly for flat-file workloads, such as model weights and raw robotics training datasets.

#### Rule 3: Enforce nodatacow on Fermi for Container Data
For any containers running directly on your Asustor NAS (Fermi), state directories must be flagged with the `nodatacow` attribute. Btrfs Copy-on-Write routines fragment active database files quickly, leading to severe performance penalties and volume write degradation.

#### Rule 4: Dedicated High-Speed NFS Data Path for Dataset Transfers
Spark's SFP/10GbE data NIC (`192.168.0.165`) provides a dedicated high-speed transfer path to Fermi's `dataset-library` volume (accessible via the `datasets.spark.lab` DNS subdomain). This 10GbE link is isolated from the 2.5GbE control plane (`.163`) and uses tuned NFS mount options (`rsize=1M`, `wsize=1M`, `noatime`) for bulk dataset ingestion. Only the `dataset-library` volume is exported over this optimized path — all other volumes remain on the standard 2.5GbE network.

### Distributed Volume Registry

#### Shannon (Control Gateway — Mac Mini Core i3)
Standard Permissions User: labadmin (UID 504 / GID 20 based on your operational manual configuration)

| Directory Path | Target Container | Operational Data Type | Perms | Backup Strategy |
|----------------|------------------|----------------------|-------|-----------------|
| `/var/gateway-data/vault` | core_vault | Encrypted Secrets / Configuration | 0700 | Vault Operator Raft snapshot command export |
| `/var/gateway-data/nginx/data` | gateway_proxy | Nginx Proxy Manager application files | 0750 | Nightly file sync archive |
| `/var/gateway-data/nginx/letsencrypt` | gateway_proxy | SSL Cert Private Keys & Chains | 0700 | High-priority secure archive sync |
| `/var/gateway-data/nginx/database` | gateway_npm_db | Local MySQL Instance (Moved off Fermi) | 0700 | mysqldump hot-backup export tool |
| `/var/gateway-data/authentik/media` | authentik_server | Profile Assets & Branding Data | 0755 | Standard block file backup |
| `/var/gateway-data/authentik/postgres` | authentik_db | Local PostgreSQL Engine (Moved off Fermi) | 0700 | pg_dump automation routine |
| *(named Docker volume `gateway-stack_upsnap_data`, not a bind path)* | upsnap | Power tracking databases & WoL maps | n/a (Docker-managed) | Copy internal database flat file out of the named volume (`docker run --rm -v gateway-stack_upsnap_data:/d ...`) — see `docs/upssnap-power-monitoring.md` for details on why this is no longer a plain filesystem path |
| `/var/gateway-data/prometheus` | core_prometheus | Time-series system monitoring logs | 0755 | Ephemeral data (Exclude from primary backups) |

#### Fermi (Storage Hub — Asustor NAS)
Standard Permissions User: labadmin (UID 504 / GID 20 synchronized to eliminate cross-node permission conflicts)

| Directory Path | Primary Resource | Operational Data Type | Perms | Btrfs CoW Attribute |
|----------------|------------------|----------------------|-------|---------------------|
| `/volume1/gateway-data/dataset-library` | MinIO / FiftyOne | Raw Robotics Datasets (RGB-D Voxel files) | 0775 | Enabled (Data protection required) |
| `/volume1/gateway-data/model-registry` | MLflow Artifact Space | Shared Base Model Weights & Checkpoints | 0755 | Enabled (Data protection required) |

#### Spark (AI Compute Node — NVIDIA DGX Mini)
Standard Permissions User: labadmin (UID 1000 / GID 1000 or synchronized to environment baselines)

| Directory Path | Target Container | Operational Data Type | Perms | Caching Target |
|----------------|------------------|----------------------|-------|----------------|
| `/var/infra-data/open-webui` | open_webui | Open WebUI application state | 0755 | Local high-speed NVMe flash cache |
| `/var/log/telemetry` | vector_shipper | Source JSON telemetry logs | 0755 | Local write buffer; full copy persists to `/mnt/datasets/telemetry` |
| `/var/infra-data/netdata` | netdata_monitor | System telemetry state data logs | 0755 | Ephemeral RAM pipeline cache |

### Automated Pre-Flight Volume Provisioning

Run the `prepare-storage.yml` playbook to provision required directories, ensure permissions match, and update database bindings to local flash storage:

```bash
cd provisioning/ansible
ansible-playbook -i inventory.ini prepare-storage.yml --ask-vault-pass
```

This automation:
1. Checks for required directories across all nodes
2. Ensures permissions match the defined registry
3. Updates database bindings to local flash storage
4. Explicitly turns off Btrfs CoW optimizations for container execution paths on Fermi

### Operational Validation: Storage Sanity Checks

#### Verifying Btrfs CoW Disable (Critical)
The `chattr +C` attribute can only be applied to a directory while it is completely empty. If a folder already contains files, applying `chattr +C` will protect *new* files from that point forward, but all existing files remain locked into CoW fragmentation loops.

**Before migrating data to Fermi**, verify the CoW attribute was successfully applied:

```bash
lsattr -d /volume1/gateway-data/*
```

Look for a capital `C` in the output flag array (e.g., `---------------C-- /volume1/gateway-data/your-folder`). If the `C` is present and the folder was empty at creation, your local databases are safe from performance degradation.

Run the validation playbook to check CoW status across your cluster:

```bash
cd provisioning/ansible
ansible-playbook -i inventory.ini validate-storage.yml
```

### Phase 0 Seed Container Lifecycle Management

The Portainer seed container (`portainer_seed`) serves as a temporary bootstrap anchor during zero-day deployments. Once Ansible completes the node onboarding, the ephemeral seed container is explicitly stopped and removed to prevent:

- **Port Conflicts**: The main Portainer stack (from docker-compose.yml) also binds to ports 9000/9443
- **Data Volume Lock Contention**: Both containers attempt to use `/var/gateway-data/portainer`

**Transition Sequence:**
1. Run `bootstrap-host.sh shannon` to spawn the seed container
2. Point Portainer UI at Git repository for core service deployment
3. Execute `onboard-node.yml` playbook on all nodes
4. Playbook automatically stops and removes `portainer_seed` container

This ensures a clean handoff from the bootstrap phase to full V2 architecture operation.

### Operational Maintenance: Executing Backup Workflows

With storage state directories separated from your repository codebase and local to individual hosts, backup workflows can be completely automated through simple commands:

#### A. Nginx Proxy Manager Database Hot Backups
Since the database for Nginx Proxy Manager now runs on Shannon's local SSD instead of over NFS, backup operations can run hot via a crontab entry on Shannon that calls a secure SQL dump tool into an isolated backup directory:

```bash
docker exec gateway_npm_db mysqldump -u npm_user -pPassword123 npm_db > /var/gateway-data/nginx/database/backup_$(date +%F).sql
```

#### B. Authentik Core User Management Mappings
Similarly, your core identity directory stack database state can be preserved through hot PostgreSQL database dumps:

```bash
docker exec authentik_postgres pg_dump -U authentik authentik > /var/gateway-data/authentik/postgres/backup_identity_$(date +%F).sql
```

Once these local snapshots are dropped onto your host filesystems, you can configure an automated backup tool like Restic or a scheduled script to push `/var/gateway-data/` directly onto your protected, RAID-backed Fermi NFS dataset shares. This setup ensures high-speed execution local to each host and guarantees complete recoverability in the event of hardware or node failures.

---

## Complete Service Inventory

### Shannon (Primary Lab Node)
| Service | Port(s) | Description |
|---------|---------|-------------|
| Portainer | 9000, 9443 | Container management UI |
| Nginx Proxy Manager | 80, 81, 443 | Reverse proxy for services with Let's Encrypt certificates |
| Vault | 8200, 8201 | Secure credential and API token engine |
| Prometheus | 9090 | Monitoring and metrics aggregation |
| Authentik | 9000, 9002, 9443, 9445 | Identity provider with PostgreSQL backend |
| UpSnap | Host network | Green power control plane for Wake-on-LAN |
| Uptime Kuma | N/A | Centralized health and uptime alerting |

### Fermi (NAS Node)
| Service | Port(s) | Description |
|---------|---------|-------------|
| PostgreSQL | 5432 | Main database for lab services |
| pgAdmin | 80 | Database administration UI |

### Spark-902f (AI/ML Node)
| Service | Port(s) | Description |
|---------|---------|-------------|
| vLLM | 8000 | OpenAI-compatible local LLM runtime |
| OpenWebUI | 3000 | Web interface backed by vLLM |
| Netdata | 19999 | Real-time hardware, thermal, and VRAM monitoring |

### Infrastructure Services
| Service | Port(s) | Description |
|---------|---------|-------------|
| SSSD | N/A | System Security Services Daemon for centralized identity |
| LDAP Outpost | 389, 6636 | Authentik LDAP service for authentication |
| Portainer Edge Agent | 9001 | Agent for remote host management |

## Deployment — merge ≠ deploy (promote model)

**Merging to `main` deploys nothing.** All changes go through a pull request
(`.github/workflows/ci-pr-validate.yml` gates every PR: bash syntax, compose
parse, probes/manifest sanity). Landing the code and deploying it are two
separate, deliberate steps:

1. **Merge** the PR → code lands on `main`. Nothing deploys.
2. **Promote** when you want it live: GitHub Action **Promote** (workflow_dispatch —
   pick the node + sha, default `refs/heads/main`) or
   `scripts/ci-promote.sh <node> <sha>` from a checkout. A promote repins that
   node's deploy branch (`deploy/<node>`), records it in
   `deployments/pegs.env`, force-redeploys via Portainer, and runs the probe
   suite. A failed promote files a `ci-deployment`-labeled alert issue.
3. **Roll back** with `scripts/ci-rollback.sh <node>` — moves the peg back to
   its previous value (from `pegs.env` history) and redeploys; alert issue
   first, escalation comments after.

Each node is **main-by-default**: a sha-less promote deploys the `main` tip at
deploy time; a node can instead be **pinned** to a specific sha as a rollback
recovery escape hatch (`scripts/ci-node-mode.sh`). Nodes deploy independently
and `main` stays the merge stream only. Portainer's GitOps source poll stays
**paused** (the deploy engine is forced redeploys, not timer syncs). Full
contract, operator runbook, stack/endpoint mapping, and failure semantics:
[docs/ci-dag-deployment.md](docs/ci-dag-deployment.md).

Agents (OpenHands, Copilot) deploy the same way: the lab MCP server exposes a
`deploy_promote(node, sha?, confirm)` tool gated to the **mcp-developer** role
(+ `confirm=true` + server-side writes flag) — it dispatches the same Promote
workflow via a least-privilege GitHub token that can *start* deploys and
nothing else. See [docs/mcp-auth-model.md](docs/mcp-auth-model.md).

Deployment internals (unchanged from before, now driven by promote only):

- **Source** `lab-infra`: the repo connection (holds the repo credentials).
  Its 60 s poll is paused by setting its interval to `""` — deploys are forced
  redeploys issued by a promote, and the poll stays paused as the safety net
  (`scripts/gitops-autoupdate.sh status|pause|resume`).
- **Workflow per host** (name = `<host>-stack`, e.g. `spark-stack`): deploys
  `hosts/<hostdir>/docker-compose.yml` from that host's deploy branch
  (`deploy/<node>`) to its edge endpoint.
  A canary workflow `gitops-selftest` runs an alpine container on shannon
  itself as the always-on end-to-end probe.
- **Env model**: GitOps deploys carry no `.env` — every `${VAR}` in a workload
  compose has a git-safe default (the production value); true secrets come from
  a per-service `env_file:` at the canonical host path
  `/var/lab/gitops/<hostname>.env` (see plan doc D3).
- **Edge agent is not in the workload compose** (`agent-compose.yml`,
  ansible-managed) — the deploy vehicle must never be deployed by its own stack.
- **Debugging**: MCP tools `gitops_sources` / `gitops_workflows` /
  `gitops_workflow` (+ `portainer_endpoints`, `portainer_containers`,
  `portainer_container_logs`) on `http://shannon.local:9100/mcp` — see the
  `lab-gitops` skill in `.claude/skills/`.

New host onboarding: `scripts/gitops-setup.sh <node>` (on shannon) creates the
workflow and seeds the env file, then seed `deployments/pegs.env` with the node's
starting sha. The gateway stack on shannon itself remains ansible-driven
(Colima path quirks) — it is not a GitOps workflow.

Design, per-phase rollout, and the original cutover/rollback runbook:
[docs/gitops-central-ops-plan.md](docs/gitops-central-ops-plan.md) (historical —
the deploy model it predates was replaced by the promote flow above;
[docs/ci-dag-deployment.md](docs/ci-dag-deployment.md) is the live contract).

## Environment Variables

Each node has a `.env.template` file with required environment variables:

| Variable | Description | Used In |
|----------|-------------|---------|
| `AUTHENTIK_POSTGRESQL__PASSWORD` | Authentik database password | Shannon |
| `AUTHENTIK_SECRET_KEY` | Authentik encryption key (min 32 chars) | Shannon |
| `AUTHENTIK_LDAP_TOKEN` | LDAP outpost authentication token | Shannon |
| `POSTGRES_PASSWORD` | NAS database password | Fermi |
| `PGADMIN_DEFAULT_PASSWORD` | pgAdmin login password | Fermi |

## Network Configuration

All services share the `lab_network` Docker bridge network. The DNS mapping for internal service discovery is defined in `networks/lab-dns-mapping.json`.

## Security Considerations

- Never commit `.env` files with real secrets
- Use strong, unique passwords for each environment variable
- Keep Portainer and Vault behind authentication
- Regular backup of `/var/gateway-data/` volumes on Shannon node

### Ansible Vault: Encrypting Secrets (`vars/vault.yml`)

All secrets live in `provisioning/ansible/vars/vault.yml`. This file ships with placeholder values (`changeme-*`, `your-...`) that **must** be replaced and encrypted before running any provisioning playbook.

#### One-time setup (run once on the provisioning workstation)

1. Fill in real secret values:
   ```bash
   cd provisioning/ansible
   # Edit vars/vault.yml, replacing every changeme-* / your-... value with a strong secret
   nano vars/vault.yml
   ```

2. Set a vault password — `.vault_pass.txt` ships as an inert placeholder (tracked in git); replace its sentinel line, then hide local edits from git:
   ```bash
   cd provisioning/ansible
   nano .vault_pass.txt    # replace REPLACE_WITH_STRONG_VAULT_PASSPHRASE_... with your passphrase (>= 32 chars)
   chmod 600 .vault_pass.txt
   git update-index --skip-worktree .vault_pass.txt   # keep the real passphrase out of status/diff/pulls
   ```

3. Encrypt:
   ```bash
   ansible-vault encrypt vars/vault.yml --vault-password-file .vault_pass.txt
   ```

4. Verify encryption worked (file should start with `$ANSIBLE_VAULT;1.2;`):
   ```bash
   head -n 1 vars/vault.yml
   git diff --stat vars/vault.yml  # should show a large change as plaintext → ciphertext
   ```

#### Running playbooks after setup

With `.vault_pass.txt` in place, no `--ask-vault-pass` flag is needed:
```bash
ansible-playbook -i inventory.ini playbook.yml          # auto-decrypts via .vault_pass.txt
ansible-playbook -i inventory.ini --tags ssh-keys playbook.yml  # provisions the maintenance key (consumes vault_breakglass_public_key)
```

Note: while `.vault_pass.txt` still holds its committed placeholder sentinel, playbooks skip loading `vars/vault.yml` (secret-dependent tasks are guarded) — set your passphrase first if a run fails on missing vault variables. If you prefer interactive prompting instead of the password file, pass `--ask-vault-pass`. The `ssh-keys` role loads `vars/vault.yml` via `include_vars`, so it works standalone once a usable key is available.

### Critical Hardening Measures

See the **Security Hardening** section above for:
- Boot-loop deadlock prevention with SSSD fallback
- Colima bridged network configuration for WoL broadcasts
- Per-service memory limits to keep the gateway within its Colima VM RAM budget
- Btrfs CoW disable validation procedures

---

## Security Hardening

### Boot-Loop Deadlock Prevention (SSSD Fallback)
Your compute nodes (Spark, Isaac) rely on SSSD to communicate with Shannon's Authentik LDAP Outpost. To prevent complete lockout during network failures or Shannon unavailability:

1. **Local File Lookups First**: The `/etc/nsswitch.conf` is configured to prioritize `files` over `sss`:
   ```
   passwd: files sss
   group: files sss
   shadow: files sss
   ```

2. **Emergency Break-Glass User**: A local `labadmin` user with UID/GID sync exists on all compute nodes with a dedicated SSH key for direct access when SSSD is unavailable.

Run the break-glass configuration (the `ssh-keys` role) to establish these fallback mechanisms:
```bash
cd provisioning/ansible
ansible-playbook -i inventory.ini --tags ssh-keys playbook.yml
```

### Colima Network Bridge Configuration (WoL Broadcast)
Shannon runs Colima on macOS, which uses a NAT network by default. To enable Layer 2 Wake-on-LAN broadcasts:

1. Stop Colima:
```bash
colima stop
```

2. Update the launch daemon configuration:
Edit `/Library/LaunchDaemons/com.labadmin.colima.plist` and replace the command string:
```xml
<string>colima start -c 2 -m 4 -d 30 --network-address --network-mode bridged --network-interface en0</string>
```

3. Load the updated configuration:
```bash
sudo launchctl load /Library/LaunchDaemons/com.labadmin.colima.plist
sudo launchctl start com.labadmin.colima
```

4. Verifybridged networking is active:
```bash
colima status
# Should show network mode: bridged
```

This bypasses the NAT layer, allowing containers to broadcast raw Layer 2 packets across your management VLAN.

### Shannon Memory Sizing (Colima VM allocation)
Shannon is hardware-complete at **32 GiB** host RAM; the Colima VM running the gateway stack is allocated **4 CPUs / 20 GB** (~two-thirds; `colima_cpus`/`colima_memory` in `group_vars/gateway.yml`, mirrored by `/Library/LaunchDaemons/com.shannon.gateway-colima.plist`). This leaves ~a third of system RAM to macOS while giving all ~13 containers peak-load headroom so nothing OOM-kills — the previous low cap caused repeated exit-137 crashes.

The `docker-compose.yml` still carries explicit per-service limits where useful:
- Prometheus: `512M` (prevents unbounded metrics growth)

All other services are sized to stay comfortably within the VM's allocation.

### Btrfs No-CoW Directory Requirement
The `chattr +C` command only applies to **empty** directories. To ensure proper application:

1. Run `prepare-storage.yml` on empty directories before populating data
2. Use `validate-storage.yml` to verify CoW attributes were applied:
   ```bash
   lsattr -d /volume1/gateway-data/*
   # Look for 'C' in output: ---------------C--
```

## Provisioning Playbooks

| Playbook | Purpose |
|----------|---------|
| `prepare-storage.yml` | Pre-flight volume provisioning and Btrfs CoW disable on Fermi |
| `onboard-node.yml` | Full node onboarding with SSSD, Docker, Wake-on-LAN, and Portainer Edge Agent |
| `validate-storage.yml` | Storage validation to verify Btrfs CoW attributes are correctly set |

---

## Complete Service Inventory

### Shannon (Primary Lab Node)
| Service | Port(s) | Description |
|---------|---------|-------------|
| Portainer | 9000, 9443 | Container management UI |
| Nginx Proxy Manager | 80, 81, 443 | Reverse proxy for services with Let's Encrypt certificates |
| Vault | 8200, 8201 | Secure credential and API token engine |
| Prometheus | 9090 | Monitoring and metrics aggregation |
| Authentik | 9000, 9002, 9443, 9445 | Identity provider with PostgreSQL backend |
| UpSnap | Host network | Green power control plane for Wake-on-LAN |
| Uptime Kuma | N/A | Centralized health and uptime alerting |

### Fermi (NAS Node)
| Service | Port(s) | Description |
|---------|---------|-------------|
| PostgreSQL | 5432 | Main database for lab services |
| pgAdmin | 80 | Database administration UI |

### Spark-902f (AI/ML Node)
| Service | Port(s) | Description |
|---------|---------|-------------|
| Ollama | 11434 | Local LLM runtime |
| OpenWebUI | 3000 | Web interface for Ollama models |
| Netdata | 19999 | Real-time hardware, thermal, and VRAM monitoring |

### Infrastructure Services
| Service | Port(s) | Description |
|---------|---------|-------------|
| SSSD | N/A | System Security Services Daemon for centralized identity |
| LDAP Outpost | 389, 6636 | Authentik LDAP service for authentication |
| Portainer Edge Agent | 9001 | Agent for remote host management |