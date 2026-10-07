# Scaling Inference: Adding a Second GPU Node

**Status:** IN EXECUTION — the second node is concrete: **oppy.local** (Ubuntu 26.04 x86_64, RTX 5090 32 GB — the second RTX A2000 was physically removed 2026-10-04), re-imaged from Windows on 2026-10-01 and brought up under [`hosts/oppy/`](../hosts/oppy/SETUP.md). Two deliberate deviations from the original GB10-centric draft, both driven by oppy's hardware: (1) it is **x86_64 with a discrete-VRAM GPU**, not another GB10 — so its vLLM image is the amd64 `v0.29.0` tag (CUDA 13.0.2, `TORCH_CUDA_ARCH_LIST` covers sm_120) and its weights are the **local NVFP4 5090 checkpoint** (17.9 GB, `/opt/oppy-models`) that holds the **full native 262,144-token window on 32 GiB** (verified 2026-10-05 by live serving on `:8000`); (2) the inter-node link is **100 GbE Mellanox fiber** (verified up on oppy at `192.168.0.156/24`) rather than the 10 GbE pattern spark uses, and it is still not required for request routing. Everything else in this doc applies as written; the checklist below is annotated for oppy. See [`service-registry.md`](service-registry.md) for what's live today.

## Why one engine per node, not more engines per model

The single-node design deliberately runs **one** `vllm serve` process holding every served model in one address space — GB10's ~121 GiB unified CPU+GPU memory is large enough that a shared KV-cache pool sized by `--gpu-memory-utilization` beats N separate processes each with their own (smaller, less batchable) pools. That property carries over to multi-node scaling: **each new node gets its own full copy of the same vLLM stack**, rather than splitting models across nodes or adding worker replicas behind a load balancer at first. This keeps the mental model identical per host ("this box serves these models from local NFS paths") and matches how the dispatcher already works today (file-drop weights once into Fermi's export; every mounted node picks them up automatically).

## What stays the same vs. what changes on a second node

| Concern | First node (`spark-902f`) | Second node (`oppy.local`) |
|---|---|---|
| OS / arch | Ubuntu 24.04, aarch64, GB10 Blackwell, driver 580-open / CUDA 13.0 | Ubuntu 26.04, x86_64, RTX 5090 32 GB, NVIDIA open driver 595.91.07 / CUDA 13.2; the vLLM image is pinned to the amd64 `v0.29.0` line because it is not a GB10 host |
| Inference service | One `vllm` compose service, OpenAI API on :8000, metrics on host :9005 (container :8005) | Identical service definition; only the IP and per-node tuning differ (`VLLM_GPU_MEMORY_UTILIZATION`, model subset, `--max-num-seqs`/`--quantization`) |
| Model weights source | NFS mount of Fermi `/volume1/model-mgr` → local path under `/mnt/nas/...`, bind-mounted read-only into the container as `/models` | Same export, same dispatcher file-drop mechanism — **no second copy of the weights is ever pulled**; oppy additionally prefers a local NVFP4 5090 checkpoint on `/opt/oppy-models` because it is the only path that holds the full 256K window on 32 GiB |
| Route pinning to Fermi data-plane NICs | `spark-fermi-nfs-route.service` pins `.148→enp1s0f1np1 src .164`, `.149→enP2p1s0f1np1 src .165` (see [`hosts/spark-902f/setup.sh`](../hosts/spark-902f/) / SETUP.md Phase 5) | On oppy, Fermi's control-path mount still uses the mgmt NIC (`192.168.0.17`); the data-plane NIC is a separate 100 GbE path at `192.168.0.156` and is validated up but not required for request routing |
| Identity/telemetry registration | UPSNap device row (`scripts/upsnap-register-stack.sh`), Portainer Edge agent, vector shipper into MinIO (see [`upssnap-power-monitoring.md`](upssnap-power-monitoring.md)) | Same registration pattern applies; oppy already has its vLLM :8000 + metrics :9005 and Portainer/Netdata registration in the lab stack |

## Bring-up checklist for the second node

1. **Hardware/network sanity**
   - Confirm GPU generation and driver/CUDA version match what the pinned image (`vllm/vllm-openai:latest-aarch64-cu130-ubuntu2404`) expects; if not, find/verify an equivalent tag before proceeding (do not assume `latest` works across arches — see SETUP.md "VLLM image pin" note).
   - Assign a management IP + at least one data-plane NIC in the shared L2 domain with Fermi (.148/.149), same as spark's `.163` mgmt / `.164`+`.165` data split.

