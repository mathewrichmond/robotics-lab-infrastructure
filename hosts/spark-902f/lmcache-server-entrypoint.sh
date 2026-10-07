#!/bin/bash
# =============================================================================
# lmcache-server-entrypoint.sh — run the LMCache MP `lmcache server` CLI with
# the SAME lmcache version as the engines' connector clients.
# -----------------------------------------------------------------------------
# Why this exists:
#   The vllm image ships lmcache 0.5.4, but the engines run 0.5.5 (upgraded
#   by vllm-entrypoint.sh when the connector is enabled). A 0.5.5 CLIENT +
#   0.5.4 SERVER is incompatible on the register path: the 0.5.4 server's IPC
#   wrapper cannot map the KV-cache handles the 0.5.5 client sends
#   ("CUDA error: mapping of buffer object failed" in the server log), so the
#   engine's register_kv_caches times out after 300s and EngineCore crashes
#   (verified 2026-10-07). Server and client must therefore run the same
#   lmcache version — this entrypoint upgrades the server to
#   ${LMCACHE_VERSION:-0.5.5} with the same --no-deps guard as
#   vllm-entrypoint.sh (the image already ships every runtime dependency; a
#   full-deps install would clobber the pinned torch/CUDA wheels), then exec's
#   the CLI with the service's command args (`server --host 0.0.0.0 ...`).
# =============================================================================

set -euo pipefail

LMCACHE_VERSION="${LMCACHE_VERSION:-0.5.5}"

if ! python3 -c "import lmcache,sys; sys.exit(0 if lmcache.__version__=='${LMCACHE_VERSION}' else 1)" 2>/dev/null; then
    echo "[lmcache-server-entrypoint] upgrading lmcache to ${LMCACHE_VERSION} (--no-deps; image ships the runtime deps)..." >&2
    pip install --no-cache-dir --no-deps "lmcache==${LMCACHE_VERSION}"
fi

echo "[lmcache-server-entrypoint] running lmcache $(python3 -c 'import lmcache; print(lmcache.__version__)' 2>/dev/null || echo '?') server: $*" >&2
exec /usr/local/bin/lmcache "$@"
