# Model Release & Naming Scheme — lab inference nodes

> Adopted 2026-12-17. Governs how models are **named**, **tagged**, and
> **released** across the two vLLM inference nodes (spark-902f, oppy), which
> legitimately run *different variants of the same model family* because of
> their hardware (GB10/~121 GiB unified vs RTX 5090/32 GiB discrete).
> Operational process stays in [model-update-runbook.md](model-update-runbook.md);
> per-host fit constraints in [qwen4-oppy-fit-and-kv-compat.md](qwen4-oppy-fit-and-kv-compat.md).

## 1. The three name layers

| Layer | Where it lives | Rule | Current values |
|---|---|---|---|
| **Served id** (what vLLM advertises) | vLLM `--served-model-name` per node | Bare family name only. Never encode variant here — changing it requires an engine restart and breaks every client mid-rollout. | spark: `qwen4` · oppy: `qwen3.8` |
| **Public name** (what clients pick) | LiteLLM router `model_name` | Clients use the canonical family name for everything. One name, all nodes. | `qwen3.8`, `qwen4` |
| **Variant tag** (how variants are distinguished) | router `model_info` metadata + weight-dir name | Quantization/node/release live in *metadata*, not in client-visible names. | see §2 |

**Variant indication mechanism:** every hand-managed router deployment carries
`model_info` tags — `family`, `variant` (quantization, e.g. `fp8`, `nvfp4`),
`node` (`spark-902f` / `oppy`), `release` (weight release, e.g. `v2026-12`).
These are visible in `/v1/model/info` and the admin UI, so an operator can see
that `qwen4` on spark is FP8 `v2026-12` while the future `qwen4` on oppy will
be NVFP4 — without clients or the selector having to care.

## 2. Weight release naming (existing convention, formalized)

```
<family>/<quant>[-<hw>]-v<YYYY[-<MM>]>
```

- `quant` — weight quantization: `fp8`, `nvfp4`, `awq`, …
- `hw` (optional) — only when a quant is hardware-pinned: `nvfp4-rtx5090`
- `vYYYY[-MM]` — release stamp of that quantized build

Examples in use: `qwen4/fp8-v2026-12` (spark), `qwen3.8/nvfp4-rtx5090-v2026-10`
(oppy), staged `qwen4/nvfp4-v2026-12` (oppy, pending Phase 2/3).

A **release** is one commit on `main` carrying: the node compose change, the
router lane change (if any), and the runbook status-table update — per the
model-update runbook. Weights themselves travel via the fermi NAS (spark) or
the DAC relay script (oppy), byte-verified before the engine switch.

## 3. Public-name rules

1. **Canonical family name is the only name clients should use** (`qwen4`,
   `qwen3.8`, …). The router fans one name out to every node serving the
   family; latency-based routing picks the node.
2. **No profile/alias suffixes.** The old `qwen3.8-long` scheme (a second
   name pinned to the big-memory node) is retired 2026-12-17: no separate long
   model is hosted, and both engines serve 262K context, so the alias added
   selector clutter and zero capability. Long-context requests just use the
   family name; per-deployment `timeout` handles big requests.
3. **Pinned-variant names (`qwen4-fp8`, `qwen4-nvfp4`) are NOT created by
   default.** They exist only for determinism-sensitive use (benchmarks,
   byte-comparable outputs) and would be added as extra router deployments at
   most — never as a replacement for the canonical name.
4. **Retirement:** when the last node stops serving a family, its lane is
   deleted in the same commit that completes the migration (Phase-3 cutover
   retires the `qwen3.8` lane). No zombie lanes: a model name in the selector
   must always resolve on ≥1 healthy node.

## 4. Current state (2026-12-17, rollout window)

| Public name | Deployments | Effective behavior |
|---|---|---|
| `qwen3.8` | oppy (nvfp4, v2026-10) + spark (fp8, legacy) | rides oppy; spark entry 404s during rollout, absorbed by failover; lane retires at Phase-3 cutover |
| `qwen4` | spark (fp8, v2026-12) | spark only; oppy (nvfp4) joins at Phase-3 cutover |
| ~~`qwen3.8-long`~~ | — | **removed 2026-12-17** |

The 15-minute LaunchDaemon (`litellm-model-sync.py`) only *adds* auto entries
for served models the hand-managed section doesn't name — with `qwen3.8` and
`qwen4` both hand-managed, the generated block is empty and no legacy names
can reappear from it.