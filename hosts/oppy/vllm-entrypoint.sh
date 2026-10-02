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

exec vllm serve \
    "${MODELS[@]}" \
    "${SERVED_ARGS[@]}" \
    "${BACKEND_ARGS[@]}" \
    "${SPEC_ARGS[@]}" \
    --max-model-len "${VLLM_MAX_MODEL_LEN:-32768}" \
    --gpu-memory-utilization "${VLLM_GPU_MEMORY_UTILIZATION:-0.85}" \
    --kv-cache-dtype "${VLLM_KV_CACHE_DTYPE:-auto}" \
    --enable-auto-tool-choice \
    --tool-call-parser "${VLLM_TOOL_PARSER:-qwen3_xml}" \
    --reasoning-parser "${VLLM_REASONING_PARSER:-qwen3}" \
    --tensor-parallel-size 1 \
    --trust-remote-code \
    --port 8000 \
    --host 0.0.0.0
