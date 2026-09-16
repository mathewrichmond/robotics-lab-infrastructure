# Spark Compute Node (spark-902f) — First-Time Setup Guide

This guide covers the complete first-time provisioning of **Spark** (`spark-902f`), the robotics lab's compute node for AI/ML inference and training. Spark runs Ollama, Open Web UI, OpenHands agent runtime, Triton (opt-in), and netdata monitoring, with 10GbE NFS mounts to Fermi's dataset library for ML training data access.

## Current Status & TODOs (as of 2026-09-15)

| # | Item | State | Notes / how-to |
|---|------|-------|----------------|
| ✅ | NVIDIA Container Toolkit + Docker GPU runtime | **DONE** | `nvidia-container-toolkit 1.20.0` preinstalled; registered via `sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker`. Verify: `docker info --format '{{json .Runtimes}}'` contains `"nvidia"`. ⚠ The flag value is the *engine* name (`docker`) — `--runtime=nvidia` errors with "unrecognized runtime". |
| ✅ | Ollama bare-metal → container migration (zero-copy) | **DONE** | Bare-metal service stopped+disabled; container serves on **:11434**; model store reused at `/usr/share/ollama/.ollama` (~122GB, no re-pull). Rollback if ever needed: `sudo systemctl start ollama` (same store, zero data risk). |
| ✅ | Ollama image pin for GB10/aarch64 | **DONE — 0.34.0 required** | ⚠ `ollama/ollama:0.6.x` detects the GPU but fails to load any model (`"unable to load model"` + NVRM `MEMSYS_SET_ZBC_REFERENCED [NV_ERR_OBJECT_NOT_FOUND]`). **Do not regress below 0.34.0.** Pinned in `.env`, compose fallback, and template. |
| 🟡 | vLLM standalone LLM server (Qwen3.8) | **CONFIGURED — weights pending** | Compose service + env vars added; image pinned arm64/cu130 (see "VLLM image pin" section). Blocked on pulling HF safetensors weights into Fermi NAS `/volume1/model-mgr/weights/qwen3.8/<version>/`. Once present: `sudo docker compose up -d vllm` → verify at :8000/v1/models → staged parity vs Ollama before flipping clients over. |
| 🟡 | Open Web UI (:3000) / Netdata (:19999) | **PENDING** | Not yet started on this host. Bring up with `sudo docker compose up -d open-webui netdata`. Set `OPEN_WEBUI_ADMIN_PASSWORD` (or read it from first-boot logs). |
| ⬜ | Triton bring-up (`--profile triton`) | **TODO — verify before enabling** | Discovery update: recent tags now ship linux/arm64 manifests (`25.03-py3` shows both amd64+arm64), so the old "no arm64 manifest" blocker is gone for newer releases. Still required before enablement: bump pin in `.env`, start via profile, then prove GB10 tensor-core use (same staged parity discipline as Ollama) — an arm64 manifest ≠ Blackwell runtime support. Ports re-homed to 9000/9001/9002 (vLLM owns :8000); UPSnap Spark record updated accordingly. See [Triton section](#triton-opt-in-on-this-host-profiles). |
| ✅ | Portainer Edge Agent → Shannon | **DONE — verified live** | Resolved 2026-09-15: admin credential reset on Shannon's instance; edge endpoint created and agent registered over the newly-published `:8000` tunnel port (`192.168.0.15:8000`). Confirmed connected from both sides — visible in Shannon's Portainer UI, plus a live ESTABLISHED TCP session between `192.168.0.15:8000` ↔ `192.168.0.163` (Spark control IP) observed on the host socket table at verification time. |
| ✅ | UPSnap registration → Shannon dashboard | **DONE — verified live** | All three Spark NIC records present in UPSnap (`p11wghbgr6yfbfu`) with correct IDs/ports: SSH 22 + Ollama 11434 online; OpenWebUI 3000, Netdata 19999, Triton offline (accurate current state). Break-glass key `/keys/maint` is now mounted into the upsnap container via `upsnap_keys` named volume (recreated 2026-09-15), so remote poweroff will work once labadmin's authorized_keys on Spark includes the matching public key from vault. Re-sync if services change: `scripts/upsnap-register-stack.sh`. |
| ⬜ | Fermi NFS mounts (`/mnt/datasets`, model registry) | **TODO** | Requires Fermi up with its NFS server running first. Run `scripts/setup-nfs-mount.sh` from this repo root, or manually per Phase 5 below. Then verify read access host-side and inside containers (`docker exec spark_webui ls /datasets`). OpenHands container also consumes `/datasets`. |

> **Ordering suggestion:** Portainer + UPSnap are independent of each other (both target Shannon); do them after the local stack is fully healthy so remote monitoring reflects a stable node. Triton last — it's opt-in, non-blocking, and needs its own parity proof on GB10 before we trust it with model serving.

## Host Overview

| Property | Value |
|---|---|
| **Hostname** | `spark-902f.local` (`spark-902f`) |
| **IP Address** | `192.168.0.163` (2.5GbE control) / `192.168.0.165` (SFP/10GbE data) |
| **OS** | Ubuntu Server 24.04 LTS (noble), aarch64/ARM64 |
| **UID/GID** | `labadmin` = 1001:1001 |
| **GPU** | NVIDIA GB10 (Blackwell unified memory) — DGX Spark; toolkit preinstalled (`install_nvidia_toolkit=true` in inventory.ini) |

## Connection Model — Run Setup ON the Target Host

> **Important:** Spark is provisioned by running `./setup.sh` **directly on this host**
> (via physical/console access or VSCode Remote-SSH). The Ansible playbook uses
> `ansible_connection=local`, so no SSH daemon is required for initial provisioning. After
> setup completes, remote management happens via Docker APIs and Portainer Edge agents over the
> network — you do not need to SSH in again unless troubleshooting at the OS level.

## DGX Spark (GB10 / aarch64) Compatibility Notes

This node is an ARM64 machine — several stack components need special handling that the repo already encodes, but which you should understand before bringup:

### Triton is opt-in on this host (`profiles`)
The `triton` service sits behind compose profile `"triton"` and is NOT started by default `docker compose up -d`. **Status update (2026-09-14):** earlier releases had no linux/arm64 manifest, but recent tags do ship both architectures now — e.g. `nvcr.io/nvidia/tritonserver:25.03-py3` reports `amd64` + `arm64` in its multi-arch manifest. Before enabling, bump the pin in `.env`, then start via profile and prove GB10 tensor-core use with a staged parity check (an arm64 manifest does not guarantee Blackwell runtime support):
```bash
# 1) Confirm your chosen tag actually has an arm64 variant (metadata only, no layer pull):
docker manifest inspect nvcr.io/nvidia/tritonserver:<TAG> | grep -oE '"architecture": "[a-z0-9]+"'

# 2) Bring it up on this host:
sudo docker compose --profile triton up -d

# 3) Verify GPU is bound inside the container before trusting it to serve models.
```

### Ollama image pin — GB10/aarch64 requirement (verified 2026-09-14)
**Do not use `ollama/ollama:0.6.x` on this host.** It detects the GB10 correctly (`library=cuda compute=12.1 name="NVIDIA GB10"`) but fails at model-load time with `"unable to load model"` and an NVRM assertion in dmesg (`NV0080_CTRL_CMD_INTERNAL_MEMSYS_SET_ZBC_REFERENCED [NV_ERR_OBJECT_NOT_FOUND]`). This is a CUDA memory-allocation failure under dual-engine pressure, **not** a permissions or file-access issue (the blob is world-readable and readable inside the container). **Use ≥ 0.34.0**, which loads and serves models end-to-end on this exact host/runtime/driver combo. Pinned consistently across `.env`, `docker-compose.yml` fallback, and `.env.template`.

### VLLM image pin — GB10/aarch64 requirement (verified 2026-09-15)
The standalone vLLM server (`spark_vllm`) replaces Ollama as the primary LLM concurrency engine for VS Code / Cline / OpenHands once HF weights are in place. Image-pinning discipline here is stricter than Ollama's: **Docker Hub `vllm/vllm-openai` publishes a SEPARATE arm64 family under `-aarch64-cuXXX-ubuntu2404` tags; plain versioned tags (`vX.Y.Z`) are amd64-only and will NOT run on this host.** Before pinning any tag, verify arch via registry manifest inspection (no pull needed):
```bash
docker manifest inspect vllm/vllm-openai:<tag> | grep -oE '"architecture": "[a-z0-9]+"'   # must say "arm64"
```
Current verified pin: **`vllm/vllm-openai:latest-aarch64-cu130-ubuntu2404`** — os=linux, arch=arm64, CUDA_VERSION 13.0.2, entrypoint `["vllm","serve"]`, ~9.3 GB uncompressed; cu130 matches this host's driver 580 / nvidia-smi-reported CUDA 13. Pinned in `.env`, compose fallback, and `.env.template`.

Bring-up + parity discipline (same staged approach as Ollama):
```bash
# 1) Weights must exist first (HF safetensors layout under the NFS model repo on Fermi NAS):
ls /mnt/nas/model_weights/qwen3.8/<version>/   # expect config.json + tokenizer files + *.safetensors

# 2) Start vLLM alongside still-running Ollama — do NOT hold both engines' models resident simultaneously (unified-memory pressure is exactly what broke Ollama 0.6.x here; use short keep-alive during comparison).
sudo docker compose -f hosts/spark-902f/docker-compose.yml up -d vllm
docker logs -f spark_vllm    # watch for "Engine ... initialized" with NO CUDA allocation errors

# 3) API parity check:
curl http://localhost:8000/v1/models
curl http://localhost:8000/v1/chat/completions -H 'Content-Type: application/json' \
     -d '{"model":"qwen3.8","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'

# 4) Tool-calling (required by VS Code/Cline): verify the pinned tag's supported parsers — `--tool-call-parser hermes` is set in compose; if this build names it differently, adjust the command arg before flipping clients over.

# 5) Concurrency proof: two simultaneous streaming completions should interleave without FIFO serialization (the original motivation for leaving Ollama).
```
Only after steps 2–5 pass: flip `open-webui` / `openhands` env off `OLLAMA_BASE_URL=http://ollama:11434`, then optionally stop bare-metal ollama (`sudo systemctl start ollama` remains the zero-data-risk rollback path per repo memory).

### GPU Parity Check (do this BEFORE cutting clients over to containerized Ollama)
Bare-metal Ollama here runs with CUDA v12/v13 libraries (`/usr/local/lib/ollama/cuda_v*`) and full GB10 offload. Official arm64 Docker tags have historically been CPU-only — verify whatever tag you pin:
```bash
# 1) Does the image bundle CUDA libs at all?
docker run --rm <OLLAMA_IMAGE> ls /usr/lib/ollama | grep -i cuda || echo "CPU-ONLY RISK"

# 2) End-to-end GPU passthrough (requires registered nvidia runtime):
docker run --rm --gpus all <OLLAMA_IMAGE> ollama version

# 3) After up: confirm models actually load on GPU, not just that the API answers:
curl http://localhost:11434/api/ps        # processor_usage should show gpu for loaded models
```
`setup.sh` runs checks 1–2 automatically before it will stop the bare-metal service.

### Bare-metal → container Ollama cutover (port 11434 conflict)
The system `ollama` service holds :11434 until stopped — compose cannot publish over a live listener. Two migration options once parity is verified:
- **Zero-copy:** set `OLLAMA_DATA_DIR=/usr/share/ollama/.ollama` in `.env` so the container serves the exact existing model store (~122GB, no re-pull), then `sudo systemctl stop ollama && sudo systemctl disable ollama`.
- **Fresh store:** leave default `/var/infra-data/ollama`, pull models again via WebUI/API after cutover.

### Vault / no-vault provisioning behavior
The repo ships an inert placeholder at `provisioning/ansible/.vault_pass.txt` (tracked in git per `.gitignore`). **Status update (2026-09-15):** on Shannon this file now decrypts `vars/vault.yml` successfully (`ansible-vault view … --vault-password-file .vault_pass.txt` → RC 0), so the secrets needed for SSSD/LDAP, break-glass key injection, and Portainer edge registration ARE available to a playbook run from this checkout. If you provision Spark from a fresh clone without that passphrase, `setup.sh` falls back to `-e portainer_edge_enabled=false -e ldap_identity_enabled=false`: those two pieces are skipped for that run only while everything else (Docker packages, NVIDIA runtime registration, data dirs, WoL) proceeds — set your passphrase locally and re-run to converge; all tasks are idempotent. Local auth keeps working meanwhile because nsswitch stays files-first.

> **Note:** the previously-truncated `vault_breakglass_public_key` in `vars/vault.yml` was repaired on 2026-09-15 to Shannon's real maintenance public key (`ssh-ed25519 AAAAC3NzaC1lZDI1… labadmin@shannon-20260726`). A backup of the prior encrypted file is at `/tmp/VARS_VAULT_ORIG_BACKUP.enc`. Re-provisioning Spark will now inject a valid break-glass pubkey into `labadmin/.ssh/authorized_keys`, which UPSnap uses for remote poweroff.

> **Setting up / running ansible directly:** replace the sentinel line with a strong passphrase (>= 32 chars), `chmod 600 .vault_pass.txt`, then `git update-index --skip-worktree .vault_pass.txt` so local edits never show in git status or get committed/pull-clobbered. While the placeholder is still there, direct invocations just need the two feature flags:
> ```bash
> cd provisioning/ansible
> ansible-playbook -i inventory.ini playbook.yml --limit spark-902f.local --tags compute \
>   -e portainer_edge_enabled=false -e ldap_identity_enabled=false --check
> ```

### Degraded-state contingencies (if a dependency is down at provisioning time)
Current status as of 2026-09-15: **both Shannon and Fermi are up.** Verified live from Shannon this session: Vault unsealed (:8200 / vault.robotics-lab.org), Prometheus :9090 with the `spark` scrape job already wired at `192.168.0.163:19999`, Authentik/LDAP healthy (`ldap://192.168.0.15:389`) ready for SSSD, UPSnap dashboard live (upsnap.robotics-lab.org / `.15:8090`) with all three Spark NIC records synced, Portainer edge tunnel published on `.15:8000`. So a fresh provisioning run can converge LDAP + break-glass key injection immediately; only the Portainer admin credential reset is still outstanding (see TODO table).

If either node *is* down when you provision:
- **Fermi (.148)** up → NFS/MinIO reachable: `/mnt/datasets` mount + vector shipper sink work (`scripts/setup-nfs-mount.sh`). Down → those mounts/sink skip or fail over.
- **Shannon (.15)** down → SSSD LDAP lookups fall back to local accounts; Portainer edge agent cannot register (skipped per above). Both self-heal on re-provisioning — no manual cleanup needed.

## Services Deployed via Docker Compose

| Container | Image | Port(s) | Purpose | Data Volume |
|---|---|---|---|---|
| `spark_vllm` | **vllm/vllm-openai:latest-aarch64-cu130-ubuntu2404** ⚠ GB10/aarch64 requirement — see "VLLM image pin" section above | 8000 (OpenAI API) / 9005 (metrics) | Standalone LLM inference server for Qwen3.8 + future HF models; primary concurrency engine replacing Ollama for VS Code/Cline/OpenHands once weights are in place | NFS bind mount to `/models` from Fermi (`/mnt/nas/model_weights`) |
| `spark_ollama` | **ollama/ollama:0.34.0** ⚠ GB10 requirement — see pin note above | 11434 | Local LLM inference engine (GPU via nvidia runtime); remains the fallback/staging engine until vLLM parity is proven, then optional rollback path | zero-copy reuse of bare-metal store at `/usr/share/ollama/.ollama` (see `.env`) |
| `spark_triton` *(opt-in)* | nvcr.io/nvidia/tritonserver:<TAG> | 9000–9002 (re-homed off :8000s so vLLM owns that range) | Triton model server for robotics TensorRT models (profile `"triton"`; NOT started by default on this arm64 host until parity-verified) | NFS bind mount to `/models` from Fermi |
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
| `OLLAMA_IMAGE` | Ollama image tag override ⚠ **must be ≥ 0.34.0 on this GB10 host** — see pin note above | ollama/ollama:0.34.0 |
| `VLLM_IMAGE` | vLLM standalone server image ⚠ **must be an `-aarch64-*` tag on this GB10 host; plain versioned tags are amd64-only and will not run here** — see "VLLM image pin" section above | vllm/vllm-openai:latest-aarch64-cu130-ubuntu2404 |
| `OLLAMA_DATA_DIR` | Container model-store path; set `/usr/share/ollama/.ollama` for zero-copy migration from bare-metal | *(empty = default /var/infra-data/ollama)* |
| `OLLAMA_HOST_PORT` | Host port the ollama container publishes to (staging trick: use an alternate port like 11435 while proving parity, then flip back) | 11434 |
| `OLLAMA_KEEP_ALIVE` | Model residency policy inside the container engine — short value (e.g. `60s`) during dual-engine staging, `-1` in production after cutover | -1 |
| `VLLM_MODEL_NAME` | HF model directory name under `/mnt/nas/model_weights` to serve (weights pulled into Fermi NAS first) | qwen3.8 |
| `VLLM_SERVED_MODEL_NAME` | Name clients see in /v1/models and use as the "model" field; keep stable across weight updates so client config doesn't churn | qwen3.8 |
| `VLLM_MAX_MODEL_LEN` | Max context length — matches Modelfile.qwen3.8:128k tier; tune down if other GPU workloads must coexist on unified memory | 131072 |
| `VLLM_GPU_MEMORY_UTILIZATION` | Fraction of GB10's ~121GiB unified pool vLLM may claim for weights+KV cache | 0.75 |
| `VLLM_HOST_PORT` | Host port for the OpenAI-compatible API (Triton re-homed off this range to avoid collision) | 8000 |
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
6. Register Portainer Edge Agent with Shannon's Portainer instance (uses vault.yml secrets)
Create compute data directories (`/var/infra-data/ollama`, `/var/infra-data/netdata`) owned by labadmin(1001:1001)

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
| Containers running | `docker ps \| grep spark_` | Default set listed (ollama, webui, openhands, netdata, vector_shipper; triton only with `--profile triton`) |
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
- Verify NVIDIA toolkit is installed on Spark host: `nvidia-smi` should show your GB10.
- **Check the runtime is registered with Docker** (separate from installing the toolkit!):
  `docker info --format '{{json .Runtimes}}'` must contain `"nvidia"`. If missing:
  `sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker`
- Check that the Ansible inventory has `install_nvidia_toolkit=true` for spark-902f.local.
- The compose service already sets `runtime: nvidia`; if you run ad-hoc, use `docker run --gpus all ...`.
- **arm64 caveat:** confirm your pinned image actually bundles CUDA libs — see "GPU Parity Check" above; a CPU-only arm64 build will silently fall back to CPU even with passthrough configured.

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

## Remote Management & Monitoring Integration

These connect Spark into the lab-wide control plane on Shannon / Fermi. All are independent of each other — do them after the local stack is healthy so remote dashboards reflect a stable node.

### Portainer Edge Agent → Shannon (remote container management)
The edge agent registers outbound to Shannon's Portainer CE (:9443 TLS). Registration keys are generated per-node by `scripts/portainer-edge-setup.sh <node-name>` and written into this host's `.env` (`PORTAINER_EDGE_KEY`). From any host with Docker access to Shannon:
```bash
# Generate/refresh the spark-902f edge key (idempotent for same node name):
../../scripts/portainer-edge-setup.sh spark-902f-edge-node-01
# Then ensure the edge-agent service is up on Spark (compose profile or dedicated unit),
# and confirm in Shannon's Portainer UI → Edge nodes that Spark shows as connected.
```
> **Already done** — completed 2026-09-15: admin credential reset, endpoint created over the `:8000` tunnel, agent confirmed connected from both sides (see status table above). The commands remain here only for re-registration if the endpoint key ever needs rotating. For fresh provisioning runs without a vault passphrase available, `-e portainer_edge_enabled=false` still skips this step automatically.

### UPSnap registration → Shannon dashboard (power + service monitoring)
UPSnap already has a **Spark device record** (`p11wghbgr6yfbfu`) with planned ports: SSH 22, VLLM-http 8000 / metrics 9005, Triton-http 9000 / grpc 9001 / metrics 9002 (re-homed off the :8000s so vLLM owns that range), Ollama 11434, OpenWebUI 3000, OpenHands 3001, Vector-syslog 514, Netdata 19999 — plus remote poweroff via the break-glass key at `/keys/maint` on `labadmin@192.168.0.163`.
```bash
# Verify from the UPSnap dashboard (upsnap.robotics-lab.org) that Spark + its ports flip online.
# Re-sync if you add/remove services (run where Shannon's gateway stack runs):
../../scripts/upsnap-register-stack.sh --dry-run   # preview SQL first
../../scripts/upsnap-register-stack.sh             # apply full idempotent sync
```

### Fermi NFS mounts → dataset library & model registry over 10GbE
Spark consumes two read-only shares for ML training data and shared weights:
- `/mnt/datasets` ← `fermi.local:/volume1/dataset-library` (bound into Open Web UI + OpenHands as `/datasets`)
- `/models` ← `fermi.local:/volume1/model-registry` (used by Triton when enabled)
```bash
# One-shot, tuned mount options (rsize/wsize 1M, noatime, hard):
../../scripts/setup-nfs-mount.sh
# Verify host-side then container-side:
ls /mnt/datasets/ && docker exec spark_webui ls /datasets/
```

## Dependencies on Other Hosts

| Host | Dependency Direction | Notes |
|---|---|---|
| **Shannon** | Spark → Shannon | SSSD/LDAP authentication; Portainer edge agent registration outbound to Shannon's Portainer (:9443); UPSnap device record + remote poweroff via break-glass key `/keys/maint` |
| **Fermi** | Spark → Fermi | NFS mounts of `/volume1/dataset-library` and `/volume1/model-registry` over 10GbE. Set up Fermi first, then run this setup script or `scripts/setup-nfs-mount.sh`. |

## Related Files

- [`docker-compose.yml`](docker-compose.yml) — Service definitions with pinned image tags and NFS bind mounts
- [`.env.template`](.env.template) — Reference for all environment variables (image overrides, auth settings)
- [`../../provisioning/ansible/playbook.yml`](../../provisioning/ansible/playbook.yml) — Ansible orchestration (compute role includes vars_files: [vars/vault.yml])
- [`../../provisioning/ansible/group_vars/compute.yml`](../../provisioning/ansible/group_vars/compute.yml) — Compute node variable definitions (packages, edge agent config, GPU toolkit flag)
- [`../../scripts/setup-nfs-mount.sh`](../../scripts/setup-nfs-mount.sh) — 10GbE optimized NFS mount script for Fermi datasets
- [`../fermi/SETUP.md`](../fermi/SETUP.md) — Fermi NAS setup guide (must be completed before Spark)