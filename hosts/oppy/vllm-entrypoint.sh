#!/bin/bash
# =============================================================================
# vllm-entrypoint.sh — build a `vllm serve` invocation for one or more local
# weight directories on the NFS model-mgr mount (/models in-container).
# -----------------------------------------------------------------------------
# Identical to spark-902f's entrypoint (arch-agnostic):
#   1. Local-path serving — passing an ABSOLUTE PATH (not "org/name") means
#      vLLM never touches huggingface.co, so bring-up works fully offline and
#      weights are always exactly what Fermi's dispatcher file-dropped to NFS.
#   2. Multi-model ready — every <name>/<version> dir found under /models is
#      served by ONE engine process; vLLM's continuous-batching scheduler then
#      shares the KV-cache pool across all models' requests fairly.
#   3. Stable client names — --served-model-name maps each versioned path back
#      to its bare model name so agent configs don't churn when new weight
#      versions land on the NAS.
#   4. Multi-root scan (oppy, 2026-10-05) — VLLM_WEIGHTS_PATH may now be a
#      COLON-SEPARATED list of scan roots (first match wins). Oppy ships two:
#      /models-local (local NVMe — the NVFP4 5090 checkpoint that fits the full
#      256K context) and /models (Fermi NFS — the FP8 checkpoint, which does NOT
#      fit 256K in 32 GB; see SETUP.md "vLLM sizing").
#
# The RTX 5090 (sm_120) and A2000 (sm_86) are the SAME vLLM line as spark's
# GB10 (v0.29.0); only the linear-backend default differs per GPU and that is
# injected via VLLM_LINEAR_BACKEND from the compose `environment:` block.
# =============================================================================

set -euo pipefail

WEIGHTS_ROOT="${VLLM_WEIGHTS_PATH:-/models}"
PRIMARY_MODEL="${VLLM_MODEL_NAME:-qwen3.8}"
SERVED_NAMES="${VLLM_SERVED_NAMES:-${VLLM_SERVED_MODEL_NAME:-}}"

echo "[vllm-entrypoint] scanning ${WEIGHTS_ROOT} for local weight dirs..." >&2

resolve_model_dir() {
    # $1 = logical model name (e.g. "qwen3.8") -> absolute path of a dir that
    # contains config.json, preferring the newest <name>/<version> subdir and
    # falling back to /models/<name>/ itself if it is already a repo root.
    local base="$1"
    local candidates=() d v latest=""
    [ -d "${WEIGHTS_ROOT}/${base}" ] || return 0   # not found; caller reports
    if [ -f "${WEIGHTS_ROOT}/${base}/config.json" ]; then
        echo "${WEIGHTS_ROOT}/${base}"; return 0
    fi
    for d in "${WEIGHTS_ROOT}/${base}"/*/; do
        [ -f "${d%/}/config.json" ] && candidates+=("$d")
    done
    if [ ${#candidates[@]} -gt 0 ]; then
        latest=$(printf '%s\n' "${candidates[@]}" | sort -V | tail -1)
        echo "$latest"
    else
        # No versioned subdir with config.json — point at the base dir anyway so
        # vLLM's own error message names the exact path we tried.
        echo "${WEIGHTS_ROOT}/${base}"
    fi
}

declare -a MODELS=() SERVED_ARGS=()

# VLLM_WEIGHTS_PATH is a colon-separated list of scan roots (first match wins).
# A single path (no colon) keeps working exactly as before, so spark's identical
# entrypoint behavior is preserved when only one root is configured.
ROOTS=()
IFS=':' read -ra ROOTS <<< "$WEIGHTS_ROOT"

resolve_model_any_root() {   # $1 = logical name -> first match across ROOTS
    local name="$1" root resolved
    for root in "${ROOTS[@]}"; do
        [ -n "$root" ] || continue
        resolved="$(WEIGHTS_ROOT="$root" resolve_model_dir "$name")" || true
        if [ -n "$resolved" ] && [ -f "${resolved%/}/config.json" ]; then
            echo "$resolved"; return 0
        fi
    done
    return 1
}

add_model() {   # $1 = logical name (may be a plain name or an explicit relative/absolute path)
    local name="$1" resolved served=""
    if [[ "$name" == /* ]]; then
        resolved="$name"                       # already absolute: use verbatim
        served="${SERVED_NAMES:-${name##*/}}"  # last path component as fallback label
    else
        resolved="$(resolve_model_any_root "$name")" || { echo "[vllm-entrypoint] ERROR: no weight dir with config.json found for '${name}' under any of: ${ROOTS[*]} — pull HF safetensors into a weights root first (Fermi's model-mgr export and/or /opt/oppy-models on oppy)." >&2; exit 1; }
        served="${SERVED_NAMES:-$name}"
    fi
    MODELS+=("$resolved")
    SERVED_ARGS+=(--served-model-name "$served")
    echo "[vllm-entrypoint] serving '$served' from $resolved" >&2
}