2. **Fermi-side ACL update** *(one-time, on Fermi)*
   - The current NFS exports (`/volume1/model-mgr`, `/volume1/dataset-mgr`) are explicitly ACL'd to `192.168.0.164,192.168.0.165` — add the new node's data-plane IP(s) to both export lines and reload/restart the NFS service so it takes effect. Without this step the mount will simply fail with permission denied; nothing else in this list depends on or hides that failure.

3. **Local setup (mirrors spark-902f)**
   - Copy/adapt `hosts/spark-902f/` as a starting point for a new `hosts/<new-host>/` directory: same `docker-compose.yml`, same `vllm-entrypoint.sh`, same `.env.template`. Adjust only host-specific values (IPs, NIC names, `VLLM_GPU_MEMORY_UTILIZATION` if memory differs).
   - Recreate the route-pinning unit (`<host>-fermi-nfs-route.service`) with this node's own data-plane NIC/source IP — do not assume it transfers from another machine.
   - Run the equivalent of spark's Phase 5 NFS mount setup and verify both exports are mounted read-only before touching anything else; confirm `mount | grep nfs4` shows the expected `clientaddr=` for this node specifically.

4. **Weights**
   - Nothing to pull or copy: whatever is already in Fermi's `/volume1/model-mgr/<name>/<version>/...` is immediately visible here once step 3's mounts succeed. If a model isn't present yet, use the existing dispatcher file-drop path (see [`hosts/fermi/services/dispatcher`](../hosts/fermi/) / SETUP.md) — it writes into the shared export exactly once regardless of how many nodes mount it.

5. **Bring up and verify parity with node A before routing any real traffic at it**
   ```bash
   docker compose up -d --force-recreate vllm
   curl http://<node-b-mgmt-ip>:8000/v1/models          # expect same served-name list as spark-902f
   curl -sN http://<node-b-mgmt-ip>:8000/v1/chat/completions \
     -H 'Content-Type: application/json' \
     -d '{"model":"qwen3.8","messages":[{"role":"user","content":"ping"}],"max_tokens":4}'
   ```
   Compare token counts/latency against the identical request to `spark-902f` — they should be close (same weights, same image), not just "returns 200".

6. **Register for observability/power management** so a failure on node B is visible in the same dashboards and UPSNap shutdown/wake sequences as node A, rather than silently dropping out of rotation.

## Routing traffic between two nodes

Tiered by effort vs. payoff; do these in order, don't skip ahead:

1. **Static per-model base URLs (do this first).** Point each agent/client config at whichever node serves that model today — e.g., if both nodes serve `qwen3.8`, pick one as primary and leave the other warm/standby or assign it different models via its own `.env` (`VLLM_MODEL_NAME` / `VLLM_EXTRA_MODELS`). This is zero new infrastructure: just edit client-side `base_url`s. It's enough to prove multi-node serving works end-to-end before any proxy work starts.
2. **L7 router selecting upstream by `model` + failover — IMPLEMENTED as the LiteLLM router.** The concrete implementation of this tier is the `litellm` compose profile in [`hosts/oppy/docker-compose.yml`](../hosts/oppy/docker-compose.yml) (`config/litellm-config.yaml`): an OpenAI-compatible front door (`:4000`) that fans out to spark-902f `.163:8000` + oppy `.17:8000` with round-robin + failover, plus a `qwen3.8-long` alias pinned to the GB10. **Note (2026-10-05):** oppy now also holds the full 262K window via the local NVFP4 checkpoint, so the `qwen3.8-long` alias is best treated as a *routing preference* for the GB10's larger session budget rather than a hard host ceiling. **Note (2026-10-06): the router has moved to its production home on shannon.local** — the always-on gateway — so the single front door survives a spark/oppy restart. Compose service `core_litellm` (`hosts/shannon/docker-compose.yml`, `:4000`), config `hosts/shannon/services/litellm/config.yaml`, master key `LITELLM_MASTER_KEY` in `~/gateway-stack/.env`. Clients (OpenHands, Open WebUI, code-server's vllm-copilot) point at it via `http://litellm:4000/v1` (docker-internal, from lab containers) or `http://192.168.0.15:4000/v1` (LAN), NPM hostname `llm.robotics-lab.org` (see `docs/proxy-mapping.md`). The oppy `router` profile is now retired/legacy. Model quirk: `qwen3.8` responses carry `reasoning_content` — clients should send `max_tokens:200` + `reasoning_effort:"low"`, else the reasoning eats the token budget and `content` comes back empty.
3. **Load-aware routing from `/metrics` (:9005).** vLLM exposes queue depth, running/waiting requests, prefix-cache hit rate, KV utilization — scrape both nodes into Prometheus (both are wired in `templates/prometheus.yml.j2` now: netdata at `.163:19999`/`.17:19999` and the `vllm` job at `.163:9005`/`.17:9005`), then switch the router's `routing_strategy` to `latency-based-routing`. Only worth enabling once tier 2 is proven stable and traffic is actually uneven enough that it matters.

