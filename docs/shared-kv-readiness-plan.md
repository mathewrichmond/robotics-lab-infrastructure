# Shared KV cache readiness plan (qwen3.8 dual-node) — DECOMMISSIONED 2026-12-17

> **UPDATE 2026-12-17 (DECOMMISSIONED).** Operator decision: the shared
> KV cache is removed outright — the `lmcache` + `valkey` services are
> gone from both hosts' composes (freeing ~12 GiB pinned host RAM +
> servers' CUDA contexts) and the engine-side safe-off latch
> (`VLLM_KV_TRANSFER_CONFIG` hard-empty) stays. The blocker is
> quantization divergence: spark serves qwen4 on FP8, the only qwen4
> format that fits oppy is NVFP4, and shared blocks require identical
> weights (fit doc §3). This plan is kept as the design record for the
> only viable future re-enable path — Path A of
> [qwen4-oppy-fit-and-kv-compat.md](qwen4-oppy-fit-and-kv-compat.md)
> (both nodes on one quantization) — which would also require restoring
> the services from git history. Nothing in this plan is active.

> **Purpose:** a concrete plan to make cross-node shared KV cache *safe*
> (spark + oppy serving the same model with byte-identical KV blocks) before
> anyone flips `VLLM_KV_TRANSFER_CONFIG` back on. Companion to
> [scaling-inference-nodes.md](scaling-inference-nodes.md) "Shared KV cache"
> (architecture + 2026-10-07 incident history) and
> [model-update-runbook.md](model-update-runbook.md) (qwen4 rollout).
>
> **Status: PLANNING ONLY.** Shared KV is OFF on both nodes and stays OFF
> until every gate below passes. Do NOT enable during the qwen4 Phase-2
> window (spark serves qwen4 exclusively; oppy serves qwen3.8 — different
> models can never share the store).

