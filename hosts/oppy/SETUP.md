# Oppy Inference Node (oppy.local) — Ubuntu Operator Guide

**Host:** `oppy.local` · **OS:** Ubuntu 26.04 LTS (x86_64) · **Role:** the lab's second vLLM inference node, with the primary model engine on a local RTX 5090. The current live state is verified: one GPU, the 100 GbE data link is up, and the OpenAI API is serving **qwen4 NVFP4 at a 70K window** from the local checkpoint (2026-12-20 re-fit after the driver/GNOME baseline rise; 2026-12-17 cutover; the qwen3.8 256K guidance below the "vLLM sizing" section is history — kept for rollback reference).

> This file is the source of truth for the live host. The older A2000-era guidance and the "100 GbE is down" notes are stale and were replaced with the verified 2026-10-05 configuration.

## Host reality

| Property | Verified value |
|---|---|
| Hostname | `oppy.local` (`oppy`) |
| Control IP | `192.168.0.17` on `enp1s0` |
| Data IP | `192.168.0.156` on `enp65s0f1np1` — **up** at 100 GbE, direct DAC to spark-902f's `.164` (`.164/32` route-pinned on this NIC; static via netplan, no DHCP on the link) |
| OS | Ubuntu 26.04 LTS (x86_64) |
| User | `labadmin` (`1001:1001`) |
| GPU | NVIDIA GeForce RTX 5090 32 GB (`sm_120`) only |
| CPU / RAM | 24 cores / 30 GiB + swap |
| Driver | NVIDIA open driver `595.91.07` — **pinned by the `gpu-driver-pin` Ansible role** (apt hold + unattended-upgrades blacklist); see [docs/gpu-driver-management.md](../../docs/gpu-driver-management.md) before any driver upgrade |
| Container runtime | Docker + `nvidia` runtime enabled |
| vLLM endpoint | `http://192.168.0.17:8000/v1/models` |

> The A2000 was physically removed. Oppy no longer has a second GPU. Any instructions for `docker compose --profile a2000` are only for a future re-installed card; they are not a live part of the current host configuration.

## Current working state

The default stack is already running and serving the qwen4 NVFP4 config
(2026-12-17 cutover; production values live in the compose defaults — `.env`
overrides are NOT needed).

```bash
curl -s http://localhost:8000/v1/models | python3 -m json.tool
```

Expected result includes:

- model id: `qwen4`
- root: `/models-local/qwen4/nvfp4-v2026-12/`
- `max_model_len`: `71680`

The working runtime settings (compose defaults) are:

```bash
VLLM_WEIGHTS_PATH=/models-local:/models/weights
VLLM_MODEL_NAME=qwen4/nvfp4-v2026-12
VLLM_MAX_MODEL_LEN=71680          # measured 32 GiB fit (2026-12-20 re-fit); see compose comment
VLLM_QUANTIZATION=modelopt
VLLM_MAX_NUM_SEQS=8
VLLM_GPU_MEMORY_UTILIZATION=0.97
VLLM_KV_CACHE_DTYPE=fp8
VLLM_LINEAR_BACKEND=triton
VLLM_ENGRAM_CONFIG='{"disk_offload":true}'   # PLE table can't be pinned here (16–18 GiB single-pin ceiling)
```

These values are defined in the host-local `hosts/oppy/.env` (git-ignored; see [.env.template](.env.template)) **and** as git-safe defaults in [docker-compose.yml](docker-compose.yml) — for a GitOps deploy the compose defaults ARE the production values (see below), so change both together.

## Deployment: Portainer GitOps (current, 2026-10-06)

The workload stack is deployed from `main` by the **`oppy-stack` GitOps workflow** — deliberate promotes only (peg `oppy=main`: every promote deploys the tip of `main`; the merge does not deploy by itself and the old 60 s poll is permanently paused — see [docs/ci-dag-deployment.md](../../docs/ci-dag-deployment.md)). The local `docker compose` commands in this guide manage the SAME project because `docker-compose.yml` pins `name: oppy-stack`.

Hard rules for this file (violating any of them takes vLLM down on the next promote redeploy):

