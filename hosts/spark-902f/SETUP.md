# Spark Compute Node (spark-902f) — First-Time Setup Guide

This guide covers the complete first-time provisioning of **Spark** (`spark-902f`), the robotics lab's compute node for AI/ML inference and training. Spark runs vLLM as its sole LLM engine, Open Web UI, OpenHands agent runtime, Triton (opt-in), and netdata monitoring, with 10GbE NFS mounts to Fermi's dataset library for ML training data and telemetry persistence.

> **Current deployment state (2026-09-20):** Ollama is retired. The bare-metal daemon is disabled, the compose service is removed, and vLLM owns the OpenAI-compatible API on `:8000`. Install `hosts/spark-902f/systemd/spark-stack.service` with the privileged handoff block to start the stack on boot. Vector writes the complete telemetry stream to `/mnt/datasets/telemetry/spark-902f`.

## Current Status & TODOs (as of 2026-09-17)

| # | Item | State | Notes / how-to |
|---|------|-------|----------------|
| ✅ | NVIDIA Container Toolkit + Docker GPU runtime | **DONE** | `nvidia-container-toolkit 1.20.0` preinstalled; registered via `sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker`. Verify: `docker info --format '{{json .Runtimes}}'` contains `"nvidia"`. ⚠ The flag value is the *engine* name (`docker`) — `--runtime=nvidia` errors with "unrecognized runtime". |
| ✅ | Ollama retirement | **DONE** | Bare-metal daemon disabled; compose service and active `OLLAMA_*` runtime settings removed. The old GGUF store and images remain only as rollback/archive assets. |
| ✅ | vLLM standalone LLM server (Qwen3.8) | **SERVING — qwen3.8 on :8000** | Image pinned to the verified arm64/cu129 v0.29.0 line. Weights load from Fermi NAS HF safetensors; `/v1/models` exposes `qwen3.8` with max_model_len 262144 (the checkpoint's native `max_position_embeddings`, raised from 131072 on 2026-10-01). |
| ✅ | Open Web UI (:3000) / OpenHands (:3001) / Netdata (:19999) | **RUNNING** | WebUI and OpenHands route through the internal vLLM OpenAI API. Netdata is exposed on the host for monitoring. |
| ✅ | Telemetry persistence + boot unit | **DONE (hardened 2026-09-22)** | `spark-stack.service` + `boot-check-images.sh` guard installed; unit force-mounts NFS then `up -d --force-recreate` (heals stale binds), retries transient failures. See Phase 8. |
| ⬜ | Triton bring-up (`--profile triton`) | **TODO — verify before enabling** | Discovery update: recent tags now ship linux/arm64 manifests (`25.03-py3` shows both amd64+arm64), so the old "no arm64 manifest" blocker is gone for newer releases. Still required before enablement: bump pin in `.env`, start via profile, then prove GB10 tensor-core use (same staged parity discipline as Ollama) — an arm64 manifest ≠ Blackwell runtime support. Ports re-homed to 9000/9001/9002 (vLLM owns :8000); UPSnap Spark record updated accordingly. See [Triton section](#triton-opt-in-on-this-host-profiles). |
| ✅ | Portainer Edge Agent → Shannon | **DONE — verified live** | Resolved 2026-09-15: admin credential reset on Shannon's instance; edge endpoint created and agent registered over the newly-published `:8000` tunnel port (`192.168.0.15:8000`). Confirmed connected from both sides — visible in Shannon's Portainer UI, plus a live ESTABLISHED TCP session between `192.168.0.15:8000` ↔ `192.168.0.163` (Spark control IP) observed on the host socket table at verification time. |
| ✅ | UPSnap registration → Shannon dashboard | **DONE — verified live** | All three Spark NIC records present in UPSnap (`p11wghbgr6yfbfu`) with correct IDs/ports: SSH 22 + Ollama 11434 online; OpenWebUI 3000, Netdata 19999, Triton offline (accurate current state). Break-glass key `/keys/maint` is now mounted into the upsnap container via `upsnap_keys` named volume (recreated 2026-09-15), so remote poweroff will work once labadmin's authorized_keys on Spark includes the matching public key from vault. Re-sync if services change: `scripts/upsnap-register-stack.sh`. |
| ✅ | Fermi NFS mounts (`/mnt/nas/model_weights`, `/mnt/datasets`) + dual-route pinning | **DONE — verified live** | Both exports mounted (vers=4.2, rsize/wsize 1M), routes pinned via `spark-fermi-nfs-route.service` (.148→enp1s0f1np1/.164). Bandwidth ~2 Gbps ceiling documented under "Known Caveats" — debug owned separately by operator; does not block serving correctness. |

> **Ordering suggestion:** Portainer + UPSnap are independent of each other (both target Shannon); do them after the local stack is fully healthy so remote monitoring reflects a stable node. Triton last — it's opt-in, non-blocking, and needs its own parity proof on GB10 before we trust it with model serving.

## Host Overview

| Property | Value |
|---|---|
| **Hostname** | `spark-902f.local` (`spark-902f`) |
| **IP Address** | `192.168.0.163` — mgmt/control, 2.5 GbE (`enP7s7`) · `192.168.0.164` — 100 GbE direct DAC to oppy (`enp1s0f1np1`, static, route-pinned to oppy `.156/32`; **re-cabled 2026-10-06, no longer a Fermi uplink**) · `192.168.0.165` — Mellanox 100 GbE uplink, **no lease (switch down)** (`enP2p1s0f1np1`) · Fermi NFS now rides the 10 GbE uplinks `.167` (`enP2p1s0f0np0`, primary) + `.166` (`enp1s0f0np0`, secondary) |
| **OS** | Ubuntu Server 24.04 LTS (noble), aarch64/ARM64 |
| **UID/GID** | `labadmin` = 1001:1001 |
| **GPU** | NVIDIA GB10 (Blackwell unified memory) — DGX Spark; toolkit preinstalled (`install_nvidia_toolkit=true` in inventory.ini) |
| **Driver policy** | Pinned by the `gpu-driver-pin` Ansible role (apt hold + unattended-upgrades blacklist on the dpkg-registered driver); see [docs/gpu-driver-management.md](../../docs/gpu-driver-management.md) before any driver upgrade |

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
# NOTE: single-platform tags may not expose architecture in the manifest at all — verify via the registry config blob instead (Docker Hub auth token → manifest JSON → follow redirect to fetch `config.digest` → parse os/architecture/Env). That is how v0.29.0 was confirmed arm64 + sm_120 without pulling.
```
Current verified pin (upgraded 2026-07-21): **`vllm/vllm-openai:v0.29.0-aarch64-cu129-ubuntu2404`** — newest stable release line on Docker Hub for the aarch64 family (verified via registry config blob: os=linux, arch=arm64, `CUDA_VERSION=12.9.1`, `TORCH_CUDA_ARCH_LIST="8.0 8.7 8.9 9.0 10.0 12.0"` → includes sm_120 = GB10/Blackwell). cu129 libs run fine under driver 580 via CUDA backward compat; no need to chase the `-cu13x-nightly-aarch64` tags unless this build has an unfixable blocker. Previous pin was `latest-aarch64-cu130-ubuntu2404` (vllm 0.20.0) — superseded, do not revert without re-checking arch first. Pinned in `.env`, compose fallback, and `.env.template`.

**⚠ KNOWN BLOCKER on this tag + Qwen3.5 FP8: CUTLASS W8A8-FP8 crash.** The v0.29.0-cu129 image passes the startup memory check but dies during profile_run with `RuntimeError: cutlass_gemm_caller ... quantization/w8a8/cutlass/c3x/cutlass_gemm_caller.cuh:62, Error Internal` (the CUTLASS block-scaled FP8 GEMM kernel fails its internal shape-compatibility check for this model's tensor dims on sm_120). **NOT a torch.compile issue** — verified 2026-09-20 that `--enforce-eager` still routes through `CutlassFp8BlockScaledMMKernel` and crashes identically. Workaround in place since 2026-09-20: **`VLLM_LINEAR_BACKEND=triton`** → entrypoint adds `--linear-backend triton`, routing FP8 GEMMs through Triton kernels instead of the broken CUTLASS path (b12x is also unusable here: base image lacks the `vllm[b12x]` extra). Set to `auto` only after re-testing parity on a fixed image line.
**Tool-call + reasoning parsers for Qwen3_5 (verified vs Ollama baseline 2026-09-20):** `--tool-call-parser qwen3_xml` (`VLLM_TOOL_PARSER`) produces correct structured OpenAI `tool_calls`; `hermes` does NOT structure it (raw text passthrough, `tool_calls:null`). `--reasoning-parser qwen3` (`VLLM_REASONING_PARSER`) routes CoT into the separate `reasoning` field like Ollama's `reasoning_content`. Both are env-driven in vllm-entrypoint.sh and injected via compose.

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
| `spark_vllm` | **vllm/vllm-openai:v0.29.0-aarch64-cu129-ubuntu2404** ⚠ GB10/aarch64 requirement — see "VLLM image pin" section above | 8000 (OpenAI API) / 9005 (metrics) | Standalone LLM inference server for Qwen3.8 + future HF models; primary concurrency engine replacing Ollama for VS Code/Cline/OpenHands once weights are in place | NFS bind mount to `/models` from Fermi (`/mnt/nas/model_weights`) |
| `spark_ollama` | **Retired** | — | Historical rollback/archive only; no compose service is deployed | Old GGUF store remains on disk but is not mounted |
| `spark_triton` *(opt-in)* | nvcr.io/nvidia/tritonserver:<TAG> | 9000–9002 (re-homed off :8000s so vLLM owns that range) | Triton model server for robotics TensorRT models (profile `"triton"`; NOT started by default on this arm64 host until parity-verified) | NFS bind mount to `/models` from Fermi |
| `spark_webui` | 192.168.0.15:5000/lab/open-webui:v0.14.3 | 3000→8080 | Web UI backed by the vLLM OpenAI API | `/var/infra-data/open-webui` + NFS bind mount to `/datasets` |
| `spark_openhands` | ghcr.io/all-hands-ai/openhands:0.59.0 | 3001 | AI agent runtime routed through vLLM | `/var/infra-data/openhands` + NFS bind mount to `/datasets` |
| `spark_netdata` | netdata/netdata:v2.0.3 | 19999 | Real-time system metrics & monitoring | Docker-managed |
| `spark_vector` | timberio/vector:0.36.0 | n/a | Telemetry shipper (filters high-loss/anomaly events and ships to MinIO) | system package / /etc/vector/vector.toml |

> **Note:** Open WebUI and OpenHands both access Fermi's `dataset-mgr` export (`/volume1/dataset-mgr @ .148`) via a read-only NFS bind mount at host path `/mnt/datasets`, route-pinned to the 10 GbE data NIC by `spark-fermi-nfs-route.service`. See Phase 5 above + Known Caveats (bandwidth ceiling).

## Secrets Configuration

Spark uses two secret sources:
1. **`.env` file** — Docker Compose image overrides, web UI auth settings (local to `hosts/spark-902f/`)
2. **`vars/vault.yml`** — Ansible Vault-encrypted variables for Portainer edge agent registration and provisioning secrets

### .env File Variables

| Variable | Description | Default / Placeholder |
|---|---|---|
| `PGID` | Group ID for container processes (Spark labadmin) | 1001 |
| `VLLM_IMAGE` | vLLM standalone server image ⚠ **must be an `-aarch64-*` tag on this GB10 host; plain versioned tags are amd64-only and will not run here** — see "VLLM image pin" section above | vllm/vllm-openai:v0.29.0-aarch64-cu129-ubuntu2404 |
| `VLLM_MODEL_NAME` | Primary logical model name — resolved by `vllm-entrypoint.sh` against directories under `/mnt/nas/model_weights`; picks newest `<name>/<version>/` containing `config.json` automatically | qwen3.8 |
| `VLLM_EXTRA_MODELS` | Comma-separated additional logical names served by the SAME engine process (shared KV pool + continuous batching). Leave empty until their weights exist on Fermi's model-mgr export; example once pulled: `phi4,llava-qwen`. See "Multi-Model Serving" section below. | *(empty)* |
| `VLLM_SERVED_NAMES` | Optional comma-separated list of stable client-facing names mapped positionally to `[primary, extras...]`. Defaults to one name per entry in `VLLM_MODEL_NAME`+`VLLM_EXTRA_MODELS`; set explicitly if you want a different public alias than the directory name so agent configs survive weight version bumps without churning. | qwen3.8 (default) |
| `VLLM_MAX_MODEL_LEN` | Max context length — 2026-10-01: raised to the checkpoint's native ceiling (`max_position_embeddings` = 262144, no rope scaling; = Modelfile.qwen3.8:max tier). KV is charged per token actually used; lower to 131072/65536 to trade max span for more concurrent full-length requests | 262144 |
| `VLLM_GPU_MEMORY_UTILIZATION` | Fraction of GB10's ~121GiB unified pool vLLM may claim for weights+KV cache. **Ceiling ≈ 0.72** while Ollama holds models resident (`KEEP_ALIVE=-1`) — anything higher fails the startup free-memory check and crash-loops ("Free memory ... less than desired GPU memory utilization"). Raise only after freeing that headroom (e.g., dropping Ollama or its keep-alive). | 0.70 |
| `VLLM_HOST_PORT` | Host port for the OpenAI-compatible API (Triton re-homed off this range to avoid collision) | 8000 |
| `OPEN_WEBUI_IMAGE` | Open Web UI image tag override | 192.168.0.15:5000/lab/open-webui:v0.14.3 |
| `NETDATA_IMAGE` | Netdata image tag override | netdata/netdata:v2.0.3 |
| `OPENHANDS_IMAGE` | OpenHands image tag override | ghcr.io/all-hands-ai/openhands:0.59.0 |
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

### Phase 5: Configure NFS Mounts from Fermi (DONE — verified live)

Spark mounts two of Fermi's exports over the SFP+/10GbE data NICs for ML training data access and shared model weights. This is handled by a dedicated script (not Ansible fstab) to support tuned mount options plus per-NIC route pinning:

| Export | Mount point | Route pinned via | Purpose |
|---|---|---|---|
| `.148:/volume1/model-mgr` | `/mnt/nas/model_weights` | `enP2p1s0f0np0` / src `.167` (10 GbE; re-pointed 2026-10-06) | HF safetensors weights — bound read-only into vLLM as `/models`, Triton when enabled, dispatcher file-drop target |
| `.148:/volume1/dataset-mgr` | `/mnt/datasets` | same as above (src `.167`) | ML training data — bound read-write into Open Web UI + OpenHands as `/datasets` |

```bash
cd /path/to/robotics-lab-infrastructure/scripts
./setup-nfs-mount.sh   # mounts both exports with tuned options AND installs the route-pinning unit
# Verify:
mount | grep -E 'model_weights|/mnt/datasets'    # expect vers=4.2, rsize/wsize 1M, clientaddr=.167
ip route get 192.168.0.148                        # → dev enP2p1s0f0np0 src 192.168.0.167  (10 GbE; 2026-10-06 re-point)
ls /mnt/nas/model_weights/weights/qwen3.8/<version>/   # config.json + tokenizer files + *.safetensors (once pulled)
```

**Dual-route pinning:** the script generates `/usr/local/sbin/spark-fermi-nfs-route.sh` and a oneshot systemd unit `spark-fermi-nfs-route.service` (enabled, runs at boot before mounts). It pins Fermi's two IPs to specific data NICs so NFS traffic never falls onto the 2.5 GbE mgmt link. **2026-10-06 re-point:** with `enp1s0f1np1` (.164) re-cabled as the direct DAC to oppy and the Mellanox 100 GbE uplinks still lease-less (switch down), the pins now ride the 10 GbE uplinks — `.148 → dev enP2p1s0f0np0 src .167`, `.149 → dev enp1s0f0np0 src .166`. Pinning Fermi through the DAC is deliberately avoided: it would hairpin NFS via oppy's IP forwarder and drop whenever oppy sleeps on UPSnap. Both exports are currently served from Fermi's primary IP (.148); the second route exists for when Fermi brings up its second interface / LAG leg. The script waits up to 60s for the uplinks' DHCP source IPs before pinning (boot-race fix) and is re-run every 5 min by `spark-fermi-nfs-route.timer` so the pins self-heal once leases reappear; re-point the pins back to the 100 GbE uplinks only after the Mellanox switches are replaced and leasing resumes. Mount options: `/mnt/datasets` is `soft` (see Known Caveats — 2026-10-06 incident), `/mnt/nas/model_weights` stays hard; a 30s `spark-nfs-watchdog` lazy-unmounts both exports on sustained Fermi path loss.

> **Bandwidth caveat:** measured throughput on this path is ~2 Gbps (iperf3 `-P 4` ≈ 2.66 Gbits/s raw TCP; NFS dd ≈ 277–280 MB/s multi-stream) — below the 10GbE expectation, most likely a 2.5 GbE segment in Fermi's uplink/switch between nodes. Impact: initial weight load only (~4 min per 30 GB at current rate). Steady-state serving is unaffected because vLLM keeps weights + KV cache resident in GPU memory after load. Debug owned separately by operator; see "Known Caveats" section.
>
> **Important:** Fermi must be set up and its NFS server running before mounting on Spark (ACLs already restrict these exports to `192.168.0.164` / `.165`). See [Fermi Setup Guide](../fermi/SETUP.md).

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

### Phase 8: Install the Boot Unit — full reboot recovery (DONE — hardened 2026-09-22)

`spark-stack.service` guarantees the full default-profile stack is up after every boot. It defends against the three failure modes observed in the 2026-09-22 hard reboot:

1. **Stale NFS binds** — the docker daemon auto-starts containers before the NFS automounts are active; 4 of 6 services (vllm weights, open-webui, openhands, vector-shipper) then run bound to an empty local dir. The unit force-mounts both Fermi exports in `ExecStartPre` and, since 2026-10-05, stops the auto-started containers first (`ExecStartPre: docker compose stop` — releases their pinned names; plain `up -d` then recreates them with the mounts active).
2. **Bad image pins** — a non-local tag makes `up -d` pull; a failed pull aborts *after* compose has already stopped+recreated the affected services (half-dead stack, no retry). `boot-check-images.sh` preflight aborts before touching any container if a pinned image is missing locally. **Rule: every tag in `.env` must exist locally (`docker compose config --images` + `docker image inspect`).**
3. **Transient boot failures** (NAS/route not ready) — `Restart=on-failure` + `RestartSec=30` with a 20-attempt/30-minute budget instead of dying once.

```bash
# Privileged handoff (run as root on Spark):
sudo install -m 0644 /home/labadmin/robotics-lab-infrastructure/hosts/spark-902f/systemd/spark-stack.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl reset-failed spark-stack.service mnt-datasets.mount mnt-datasets.automount mnt-nas-model_weights.mount mnt-nas-model_weights.automount
sudo systemctl enable --now spark-stack.service
systemctl status spark-stack.service --no-pager   # expect "active (exited)"
docker ps --format 'table {{.Names}}\t{{.Status}}'
```

> ⚠ The unit's `ExecStartPre` calls the **repo copy** of `boot-check-images.sh` (`hosts/spark-902f/boot-check-images.sh`, must be executable: `chmod +x`) so repo edits are picked up without re-installing the unit. The repo checkout lives at that path on Spark, so the unit depends on the repo staying in place.
>
> **If the unit is stuck `failed` after a NAS outage:** `sudo systemctl reset-failed spark-stack.service && sudo systemctl start spark-stack.service` — it re-runs mounts, the image guard, and force-recreate.

> **Deploy mode — what the repo checkout tracks:** the clone on Spark follows the node's **mode** from `deployments/pegs.env` (peg model v2): `main` (main tip at deploy time) or a sha pin for rollback/recovery. `main` is the merge stream; merging to `main` never changes what a Spark reboot runs — only a **promote** deploys (`scripts/ci-promote.sh spark` or the Promote workflow — see [docs/ci-dag-deployment.md](../../docs/ci-dag-deployment.md)). `./scripts/manage.sh converge` from the workstation resolves the mode and resets the clone accordingly, re-running compose only when the compose file actually changed. Check/switch the mode with `scripts/ci-node-mode.sh spark`.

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

### Open WebUI stuck on the splash screen after an upgrade (stale browser cache)
Signature: the page hangs on the Open WebUI splash logo and the browser tab favicon
flickers between the logo and the loading spinner (~200 ms cycle). Container logs show
the same three requests looping forever:

```
GET /_app/immutable/chunks/<hash>.js 404   ← stale chunk hash from the PREVIOUS build
GET /_app/version.json 200
GET /manifest.json 200
```

Cause: a browser tab (or cached SPA shell) still holds the pre-upgrade `index.html`,
which references immutable chunk hashes that no longer exist after the image bump
(e.g. the v0.11.4 → v0.14.3 upgrade on 2026-12-18). The failed module import makes
SvelteKit reload the page; the stale shell is served again, and the loop never breaks.
The backend and proxy are healthy — `/health` returns `{"status":true}` and the server
serves the correct new shell with `cache-control: no-cache`.

Fix (client-side): hard-reload the tab (`Cmd+Shift+R`); if that fails, DevTools →
Network → "Disable cache" + reload; if a service worker was registered by an older
install, DevTools → Application → Service Workers → Unregister, then reload. Verify
the loop stops in the logs: `docker logs spark_webui --tail 20` should stop showing
repeated 404 chunk requests.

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

### Multi-Model Serving (vLLM)

All models — primary plus any extras added later — are served by a **single vLLM engine process**, not one container per model. This is deliberate:

- **Shared KV-cache pool:** GB10's ~121 GiB unified CPU+GPU memory backs one contiguous pool sized by `--gpu-memory-utilization` (`VLLM_GPU_MEMORY_UTILIZATION`). Weights for every loaded model live in that same pool alongside the shared KV budget, so adding a second or third model doesn't fragment GPU memory across separate processes competing for the same physical device.
- **Continuous batching + prefix caching (both on by default):** requests from many concurrent agents/sessions get batched into the same forward pass regardless of which model they target; sessions sharing common system prompts reuse already-computed KV blocks instead of recomputing them — this is what makes "many context threads" cheap rather than linearly expensive per thread.
- **Fair time-sharing:** vLLM's scheduler preempts/recomputes lower-priority sequences under pressure rather than starving one client/model indefinitely — better behavior for mixed agent workloads than N independent engines each holding their own static memory reservation.

**How models are resolved at startup** (`vllm-entrypoint.sh`, bound-mounted read-only, replaces the image entrypoint):
1. Scans `/models` (= host path `/mnt/nas/model_weights`) for directories named after `VLLM_MODEL_NAME` and each comma-separated name in `VLLM_EXTRA_MODELS`.
2. For each logical name: if `<name>/config.json` exists directly, use it; otherwise pick the newest (version-sorted) `<name>/<version>/` subdirectory containing a `config.json`; falls back to the base dir so vLLM's own error message names the exact missing path.
3. Builds one `vllm serve <path> [<extra paths>] ...` invocation with stable client-facing served-names from `VLLM_SERVED_NAMES` when set — this is what lets agent configs keep pointing at e.g. `qwen3.8` while you swap in newer weight versions on Fermi without touching any downstream config.

**Why local-path serving instead of HF hub references:** Spark has no guaranteed internet egress for model pulls; weights are pulled once into Fermi's `model-mgr` export (see [`../fermi/SETUP.md`](../fermi/SETUP.md) + the dispatcher service), then every node simply mounts that share and serves whatever version is present locally. This also means bring-up works fully offline after initial setup, and a failed/partial download never leaves vLLM silently falling back to an older cached copy from the hub — it either finds the exact directory or fails fast with a clear message at container start.

```bash
# Example: serve qwen3.8 plus two more models in one engine process
VLLM_MODEL_NAME=qwen3.8 VLLM_EXTRA_MODELS=phi4,llava-qwen docker compose up -d --force-recreate vllm
curl http://192.168.0.163:8000/v1/models   # all three should appear under their served names
```

**Adding a second GPU inference node:** see [`../../docs/scaling-inference-nodes.md`](../../docs/scaling-inference-nodes.md) — covers the Fermi-side ACL update, per-node route-pinning unit, parity verification against this node before routing real traffic at it, and the tiered (static → L7 proxy by `model` field → metrics-driven load balancing) routing plan. Not implemented yet; treat as design/checklist only until that doc's status header says otherwise.

### Known Caveats

- **2026-10-06 12:25 incident — a Fermi-path network glitch wedged the box via HARD NFS mounts; mitigated same day.** Unlike the GB10 memory lockups (memory healthy all 5h of that boot: PSI 0%, 38–80 GiB MemAvailable, Fermi up the whole time), this death was network-side: at 12:22:09 both 100G data uplinks went through a NetworkManager re-activation (L2 event on the switch side; no carrier loss in the kernel log), Fermi's NFS path got briefly unreachable, and every process writing to `/mnt/datasets` (vector-shipper telemetry, OpenHands) blocked in **D state** because the mount was the kernel-default `hard` — the box went non-responsive until a power cycle. Fixes applied (run `apply-mem-fixes.sh`): (1) `/mnt/datasets` fstab entry now carries `soft` (I/O fails after ~1.2s instead of blocking forever; `/mnt/nas/model_weights` stays hard — boot-time reads only); (2) `spark-nfs-watchdog` timer (30s): 2 consecutive Fermi ping failures → lazy-unmount both exports to release all blocked tasks, re-mount on recovery; (3) `spark-fermi-nfs-route.sh` now waits up to 60s for the uplinks' DHCP source IPs before pinning (old boot-race failed with “Invalid prefsrc address”) + `spark-fermi-nfs-route.timer` re-pins every 5 min so the pins self-heal. **OPEN INFRA ITEM:** both 100G uplinks (`enp1s0f1np1`/`enP2p1s0f1np1`, 100 Gb/s links up) have held **no DHCP leases** since at least 2026-10-06 07:26 (and likely earlier) — “state changed no lease” every 45s; NFS currently runs over the 10G fallback uplink (`.167`). Check the DHCP server scope / switch port config for `.164`/`.165`; `sudo dhclient -v enp1s0f1np1` shows whether DORA completes. Until then, bandwidth is the documented ~2 Gbps ceiling.
- **GB10 unified-memory hard lockups (whole-box freeze, no clean shutdown) — recurring; mitigated 2026-10-05.** A failed NVIDIA driver allocation under unified-pool pressure freezes the ENTIRE DGX Spark instead of raising CUDA OOM: dmesg shows `NV_ERR_NO_MEMORY` right before the freeze (NVIDIA forum 358951 / 353752 / 381655). Hit Sep 24/25/28 and RECURRED on Oct 5 at `VLLM_GPU_MEMORY_UTILIZATION=0.60` (NV_ERR minutes after vLLM's ~598k-token KV-cache reservation, then a mid-entry journal cut = hard freeze). Root pressure: vLLM's KV-cache reservation + ~30 GiB of NFS page cache from weight loads starve the free pool the driver's burst allocator needs. Fixes applied (run `apply-mem-fixes.sh`): (1) `VLLM_GPU_MEMORY_UTILIZATION` 0.60 → 0.50 (~60 GiB reserved, ~60 GiB headroom); (2) `vm.vfs_cache_pressure=1000` so the kernel proactively reclaims page cache instead of stalling; (3) the `spark-mem-guard` timer (60s) drops clean page cache on a fresh `NV_ERR_NO_MEMORY` or when `MemAvailable` < 12 GiB — the pre-freeze rescue. Revisit raising utilization toward 0.55–0.58 only with a stable week of netdata headroom.
- **NFS bandwidth ceiling (~2 Gbps, not 10 GbE):** measured single-stream `dd` ~196 MB/s; multi-stream (4 parallel) WRITE ~277 / READ ~280 MB/s ≈ 2 Gbps aggregate; raw TCP via `iperf3 -P 4` SUM caps at the same ~2.66 Gbits/sec — meaning this is a physical-path limit (suspected 2.5GbE segment on Fermi's uplink port or the switch between nodes), NOT an NFS service/config issue and NOT Spark-side configuration. Impact: initial model-weight load time only (~4 min per 30 GB at current rates). Steady-state inference serving is unaffected because vLLM keeps weights + KV cache resident in GPU memory after load completes. Debugging owned separately by operator (see Phase 5 "Bandwidth caveat"); does not block correctness of any other step in this setup.
- **Ollama → vLLM base-URL flip for Open WebUI/OpenHands is intentionally deferred** until qwen3.8 weights exist on Fermi's `model-mgr` export and a staged parity check passes — see Phase 4 Step C above. Don't treat the still-present `OLLAMA_BASE_URL=http://ollama:11434` env var as an oversight; it's the rollback path while vLLM is being brought up.

## Dependencies on Other Hosts

| Host | Dependency Direction | Notes |
|---|---|---|
| **Shannon** | Spark → Shannon | SSSD/LDAP authentication; Portainer edge agent registration outbound to Shannon's Portainer (:9443); UPSnap device record + remote poweroff via break-glass key `/keys/maint` |
| **Fermi** | Spark → Fermi | NFS mounts of `/volume1/model-mgr` (→ `/mnt/nas/model_weights`) and `/volume1/dataset-mgr` (→ `/mnt/datasets`) over 10GbE, route-pinned by `spark-fermi-nfs-route.service`. Set up Fermi first, then run this setup script or `scripts/setup-nfs-mount.sh`. Bandwidth currently capped ~2 Gbps — see "Known Caveats" above. |

## Related Files

- [`docker-compose.yml`](docker-compose.yml) — Service definitions with pinned image tags and NFS bind mounts
- [`.env.template`](.env.template) — Reference for all environment variables (image overrides, auth settings)
- [`../../provisioning/ansible/playbook.yml`](../../provisioning/ansible/playbook.yml) — Ansible orchestration (compute role includes vars_files: [vars/vault.yml])
- [`../../provisioning/ansible/group_vars/compute.yml`](../../provisioning/ansible/group_vars/compute.yml) — Compute node variable definitions (packages, edge agent config, GPU toolkit flag)
- [`../../scripts/setup-nfs-mount.sh`](../../scripts/setup-nfs-mount.sh) — 10GbE optimized NFS mount script for Fermi datasets
- [`../fermi/SETUP.md`](../fermi/SETUP.md) — Fermi NAS setup guide (must be completed before Spark)