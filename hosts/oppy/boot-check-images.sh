#!/usr/bin/env bash
# =============================================================================
# boot-check-images.sh — pre-flight guard for oppy-stack.service
# -----------------------------------------------------------------------------
# Fails FAST if any default-profile compose image is missing locally, so boot
# never attempts a pull that would stop+recreate services mid-flight and leave
# the stack half-dead (same incident class that motivated spark's guard).
#
# Every pinned tag must exist locally (pull them in a network-connected window
# first — oppy DOES have internet egress, unlike spark). Profile-gated services
# (a2000, router) are NOT checked: `docker compose config` without --profile
# only lists default-profile services.
# =============================================================================
set -u
cd "$(dirname "$0")"

missing=0
while IFS= read -r img; do
    [ -n "$img" ] || continue
    if ! docker image inspect "$img" >/dev/null 2>&1; then
        echo "oppy-stack: image NOT present locally: $img" >&2
        missing=1
    fi
done < <(docker compose config --images 2>/dev/null)

if [ "$missing" -ne 0 ]; then
    echo "oppy-stack: ABORTING before touching containers — fix the image pin in .env" >&2
    echo "oppy-stack: (see hosts/oppy/SETUP.md / .env.template IMAGE OVERRIDES)" >&2
    echo "oppy-stack: or pull the missing images manually, then: systemctl restart oppy-stack.service" >&2
    exit 1
fi

echo "oppy-stack: all $(docker compose config --images | wc -l) default-profile images present locally — offline-safe boot OK"
exit 0
