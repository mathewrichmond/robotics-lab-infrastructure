#!/usr/bin/env bash
# =============================================================================
# ci-node-mode.sh — query/set a node's deployment mode (peg-model v2)
# -----------------------------------------------------------------------------
# The deployment mode of a node lives in deployments/pegs.env on main:
#
#   NODE=main          the node deploys from refs/heads/main at trigger time
#                      (default — merging to main still deploys NOTHING; only
#                      an explicit promote/rollback picks main up)
#   NODE=<full-sha>    the node is PINNED: it deploys that exact sha (a
#                      rollback/recovery override)
#
# Reading the mode needs no checkout (queries origin/main directly); setting
# one must run from a checkout with push access to main.
#
# Usage:
#   scripts/ci-node-mode.sh <node>                       # show mode (origin/main)
#   scripts/ci-node-mode.sh --all                        # show all nodes
#   scripts/ci-node-mode.sh <node> --pin <sha>          # pin node at <sha> + deploy
#   scripts/ci-node-mode.sh <node> --mode main          # unpin: follow main + deploy
#   scripts/ci-node-mode.sh <node> --mode main --no-deploy   # record only
#
# --pin is equivalent to `scripts/ci-promote.sh <node> <sha>` (which pins);
# --mode main clears the pin so the next promote deploys the main tip.
#
# Env: GATEWAY_ENV as in ci-redeploy.sh (Portainer creds, when deploying).
# Exit: 0 = ok, 1 = failure.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
NODES="spark fermi oppy shannon"

log() { echo "[mode] $*"; }
die() { log "ERROR: $*"; exit 1; }

usage() { sed -n '2,30p' "$0"; }

read_mode_from_origin() { # node -> value on origin/main (empty when unset)
    local node="$1"
    git -C "$REPO_ROOT" fetch -q origin main 2>/dev/null || true
    git -C "$REPO_ROOT" show origin/main:deployments/pegs.env 2>/dev/null \
        | { grep -E "^${node}=" || true; } | cut -d= -f2 | tr -d '[:space:]' || true
}

if [[ "${1:-}" == "--all" ]]; then
    command -v git >/dev/null || die "git required"
    for n in $NODES; do
        v="$(read_mode_from_origin "$n")"
        echo "$n=${v:-<unset>}"
    done
    exit 0
fi

[[ -n "${1:-}" ]] || { usage; exit 2; }
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
NODE="$1"; shift
found=0
for n in $NODES; do [[ "$n" == "$NODE" ]] && found=1; done
[[ "$found" == "1" ]] || die "unknown node '$NODE' ($NODES)"

# --- read-only mode (no flags): show current mode from origin/main -----------
if [[ $# -eq 0 ]]; then
    v="$(read_mode_from_origin "$NODE")"
    if [[ -z "$v" ]]; then
        log "$NODE=<unset> — no mode recorded on origin/main"
    elif [[ "$v" == "main" ]]; then
        log "$NODE=main (follows main at deploy time)"
    elif [[ "$v" == refs/heads/main ]]; then
        log "$NODE=main (recorded as refs/heads/main)"
    else
        log "$NODE=$v (PINNED)"
    fi
    exit 0
fi

# --- set mode (needs a checkout) ----------------------------------------------
[[ -d "$REPO_ROOT/.git" ]] || die "must run from a checkout of this repo to change modes"
cd "$REPO_ROOT"
git remote get-url origin >/dev/null 2>&1 || die "no origin remote"

NEW=""   # value to record in pegs.env: "main" or a full sha
DEPLOY=1
while [ $# -gt 0 ]; do
  case "$1" in
    --pin)
      [[ -n "${2:-}" ]] || die "--pin needs a sha"
      NEW="$(git rev-parse --verify --quiet "${2}^{commit}")" || die "'$2' is not a known commit"
      shift 2 ;;
    --mode)
      [[ "${2:-}" == "main" ]] || die "--mode only supports 'main' (unpin; use --pin <sha> to pin)"
      NEW="main"; shift 2 ;;
    --no-deploy) DEPLOY=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done
[[ -n "$NEW" ]] || die "nothing to set — pass --pin <sha> or --mode main"

if [[ "$DEPLOY" == "1" ]]; then
  if [[ "$NEW" == "main" ]]; then
    # Unpin: the node follows main. Record it and redeploy the current main tip
    # so the running state converges with the mode (promote resolves main at
    # deploy time, so just delegate).
    log "unpinning $NODE -> mode=main"
    exec bash "$SCRIPT_DIR/ci-promote.sh" "$NODE" refs/heads/main
  else
    log "pinning $NODE -> $NEW"
    exec bash "$SCRIPT_DIR/ci-promote.sh" "$NODE" "$NEW"
  fi
fi

# --no-deploy: record only, via ci-promote.sh --no-deploy (pin case) or a
# direct edit (unpin case — ci-promote.sh always resolves a sha).
if [[ "$NEW" != "main" ]]; then
  exec bash "$SCRIPT_DIR/ci-promote.sh" "$NODE" "$NEW" --no-deploy
fi

git fetch -q origin || die "git fetch origin failed"
tmp="$(mktemp)"
if grep -qE "^${NODE}=" deployments/pegs.env 2>/dev/null; then
  sed "s|^${NODE}=.*|${NODE}=${NEW}|" deployments/pegs.env >"$tmp"
else
  cat deployments/pegs.env >"$tmp" 2>/dev/null || true
  echo "${NODE}=${NEW}" >>"$tmp"
fi
mv "$tmp" deployments/pegs.env
git config user.name  "$(git config user.name  || echo lab-ci)"
git config user.email "$(git config user.email || echo ci@robotics-lab.local)"
git add deployments/pegs.env
if git diff --cached --quiet deployments/pegs.env; then
  log "mode already ${NODE}=${NEW}"
else
  git commit -q -m "chore(ci): set ${NODE} mode to ${NEW}" || die "commit failed"
  git push -q origin HEAD:main || die "failed to push mode record to main"
  log "recorded ${NODE}=${NEW} on main ($(git rev-parse --short HEAD))"
fi