## Shared KV cache across the two nodes (2026-10-07)

BLOCKED — the LMCache MP connector works for spark with its local server, but
it cannot share KV between spark and oppy's different physical GPUs. Oppy's
connector is intentionally disabled and its engine uses local prefix caching.
The attempted remote registration failed with `Device UUID ... not found in the
discovered devices`: CUDA IPC handles are host/device-local; the 100G DAC does
not make oppy's GPU visible to spark. A cross-host solution needs an
HMA-capable transport that copies/transfers KV data between distinct GPUs.
The configuration below records the tested spark-local setup and the failed
cross-host attempt; do not re-enable the oppy connector with this MP server.

| Piece | Where | What |
|---|---|---|
| `spark_lmcache` service | spark-902f (`hosts/spark-902f/docker-compose.yml`, service `lmcache`) | LMCache **ZMQ+HTTP multiprocess server** — the `lmcache server` CLI shipped in the vllm image, upgraded to **lmcache ${LMCACHE_VERSION:-0.5.5}** by `lmcache-server-entrypoint.sh` (host bind-mount, same `--no-deps` version guard as the engine entrypoint — the image ships 0.5.4; server and client must run one version for register wire-protocol compatibility); L1 store = pinned host RAM, LRU-evicted, no persistence (`--l1-size-gb ${LMCACHE_L1_GB:-8}`), chunk size `--chunk-size ${LMCACHE_CHUNK_SIZE:-1568}`. ⚠ Must be the ZMQ `lmcache server`, NOT the legacy plain-socket `lmcache_server` CLI: the connector speaks ZMQ, so a plain-socket port accepts a raw connect but the ZMQ handshake never completes → 300s connector timeout + engine crash-loop (verified 2026-10-07). The chunk size must be a multiple of the model's vLLM block size (1568 for qwen3.8/fp8 on this image; server default 256 is not, so set it explicitly). Published on the **DAC IP** `192.168.0.164:5555` so oppy reaches it peer-to-peer on the 100G link. |
| `LMCacheMPConnector` | both vLLM engines (`VLLM_KV_TRANSFER_CONFIG` env → `--kv-transfer-config`, wired by each `vllm-entrypoint.sh`) | `kv_role: kv_both` (publish + fetch) pointing at `tcp://192.168.0.164:5555`. ⚠ The aarch64 image ships **lmcache 0.5.4**, whose hybrid-model KV-layout detection is not vLLM-0.29.0-compatible (it imports a removed vLLM symbol → `Unsupported kv_layout: none` crash for this GDN model). The spark entrypoint therefore upgrades the **client** to **lmcache ${LMCACHE_VERSION:-0.5.5}** (what oppy ships) with `pip install --no-deps` when the connector is enabled — matches oppy and fixes the layout bug. ⚠ The ZMQ **server must run the SAME version as its clients** (register wire-protocol compatibility): `lmcache-server-entrypoint.sh` upgrades the server to ${LMCACHE_VERSION:-0.5.5} with the same `--no-deps` guard (the image ships 0.5.4). |
| Isolated IPC | server `--isolated-ipc` flag + `"lmcache.mp.isolated_ipc":true` in each engine's `kv_connector_extra_config` | The vLLM engine and the LMCache server run in **separate `ipc=private` containers** (each with its own 64MB /dev/shm). LMCache's default CUDA wrapper (`CudaIPCWrapper`, torch `_share_cuda_` storage IPC) needs a **shared /dev/shm** to map the client's KV-cache handles into the server process → with private IPC namespaces the register fails with `CUDA error: mapping of buffer object failed` in the server log, the engine's `register_kv_caches` times out after 300s, and `EngineCore` fails to start (verified 2026-10-07, on both a 0.5.4 and a 0.5.5 server — the cause is the IPC namespace, not the version). The `--isolated-ipc`/`lmcache.mp.isolated_ipc` switches select the driver-level `RawCudaIPCWrapper` (`cudaIpcGetMemHandle`/`OpenMemHandle` rendezvous in the nvidia kernel driver), which works across fully isolated containers. The two switches MUST match (server flag ↔ client extra config). |
| `VLLM_KV_CACHE_DTYPE=fp8` | both | pins identical block dtype so shared blocks are byte-identical across engines. |
| Client version correction (2026-10-07) | both engine entrypoints | The earlier note that oppy's image ships 0.5.5 was incorrect: the running package was 0.5.4, whose `RequestType.GET_EXPERIMENTAL=40` caused spark's 0.5.5 server to fail decoding requests (`Invalid enum value 40`). Both engine entrypoints now upgrade to `${LMCACHE_VERSION:-0.5.5}` with `pip install --no-deps` when KV sharing is enabled. |

