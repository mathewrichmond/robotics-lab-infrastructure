# qwen4 on oppy — fit analysis & KV-cache compatibility decision (2026-12-17)

> **Status: ANALYSIS ONLY.** Nothing deployed; oppy untouched. The
> operator pauses at every ★ gate below before anything starts. Companion
> to [model-update-runbook.md](model-update-runbook.md) (rollout) and
> [shared-kv-readiness-plan.md](shared-kv-readiness-plan.md) (KV safety
> gates — this doc re-derives them for the qwen4 era).

## 1. Questions

1. Can qwen4 fit on oppy (RTX 5090 32 GiB VRAM, 30 GiB host RAM)?
2. Can spark and oppy share a KV cache ("same embeddings") — and what
   would that require?
3. If compatibility forces a quantization change on spark, in what order
   is it safe? (Operator rule: **oppy first, spark last.**)

## 2. TL;DR verdict

- **Fit: yes, probably — and it must be NVFP4.** FP8 qwen4 weights are
  39.7 GB on their own (> 32 GiB card). The NVFP4 checkpoint measures
  46.86 GB total = **20.48 GB N-gram table (host RAM)** + **26.38 GB
  VRAM weights**. At oppy's verified 0.94 utilization that leaves ≈5.9 GB
  for KV + activations + CUDA graphs — enough to boot, with a fitted
  context window well below qwen3.8's 290K tokens (estimate ~64–128K;
  the engine's `--max-model-len auto` line is authoritative). Weights and
  image are already staged and byte-verified on oppy (runbook manifest).
