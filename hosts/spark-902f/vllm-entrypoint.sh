#!/bin/bash
# =============================================================================
# vllm-entrypoint.sh — build a `vllm serve` invocation for one or more local
# weight directories on the NFS model-mgr mount (/models in-container).
# -----------------------------------------------------------------------------
# Why this exists instead of a plain compose command:
#   1. Local-path serving — passing an ABSOLUTE PATH (not "org/name") means
#      vLLM never touches huggingface.co, so bring-up works fully offline and
#      weights are always exactly what Fermi's dispatcher file-dropped to NFS.
#   2. Multi-model ready — every <name>/<version> dir found under /models is
#      served by ONE engine process; vLLM's continuous-batching scheduler then
#      shares the KV-cache pool across all models' requests fairly, which is
#      the design goal for many agents hitting a few models concurrently.
#   3. Stable client names — --served-model-name maps each versioned path back
#      to its bare model name (qwen3.8) so agent configs don't churn when new
#      weight versions land on the NAS.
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

add_model() {   # $1 = logical name (may be a plain name or an explicit relative/absolute path)
    local name="$1" resolved served=""
    if [[ "$name" == /* ]]; then
        resolved="$name"                       # already absolute: use verbatim
        served="${SERVED_NAMES:-${name##*/}}"  # last path component as fallback label
    else
        resolved="$(resolve_model_dir "$name")" || true
        [ -n "${resolved}" ] || { echo "[vllm-entrypoint] ERROR: no weight dir found for '${name}' under ${WEIGHTS_ROOT} — pull HF safetensors into Fermi's model-mgr export first." >&2; exit 1; }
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

# ⚠ GB10/sm_120 WORKAROUND (v0.29.0-cu129 line): the CUTLASS W8A8-FP8 block-scaled GEMM path
#   crashes during profile_run with "cutlass_gemm_caller ... Error Internal" on this model arch —
#   and it is NOT a torch.compile issue: --enforce-eager still routes through CutlassFp8BlockScaledMMKernel,
#   so eager alone does not fix it (verified 2026-09-20). The real bypass is forcing a different
#   FP8-GEMM backend via --linear-backend; b12x = NVIDIA's native cuBLASLt SM12x (Blackwell) kernels.
#   Set VLLM_LINEAR_BACKEND=auto to re-test the default selection once a fixed image lands.
BACKEND_ARGS=(--linear-backend "${VLLM_LINEAR_BACKEND:-b12x}")

# Optional native MTP speculative decoding (perf audit 2026-09-25): the Qwen3.5
# family ships mtp_num_hidden_layers=1 in the checkpoint, and vLLM v0.29.0 has
# `qwen3_5_mtp` registered as a speculative method — the MTP module is loaded
# from the TARGET checkpoint, no separate draft model needed. Expected ~1.3-1.7x
# decode throughput. Empty (unset) = disabled.
SPEC_ARGS=()
if [ -n "${VLLM_SPECULATIVE_CONFIG:-}" ]; then
    SPEC_ARGS+=(--speculative-config "${VLLM_SPECULATIVE_CONFIG}")
fi

# --- Free-form pass-through for model-specific flags (qwen4 era, 2026-12-16) -
# VLLM_EXTRA_ARGS = space-separated extra `vllm serve` flags, e.g. qwen4 on
# GB10: "--enable-prefix-caching --disable-flashinfer-autotune
#  --attention-config.indexer_kv_dtype fp8" (see compose env + docs/
# model-update-runbook.md "qwen4 engine notes"). Empty = disabled. Appended
# after the fixed flags so host env can override when needed.
EXTRA_ARGS=()
if [ -n "${VLLM_EXTRA_ARGS:-}" ]; then
    read -ra EXTRA_ARGS <<< "$VLLM_EXTRA_ARGS"
fi
EXTRA_ARGS_EXPANDED=()
if [ ${#EXTRA_ARGS[@]} -gt 0 ]; then EXTRA_ARGS_EXPANDED=("${EXTRA_ARGS[@]}"); fi

# --- Cross-node shared KV cache over the 100G DAC (LMCache MP server) -------
# When VLLM_KV_TRANSFER_CONFIG is set (docker-compose.yml), this engine joins
# the lab's shared prefix-KV cache: prefix-KV blocks it stores are published to
# the shared LMCache server (spark-902f, published on the DAC IP) and it
# fetches blocks published by the peer node, so a conversation routed from one
# node to the other does not pay full prefill. MUST be the MP connector: it
# declares HMA support, which this GDN hybrid-attention model requires at
# engine startup (the plain LMCacheConnectorV1 crashes with "Failed to promote
# local KV cache specs").
#
# LMCache version: the aarch64 vllm image ships lmcache 0.5.4, whose hybrid-model
# KV-layout detection imports a vLLM symbol (get_kv_cache_layout) that no longer
# exists in vLLM 0.29.0, so the GDN hybrid model crash-loops at register_kv_caches
# with "Unsupported kv_layout: none". 0.5.5 (the version oppy ships) uses the
# current vLLM layout API, so when the connector is enabled we upgrade to
# ${LMCACHE_VERSION:-0.5.5}. --no-deps: the image already ships every runtime
# dependency, and a full-deps install would upgrade the pinned torch/CUDA wheels
# and break the image (verified 2026-10-07).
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
    "${SERVED_ARGS[@]}" \
    "${BACKEND_ARGS[@]}" \
    "${SPEC_ARGS[@]}" \
    "${EXTRA_ARGS_EXPANDED[@]}" \
    "${KV_ARGS_EXPANDED[@]}" \
    --max-model-len "${VLLM_MAX_MODEL_LEN:-262144}" \
    --gpu-memory-utilization "${VLLM_GPU_MEMORY_UTILIZATION:-0.78}" \
    --kv-cache-dtype "${VLLM_KV_CACHE_DTYPE:-auto}" \
    --enable-auto-tool-choice \
    --tool-call-parser "${VLLM_TOOL_PARSER:-qwen3_xml}" \
    --reasoning-parser "${VLLM_REASONING_PARSER:-qwen3}" \
    --tensor-parallel-size 1 \
    --trust-remote-code \
    --port 8000 \
    --host 0.0.0.0