- **No relative binds.** The workflow stages ONLY `hosts/oppy/docker-compose.yml`; a `./…` bind resolves against a nonexistent file, the deploy tears down the running project, then fails to create the new containers. Use `${LAB_REPO_DIR:-/home/labadmin/robotics-lab-infrastructure}/hosts/oppy/…` absolute paths (same as spark-902f). This exact mistake caused the 2026-10-06 incident (vLLM down from 09:50 until the binds were fixed).
- **No variables without a git-safe default** — no `.env` travels with a GitOps deploy (D3). Every `${VAR}` must carry a `:-default` where the default IS the production value.
- **The Portainer edge agent is NOT in this stack** (D4). It lives in [agent-compose.yml](agent-compose.yml) as the separate `oppy-agent` project (container `oppy-portainer-edge-agent`). The live copy on the host is at `/home/labadmin/oppy-agent/`; deploy it with `docker compose -f agent-compose.yml up -d` from that directory.
- **Pinned `container_name`s are the collision point** — only one project may manage `oppy_vllm`/`oppy_netdata`.

### Verifying the workflow

From any host with lab MCP access: `gitops_workflows(name="oppy-stack")` should show source/artifact/target all healthy. If vLLM disappears right after a commit to `main`, the new artifact is what broke the deploy — fix-forward on `main` (next sync redeploys), do not patch the host's containers by hand.

## Why the original config OOMed

The old setup assumed the wrong model path and unsafe concurrency defaults:

- The Fermi NFS FP8 weights set does not fit the 5090's 32 GiB discrete VRAM at 256K with the default `max_num_seqs`.
- The hybrid attention + linear-attention Qwen3.8 family reserves a significant amount of state per concurrent sequence.
- The default `VLLM_MAX_NUM_SEQS=256` was the trigger that caused the startup OOM loop.
- The local NVFP4 checkpoint is the correct model for this host and does fit the full 256K window on the 5090.

The verified fix was:

1. prefer the local NVFP4 weights first via `VLLM_WEIGHTS_PATH=/models-local:/models/weights`
2. set `VLLM_QUANTIZATION=modelopt`
3. set `VLLM_MAX_MODEL_LEN=71680` (2026-12-20 re-fit; was 98304/262144 earlier)
4. set `VLLM_MAX_NUM_SEQS=8` (was 16; lowered 2026-12-20 — see below)
5. keep `VLLM_GPU_MEMORY_UTILIZATION=0.97` (2026-12-19: restored from 0.94 — the 2026-12-18 crash loop was caused by the unattended NVIDIA driver upgrade (595.99.02 → 595.112.07) + resident gdm/GNOME raising the startup baseline ~0.4 GiB, leaving 1.37 GiB for KV where the 96K window needs 1.67 GiB. 2026-12-20 follow-up: util 0.97 ALONE did not fix it — the extensible-KV planner still saw 1.37 GiB; the verified-fitting trio is util 0.97 + seqs 8 + max_model_len 71680. History: 0.96 crash-looped 1,567× on the 2026-12-16 wake while `oppy_lmcache` was resident; 0.94 was set then; lmcache was decommissioned 2026-12-17. If this ever OOMs, lower `VLLM_MAX_MODEL_LEN` further rather than lowering util)
6. keep `VLLM_KV_CACHE_DTYPE=fp8`

## NFS and local weights

The host still uses Fermi as the central model source, but the working path is the local checkpoint under `/opt/oppy-models/weights`.

- Fermi export: `192.168.0.148:/volume1/model-mgr` mounted at `/mnt/nas/model_weights`
- Local 5090 checkpoint (live): `/opt/oppy-models/weights/qwen4/nvfp4-v2026-12`
- Previous live checkpoint (rollback): `/opt/oppy-models/weights/qwen3.8/nvfp4-rtx5090-v2026-10`
- vLLM scan order: local NVMe first, then Fermi fallback

This is intentional. The local NVMe checkpoints load in seconds and are the
serving path; the FP8 NFS models are fallbacks. The qwen4 NVFP4 checkpoint
serves a 70K window on this card as of the 2026-12-20 re-fit (the 96K/256K
values are history — see the compose `VLLM_MAX_MODEL_LEN` comment).

## Network status

The 100 GbE link between oppy and spark is a **direct attach DAC** to spark-902f's `enp1s0f1np1` (`.164`) — it is not switch- or DHCP-dependent:

```bash
ip -brief addr show
# enp65s0f1np1     UP     192.168.0.156/24
ip route get 192.168.0.164
# 192.168.0.164 dev enp65s0f1np1 src 192.168.0.156   # pinned /32 over the DAC
```

Addressing is static `192.168.0.156/24` with `ipv4.never-default`, so the control-plane default route still rides the 2.5/10 GbE uplinks. This link is not required for the request path, but it is available for data-plane traffic when needed (measured ~91.7 Gbit/s aggregate, 8 parallel iperf3 streams, 2026-10-06).

## Operational checklist