# Primary model (compose default) + any comma-separated extras.
add_model "$PRIMARY_MODEL"
if [ -n "${VLLM_EXTRA_MODELS:-}" ]; then
    IFS=',' read -ra extra <<< "$VLLM_EXTRA_MODELS"
    for m in "${extra[@]}"; do add_model "$(echo "$m" | xargs)"; done
fi

# Linear backend is fully env-driven (VLLM_LINEAR_BACKEND, injected by compose):
#   - RTX 5090 (sm_120): `triton` by default — the CUTLASS W8A8-FP8 block-scaled
#     GEMM path crash-observed on spark's GB10 (also sm_120); `auto` once proven clean.
#   - A2000 (sm_86): `auto` is fine (Ampere, no sm_120 CUTLASS FP8 bug).
BACKEND_ARGS=(--linear-backend "${VLLM_LINEAR_BACKEND:-auto}")

# Optional native MTP speculative decoding (the Qwen3.5 family ships
# mtp_num_hidden_layers=1; vLLM v0.29.0 registers `qwen3_5_mtp`). Empty = disabled.
SPEC_ARGS=()
if [ -n "${VLLM_SPECULATIVE_CONFIG:-}" ]; then
    SPEC_ARGS+=(--speculative-config "${VLLM_SPECULATIVE_CONFIG}")
fi

# --- Free-form pass-through for model-specific flags (qwen4 era, 2026-12-17;
# ported verbatim from spark-902f's entrypoint) ------------------------------
# VLLM_EXTRA_ARGS = space-separated extra `vllm serve` flags, e.g. qwen4 on
# the 5090: "--enable-prefix-caching --disable-flashinfer-autotune
#  --attention-config.indexer_kv_dtype fp8" (see compose env + docs/
# model-update-runbook.md "qwen4 engine notes"). Empty = disabled. Appended
# after the fixed flags so host env can override when needed.
EXTRA_ARGS=()
if [ -n "${VLLM_EXTRA_ARGS:-}" ]; then
    read -ra EXTRA_ARGS <<< "$VLLM_EXTRA_ARGS"
fi
# Optional --engram-config JSON (qwen4 PLE/n-gram table placement). Separate
# env because the JSON braces would break compose ${:-} interpolation; it is
# appended to EXTRA_ARGS as ONE space-free argv word. oppy 2026-12-17: the
# cpu_offload default pins the whole 19.07 GiB table in ONE cuMemHostAlloc,
# which this box cannot do (single-allocation pin ceiling measured between
# 16 and 18 GiB; chunked pinning to 24 GiB works) → disk_offload instead.
if [ -n "${VLLM_ENGRAM_CONFIG:-}" ]; then
    EXTRA_ARGS+=(--engram-config "${VLLM_ENGRAM_CONFIG}")
