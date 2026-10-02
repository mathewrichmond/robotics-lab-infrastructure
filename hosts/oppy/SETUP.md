# Oppy Inference Node (oppy.local) — Ubuntu Bring-up Guide

**Host:** `oppy.local` · **OS:** Ubuntu 26.04 LTS (x86_64) · **Role:** the lab's **second vLLM inference node**, alongside `spark-902f` (the GB10/aarch64 primary). End state: a **LiteLLM router** directs OpenAI requests across both engines over the control-plane LAN, with a **100 GbE** link between the two for high-bandwidth data paths (down for now — see [100 GbE data path](#100-gbe-data-path-pending)).

> **History:** oppy was initially a Windows 11 Pro / Docker Desktop "Simulation & Physics" workstation (`setup.ps1`). It has since been **re-imaged to Ubuntu** and is now being brought up as a GPU inference node. The old Windows files are gone; this guide is the source of truth. The A2000 remains available for simulation/physics or a smaller model.

## Host Overview

| Property | Value |
|---|---|
| **Hostname** | `oppy.local` (`oppy`) |
| **Control IP** | `192.168.0.17` — 2.5 GbE mgmt (`enp1s0`), SSH :22, Portainer Edge, vLLM API :8000, metrics :9005, Netdata :19999, router :4000 |
| **Data IP (100 GbE)** | target `192.168.0.156` (Mellanox ConnectX) — **IN PLACE, DOWN** (switches overheating; fan pending). Not used yet. |
| **OS** | Ubuntu 26.04 LTS (Resolute Raccoon), x86_64, kernel 7.0.0 |
| **UID/GID** | `labadmin` = **1001:1001** (in `sudo` group; NOT yet in `docker` group) |
| **GPU 0** | NVIDIA **RTX A2000 12 GB** — sm_86 (Ampere) — optional small-model engine |
| **GPU 1** | NVIDIA **GeForce RTX 5090 32 GB** — sm_120 (Blackwell) — **primary vLLM engine** |
| **CPU / RAM** | 24 cores / 30 GiB + 8 GiB swap |
| **Driver / toolkit** | NVIDIA open driver **595.91.07** (already installed); `nvidia-container-toolkit` **1.20.1** (already installed) |

> ⚠ **The bringup plan's old `.108`/`.156` control/data IPs are STALE** after the re-image. `192.168.0.17` is the live control IP (verified with `ip -brief addr` on 2026-10-01). Update any downstream record (Upsnap, DNS, Prometheus) to `.17`.

> ⚠ **Discrete VRAM, not unified.** Unlike spark's GB10 (one ~121 GiB CPU+GPU pool), oppy's GPUs have separate VRAM (32 GB / 12 GB). vLLM must fit the weights + KV cache **inside the GPU's own memory**. This is why oppy's `VLLM_MAX_MODEL_LEN` default is much lower than spark's 256K — see [vLLM sizing](#vllm-sizing-on-32-gb-of-discrete-vram).

## Current Status & TODOs (as of 2026-10-01)