- **The bigger risk is host RAM, not VRAM:** the 20.48 GB N-gram table is
  host-resident (19.1 GiB of oppy's 30 GiB). The former `oppy_lmcache`
  (4 GiB L1 pool + ~0.4 GiB CUDA context) was **decommissioned 2026-12-17**
  with the shared-KV removal — that headroom is already free for the test
  window, no stop step needed.
- **KV compatibility: FP8-spark + NVFP4-oppy can NEVER share blocks.**
  Shared blocks are raw KV bytes reused across nodes; they are only
  correct if numerically identical, which requires **identical weights**.
  Any quantization difference changes hidden states → changes K/V →
  cross-node reuse garbles output (a deeper violation than the H1 layout
  hypothesis from the 2026-10-07 incident). So "keep KV compatibility"
  ⇔ both nodes run the same quantization ⇔ spark eventually adopts
  NVFP4 (**Path A**). If spark must stay FP8, there is no sharing and the
  answer is two variants + router routing (**Path B**).
  **Operator decision 2026-12-17: sharing is decommissioned outright** —
  the `lmcache` + `valkey` services are removed from both hosts' composes
  (freeing ~12 GiB pinned host RAM + the servers' CUDA contexts) and the
  engine-side safe-off latch (`VLLM_KV_TRANSFER_CONFIG` hard-empty) stays.
  Step 5 below is only revisited if the operator reverses that decision.
- **Tokenizers/embeddings: verified identical** between the FP8 and NVFP4
  repos (§5.1) — not a blocker on either path.
- **The one unknown that decides Path A:** does the arm64/SM121 build of
  the `qwen4` image support modelopt **NVFP4 weights**? Every recorded
  SM121 fact covers NVFP4 *KV dtype* (a different feature). A one-off
  probe container on spark answers it without touching the stack (§6 step 2).

## 3. Checkpoint anatomy (measured 2026-12-17)

`nvidia/Qwen4-35B-A3B-NVFP4`: 39,858,509,681 params, 46,861,194,748 B,
per-tensor sizes from safetensors headers (HTTP range reads):

| Component | Size | dtype | Placement |
|---|---|---|---|
| N-gram table (`layers.*.ple.ple_embedding.ngram_embedding.*`) | 20.48 GB | F8_E4M3 | **host RAM** (architecture offload) |
| MoE experts (`mlp.experts.*`) | 19.73 GB | U8-packed NVFP4 16.11 + F8_E4M3 scales 2.01 + BF16 remainder 1.61 | VRAM |
| linear-attn (GDN) | 2.02 GB | BF16 | VRAM |
| full-attn | 1.26 GB | BF16 | VRAM |
| embed_tokens + lm_head | 2.05 GB | BF16 | VRAM |
| dense MLP + misc + visual + MTP head | 1.32 GB | BF16 | VRAM |
| **VRAM subtotal** | **26.38 GB (24.57 GiB)** | | |

modelopt quant groups (config.json): `group_0` = 4-bit float weights +
4-bit activations, group_size 16, targets = `mlp.experts` of every layer;
`group_1` = 8-bit. So spark's FP8 = 8-bit experts; NVFP4 = 4-bit experts.

## 4. oppy fit math

**VRAM** (32 GiB × 0.94 = 30.08 GiB = 32.30 GB):

- weights 26.38 GB → **≈5.9 GB (5.5 GiB) left** for KV + activations +
  CUDA graphs + non-torch overhead.
- Calibration anchor: qwen3.8 today (Qwen3.8-27B NVFP4, 17.9 GB
  checkpoint, no giant N-gram table) leaves ≈14.4 GB and serves a
  290,768-token window (193 blocks × 1568, live-verified). qwen4 leaves
  ≈6 GB → expect a materially smaller window. `--max-model-len auto`
  prints the fitted value at boot — that line is the gate input.
- Knobs if the fitted window is too small, in order: `max_num_seqs`
  16→8 (hybrid models reserve state per sequence — this was qwen3.8's
  original OOM trigger); disable MTP spec-decode (fewer CUDA graphs);
  util 0.94→0.95/0.96 (the 2026-12-16 crash-loop was 0.96 + the resident
  lmcache CUDA context + GNOME — lmcache was decommissioned 2026-12-17,
  freeing ~0.5 GiB GPU + 4 GiB host RAM, but re-test before raising).
- Worst case: NVFP4 doesn't fit at all → oppy cannot serve qwen4 in any
  format (FP8 is larger) → oppy stays on qwen3.8, the qwen4 lane stays
  spark-only, and KV sharing is moot. The test answers this.

**Host RAM** (30 GiB):

- N-gram table 20.48 GB = **19.07 GiB resident** → ≈10.9 GiB left.
- `oppy_lmcache` L1 = 4 GiB pinned + GNOME + system + docker — this was
  the original OOM risk. **Resolved 2026-12-17:** the `oppy_lmcache`
  service was decommissioned (shared-KV removal), freeing 4 GiB RAM and
  ≈0.3–0.5 GiB VRAM (CUDA context); ≈11 GiB remains for the vLLM host
  process + N-gram table.
- Swap exists as a backstop but degrades latency if touched.

## 5. KV-cache compatibility verdict

**Hard rule:** LMCache blocks are raw KV bytes keyed by a sha256 over
token-id content. A block computed on node X is reusable on node Y only
if Y would compute numerically identical bytes for the same tokens. That
requires **identical weights**, identical image line, identical cache
dtype/layout/block size, and identical tokenizer.

### 5.1 What is already verified (not blockers)

- **Tokenizer identical across the FP8 and NVFP4 repos:**
  `tokenizer_config.json`, `tokenizer-compat/*`, `tokenization_qwen4.py`,
  processor configs = identical blob ids; `tiktoken.model` has different
  file hashes **only from LF-vs-CRLF serialization** — decoded, both are
  byte-identical 1,843,045-byte payloads. (config.json differs only in
  the quant section, as expected.)
- Prefix-caching hash algo sha256 on both engines; fp8 KV pinned on both
  compose lines; both nodes already pin the same image list digest
  `qwen4@sha256:63a160da…`.

### 5.2 What must be re-verified at oppy first boot

- Resolved `block_size` = 2176 (spark-verified; oppy's current 1568 is
  the qwen3.8/v0.29.0 line).
- `kv_cache_layout` = BLNHC (spark); oppy's `None` is the old image line —
  the qwen4 image should report BLNHC on amd64 too (H1 check).
- `mamba_page_size_padded` / `mamba_ssm_cache_dtype` equal (same image →
  expected equal; confirm from `/metrics`).

### 5.3 Standing hazards (from the readiness plan)

- **H2:** LMCache `--chunk-size` (1568 on both servers, inert) is NOT a
  multiple of 2176. Re-derive as a multiple of the qwen4 block size
  (recommend exactly 2176, identical on both hosts) — only matters at
  enablement time, but the value must not stay 1568.
- **H3:** `FLUSHALL spark_valkey` before any enablement (store verified
  DBSIZE 0 on 2026-12-16); no model-namespacing exists, so flush
  discipline is permanent.

### 5.4 The two paths

| | **Path A — one variant (NVFP4 both)** | **Path B — two variants** |
|---|---|---|
| spark | FP8 → NVFP4 (last, gated) | stays FP8 (gated, stable, zero risk) |
| oppy | NVFP4 | NVFP4 |
| shared KV | achievable after R1–R4 + E0–E4 re-scoped | **permanently off** (weights differ) |
| spark quality | experts 8-bit → 4-bit (measure via comparison battery) | unchanged |
| spark window | grows ~1.08M → ~1.4–1.5M tokens (13.3 GB freed; less unified-pool pressure, relevant to the NV_ERR hard-freeze history) | unchanged |
| cost | kernel probe + a spark test window (NVFP4's 46.9 GB can't run beside the current 90.75 GiB allocation) | lose cross-node prefix reuse; two configs to maintain |

**Decision gate (after the oppy test):** Path A if oppy fits with an
acceptable window AND the spark kernel probe passes AND the operator
accepts 4-bit experts on spark; otherwise Path B. Path B is fully
acceptable — the router's latency-based routing pools both variants under
one `qwen4` alias (oppy = fast path, spark = long-context/redundancy).

## 6. Recommended sequence (★ = operator pause)

0. ★ **This analysis lands** (docs-only). Operator decides whether to proceed.
1. ★ **oppy Phase-2b test** — "test qwen4 on oppy first":
   - Pre-window: none — the `oppy_lmcache` service was decommissioned
     2026-12-17 (its 4 GiB L1 + CUDA context are already freed).
     Note: oppy is the qwen3.8-preferred node and spark 404s qwen3.8, so
     the router's qwen3.8 lane is down for the window — schedule it.
   - Commit: oppy compose → qwen4 line (image pin already pulled;
     `VLLM_MODEL_NAME=qwen4`; weights
     `/opt/oppy-models/weights/qwen4/nvfp4-v2026-12`; `modelopt`; fp8 KV +
     `--attention-config.indexer_kv_dtype fp8`; prefix caching; qwen4
     parsers; MTP speculative config; util 0.94; `max_num_seqs 16`;
     `max_model_len` UNSET (auto-fit); `VLLM_KV_TRANSFER_CONFIG` stays
     empty; ready timeout 3600 s).
   - Observe: fitted `max_model_len` (auto line), `num_gpu_blocks` / KV
     tokens, host RSS vs 30 GiB, cold-start wall time (spark's first cold
     start took up to 1 h; budget a window).
   - Gate: node-probe 5/5 + comparison battery (short/long latency,
     tool-calling, reasoning). Rollback = `git revert` (~60 s + cold
     start); qwen3.8 weights stay on NVMe.
   - ★ Operator gate: fit results → **choose Path A or B**.

   **Outcome (2026-12-17, executed):** oppy IS on qwen4 NVFP4 (commits
   2779120 → 09393a4). Three findings the plan didn't anticipate:
   1. **PLE table can't be pinned here.** The default `cpu_offload` engram
      backend makes ONE 19.07 GiB `cuMemHostAlloc` for the N-gram table;
      this box refuses single pins above ~16–18 GiB (chunked pinning to
      24 GiB works; 27 GiB MemAvailable; spark's GB10 pins it fine). Fix:
      `VLLM_ENGRAM_CONFIG={"disk_offload":true}` — table stays in the
      checkpoint files, rows read on demand. Host RSS dropped from ~25 GiB
      to ~6 GiB; no measurable latency cost in the comparison battery.
   2. **Omitting `--max-model-len` does NOT auto-fit.** The engine takes the
      checkpoint's 1048576 max position embeddings and hard-fails KV
      planning. Measured: ~2.5 GiB KV before CUDA graphs, ~1.77 GiB after;
      engine max-window estimate ~108800. **96K (98304) is the production
      window** (KV 106,611 tokens, 1.08x full-window concurrency). 256K
      never fit this card for qwen4 — the "auto-fit 256K" assumption in the
      plan was wrong.
   3. Cold start ~6 min (not 1 h) once disk_offload replaced the 20.5 GB
      host-RAM table load. Probe battery 4/4 (metrics blip aside); decode
      ~640 tok/s vs spark FP8 ~35–45 → router lane makes oppy PREFERRED
      (qwen3.8 lane retired in the same change).
2. *(Path A only)* ★ **spark NVFP4 kernel probe:** one-off container on
   spark, no model load — import vllm/modelopt and run a tiny NVFP4 linear
   smoke test on the GPU (~2–4 GB of the ~30 GB unallocated unified
   headroom; zero GitOps impact; removable). Fail → Path B.
3. *(Path A only, probe passes)* ★ **spark NVFP4 switch — last, gated,
   low-traffic window.** Rollback fire-drill validated 2026-12-17 (~8 min
   to restore). Comparison battery vs the FP8 baseline quantifies quality
   delta before the operator commits.
4. **Phase-3 cutover** (both paths): router `qwen4` lane adds the oppy
   deployment (latency routing across the two variants or one variant).
5. *(Path A only; **superseded 2026-12-17** — sharing decommissioned)*
   **Shared-KV enablement:** the `lmcache`/`valkey` services are removed
   from both composes. Re-enabling now requires the operator to reverse
   that decision, restore the services from git history, and re-scope the
   readiness plan's R1–R4 + E0–E4 for the qwen4 era (block 2176, BLNHC,
   chunk 2176, FLUSHALL). Not planned.

## 7. Risk register

| Risk | Likelihood | Mitigation |
|---|---|---|
| oppy VRAM OOM even with auto-fit | medium (≈5.5 GiB headroom after weights) | seqs 8; MTP off; util 0.95+ (lmcache already removed — ~0.5 GiB freed 2026-12-17). **Outcome:** didn't trigger — the real constraint was KV headroom, solved by pinning max_model_len to 96K |
| oppy host-RAM OOM (19.1 GiB N-gram) | ~~medium~~ **realized, mis-scoped** | Not aggregate RAM (27 GiB was free) — a single 19.07 GiB `cuMemHostAlloc` exceeds this box's 16–18 GiB single-pin ceiling; swap could never have helped. Fixed by engram `disk_offload` (2026-12-17, commit 45bc0ab); table no longer host-resident |
| very long cold start | high | 3600 s timeout in recipe; schedule a window |
| qwen3.8 lane down during oppy window | certain (oppy preferred; spark 404s) | schedule/accept; no fallback exists today |
| spark NVFP4 unsupported on arm64/SM121 | unknown | probe (step 2); Path B fallback |
| spark quality regression FP8→NVFP4 | low–med | comparison battery; operator decides; Path B keeps FP8 |
| shared-KV garbling repeat | eliminated | services decommissioned 2026-12-17; safe-off latch kept on both engines |

## 8. LiteLLM router error (related open item, 2026-12-17)

- spark engine: **31/31 requests successful, 0 errors** since the qwen4
  redeploy (includes the direct-session traffic) — the model path is healthy.
- router process: alive, `/health` live+ready; the git qwen4 lane is
  intact; `cooldown_time` 30 s expired long ago.
- The authenticated router path cannot be exercised off-shannon (no master
  key on the workstation). If the error persists on a fresh retry, check
  on shannon: `docker logs core_litellm --tail 100`, and a curl of
  `/v1/models` + a minimal chat completion with the client key.
## 9. Addendum — 2026-12-18 crash loop: baseline VRAM drift broke the 96K fit at util 0.94

- **Symptom:** `oppy_vllm` crash-looped (880+ restarts) from the 2026-12-18
  17:57 boot onward, exit 1 at engine init: *"To serve at least one request
  with the model's max seq len (98304), 1.67 GiB KV cache is needed, which is
  larger than the available KV cache memory (1.37 GiB)"* at
  `gpu_memory_utilization=0.94`. Engine's own fallback estimate of the max
  window at 0.94 had dropped to ~71808.
- **Root cause:** the section-4 fit math was still correct, but the *baseline*
  shifted under it ~0.4 GiB: an unattended-upgrade installed NVIDIA driver
  **595.112.07** (from 595.99.02) on 2026-12-16, and resident **gdm/GNOME**
  (~356 MiB, gnome-shell) sits on the card. No leak or foreign GPU process;
  card otherwise idle. The 0.94 production value itself was a 2026-12-16
  workaround for the (since decommissioned) `oppy_lmcache` CUDA context — see
  compose comment history — and was never raised back after lmcache removal.
- **Fix:** `VLLM_GPU_MEMORY_UTILIZATION` 0.94 → **0.97** in the compose git-safe
  default + `.env.template` (2026-12-19). 0.97 → 30.4 GiB engine budget vs
  ~30.2 GiB free at boot (engine clamps to free), restoring ~1 GiB of KV
  headroom — 96K (1.67 GiB) fits with margin.
- **Rollback lever if 0.97 ever OOMs:** `VLLM_MAX_MODEL_LEN=71680` (the
  engine's own measured ceiling at the old 0.94 baseline) rather than lowering
  util back — the low baseline at commit-time makes a util drop the wrong
  direction now.
- **Standing hazard added:** driver/GNOME baseline drift on oppy is now a
  tracked failure mode — any driver upgrade can silently eat ~0.4 GiB of KV
  headroom. Re-check `Available KV cache memory` in the boot log after any
  driver change.
