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

The two engines now share a prefix-KV cache over the 100 GbE DAC, so a
conversation that the router routes from one node to the other does NOT pay
full prefill cost: whichever engine got the prefix first publishes its KV
blocks to a shared store, and the other engine fetches them on a cache miss.

**Architecture:**

| Piece | Where | Role |
|---|---|---|
| `valkey/valkey:8-alpine` service (`spark_valkey`) | spark-902f, bound to the DAC IP `192.168.0.164:6379` | shared remote KV store — pure RAM, `allkeys-lru`, 16 GB default (`VALKEY_MAXMEMORY`), no persistence (blocks are ephemeral) |
| vLLM `--kv-transfer-config` `LMCacheConnectorV1`, `kv_role: kv_both` | both `vllm` services (`VLLM_KV_TRANSFER_CONFIG` in each compose, git-safe default) | each engine publishes its prefix-KV blocks to the store and fetches blocks published by the peer; LMCache also keeps a small local CPU tier (`max_local_cpu_size: 8` GB) |
| LMCache 0.5.5 | pip-installed at boot by `vllm-entrypoint.sh` (`--no-deps`; the image ships all runtime deps) | the connector library; do NOT install with full deps — it upgrades the pinned torch/CUDA wheels and breaks the image |

All store traffic rides the direct 100 GbE link (DAC `.164` ↔ `.156`), not
the control LAN: both engines reach the store via `redis://192.168.0.164:6379`
(host-kernel-routed onto the DAC on each side; containers verified reaching
the peer's vLLM over the DAC in <5 ms). Both engines pin `fp8` KV cache
(`VLLM_KV_CACHE_DTYPE`) so blocks are byte-identical on both sides (oppy
already ran fp8 in production; spark's `auto` would resolve to fp8 for this
FP8 checkpoint, but the pin makes it explicit and halves remote bytes vs bf16).

**Behavior:** GPU prefix caching (vLLM-native) still works as the hot tier on
each node; the shared store is the cross-node tier. A prefix first seen on
node A lands in the store; when the router sends the next turn to node B,
B's engine misses its local GPU cache, pulls the blocks from the store over
the DAC, and skips re-prefill. (For hybrid attn+SSM models like `qwen3.8`,
attention KV transfers but the SSM/mamba state is re-scanned on the receiving
node — still far cheaper than full prefill.)

**Verify:**

```bash
# store reachable over the DAC + holding blocks:
ssh oppy-labadmin 'docker exec spark_valkey'   # (or from either host)
valkey-cli -h 192.168.0.164 db-size            # > 0 once traffic flows
valkey-cli -h 192.168.0.164 info memory | grep used_memory
# DAC byte counters move with cache traffic:
ip -s link show enp1s0f1np1 | grep -A1 received   # spark
ip -s link show enp65s0f1np1 | grep -A1 received  # oppy
# cross-node hit test: send a long prompt to one engine, then the same
# prefix + a new question to the OTHER; its TTFT should drop and
# vllm:prefix_cache_hits_total should climb.
```

**Rollback:** the connector is additive. Drop `VLLM_KV_TRANSFER_CONFIG`
(and `LMCACHE_VERSION`) from both compose files, `git push`, and the GitOps
deploys revert both engines to per-node-only prefix caching; `spark_valkey`
retires with the spark redeploy. No other config depends on it.

**Tuning knobs:** `VALKEY_MAXMEMORY` (store size; spark has ~50 GiB of headroom),
`max_local_cpu_size` in `VLLM_KV_TRANSFER_CONFIG` (per-node CPU tier), and the
router's `routing_strategy` (tier 3 above) — with a shared cache, round-robin
is already far cheaper than it used to be; session-sticky routing on top is
optional polish, not a prerequisite.

## What this design does NOT do (yet)

- ~~No shared/replicated KV cache across the two nodes~~ — done 2026-10-07, see *Shared KV cache* above. What remains: the cache is shared, routing is still not cache-aware (round-robin), and the SSM/mamba state of hybrid models is re-scanned rather than transferred.
- No automatic failover: if node A dies mid-request, in-flight requests on that node are lost; clients retry against whichever URL they're pointed at next. Acceptable for this lab's current usage profile; revisit only if a client actually depends on zero-dropped-turn semantics.
- The shared KV store has no replication: if the Valkey store (on spark) is unreachable — DAC down, spark down — the other engine simply falls back to its local GPU/CPU prefix cache (cache misses, not request failures). Re-cabling the DAC or reviving spark restores sharing with no config change.
