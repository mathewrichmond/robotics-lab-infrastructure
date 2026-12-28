# Scaling Inference: Adding a Second GPU Node

**Status:** IN EXECUTION — the second node is concrete: **oppy.local** (Ubuntu 26.04 x86_64, RTX 5090 32 GB — the second RTX A2000 was physically removed 2026-10-04), re-imaged from Windows on 2026-10-01 and brought up under [`hosts/oppy/`](../hosts/oppy/SETUP.md). Two deliberate deviations from the original GB10-centric draft, both driven by oppy's hardware: (1) it is **x86_64 with a discrete-VRAM GPU**, not another GB10 — so its vLLM image is the amd64 `v0.29.0` tag (CUDA 13.0.2, `TORCH_CUDA_ARCH_LIST` covers sm_120) and its weights are the **local NVFP4 5090 checkpoint** (17.9 GB, `/opt/oppy-models`) that holds the **full native 262,144-token window on 32 GiB** (verified 2026-10-05 by live serving on `:8000`); (2) the inter-node link is **100 GbE Mellanox fiber** (verified up on oppy at `192.168.0.156/24`) rather than the 10 GbE pattern spark uses, and it is still not required for request routing. Everything else in this doc applies as written; the checklist below is annotated for oppy. See [`service-registry.md`](service-registry.md) for what's live today.

**Host constraint (2026-12-16): oppy is dual-boot (Linux/Windows) and runs the inference stack only** (vLLM/LMCache + host agents). No always-on gateway services (NPM, LiteLLM router, web UIs) belong on oppy — the December web/NPM cutover experiment was cancelled and reverted (see `service-registry.md` Oppy section).

## Why one engine per node, not more engines per model

The single-node design deliberately runs **one** `vllm serve` process holding every served model in one address space — GB10's ~121 GiB unified CPU+GPU memory is large enough that a shared KV-cache pool sized by `--gpu-memory-utilization` beats N separate processes each with their own (smaller, less batchable) pools. That property carries over to multi-node scaling: **each new node gets its own full copy of the same vLLM stack**, rather than splitting models across nodes or adding worker replicas behind a load balancer at first. This keeps the mental model identical per host ("this box serves these models from local NFS paths") and matches how the dispatcher already works today (file-drop weights once into Fermi's export; every mounted node picks them up automatically).

## What stays the same vs. what changes on a second node