> **UPDATE 2026-12-17 (rollout plan confirmed by the operator).** The
> rollout proceeds in order: 1) spark stable on qwen4 (FP8 — currently
> live), 2) bring oppy up on qwen4 (NVFP4, weights + image already staged),
> 3) cut oppy over to qwen4. (An earlier commit that day had rolled spark
> back to qwen3.8 on a mis-scoped "shared-KV precondition" reading; that
> was the wrong plan and has been reverted — both the spark compose and
> the router's qwen4 lane are back on the qwen4 line.)
>
> What this means for THIS document: **shared KV stays OFF through the
> whole rollout window**, during which the two nodes serve different
> models — a hard rule regardless of the H1–H4 hypotheses. The moment
> oppy is also on qwen4, both engines run the SAME image line (one
> manifest-list digest, per-platform image), and the R1–R4 readiness
> gates + E0–E4 staged enablement below become the path to safely turning
> the shared cache on. The block-size facts below (qwen4 image 2176 vs
> qwen3.8 1568, LMCache `--chunk-size 1568`) are exactly why step 2 of the
> rollout must finish BEFORE any KV enablement — on the qwen4 line the
> servers' `--chunk-size` must be re-derived from the qwen4 image's
> resolved block size (H2) and validated by kv-preflight (R1).

---

## 0. Why it garbled last time (root-cause hypotheses)

The 2026-10-07 incident (garbled reasoning tokens that "snapped back"
mid-stream, reverted in `f263411`/`90d4095`) has no recorded root cause.
Measured today (2026-12-17, live `/metrics` from both engines), here are the
candidate mechanisms, ranked:

| # | Hypothesis | Evidence | Status |
|---|---|---|---|
| H1 | **Hybrid (GDN) state mis-handled across nodes.** qwen3.8 is hybrid linear+sparse attention; mamba/SSM state is fp32 (not fp8) and position-dependent. The L2 "mamba unified view" packs it as ordinary bytes; any layout/interpretation mismatch between the aarch64 and amd64 builds would corrupt exactly the reasoning stream while attention-KV lookups still work — matching the "corrupted then snapped back" symptom. | spark (qwen4 image, new vLLM) reports `kv_cache_layout="BLNHC"`; oppy (v0.29.0 image) reports `kv_cache_layout="None"`. **Both nodes today run DIFFERENT vLLM image lines** (`qwen4@sha256:63a160da…` vs `v0.29.0`), so layouts/semantics are not guaranteed equal. On 2026-10-07 both ran `v0.29.0` lines, so the image mismatch is not the historical cause — but it is a NEW hazard for any re-enable. | UNVERIFIED — top suspect |
| H2 | **Chunk/block-size mismatch on the server.** Both MP servers hard-default `--chunk-size 1568`. Correct for oppy qwen3.8 (block_size=1568, live-verified). But spark's *current* engine resolves block_size=**2176** (qwen4), and 1568 % 2176 ≠ 0 — the connector's `chunk_size % block_size == 0` assertion would crash-loop spark's engine the moment its connector re-enables under the qwen4 image. | live metrics both nodes; compose comment ("chunk size MUST be a multiple of the model's vLLM block size") | CONFIRMED HAZARD (affects qwen4-era re-enable, not the 10-07 incident) |
| H3 | **Stale/mixed-version chunks in shared Valkey.** Nothing namespaces keys by model, image, or lmcache version. A chunk published under one build can be retrieved by a later one. The runbook already mandates `FLUSHALL` after model updates; during the 10-07 first-enable the store may also have held junk from crash-loop attempts. | compose/runbook caveats | PLAUSIBLE CONTRIBUTOR |
| H4 | **L2 transfer corruption** (truncated/overlapping chunk copies over the DAC). | no evidence either way | UNLIKELY but untested |

**Bottom line:** the two nodes must serve *the same model, same image digest,
same cache dtype, same resolved block size* before the store can be trusted,
and the store must be *flushed at every such change*.

---

## 1. Feasibility: qwen3.8 on oppy — ALREADY PROVEN (live today)

Nothing needs to be deployed to answer this: **oppy is serving qwen3.8 right
now** (verified 2026-12-17):

- `GET 192.168.0.17:8000/v1/models` → `qwen3.8`, root
  `/models-local/qwen3.8/nvfp4-rtx5090-v2026-10/`, `max_model_len=262144`.
- Engine config (live `/metrics`): `block_size=1568`, `cache_dtype=fp8`,
  `gpu_memory_utilization=0.94`, `num_gpu_blocks=193` (≈290K token KV
  budget), `MAX_NUM_SEQS=16`, `modelopt` quantization, `triton` linear
  backend. This is exactly the verified 2026-10-05 fit documented in
  [hosts/oppy/SETUP.md](../hosts/oppy/SETUP.md) (NVFP4 checkpoint + 0.94 +
  fp8 KV + max_num_seqs=16).
- `oppy_lmcache` server is up (port 5555 on `.17`) but **inert** — engine's
  `VLLM_KV_TRANSFER_CONFIG` is hard-set empty (the safe-off state).

So the "first question" — can qwen3.8 run on the 5090 — has been answered by
the node's own production state. **The real hard part is the KV-cache safety
work below, not the qwen3.8 fit.**

### The one thing that is NOT currently feasible: spark as qwen3.8 fallback

spark is serving **qwen4** (Phase-2 test, image
`vllm/vllm-openai:qwen4@sha256:63a160da…`) and the router's `qwen3.8`
deployments include spark `.163:8000` — which currently **404s for qwen3.8**
(the router config documents this: qwen3.8 rides oppy during the test
window). Cross-node sharing requires BOTH nodes to serve qwen3.8, so any
enablement is gated behind spark returning to qwen3.8 (qwen4 cutover
rollback, or — after the 48 h soak — a deliberate rollback plan).

⚠ While spark serves qwen4, its engine would crash-loop if the connector
were enabled (H2: chunk 1568 vs block 2176). This is another reason enablement
must wait.

---

## 2. What "same embeddings / shared KV" actually requires

The tokenizer/embedding identity question: both nodes load the *same*
qwen3.8 checkpoint family (NVFP4 on oppy, FP8 on spark — same weights
conversion of the same model), so tokenizers and embedding matrices are
identical. Prefix-cache block keys are sha256 over token-id content
(`prefix_caching_hash_algo="sha256"` on both engines — verified), so hashing
is already model-agnostic and identical. **What is NOT currently guaranteed
is that a stored *block payload* means the same thing on both nodes** — the
KV layout, mamba-state packing, block size, and per-layer dtype must match,
plus the store must be purged whenever any of them change.

Invariance contract (ALL must hold at enable time):

| Invariant | spark | oppy | Enforced by |
|---|---|---|---|
| Served model = qwen3.8 (same checkpoint family) | ❌ (serving qwen4) | ✅ | compose `VLLM_MODEL_NAME` + probe |
| vLLM image line + digest | `qwen4@63a160da…` ❌ | `v0.29.0` ❌ | digest pin, same for both |
| `VLLM_KV_CACHE_DTYPE=fp8` | ✅ | ✅ | compose (already pinned) |
| Resolved `block_size` equal on both | 2176 (qwen4) ❌ | 1568 | verify via `/metrics` `cache_config_info` at enable time |
| `kv_cache_layout` equal | BLNHC (qwen4) ❌ | None (v0.29.0) | verify via `/metrics` |
| `mamba_ssm_cache_dtype` | float32 | float32 | ✅ (engine default) |
| lmcache client+server version | 0.5.5 guard | 0.5.5 guard | entrypoints (already wired) |
| MP server `--chunk-size` | 1568 ❌ (needs 2176-era value only while qwen4) | 1568 ✅ | `LMCACHE_CHUNK_SIZE` env per model era |
| `--isolated-ipc` ↔ `lmcache.mp.isolated_ipc` | ✅ | ✅ | compose |
| Valkey L2 empty or flushed since last invariant change | ⚠ (empty per 2026-12-16 audit; verify) | ⚠ | `FLUSHALL` step below |

Note: **both nodes running the same image digest is a strong new
recommendation** (it makes layout/H1-class mismatches impossible to drift).
Today that would mean putting oppy on the qwen4 image line even while it
serves qwen3.8, or putting spark back on `v0.29.0` when it returns to
qwen3.8. The latter is the natural moment: at qwen4 cutover-rollback or at
the Phase-4 close-out, both hosts converge on one image line again.

---

## 3. Readiness work (do this NOW, while cache is off — no risk)

These are safe, additive, and don't turn anything on:

### R1. Preflight script: `scripts/model-update/kv-preflight.sh` (new)

One command, run from any host, that checks the full invariance contract
against LIVE state and prints PASS/FAIL per row:

1. `/v1/models` on both nodes → same served model id.
2. `cache_config_info` on both `/metrics` → equal `block_size`,
   `cache_dtype`, `kv_cache_layout`, `prefix_caching_hash_algo`,
   `mamba_ssm_cache_dtype`.
3. Image digest equality: compare `docker inspect` (via portainer logs tool
   or host SSH) of `spark_vllm` vs `oppy_vllm` RepoDigests.
4. lmcache version match (server logs print it at boot).
5. Valkey reachability from both DAC endpoints + `DBSIZE` snapshot
   (record baseline; expect 0).
6. `LMCACHE_CHUNK_SIZE` on both servers == a multiple of the resolved
   block_size (and equal across nodes).
7. Probe battery on both nodes (5/5) before declaring "ready".

Exit non-zero on any FAIL; this is the gate input.

### R2. Flush automation / discipline

- Add to the runbook + scaling doc: **`FLUSHALL` on `spark_valkey` is a
  required step in Phase 2/3/4 of EVERY model update** (not just "caveat"),
  executed *before* any re-enable test, via
  `docker exec spark_valkey valkey-cli FLUSHALL` on spark.
- Optionally: a tiny `scripts/model-update/kv-flush.sh` wrapper that also
  restarts both `*_lmcache` servers (caveat 3: a server restart does NOT
  self-heal its engine — the engine must be restarted too; the wrapper
  should refuse to run unless it can also bounce the engines, or document
  the manual engine restart).

### R3. Observability so a repeat incident is visible in minutes

- Add vLLM `:8000/metrics` as Prometheus scrape targets for both nodes
  (today only netdata `:19999` is scraped). Need: `vllm:prefix_cache_hits/
  queries` per node, LMCache hit/miss if exposed, Valkey `DBSIZE`/
  `used_memory` (exporter or periodic probe).
- A canary chat prompt (fixed long prefix, deterministic reply) run through
  each node post-enable, output diffed — cheap regression tripwire for
  H1-class corruption.

### R4. Fix the compose-level guard rails

- The `VLLM_KV_TRANSFER_CONFIG` empty hard-sets on both hosts are correct
  (no `:-` fall-through) — keep as is.
- Add a comment + preflight check for the **chunk-size trap** (H2) so a
  future re-enable under a different model era is caught, not crash-looped.

---

## 4. Enablement procedure (ONLY after R1–R4 land AND both nodes serve qwen3.8 on one image line)

Staged, single-variable-at-a-time, with a rollback at every step. None of
this runs until the operator explicitly green-lights it.

- **E0. Preconditions:** spark back on qwen3.8 + the common image line
  (this is itself a gated change); R1 preflight 7/7 PASS; `FLUSHALL`;
  probe battery 5/5 both nodes; baseline outputs recorded (canary +
  comparison battery).
- **E1. Single-node, local L1 only (no cross-node):** enable the connector
  on ONE node (oppy first — it's the qwen3.8-preferred node) against its own
  local server, `--l2-adapter` REMOVED. Verifies the connector + isolated
  IPC + engine register path on the current image line with zero cross-node
  blast radius. Soak ≥ 1 h incl. canary. Rollback: empty
  `VLLM_KV_TRANSFER_CONFIG`, redeploy (~60 s GitOps).
- **E2. Cross-node L2, publish-only (`kv_role: kv_producer` on spark,
  `kv_consumer` on oppy):** data flows one direction; a bad chunk can only
  degrade oppy's prefill, never spark's. Verify TTFT drop on oppy for a
  prefix computed on spark (the doc's "Verify data is actually moving"
  recipe: Valkey DBSIZE climbs, DAC RX climbs, oppy TTFT ≈ transfer time).
  Canary diff on BOTH nodes. Soak ≥ 24 h.
- **E3. Full `kv_both` + parallel-prefix verification:** flip both to
  `kv_both`, re-run canary under ping-pong routing (force the router to
  alternate nodes mid-conversation). This is the exact scenario that could
  have garbled outputs on 10-07 — give it a dedicated test: one long
  streaming conversation, alternating nodes per turn, output continuity
  checked token-stream-wise, not just at the end.
- **E4. Unattended soak 48 h**, then declare stable; keep `FLUSHALL`-on-model-update
  discipline forever.

**Global kill switch at every stage:** empty `VLLM_KV_TRANSFER_CONFIG` on
both hosts + GitOps redeploy. Cache loss ≠ request failure by design; the
engines fall back to local prefix caching. The catastrophic scenario
(both nodes garbled simultaneously) is contained because rollback is a
config revert, not a data-repair operation. Ollama emergency instance stays
disabled and untouched — with per-stage rollback there should be no path to
needing it.

**Blast-radius note for E2/E3:** the one true simultaneous-failure vector is
a corrupted chunk in Valkey being fetched by both nodes. Mitigation:
E2's producer/consumer asymmetry means corruption is discovered on the
consumer while the producer (spark, which hosts the router's redundancy) is
still verifiably clean; and `FLUSHALL` + engine restarts clear it in
minutes.

---

## 5. Sequencing against the qwen4 rollout

1. **Now (Phase-2 window):** R1–R4 land as docs/scripts/compose-comment
   commits. No runtime changes. spark keeps serving qwen4; oppy keeps
   serving qwen3.8; cache stays OFF.
2. **Phase-2 gate (spark qwen4):** unaffected by this work.
3. **Phase-3 cutover decision:** if qwen4 cuts over to both nodes, the
   "both nodes serve qwen3.8" precondition is gone — shared KV would then
   need a qwen4-era re-derivation of §2 (block size 2176 on the qwen4
   image; the 2176 multiple must replace 1568 everywhere; verify layout
   equality arm64-vs-amd64 on the SAME digest). The plan file should be
   re-scoped at that point rather than force-fitting the qwen3.8 contract.
   **DONE 2026-12-17:** the qwen4-era re-derivation lives in
   [qwen4-oppy-fit-and-kv-compat.md](qwen4-oppy-fit-and-kv-compat.md) —
   including the hard rule that FP8-spark + NVFP4-oppy can never share
   blocks (identical weights required), the Path A/B decision, and the
   tokenizer-identity verification.
4. **If qwen4 is rolled back instead:** spark returns to qwen3.8 on
   `v0.29.0-aarch64…`; then run E0–E4 as written (oppy already on the
   matching line).

---

## 6. Open questions (answer during R1 implementation)

- Does lmcache 0.5.5 namespace Valkey keys by anything model-specific?
  (Check the resp-adapter key schema in the image:
  `docker exec spark_lmcache python3 -c "import lmcache, inspect; ..."` —
  if keys are content-hash-only, H3 is structural and FLUSHALL discipline
  is mandatory forever; if a model tag exists, preflight can assert it.)
- What does `kv_cache_layout` mean semantically across the two image lines,
  and is "None" (oppy) vs "BLNHC" (spark) merely cosmetic or a real
  layout difference? (Decides how much H1 was implicated on 10-07.)
- Can the canary tripwire be automated into the probe battery
  (`node-probe.sh` +6th probe: deterministic long-prefix reply diff)?