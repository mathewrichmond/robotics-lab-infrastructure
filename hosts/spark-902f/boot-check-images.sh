#!/usr/bin/env bash
# =============================================================================
# boot-check-images.sh — pre-flight guard for spark-stack.service
# -----------------------------------------------------------------------------
# Fails FAST if any default-profile compose image is missing locally.
#
# Why this exists (2026-09-22 hard-reboot incident):
#   A stale .env image pin (open-webui v1.7.9 / openhands v0.21.3 — both
#   "manifest unknown" upstream) made `docker compose up -d` at boot try to
#   PULL. Compose stops+recreates services whose config changed BEFORE it
#   pulls — so open-webui/openhands were stopped, the pull then failed, and
#   the stack came up half-dead with the unit marked failed and no retry.
#
# With every pinned tag present locally, `docker compose up -d` needs no
# network at all (compose only pulls for references it can't find locally),
# making boot recovery offline-safe. This script turns that invariant into
# an explicit, loudly-failing preflight instead of a silent mid-flight pull.
#
# Profile-gated services (triton) are NOT checked — `docker compose config`
# without --profile only lists default-profile services, and the triton image
# (amd64-only) is never pulled on this arm64 host.
# =============================================================================
set -u
cd "$(dirname "$0")"

missing=0
while IFS= read -r img; do
    [ -n "$img" ] || continue
    if ! docker image inspect "$img" >/dev/null 2>&1; then
        echo "spark-stack: image NOT present locally: $img" >&2
        missing=1
    fi
done < <(docker compose config --images 2>/dev/null)

if [ "$missing" -ne 0 ]; then
    echo "spark-stack: ABORTING before touching containers — fix the image pin in .env" >&2
    echo "spark-stack: (see hosts/spark-902f/SETUP.md 'VLLM image pin' / IMAGE OVERRIDES)" >&2
    echo "spark-stack: or pull the missing images manually, then: systemctl restart spark-stack.service" >&2
    exit 1
fi

echo "spark-stack: all $(docker compose config --images | wc -l) default-profile images present locally — offline-safe boot OK"
exit 0