| Concern | First node (`spark-902f`) | Second node (`oppy.local`) |
|---|---|---|
| OS / arch | Ubuntu 24.04, aarch64, GB10 Blackwell, driver 580-open / CUDA 13.0 | Ubuntu 26.04, x86_64, RTX 5090 32 GB, NVIDIA open driver 595.91.07 / CUDA 13.2; the vLLM image is pinned to the amd64 `v0.29.0` line because it is not a GB10 host |
| Inference service | One `vllm` compose service, OpenAI API + metrics on container :8000, metrics published to host :9005 | Identical service definition; only the IP and per-node tuning differ (`VLLM_GPU_MEMORY_UTILIZATION`, model subset, `--max-num-seqs`/`--quantization`) |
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
2. **L7 router selecting upstream by `model` + failover — IMPLEMENTED as the LiteLLM router.** The concrete implementation of this tier is the `litellm` compose profile in [`hosts/oppy/docker-compose.yml`](../hosts/oppy/docker-compose.yml) (`config/litellm-config.yaml`): an OpenAI-compatible front door (`:4000`) that fans out to spark-902f `.163:8000` + oppy `.17:8000` with round-robin + failover, plus a `qwen3.8-long` alias pinned to the GB10. **Note (2026-10-05):** oppy now also holds the full 262K window via the local NVFP4 checkpoint, so the `qwen3.8-long` alias is best treated as a *routing preference* for the GB10's larger session budget rather than a hard host ceiling. **Note (2026-10-06): the router has moved to its production home on shannon.local** — the always-on gateway — so the single front door survives a spark/oppy restart. Compose service `core_litellm` (`hosts/shannon/docker-compose.yml`, `:4000`), config `hosts/shannon/services/litellm/config.yaml`, master key `LITELLM_MASTER_KEY` in `~/gateway-stack/.env`. Clients (OpenHands, Open WebUI, code-server's vllm-copilot) point at it via `http://litellm:4000/v1` (docker-internal, from lab containers) or `http://192.168.0.15:4000/v1` (LAN), NPM hostname `llm.robotics-lab.org` (see `docs/proxy-mapping.md`). The oppy `router` profile is now retired/legacy. Model quirk: `qwen3.8` responses carry `reasoning_content` — clients should send `max_tokens:200` + `reasoning_effort:"low"`, else the reasoning eats the token budget and `content` comes back empty. **Note (2026-10-07): routing is now oppy-preferred + redundant.** `qwen3.8` pools **both** nodes with **oppy preferred** (the faster engine — `latency-based-routing` sends each request to the currently lowest-latency engine, so the RTX 5090 takes the heavy lifting and traffic shifts to / fails over to the GB10 when oppy is loaded or down), and `qwen3.8-long` is now **redundant** — spark preferred (the GB10's ~121 GiB session budget is the best-suited home for big requests), oppy as fallback (it holds 262K via NVFP4), so a spark outage degrades long-context instead of killing it. Live-verified 2026-10-07: 4/4 router requests served by oppy while spark reloaded (failover), and both nodes serve concurrent traffic (both `vllm:generation_tokens_total` counters advanced through one 8-request burst). **Note (2026-12-17): the `qwen3.8-long` alias is REMOVED** — no separate long model is hosted and both engines serve 262K, so the alias added selector clutter and zero capability; clients use the canonical family name for all requests. **Note (2026-12-17, Phase-3 cutover): oppy is on qwen4 NVFP4 and the router `qwen4` lane pools both nodes** (oppy PREFERRED — ~640 tok/s decode vs spark's ~35–45; oppy's window is 96K, spark's 256K), and the `qwen3.8` lane is **retired** (no node serves qwen3.8 anymore). Naming/variant scheme: [`docs/model-naming-scheme.md`](model-naming-scheme.md). **Note (2026-12-17, smart routing + LiteLLM 1.114.0 upgrade):** the router gained two pre-call checks on top of latency-based routing — `enable_pre_call_checks: true` (the router tokenizes each prompt and skips deployments whose context window can't fit it, so >96K-token requests go straight to spark's 256K instead of failing on oppy and bouncing through retries) and `optional_pre_call_checks: [session_affinity]` (clients that send `x-litellm-session-id` or `metadata.session_id` stick to one deployment for 3600 s, preserving vLLM prefix-cache locality — KV caches can't be shared across the two different architectures). Clients that send no session id fall through to plain latency routing (which still prefers oppy for standard traffic). Image bumped 1.105.0 → 1.114.0 (`ghcr.io/berriai/litellm@sha256:0832…54ab4`, mirrored as `lab/litellm:1.114.0`) and the memory limit raised 1024M → 2048M (1.114 idles ~900 MiB; it `gc.freeze`-pins ~2.1M startup objects). Verified pre-cutover against a sidecar: 4/4 same-session requests pinned, a 100,023-token prompt routed to spark, sentinel clean; post-cutover 5/5 steady-state requests on oppy, qwen3.8 still 400s. **Note (2026-12-18, weighted load balancing): latency-based routing replaced by `simple-shuffle` + per-deployment weights** — latency routing pinned ~100% of standard traffic to oppy (it decodes ~640 tok/s vs spark's ~35–45), leaving spark as idle redundancy. The `qwen4` deployments now carry `weight: 0.7` (oppy) / `weight: 0.3` (spark), so with both nodes healthy requests split ~70/30; failover is unchanged (a node marked down via `allowed_fails: 1` / `cooldown_time: 30` is excluded and the survivor takes 100%). Pre-call context-window checks and session affinity are kept (big-context prompts still route straight to spark's 256K; session-id clients still stick to one node — the weighted split applies per session's first request). Weighted shuffle was chosen over `least-busy` because it has no dependency on node-metric polling (the :9005 scrape has been unreliable here) and still guarantees spark a steady share. **Note (2026-12-18, completion-window guard):** weighted routing surfaced a mixed-window 400 — clients tune `max_completion_tokens` to spark's 256K (`262144`), which oppy's `max_model_len=98304` rejects with a 400 LiteLLM does **not** fail over ("No fallback was attempted"), so ~70% of requests died once oppy re-entered rotation. The router's pre-call context check only filters on *prompt* tokens vs `max_input_tokens` — it never sees the client's completion request. Fix: a second proxy callback, `plugins/completion_window_guard.py` (registered in `litellm_settings.callbacks` alongside the reasoning-effort remap), clamps `max_completion_tokens`/`max_tokens` pre-call so prompt-estimate + completion fits the *smallest* window in the group (oppy's 98304, chars/3 conservative estimate − 2048 safety margin), making every request valid on both nodes regardless of which one routing picks. Prompt-side overflow remains the pre-call check's job (those go to spark, where the clamp never binds).
3. **Load-aware routing from `/metrics` (:9005).** vLLM exposes queue depth, running/waiting requests, prefix-cache hit rate, KV utilization — scrape both nodes into Prometheus (both are wired in `templates/prometheus.yml.j2` now: netdata at `.163:19999`/`.17:19999` and the `vllm` job at `.163:9005`/`.17:9005`), then switch the router's `routing_strategy` to `latency-based-routing`. **Implemented 2026-10-07:** `routing_strategy: latency-based-routing` is live in `hosts/shannon/services/litellm/config.yaml` (failover knobs unchanged: `num_retries: 2`, `allowed_fails: 1`, `cooldown_time: 30`) — see the tier-2 note above for the verified behavior.

## Shared KV cache across the two nodes (2026-10-07; DECOMMISSIONED 2026-12-17)

**Status 2026-12-17 (current): DECOMMISSIONED — removed from both composes.**
Operator decision following the qwen4 fit analysis: spark serves qwen4 on
FP8 while the only qwen4 format that fits oppy is NVFP4, and shared KV
blocks are raw KV bytes that require identical weights on both nodes —
FP8 and NVFP4 nodes can never interoperate (see
[qwen4-oppy-fit-and-kv-compat.md](qwen4-oppy-fit-and-kv-compat.md) §3).
The `lmcache` services (`spark_lmcache` 8 GiB + `oppy_lmcache` 4 GiB
pinned L1) and the `spark_valkey` L2 store were removed from
`hosts/spark-902f/docker-compose.yml` / `hosts/oppy/docker-compose.yml`,
freeing ~12 GiB of pinned host RAM across the two hosts plus the servers'
CUDA contexts (~0.5 GiB VRAM each). The engine-side safe-off latch
(`VLLM_KV_TRANSFER_CONFIG` hard-set empty) is KEPT on both hosts, and the
`lmcache-server-entrypoint.sh` scripts stay in the repo as part of the
re-enable record. Future re-enablement requires Path A of the fit doc
(both nodes on one quantization) AND the operator reversing this decision;
the removed services are recoverable from this doc's architecture table +
git history. The 100G DAC link retains its other uses (NVFP4 weight relay
between the nodes).

**Status 2026-10-07: DISABLED on both nodes.** The shared store garbled reasoning output (corrupted tokens that "snapped back" mid-stream — P620's Qwen reasoning was mangled by cross-node prefix reuse) and the operator left it OFF for unattended operation. The architecture below still stands (all pieces remain provisioned and running idle), but **both vLLM engines now run with `VLLM_KV_TRANSFER_CONFIG` hard-set to empty** (commits `f263411` oppy / `90d4095` spark, each with the reference JSON preserved in the compose comment blocks), so each engine uses its own local prefix cache only. **To re-enable:** restore the `VLLM_KV_TRANSFER_CONFIG` JSON from the comment block in **both** `hosts/spark-902f/docker-compose.yml` and `hosts/oppy/docker-compose.yml` and redeploy both via GitOps (workflows 10/11) — the `spark_lmcache` / `oppy_lmcache` MP servers and the `spark_valkey` L2 store need no changes. (Failover is covered instead by the router's redundant deployment pairs: a node-down window degrades rather than kills inference — see tier 2 above.)

**Status 2026-12-16 (verified safe-OFF):** operator audit confirmed the off state end-to-end: both engines' `VLLM_KV_TRANSFER_CONFIG` is empty at runtime (oppy: container env + host `.env` + `main`; spark: `main` `90d4095`), zero clients registered on either `*_lmcache` server, and the shared `spark_valkey` store is **empty** (DBSIZE 0). The running spark engine was still a stale pre-`90d4095` container (node boot units recreate the stack from the host clone; the spark clone predated the off commit) — both host clones were re-synced to `main` and `spark_vllm` recreated off, so runtime now matches `main` and the boot units converge to it. The `--l2-adapter` flags stay in place on both servers but are inert (no connected engine ⇒ no L1 data ⇒ nothing to copy to L2). Re-enable caveats before flipping the switch back on: (1) **flush `spark_valkey` (`FLUSHALL`) after any model update** — stale chunks of an older model could be retrieved by the new one; (2) oppy needs `VLLM_GPU_MEMORY_UTILIZATION=0.94` (the 2026-12-16 wake crash-looped 1,567 times at 0.96 because the resident `oppy_lmcache` CUDA context + GNOME + vLLM's startup baseline exceed 0.96's headroom); (3) the 0.5.5 heartbeat recovery callback cannot re-register on the server thread (`cuMemGetAddressRange` → `CUDA_ERROR_INVALID_CONTEXT` on a context-less thread) — restarting a `*_lmcache` server does NOT self-heal its engine; restart the engine too.

Architecture (2026-10-07; **removed from composes 2026-12-17 — kept as the
design record for the re-enable path**) — when enabled,
the two engines share a prefix-KV store across the 100G DAC. Each host
runs its **own** LMCache MP server (zero-copy L1 over driver-level CUDA IPC to
its own engine) and both servers attach a **shared Valkey L2** on spark's DAC
IP, so a prefix-KV chunk computed on either node is retrievable on the other:

| Piece | Where | What |
|---|---|---|
| `spark_lmcache` / `oppy_lmcache` | one LMCache MP server per host (`lmcache` service in each host's compose) | LMCache **ZMQ+HTTP multiprocess server** — the `lmcache server` CLI in the vllm image, upgraded to **lmcache ${LMCACHE_VERSION:-0.5.5}** by `lmcache-server-entrypoint.sh` (host bind-mount, same `--no-deps` version guard as the engine entrypoint; the images ship 0.5.4, which is wire-incompatible with 0.5.5 — server and client must run one version). L1 = pinned host RAM (spark ${LMCACHE_L1_GB:-8} GiB, oppy ${LMCACHE_L1_GB:-4} GiB), LRU-evicted, no persistence. Chunk size MUST be a multiple of the vLLM block size (1568 for qwen3.8/fp8 — server default 256 is not; `--chunk-size ${LMCACHE_CHUNK_SIZE:-1568}`). ⚠ Must be the ZMQ `lmcache server`, NOT the legacy plain-socket `lmcache_server` CLI (the connector speaks ZMQ; the plain-socket server's port accepts a raw connect but the ZMQ handshake never completes → 300s timeout + engine crash-loop — verified 2026-10-07). |
| `spark_valkey` | spark-902f (`hosts/spark-902f/docker-compose.yml`, service `valkey`) | **Shared L2 store**: Valkey 8 (`valkey/valkey:8-alpine`, pinned in the lab registry), `${VALKEY_MAXMEMORY:-17179869184}` = 16 GiB, `allkeys-lru`, no persistence. Published on the **DAC IP** `192.168.0.164:${VALKEY_PORT:-6390}` so oppy's server reaches it on the 100G link; spark's server reaches it locally (same host). Both LMCache servers attach it via `--l2-adapter` (the `resp` adapter = LMCache's native C++ RESP connector — no pip deps; the `valkey` L2 type needs `valkey-glide`, which is NOT in the image). |
| `LMCacheMPConnector` | both vLLM engines (`VLLM_KV_TRANSFER_CONFIG` env → `--kv-transfer-config`, wired by each `vllm-entrypoint.sh`) | `kv_role: kv_both` (publish + fetch). spark's engine → `tcp://192.168.0.164:5555` (its own local server); oppy's engine → `tcp://192.168.0.17:5555` (its own local server). Both entrypoints upgrade the client to lmcache 0.5.5 `--no-deps` when the connector is enabled. |
| Isolated IPC | server `--isolated-ipc` flag + `"lmcache.mp.isolated_ipc":true` in each engine's `kv_connector_extra_config` | The vLLM engine and its LMCache server run in **separate `ipc=private` containers** (each with its own 64MB /dev/shm). The default CudaIPCWrapper (torch `_share_cuda_` storage IPC) needs a shared /dev/shm → register fails with `CUDA error: mapping of buffer object failed`, 300s register timeout, `EngineCore` crash (verified 2026-10-07, both 0.5.4 and 0.5.5 servers — the cause is the IPC namespace, not the version). The `--isolated-ipc`/`lmcache.mp.isolated_ipc` switches select the driver-level `RawCudaIPCWrapper` (`cudaIpcGetMemHandle`/`OpenMemHandle` rendezvous in the nvidia kernel driver) — works across fully isolated containers. The two switches MUST match (server flag ↔ client extra config). |
| `VLLM_KV_CACHE_DTYPE=fp8` | both | pins identical block dtype so shared blocks are byte-identical across engines. |

**Why TWO servers instead of one shared server:** the zero-copy L1 path moves
GPU KV-cache handles (CUDA IPC), which rendezvous inside the nvidia kernel
driver and can only be resolved for GPUs the server process can see locally.
A single server on spark therefore cannot register oppy's engine: it dies with
`Device UUID ... not found in the discovered devices` (verified 2026-10-07).
The 100G DAC is a NIC, not a GPU fabric — no container/host IPC mode changes
that. So the design is: **zero-copy L1 per host** (each engine ↔ its own
server) + **copy-based L2 across hosts** (chunks as plain fp8 bytes over the
DAC into shared Valkey). One 1568-token fp8 chunk ≈ 3.2 MiB ≈ ~12 ms on the
100G DAC — a 100k-token prefix is ~64 chunks ≈ 205 MB ≈ 20–30 ms of transfer
vs. multi-second full prefill. Cross-node TTFT ≈ L2 transfer time when the
prefix is in Valkey.

**HMA note (why the MP connector):** this model (Qwen3.8, GDN hybrid-attention)
runs on vLLM's *hybrid* KV-cache manager; a connector without `SupportsHMA`
forces the hybrid manager off and vLLM dies at startup with `ValueError:
Failed to promote local KV cache specs to one unified type` (verified:
`LMCacheConnectorV1` crash-looped spark). The MP connector declares HMA; its
register path also carries the "mamba unified view" KV-layout edits that make
GDN chunks storable as ordinary L2 objects.

| Piece | Where | What |
|---|---|---|
| `spark_lmcache` service | spark-902f (`hosts/spark-902f/docker-compose.yml`, service `lmcache`) | LMCache **ZMQ+HTTP multiprocess server** — the `lmcache server` CLI shipped in the vllm image, upgraded to **lmcache ${LMCACHE_VERSION:-0.5.5}** by `lmcache-server-entrypoint.sh` (host bind-mount, same `--no-deps` version guard as the engine entrypoint — the image ships 0.5.4; server and client must run one version for register wire-protocol compatibility); L1 store = pinned host RAM, LRU-evicted, no persistence (`--l1-size-gb ${LMCACHE_L1_GB:-8}`), chunk size `--chunk-size ${LMCACHE_CHUNK_SIZE:-1568}`. ⚠ Must be the ZMQ `lmcache server`, NOT the legacy plain-socket `lmcache_server` CLI: the connector speaks ZMQ, so a plain-socket port accepts a raw connect but the ZMQ handshake never completes → 300s connector timeout + engine crash-loop (verified 2026-10-07). The chunk size must be a multiple of the model's vLLM block size (1568 for qwen3.8/fp8 on this image; server default 256 is not, so set it explicitly). Published on the **DAC IP** `192.168.0.164:5555` so oppy reaches it peer-to-peer on the 100G link. |


**Verify data is actually moving cross-node:**

```bash
# 1. shared store is alive + receiving chunks (DBSIZE / used_memory grow after
#    long-prompt traffic on EITHER node):
ssh spark-labadmin 'docker exec spark_valkey valkey-cli -p 6379 dbsize'
ssh spark-labadmin 'docker exec spark_valkey valkey-cli -p 6379 info memory | grep used_memory_human'
# 2. DAC link activity: rx bytes on enp1s0f1np1 (spark) / enp65s0f1np1 (oppy)
#    climb while L2 stores/retrieves flow:
ssh spark-labadmin 'ip -s link show enp1s0f1np1 | grep -A1 "RX:"'
# 3. cross-node proof: run a long prompt at the router until node A serves it,
#    then send the same prefix to node B (pin the node via the router or hit
#    the node's :8000 directly). B's TTFT should drop to ≈ L2 transfer time
#    (tens of ms for ~100k tokens) instead of full-prefill seconds.
# 4. per-server L1 RSS (each host's own pinned pool):
ssh spark-labadmin 'docker stats --no-stream --format "{{.Name}} {{.MemUsage}}" spark_lmcache'
ssh oppy-labadmin 'docker stats --no-stream --format "{{.Name}} {{.MemUsage}}" oppy_lmcache'
```

**Caveats (by design, today):**
- Cross-node reuse is the **L2 copy path**: chunk bytes over the DAC, not
  zero-copy. L2 stores are async (background); a retrieve bounds that node's
  prefill. The L1 pools and the Valkey L2 are all **LRU-evicted, no
  persistence** — a restart of any of them = cache misses, never request
  failures (engines fall back to local prefix caching).
- Shared L2 capacity is ${VALKEY_MAXMEMORY} (16 GiB default) for BOTH nodes' KV
  chunks combined — sized to the hot working set, evicted LRU when full.
- No replication of the GPU L1 pools: each host's L1 is local. Only the Valkey
  L2 is shared.

**Rollback (additive at every tier; current state 2026-12-16 is the second
bullet — connector off on both hosts, L2 adapters still wired but inert):**
- Drop `--l2-adapter` from both LMCache server commands (and optionally the
  `valkey` service) → back to per-host local sharing only (oppy's blocks stop
  reaching spark and vice-versa; each engine keeps zero-copy L1 to its own
  server).
- Drop/empty `VLLM_KV_TRANSFER_CONFIG` on a host (and optionally its `lmcache`
  service) → that engine returns to per-node-only vLLM prefix caching. GitOps
  redeploys; no engine-internal config changes.
- Restart `spark_valkey` / either `*_lmcache` container to reclaim memory —
  total cache miss, no request impact.

## What this design does NOT do (yet)

- ~~No shared/replicated KV cache across the two nodes~~ — **DONE 2026-10-07** via two per-host LMCache MP servers (zero-copy L1) + a shared Valkey L2 on the DAC (see the section above and its caveats). **Currently DISABLED (2026-10-07)** — it garbled P620 reasoning output and the operator left it off for unattended operation; both engines use their local prefix cache only, with the re-enable procedure documented at the top of that section.
- No automatic failover: if node A dies mid-request, in-flight requests on that node are lost; clients retry against whichever URL they're pointed at next. Acceptable for this lab's current usage profile; revisit only if a client actually depends on zero-dropped-turn semantics.