fi
EXTRA_ARGS_EXPANDED=()
if [ ${#EXTRA_ARGS[@]} -gt 0 ]; then EXTRA_ARGS_EXPANDED=("${EXTRA_ARGS[@]}"); fi

# Optional weight offload to host RAM (32 GiB discrete-VRAM hosts like oppy):
# when weights + KV cache don't fit together, shed N GiB of weights to system
# memory. Empty = disabled (spark's 121 GiB GB10 never needs it).
CPU_OFFLOAD_ARGS=()
if [ -n "${VLLM_CPU_OFFLOAD_GB:-}" ]; then
    CPU_OFFLOAD_ARGS+=(--cpu-offload-gb "${VLLM_CPU_OFFLOAD_GB}")
fi

# Explicit quantization method. oppy's NVFP4 5090 checkpoint needs `modelopt`
# (2026-10-05). Empty = vLLM's auto-detect (spark's FP8 path, unchanged).
QUANT_ARGS=()
if [ -n "${VLLM_QUANTIZATION:-}" ]; then
    QUANT_ARGS+=(--quantization "${VLLM_QUANTIZATION}")
fi

# Cap on concurrent sequences. CRITICAL for hybrid attn+SSM models (qwen3.5/3.8
# family): the linear-attention state buffer is ~0.05 GiB PER SEQUENCE, so the
# default max_num_seqs=256 reserves ~12 GiB and OOMs a 32 GB card at startup
# (measured on oppy: 77 crash-loops). 16 matches the published 5090 config.
SEQS_ARGS=()
if [ -n "${VLLM_MAX_NUM_SEQS:-}" ]; then
    SEQS_ARGS+=(--max-num-seqs "${VLLM_MAX_NUM_SEQS}")
fi

# --max-model-len ONLY when set (qwen4 auto-fit, 2026-12-17): an empty
# VLLM_MAX_MODEL_LEN omits the flag entirely and the engine fits the largest
# window to the KV headroom left after loading weights (the `--max-model-len
# auto` log line at boot is authoritative). qwen4 on oppy ships it unset
# (26.38 GB NVFP4 weights leave ≈5.5 GiB for KV); pinned values like qwen3.8's
# 262144 still pass through unchanged.
MAXLEN_ARGS=()
if [ -n "${VLLM_MAX_MODEL_LEN:-}" ]; then
    MAXLEN_ARGS+=(--max-model-len "${VLLM_MAX_MODEL_LEN}")
fi
MAXLEN_ARGS_EXPANDED=()
if [ ${#MAXLEN_ARGS[@]} -gt 0 ]; then MAXLEN_ARGS_EXPANDED=("${MAXLEN_ARGS[@]}"); fi

# Bash <4.4 + `set -u` treats `"${EMPTY_ARR[@]}"` as unbound — guard every
# optional arg list (SERVED_ARGS can legitimately be empty).
SERVED_ARGS_EXPANDED=()
if [ ${#SERVED_ARGS[@]} -gt 0 ]; then SERVED_ARGS_EXPANDED=("${SERVED_ARGS[@]}"); fi

# --- Cross-node shared KV cache over the 100G DAC (LMCache MP server) -------
# When VLLM_KV_TRANSFER_CONFIG is set (docker-compose.yml), this engine joins
# the lab's shared prefix-KV cache: prefix-KV blocks it stores are published to
# the shared LMCache server on spark-902f (published on the DAC IP .164:5555)
# and it fetches blocks published by the peer node, so a conversation routed
# from one node to the other does not pay full prefill. The
# LMCacheMPConnector is bundled in vLLM 0.29.0. The image's bundled lmcache
# build is wire-incompatible with spark's server (its RequestType enum assigns
# GET_EXPERIMENTAL=40, which the server rejects), so the guarded install below
# pins both sides to ${LMCACHE_VERSION:-0.5.5}. Use --no-deps: a full-deps
# install would upgrade the pinned torch/CUDA wheels and break the image.
# MUST be the MP connector:
# it declares HMA support, which this GDN hybrid-attention model requires at
# engine startup (the plain LMCacheConnectorV1 crash-loops with "Failed to
# promote local KV cache specs").
KV_ARGS=()
if [ -n "${VLLM_KV_TRANSFER_CONFIG:-}" ]; then
    if ! python3 -c "import lmcache,sys; sys.exit(0 if lmcache.__version__=='${LMCACHE_VERSION:-0.5.5}' else 1)" 2>/dev/null; then
        echo "[vllm-entrypoint] upgrading lmcache to ${LMCACHE_VERSION:-0.5.5} (--no-deps; image ships the runtime deps)..." >&2
        pip install --no-cache-dir --no-deps "lmcache==${LMCACHE_VERSION:-0.5.5}"
    fi
    KV_ARGS+=(--kv-transfer-config "${VLLM_KV_TRANSFER_CONFIG}")
fi
KV_ARGS_EXPANDED=()
if [ ${#KV_ARGS[@]} -gt 0 ]; then KV_ARGS_EXPANDED=("${KV_ARGS[@]}"); fi

exec vllm serve \
    "${MODELS[@]}" \
    "${SERVED_ARGS_EXPANDED[@]}" \
    "${BACKEND_ARGS[@]}" \
    "${QUANT_ARGS[@]}" \
    "${SPEC_ARGS[@]}" \
    "${SEQS_ARGS[@]}" \
    "${CPU_OFFLOAD_ARGS[@]}" \
    "${EXTRA_ARGS_EXPANDED[@]}" \
    "${KV_ARGS_EXPANDED[@]}" \
    "${MAXLEN_ARGS_EXPANDED[@]}" \
    --gpu-memory-utilization "${VLLM_GPU_MEMORY_UTILIZATION:-0.85}" \
    --kv-cache-dtype "${VLLM_KV_CACHE_DTYPE:-auto}" \
    --enable-auto-tool-choice \
    --tool-call-parser "${VLLM_TOOL_PARSER:-qwen3_xml}" \
    --reasoning-parser "${VLLM_REASONING_PARSER:-qwen3}" \
    --tensor-parallel-size 1 \
    --trust-remote-code \
    --port 8000 \
    --host 0.0.0.0
