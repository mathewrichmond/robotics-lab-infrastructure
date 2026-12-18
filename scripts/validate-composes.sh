#!/usr/bin/env bash
# =============================================================================
# validate-composes.sh — CI compose validation (runs on the PR/host, not on a node)
# -----------------------------------------------------------------------------
# Validates every compose file in the repo with `docker compose config`, which
# catches YAML errors, bad interpolation, unknown top-level keys, volume/port
# shape problems — everything the deploy would hit at parse time.
#
# Two hurdles when validating host composes off-node:
#   1. D3 env_file paths (/var/lab/gitops/<host>.env) only exist on the node /
#      gateway. We rewrite them to a stub env file for the validation run —
#      compose config only needs the file to EXIST, and every ${VAR} the
#      composes use carries a git-safe default (D3), so the stub carries no
#      real values.
#   2. Relative bind sources (./file) resolve against the compose file's dir;
#      we validate in-place so repo-relative binds resolve correctly.
#
# Usage: ./scripts/validate-composes.sh          # from anywhere; paths resolved
# Env:   COMPOSE_STUB_DIR — where to write the stub env (default: mktemp -d)
# Exit:  0 = all composes valid, 1 = at least one failed (message per failure)
# =============================================================================
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

STUB_DIR="${COMPOSE_STUB_DIR:-$(mktemp -d)}"
STUB_ENV="$STUB_DIR/ci-stub.env"
# A syntactically valid env file with no real secrets.
printf '# CI validation stub — no real values\nCI_VALIDATION_STUB=1\n' > "$STUB_ENV"

fail=0
shopt -s nullglob
for f in hosts/*/docker-compose.yml hosts/*/agent-compose.yml; do
    [ -f "$f" ] || continue
    probe="$f"
    # Rewrite node-only env_file paths to the stub so off-node validation works.
    if grep -q '/var/lab/gitops/.*\.env' "$f"; then
        probe="$STUB_DIR/$(basename "$(dirname "$f")")-$(basename "$f")"
        sed -E "s#/var/lab/gitops/[A-Za-z0-9._-]+\.env#$STUB_ENV#g" "$f" > "$probe"
    fi
    if err=$(docker compose -f "$probe" config 2>&1 >/dev/null); then
        echo "OK   $f"
    else
        echo "FAIL $f"
        echo "$err" | tail -3 | sed 's/^/     /'
        fail=1
    fi
done

if [ "$fail" -ne 0 ]; then
    echo "::error::compose validation failed — fix the files above before merging"
fi
exit "$fail"