### Prereqs

```bash
sudo nvidia-ctk runtime configure --runtime=docker
sudo systemctl restart docker
sudo usermod -aG docker labadmin
sudo mkdir -p /mnt/nas/model_weights
sudo mount -a
```

### Rebuild/verify the stack

```bash
cd /home/labadmin/robotics-lab-infrastructure/hosts/oppy
docker compose up -d --force-recreate     # project: oppy-stack (name pinned in the compose file)
curl -fsS http://localhost:8000/v1/models
```

> For production config changes, edit the git-safe defaults in `docker-compose.yml` and merge to `main` — then **promote** the change to this host (`scripts/ci-promote.sh oppy` or the Promote workflow; see [docs/ci-dag-deployment.md](../../docs/ci-dag-deployment.md)). The GitOps source poll is deliberately **paused**, so merging alone deploys nothing: the node's **mode** in `deployments/pegs.env` (`main` or a sha pin — check with `scripts/ci-node-mode.sh oppy`) decides what a promote deploys, and a reboot/re-sync converges to that mode. A local-only `up -d` will be reverted on the next promote redeploy if the artifact differs.

### Optional future router

```bash
docker compose --profile router up -d
```

The router still lives as an optional layer. It is not required for the host to serve the model successfully.

## Optional A2000 profile

A second GPU is not present right now. If the A2000 is re-installed later, set the appropriate GPU index in `.env` and then bring up the profile:

```bash
docker compose --profile a2000 up -d
```

Until then, leave the profile off. Do not treat the A2000 as a live part of the current host topology.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `vllm` OOMs at startup ("Free memory ... less than desired GPU memory utilization") | Keep `VLLM_MAX_NUM_SEQS=8`, `VLLM_MAX_MODEL_LEN=71680` (qwen4 measured fit as of 2026-12-20), and `VLLM_GPU_MEMORY_UTILIZATION=0.97` (2026-12-19: 0.94 crash-looped after the 2026-12-18 driver upgrade (595.112.07) + gdm/GNOME raised the baseline ~0.4 GiB; 2026-12-20: util 0.97 alone still left "Available KV cache memory < needed" — the fitting trio is util 0.97 + seqs 8 + 71680. If KV still runs short, drop `VLLM_MAX_MODEL_LEN` further rather than touching util) |
| `vllm` crash-loops with CUDA OOM in `cuMemHostAlloc` during PLE/n-gram init | The engram `disk_offload` setting is missing: `VLLM_ENGRAM_CONFIG={"disk_offload":true}` (the default `cpu_offload` needs ONE 19.07 GiB pinned allocation; this box refuses single pins above ~16–18 GiB) |
| Model resolves to the wrong weights | Confirm `VLLM_WEIGHTS_PATH=/models-local:/models/weights` |
| `modelopt` loader errors | Ensure the path is the local NVFP4 checkpoint, not the NFS FP8 model |
| 100 GbE missing from host config | Check the live interface: `ip -brief addr show` and confirm `192.168.0.156` is on `enp65s0f1np1` |
| `docker` permission errors | Add `labadmin` to the `docker` group and re-login |
| vLLM disappears minutes after a promote | The GitOps deploy of the new artifact failed (2026-10-06 pattern: network+volume created, zero containers, old project torn down). Audit the deployed commit for the three compose rules above (relative binds, missing git-safe defaults, agent in the workload). Fix-forward on `main`; the next promote redeploys. |
| Edge agent not registered in Portainer | It is the `oppy-agent` project (agent-compose.yml + `.env` in `/home/labadmin/oppy-agent/` on the host) — `docker compose -f agent-compose.yml up -d` there. It must never be added back into `docker-compose.yml` (D4). |

## Related files

- [hosts/oppy/docker-compose.yml](docker-compose.yml) — GitOps workload artifact (project `oppy-stack`)
- [hosts/oppy/agent-compose.yml](agent-compose.yml) — Portainer edge agent (project `oppy-agent`, D4)
- `hosts/oppy/.env` — host-local, git-ignored; committed template: [hosts/oppy/.env.template](.env.template)
- [hosts/oppy/vllm-entrypoint.sh](vllm-entrypoint.sh)
- [docs/scaling-inference-nodes.md](../../docs/scaling-inference-nodes.md)
- [hosts/oppy/config/litellm-config.yaml](config/litellm-config.yaml) — ⚠ retired 2026-12-17 (stale qwen3.8 lanes); production router config is [hosts/shannon/services/litellm/config.yaml](../shannon/services/litellm/config.yaml)
