#!/bin/bash
# =============================================================================
# lmcache-server-entrypoint.sh — run the LMCache MP `lmcache server` CLI with
# the SAME lmcache version as the engines' connector clients.
# -----------------------------------------------------------------------------
# OPPY COPY of hosts/spark-902f/lmcache-server-entrypoint.sh — keep in sync.
# -----------------------------------------------------------------------------
# Why this exists:
#   The vllm image ships lmcache 0.5.4, which is not wire-compatible with
#   0.5.5 on the MP request enum (0.5.4's RequestType assigns
#   GET_EXPERIMENTAL=40; the 0.5.5 server's enum ends at 33 and dies its
#   MQ thread with "Invalid enum value 40" on a 0.5.4 client request —
#   verified 2026-10-07). This entrypoint upgrades the server to
#   ${LMCACHE_VERSION:-0.5.5} with the same --no-deps guard as
#   vllm-entrypoint.sh (the image already ships every runtime dependency; a
#   full-deps install would clobber the pinned torch/CUDA wheels), then
#   exec's the CLI with the service's command args
#   (`server --host 0.0.0.0 ... --isolated-ipc ...`).
#
#   `--isolated-ipc` is passed by the compose command (NOT here) because it
#   is a server CLI flag, and the L2/IPC knobs stay reviewable in compose.
# =============================================================================

set -euo pipefail

LMCACHE_VERSION="${LMCACHE_VERSION:-0.5.5}"

if ! python3 -c "import lmcache,sys; sys.exit(0 if lmcache.__version__=='${LMCACHE_VERSION}' else 1)" 2>/dev/null; then
    echo "[lmcache-server-entrypoint] upgrading lmcache to ${LMCACHE_VERSION} (--no-deps; image ships the runtime deps)..." >&2
    pip install --no-cache-dir --no-deps "lmcache==${LMCACHE_VERSION}"
fi

echo "[lmcache-server-entrypoint] running lmcache $(python3 -c 'import lmcache; print(lmcache.__version__)' 2>/dev/null || echo '?') server: $*" >&2
exec /usr/local/bin/lmcache "$@"
