# Oppy Inference Node (oppy.local) — Ubuntu Operator Guide

**Host:** `oppy.local` · **OS:** Ubuntu 26.04 LTS (x86_64) · **Role:** the lab's second vLLM inference node, with the primary model engine on a local RTX 5090. The current live state is verified: one GPU, the 100 GbE data link is up, and the OpenAI API is serving a 256K-capable Qwen3.8 model from the local NVFP4 checkpoint.

> This file is the source of truth for the live host. The older A2000-era guidance and the "100 GbE is down" notes are stale and were replaced with the verified 2026-10-05 configuration.

## Host reality

| Property | Verified value |
|---|---|
| Hostname | `oppy.local` (`oppy`) |
| Control IP | `192.168.0.17` on `enp1s0` |
| Data IP | `192.168.0.156` on `enp65s0f1np1` — **up** at 100 GbE |
| OS | Ubuntu 26.04 LTS (x86_64) |
| User | `labadmin` (`1001:1001`) |
| GPU | NVIDIA GeForce RTX 5090 32 GB (`sm_120`) only |
| CPU / RAM | 24 cores / 30 GiB + swap |
| Driver | NVIDIA open driver `595.91.07` |
| Container runtime | Docker + `nvidia` runtime enabled |
| vLLM endpoint | `http://192.168.0.17:8000/v1/models` |

> The A2000 was physically removed. Oppy no longer has a second GPU. Any instructions for `docker compose --profile a2000` are only for a future re-installed card; they are not a live part of the current host configuration.

## Current working state

The default stack is already running and serving the verified 256K config.

```bash
curl -s http://localhost:8000/v1/models | python3 -m json.tool
```

Expected result includes:

- model id: `qwen3.8`
- root: `/models-local/qwen3.8/nvfp4-rtx5090-v2026-10/`
- `max_model_len`: `262144`

The working runtime settings are:

```bash
VLLM_WEIGHTS_PATH=/models-local:/models/weights
VLLM_MODEL_NAME=qwen3.8
VLLM_MAX_MODEL_LEN=262144
VLLM_QUANTIZATION=modelopt
VLLM_MAX_NUM_SEQS=16
VLLM_GPU_MEMORY_UTILIZATION=0.96
VLLM_KV_CACHE_DTYPE=fp8
VLLM_LINEAR_BACKEND=triton
```

These values are defined in [hosts/oppy/.env](.env) and are the ones that were verified to work on this host.

## Why the original config OOMed

The old setup assumed the wrong model path and unsafe concurrency defaults:

- The Fermi NFS FP8 weights set does not fit the 5090's 32 GiB discrete VRAM at 256K with the default `max_num_seqs`.
- The hybrid attention + linear-attention Qwen3.8 family reserves a significant amount of state per concurrent sequence.
- The default `VLLM_MAX_NUM_SEQS=256` was the trigger that caused the startup OOM loop.
- The local NVFP4 checkpoint is the correct model for this host and does fit the full 256K window on the 5090.

The verified fix was:

1. prefer the local NVFP4 weights first via `VLLM_WEIGHTS_PATH=/models-local:/models/weights`
2. set `VLLM_QUANTIZATION=modelopt`
3. set `VLLM_MAX_MODEL_LEN=262144`
4. set `VLLM_MAX_NUM_SEQS=16`
5. keep `VLLM_GPU_MEMORY_UTILIZATION=0.96`
6. keep `VLLM_KV_CACHE_DTYPE=fp8`

## NFS and local weights

The host still uses Fermi as the central model source, but the working 256K path is the local checkpoint under `/opt/oppy-models/weights`.

- Fermi export: `192.168.0.148:/volume1/model-mgr` mounted at `/mnt/nas/model_weights`
- Local 5090 checkpoint: `/opt/oppy-models/weights/qwen3.8/nvfp4-rtx5090-v2026-10`
- vLLM scan order: local NVFP4 first, then Fermi fallback

This is intentional. The local NVFP4 model is the one that fits the 32 GiB 5090 and supports the full 256K context window. The older FP8 NFS model is still present as a fallback, but it is not the correct long-context target for this host.

## Network status

The 100 GbE link between oppy and spark is now confirmed up on the host:

```bash
ip -brief addr show
# enp65s0f1np1     UP     192.168.0.156/24
```

This link is not required for the request path, but it is available for data-plane traffic when needed.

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
cd /home/labadmin/src/robotics-lab-infrastructure/hosts/oppy
docker compose up -d --remove-orphans
curl -fsS http://localhost:8000/v1/models
```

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
| `vllm` OOMs at startup | Keep `VLLM_MAX_NUM_SEQS=16`, `VLLM_MAX_MODEL_LEN=262144`, and `VLLM_GPU_MEMORY_UTILIZATION=0.96` |
| Model resolves to the wrong weights | Confirm `VLLM_WEIGHTS_PATH=/models-local:/models/weights` |
| `modelopt` loader errors | Ensure the path is the local NVFP4 checkpoint, not the NFS FP8 model |
| 100 GbE missing from host config | Check the live interface: `ip -brief addr show` and confirm `192.168.0.156` is on `enp65s0f1np1` |
| `docker` permission errors | Add `labadmin` to the `docker` group and re-login |

## Related files

- [hosts/oppy/docker-compose.yml](docker-compose.yml)
- [hosts/oppy/.env](.env)
- [hosts/oppy/.env.template](.env.template)
- [hosts/oppy/vllm-entrypoint.sh](vllm-entrypoint.sh)
- [docs/scaling-inference-nodes.md](../../docs/scaling-inference-nodes.md)
- [hosts/oppy/config/litellm-config.yaml](config/litellm-config.yaml)