**Why the MP connector specifically (not the plain `LMCacheConnectorV1`):** this
model (Qwen3.8, GDN hybrid-attention) runs on vLLM's *hybrid* KV-cache manager.
A connector that doesn't declare `SupportsHMA` forces the hybrid manager off, and
vLLM then dies at engine startup with `ValueError: Failed to promote local KV
cache specs to one unified type` (verified 2026-10-07: the V1 connector
crash-looped spark; the MP connector — which ships in vLLM 0.29.0 and declares
HMA — boots cleanly). The aarch64 image ships **lmcache 0.5.4**, but that build
is not vLLM-0.29.0-compatible for this hybrid model: its KV-layout lookup imports
a vLLM symbol (`get_kv_cache_layout`) that no longer exists, so the engine
crash-loops at `register_kv_caches` with `ValueError: Unsupported kv_layout:
none`. Both engine entrypoints therefore upgrade lmcache to
**${LMCACHE_VERSION:-0.5.5}** (whose layout lookup uses the current vLLM API and
whose MP request enum matches the server) via `pip install --no-deps` — the image already
ships every runtime dependency, so the upgrade is safe (a *full-deps* install is
what would break the pinned torch/CUDA wheels; `--no-deps` avoids that).

**Future verification (after a remote-GPU HMA-capable transport is implemented):**

```bash
# server is healthy + reachable on the DAC IP (from oppy):
ssh oppy-labadmin 'python3 -c "import socket; socket.create_connection((\"192.168.0.164\", 5555), 3).close(); print(\"ok\")"'
# server RSS grows as KV chunks accumulate (LRU-evicted at the L1 ceiling — see caveat):
ssh spark-labadmin 'docker stats --no-stream --format "{{.Name}} {{.MemUsage}}" spark_lmcache'
# DAC link activity: rx bytes on enp1s0f1np1 (spark) / enp65s0f1np1 (oppy) climb
# while both engines serve:
ssh spark-labadmin 'ip -s link show enp1s0f1np1 | grep -A1 "RX:"'
# cross-node proof: run the same long prompt at the router, forcing each node to
# serve one turn; the second node's TTFT drops and
# `vllm:prefix_cache_hits_total` on that node climbs (scrape :9005 or the
# Prometheus vllm job).
```

**Spark-local cache caveats:**
- The store is pinned host RAM: **LRU-evicted, no persistence.** A server restart
   loses cached entries; it does not restart the model API. Watch `spark_lmcache`
   RSS and adjust `LMCACHE_L1_GB` if needed; restarting it reclaims the pool.
- The store is local to spark. Oppy does not depend on it; oppy currently uses
   only its own prefix cache.

**Current state and rollback:** oppy's connector is already disabled; oppy uses
local prefix caching and is serving normally. Spark's local LMCache MP connector
and server remain enabled. To remove that local spark integration too, unset
`VLLM_KV_TRANSFER_CONFIG` in spark's compose (and optionally remove the `lmcache`
service) and push; GitOps redeploys spark and returns it to per-node-only prefix
caching. The failed cross-host setup must not be re-enabled on oppy.

## What this design does NOT do (yet)

- ~~No shared/replicated KV cache across the two nodes~~ — **DONE 2026-10-07** via the shared LMCache MP server above (single store on spark over the 100G DAC; no replication beyond that — see its caveats). Each engine still keeps its own local prefix cache as the fallback.
- No automatic failover: if node A dies mid-request, in-flight requests on that node are lost; clients retry against whichever URL they're pointed at next. Acceptable for this lab's current usage profile; revisit only if a client actually depends on zero-dropped-turn semantics.