| # | Item | State | Notes / how-to |
|---|------|-------|----------------|
| ✅ | NVIDIA open driver 595.91.07 | **DONE** | Both GPUs visible to `nvidia-smi` (A2000 sm_86, 5090 sm_120). |
| ✅ | Docker 29.1.3 + nvidia-container-toolkit 1.20.1 | **DONE** | Installed. Runtime not yet registered (next row). |
| ⬜ | Docker `nvidia` runtime registered | **TODO (sudo)** | `sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker` |
| ⬜ | `labadmin` in `docker` group | **TODO (sudo)** | `sudo usermod -aG docker labadmin` (then re-login); or run `sudo docker …` |
| ⬜ | Fermi NFS weights mount (`/mnt/nas/model_weights`) | **TODO (sudo)** | Over the 2.5 GbE control path — **no Fermi ACL change needed** (control-path export is open to `192.168.0.0/24`). See [NFS weights](#nfs-model-weights-from-fermi). |
| ⬜ | vLLM on RTX 5090 serving `qwen3.8` | **TODO** | `./setup.sh` (default profile). |
| ⬜ | Netdata :19999 + Portainer Edge agent | **TODO** | Same `./setup.sh` (default profile). |
| ⬜ | LiteLLM router (final design) | **TODO (opt-in)** | `docker compose --profile router up -d` → :4000. See [Router](#litellm-router-final-design). |
| ⬜ | A2000 secondary engine | **OPTIONAL** | `docker compose --profile a2000 up -d` → :8001. |
| ⬜ | Boot unit (`oppy-stack.service`) | **TODO (sudo)** | Persist across reboots. See [Boot unit](#boot-unit-persist-across-reboots). |
| ⬜ | 100 GbE oppy↔spark data path | **BLOCKED** | Mellanox leaf switches crashing (overheating); replacement fan ordered, not installed. Not required for request routing. See [100 GbE data path](#100-gbe-data-path-pending). |
| ⬜ | Identity parity (SSSD/LDAP + break-glass) via Ansible | **OPTIONAL** | Run the `compute` role (oppy is now in the `[compute]` inventory group). |

> **Ordering:** do the four sudo prerequisites + NFS first, then `./setup.sh`. Router/A2000/boot-unit are follow-ups. The 100 GbE path is independent and unblocks only when the switches are fixed.

## Prerequisites — what needs sudo

Docker, the NVIDIA driver, and the container toolkit are already installed. The remaining **host-level** work needs elevation. `./setup.sh` detects each and prints the exact command; run them once:

```bash
# 1. Register the NVIDIA container runtime with Docker (required for `--gpus` / `runtime: nvidia`):
sudo nvidia-ctk runtime configure --runtime=docker
sudo systemctl restart docker

# 2. Let labadmin use Docker without sudo (one-time; re-login or `newgrp docker` after):
sudo usermod -aG docker labadmin

# 3. Mount Fermi's model-weights export (see NFS section for the full explanation):
sudo mkdir -p /mnt/nas/model_weights
echo '192.168.0.148:/volume1/model-mgr /mnt/nas/model_weights nfs rw,vers=4,rsize=1048576,wsize=1048576,noatime,_netdev 0 0' | sudo tee -a /etc/fstab
sudo mount -a

# Verify:
docker info --format '{{json .Runtimes}}'    # contains "nvidia"
nvidia-smi -L                                  # [0] A2000, [1] RTX 5090
ls /mnt/nas/model_weights/weights/             # expect qwen3.8/<version>/ with config.json
```

> If you'd rather not add `labadmin` to the `docker` group, every `docker` command in this guide can be prefixed with `sudo`.

## Bring-up (non-sudo, after the prerequisites above)

```bash
cd ~/src/robotics-lab-infrastructure/hosts/oppy
./setup.sh
# → creates .env from template, brings up vLLM (5090) + Netdata + Portainer Edge,
#   then polls :8000 and prints the served models.
```

Verify from any operator machine:

```bash
curl -s http://192.168.0.17:8000/v1/models | python3 -m json.tool
curl -sN http://192.168.0.17:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen3.8","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'
```

## vLLM sizing on 32 GB of discrete VRAM

The single most important difference from spark: **oppy cannot assume it can run the same 256K context.** Budget the 5090's 32 GiB:

```
32 GiB  ≥  weights_bytes  +  KV_cache(max_model_len × num_kv_layers × 2 × bytes_per_elem)  +  activations
```

- **Weights** are fixed for a given model/dtype. Check the total on Fermi:
  `du -sh /mnt/nas/model_weights/weights/qwen3.8/<version>/*.safetensors`.
- **KV cache** grows linearly with `max_model_len` (and with batch size). This is the part `VLLM_MAX_MODEL_LEN` controls.
- `VLLM_GPU_MEMORY_UTILIZATION=0.85` (default) caps what vLLM may claim, leaving ~4.8 GiB for the desktop display + OS.

**Default ships at `VLLM_MAX_MODEL_LEN=32768`** (32K) — a safe first-bring-up value that will reliably start on 32 GiB for a large FP8 model. To go higher:

1. Raise `VLLM_MAX_MODEL_LEN` in `.env` (e.g. `131072`) and `docker compose up -d vllm`.
2. Watch `docker logs -f oppy_vllm` for a clean start (it prints the computed KV-cache size and max concurrency). If it OOMs on startup, drop back.
3. For a true 256K target on 32 GiB, you'll likely need `--cpu-offload-gb N` (add to `vllm-entrypoint.sh`) to shed some weights to the 30 GiB of RAM — trading a little latency for reach. Only do this if the model truly must run here at 256K; otherwise **route long-context requests to spark** via the router's `qwen3.8-long` alias (see below).

> **Practical recommendation:** keep oppy at a mid-range window (32K–128K) for its 5090 and let spark own the 256K/long-context traffic. That's exactly what the router's two aliases are for.

## NFS model weights from Fermi

vLLM serves HF safetensors from Fermi's `/volume1/model-mgr` export, mounted read-only into the container as `/models`. Same source + dispatcher file-drop as spark — **no second copy of weights is ever pulled**; whatever the dispatcher placed on the NAS is what oppy serves.

- **Path:** `192.168.0.148:/volume1/model-mgr` → `/mnt/nas/model_weights` (bound read-only into vLLM as `/models`; the in-container scan root is `/models/weights`, i.e. `VLLM_WEIGHTS_PATH`).
- **Over which link:** the 2.5 GbE control path (`.17`). Fermi's **control-path** NFS export is open to `192.168.0.0/24`, so **no Fermi ACL change is needed** for now.
- **No route pinning needed** yet — oppy currently has only the mgmt NIC up. When the 100 GbE/10 GbE data NIC comes back, add an `oppy-fermi-nfs-route.service` (pattern: `scripts/setup-nfs-mount.sh`) that pins Fermi's IP to the data NIC + source address, and add oppy's data IP to Fermi's **data-path** export ACL.
- Persistence: the `_netdev` fstab entry gives systemd a `mnt-nas-model_weights.mount` unit (auto-mounted at boot); the [boot unit](#boot-unit-persist-across-reboots) force-starts it before containers.

## LiteLLM router (final design)

The router is the end-state entry point: clients speak OpenAI to it; it spreads load and fails over across `spark-902f` (GB10) and `oppy` (5090). It is an **opt-in compose profile** so it doesn't start until both engines are healthy.

```bash
# Set a strong key first:
#   in .env:  LITELLM_MASTER_KEY=<long-random-string>
docker compose --profile router up -d      # → :4000
curl -s http://192.168.0.17:4000/health/liveliness
curl -s http://192.168.0.17:4000/v1/models -H "Authorization: Bearer $LITELLM_MASTER_KEY"
```

Two logical models are exposed (`config/litellm-config.yaml`):

| Alias | Routes to | Use for |
|---|---|---|
| `qwen3.8` | spark **and** oppy (round-robin + failover) | standard-length requests |
| `qwen3.8-long` | **spark only** | long-context / large `max_tokens` (the 256K GB10) |

**Placement:** it lives on oppy here for bring-up convenience (self-contained + a direct future 100 GbE path to spark). For production resiliency, move the `litellm` service to `shannon.local` (the always-on gateway) — the config and image are location-agnostic. See [`docs/scaling-inference-nodes.md`](../../docs/scaling-inference-nodes.md) "Routing traffic between two nodes" for the tiered plan (static → L7 by `model` → metrics-driven).

**PIN the image** before production: `ghcr.io/berriai/litellm:main-latest` is a rolling tag — set `LITELLM_IMAGE` to a specific release in `.env`.

## 100 GbE data path (pending)

The fiber between oppy and spark is **in place**, but the two Mellanox leaf switches are **crashing from overheating**; a replacement fan is ordered and not yet installed, so the 100 GbE link is **down**.

- **Does it block bring-up? No.** Request-level routing (LiteLLM) and NFS weights both use the 2.5 GbE control path — requests are small and weights are loaded once then resident in VRAM.
- **What the 100 GbE link is for:** high-bandwidth inter-node data/weight transfer (and, later, any shared-storage or replication path between the two inference nodes). It is NOT the request path for the current router design.
- **When the switches are back:** configure the Mellanox NIC (verify with `mlxlink` / `lspci | grep -i mellanox`), assign `192.168.0.156`, then add `oppy-fermi-nfs-route.service` + the data-path Fermi ACL for storage traffic. Re-run `nvidia-smi topo -m` to confirm the 5090↔A2000 PCIe topology is unchanged.

## Boot unit (persist across reboots)

`systemd/oppy-stack.service` guarantees the default-profile stack (vLLM 5090 + Netdata + Portainer Edge) is up after every boot, with the same hardened pattern as spark (force-mount NFS → image guard → `up -d --force-recreate`, 20-retry/30-min budget).

```bash
sudo install -m 0644 \
  /home/labadmin/src/robotics-lab-infrastructure/hosts/oppy/systemd/oppy-stack.service \
  /etc/systemd/system/
sudo chmod +x /home/labadmin/src/robotics-lab-infrastructure/hosts/oppy/boot-check-images.sh
sudo systemctl daemon-reload
sudo systemctl enable --now oppy-stack.service
systemctl status oppy-stack.service --no-pager    # expect "active (exited)"
```

> The unit references the **repo copy** of `boot-check-images.sh` (path baked in) so repo edits are picked up without reinstalling the unit. Rule (same as spark): **every pinned tag in `.env` must exist locally** (`docker compose config --images` + `docker image inspect`) — oppy has internet egress, so pull missing images in a connected window before relying on offline boot.
> **If it's stuck `failed` after a NAS outage:** `sudo systemctl reset-failed oppy-stack.service && sudo systemctl start oppy-stack.service`.

## Optional: A2000 secondary engine

Serve a smaller model (or embeddings/reranker) on the A2000 in a separate engine process:

```bash
# .env: VLLM_A2000_MODEL_NAME=<small-model>   (weights must exist on Fermi)
docker compose --profile a2000 up -d          # → :8001
```

The A2000 is sm_86 (Ampere) — `VLLM_A2000_LINEAR_BACKEND=auto` is fine (no sm_120 CUTLASS FP8 bug). If you're not using it, leave it off so the A2000 stays free for simulation/physics.

## Troubleshooting

| Symptom | Cause / Fix |
|---|---|
| `vllm` crash-loops, "no weight dir found" | NFS not mounted / Fermi ACL. `ls /mnt/nas/model_weights/weights/qwen3.8/<version>/config.json` must exist. Confirm the mount + `showmount -e 192.168.0.148`. |
| `vllm` OOMs at startup ("Free memory ... less than desired") | `VLLM_MAX_MODEL_LEN` too high for 32 GiB, or weights too big. Lower `VLLM_MAX_MODEL_LEN` or `VLLM_GPU_MEMORY_UTILIZATION`; consider `--cpu-offload-gb`. |
| `vllm` dies in profile_run with `cutlass_gemm_caller ... Error Internal` | The sm_120 CUTLASS W8A8-FP8 bug (same as spark's GB10). Keep `VLLM_LINEAR_BACKEND=triton`. |
| `docker: permission denied` | `labadmin` not in `docker` group — `sudo usermod -aG docker labadmin` + re-login, or use `sudo docker`. |
| `could not select device driver "nvidia"` | Runtime not registered — `sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker`. |
| `vllm` sees the wrong GPU | `nvidia-smi -L` — if indices changed after a PCIe re-seat, update `VLLM_GPU_ID` / `VLLM_A2000_GPU_ID` in `.env`. |
| Edge agent never registers in Portainer | `.env` still has the placeholder `PORTAINER_EDGE_KEY` — `scripts/portainer-edge-setup.sh oppy-edge-node-01` (or `deploy-stack.sh`) writes the real one. |
| Router up but 401 on `/v1/*` | Missing/wrong key — send `Authorization: Bearer $LITELLM_MASTER_KEY`. |

## Dependencies on other hosts

| Host | Direction | Notes |
|---|---|---|
| **Fermi** | oppy → Fermi | NFS mount of `/volume1/model-mgr` → `/mnt/nas/model_weights` over the 2.5 GbE control path (open to `192.168.0.0/24`). Data-path ACL + route pinning deferred to the 100 GbE cutover. |
| **Spark** | oppy ↔ spark | LiteLLM routes to `192.168.0.163:8000` over the control LAN. The 100 GbE link (down) is for future high-bandwidth data paths, not request routing. |
| **Shannon** | oppy → Shannon | Portainer Edge agent (outbound); Netdata :19999 scraped by Prometheus; recommended future home for the LiteLLM router. Optional SSSD/LDAP identity. |

## Related files

- [`docker-compose.yml`](docker-compose.yml) — vLLM (5090) + A2000 (profile) + LiteLLM (profile) + Netdata + Portainer Edge
- [`.env.template`](.env.template) — image pins, GPU IDs, vLLM sizing, router key
- [`vllm-entrypoint.sh`](vllm-entrypoint.sh) — multi-model local-path serving (same as spark)
- [`config/litellm-config.yaml`](config/litellm-config.yaml) — router model list + routing strategy
- [`systemd/oppy-stack.service`](systemd/oppy-stack.service) + [`boot-check-images.sh`](boot-check-images.sh) — boot persistence + image guard
- [`../../docs/scaling-inference-nodes.md`](../../docs/scaling-inference-nodes.md) — multi-node routing design (oppy is now the concrete second node)
- [`../spark-902f/SETUP.md`](../spark-902f/SETUP.md) — the reference vLLM node (GB10/aarch64)
