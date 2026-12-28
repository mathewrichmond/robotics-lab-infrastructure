#!/usr/bin/env bash
# =============================================================================
# ci-promote.sh — deploy a node at its mode (main) or a pinned/override sha
# -----------------------------------------------------------------------------
# Peg-model v2 (docs/ci-dag-deployment.md): merging to main deploys NOTHING.
# A promote is the only thing that moves code onto a host:
#
#   1. validate <sha> — resolve at DEPLOY TIME:
#        sha arg given (e.g. refs/heads/main)  -> that ref's commit, resolved
#                                                 against origin AFTER fetch
#        sha arg empty/omitted + node mode     -> main unless the node is
#            == main      (deploy time)          pinned; a pinned node deploys
#        sha arg empty/omitted + node mode     -> its recorded pin sha
#            == <sha>
#   2. repin refs/heads/deploy/<node> at <sha> (bookkeeping: the branch tip
#      records what the node last deployed; Portainer artifacts reference it)
#   3. update deployments/pegs.env: NODE=<sha> when an explicit sha was given
#      (pin), NODE=main when promoting a main-mode node
#   4. deploy: ci-redeploy.sh <node> (forced redeploy; handles the shannon
#      Vault unseal) — skipped with --no-deploy
#   5. probe: ci-postdeploy-tests.sh --node <node> — skipped with --no-deploy
#
# On a deploy/probe failure the peg is left AT THE NEW SHA (a failed promote
# should fail loud and visible, not silently roll back); use
# scripts/ci-rollback.sh <node> to move the peg back and redeploy.
#
# Usage (from a checkout of this repo with push access — the shannon-ci
# runner, shannon's gateway clone, or a workstation with gh auth):
#   scripts/ci-promote.sh <node> [<sha>] [flags]
#     node:    spark | fermi | oppy | shannon   (REQUIRED, first argument)
#     sha:     ref/commit to deploy (default: the node's mode — main unless
#              the node is pinned to a sha in deployments/pegs.env)
#   flags:
#     --dry-run     print the plan, change nothing
#     --no-deploy   repin + record the peg only (no redeploy, no probes)
#     --pin         record NODE=<sha> as the node's mode (pin), instead of
#                   leaving a main-mode node following main
#     --any-sha     allow a sha that is not an ancestor of origin/main
#
# Example: scripts/ci-promote.sh spark --dry-run
#
# Env: GATEWAY_ENV (default ~/gateway-stack/.env) for Portainer creds, as in
#      ci-redeploy.sh. Exit: 0 = promoted (+deployed when asked), 1 = failure.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GATEWAY_ENV="${GATEWAY_ENV:-$HOME/gateway-stack/.env}"
PEGS_FILE="$REPO_ROOT/deployments/pegs.env"

log() { echo "[promote] $*"; }
die() { log "ERROR: $*"; exit 1; }

command -v git >/dev/null || die "git required"
if [[ -z "${1:-}" ]]; then sed -n '2,40p' "$0"; exit 2; fi
case "${1:-}" in
  -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
esac

NODE="$1"; shift
# Optional positional sha; flags start with '-', so stop at the first flag.
# Empty means "the node's mode" (main unless pinned) — resolved after fetch.
SHA_ARG=""
if [[ $# -gt 0 && "${1:0:1}" != "-" ]]; then SHA_ARG="$1"; shift; fi

DRY_RUN=0; DO_DEPLOY=1; ANY_SHA=0; PIN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY_RUN=1 ;;
    --no-deploy) DO_DEPLOY=0 ;;
    --pin)       PIN=1 ;;
    --any-sha)   ANY_SHA=1 ;;
    -h|--help)   sed -n '2,40p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac; shift
done

case "$NODE" in spark|fermi|oppy|shannon) ;; *) die "unknown node '$NODE' (spark fermi oppy shannon)" ;; esac

# --- work inside a checkout ---------------------------------------------------
if [[ ! -d "$REPO_ROOT/.git" ]]; then
  die "$REPO_ROOT is not a git checkout — ci-promote.sh must run from one"
fi
cd "$REPO_ROOT"
git remote get-url origin >/dev/null 2>&1 || die "no origin remote"
git fetch -q origin || die "git fetch origin failed"

# --- current mode (pegs.env on main is the record of truth) ----------------------
# Read from origin/main, not the working tree: the caller's checkout may be
# stale, and the mode must reflect what's recorded centrally.
CURRENT_MODE=""
CURRENT_MODE="$(git show origin/main:deployments/pegs.env 2>/dev/null \
  | grep -E "^${NODE}=" | cut -d= -f2 | tr -d '[:space:]' || true)"

# --- resolve the target sha (deploy-time semantics) ------------------------------
# Precedence: explicit sha arg > --pin <sha> > node's mode.
RECORD_MODE=""   # what pegs.env will say for this node after the promote
if [[ -n "$SHA_ARG" ]]; then
  # Explicit ref/sha. "refs/heads/main" resolves against origin AFTER fetch,
  # so "deploy main" always means the tip at deploy time.
  TARGET_SHA="$(git rev-parse --verify --quiet "origin/${SHA_ARG#refs/heads/}^{commit}" 2>/dev/null || git rev-parse --verify --quiet "${SHA_ARG}^{commit}")" \
    || die "'$SHA_ARG' is not a known commit (fetch origin first?)"
  if [[ "$SHA_ARG" == "refs/heads/main" || "$SHA_ARG" == "main" ]]; then
    RECORD_MODE="main"
    [[ "$PIN" == "1" ]] && die "--pin is only valid without an explicit sha (a pin is a specific sha)"
  elif [[ "$PIN" == "1" ]]; then
    RECORD_MODE="$TARGET_SHA"
  fi
elif [[ "$PIN" == "1" ]]; then
  die "--pin needs a sha argument: ci-promote.sh $NODE <sha> --pin"
else
  # No sha: the node's mode decides.
  case "$CURRENT_MODE" in
    "")        die "node $NODE has no mode recorded in deployments/pegs.env — promote with an explicit sha first (or --any-sha to bootstrap)" ;;
    main|refs/heads/main)
      TARGET_SHA="$(git rev-parse --verify --quiet 'origin/main^{commit}')" \
        || die "cannot resolve origin/main"
      RECORD_MODE="main" ;;
    *)         # pinned: deploy the recorded pin
      TARGET_SHA="$(git rev-parse --verify --quiet "${CURRENT_MODE}^{commit}")" \
        || die "node $NODE is pinned at '${CURRENT_MODE}' which is not a known commit — unpin with: scripts/ci-node-mode.sh $NODE --mode main"
      RECORD_MODE="$TARGET_SHA" ;;
  esac
fi
SHORT="$(git rev-parse --short "$TARGET_SHA")"
RECORD_SHA="${RECORD_MODE:-$TARGET_SHA}"

if [[ "$ANY_SHA" == "0" ]]; then
  git merge-base --is-ancestor "$TARGET_SHA" origin/main \
    || die "$SHORT is not on origin/main — pass --any-sha to promote it anyway (rollbacks re-pin an older main ancestor, which IS on main)"
fi

log "node=$NODE target=$SHORT current-mode=${CURRENT_MODE:-<unset>} record=${RECORD_MODE:-$RECORD_SHA}"

# No-op check: same deployed sha AND mode already recorded.
if [[ -n "$CURRENT_MODE" && "$RECORD_SHA" == "$CURRENT_MODE" ]]; then
  log "peg already at $SHORT (mode unchanged)"
  if [[ "$DO_DEPLOY" == "0" ]]; then exit 0; fi
  # still redeploy/probe: operator asked to (re)deploy
fi

if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY-RUN: would repin refs/heads/deploy/$NODE -> $TARGET_SHA"
  log "DRY-RUN: would set ${NODE}=${RECORD_SHA} in deployments/pegs.env"
  [[ "$DO_DEPLOY" == "1" ]] && log "DRY-RUN: would run ci-redeploy.sh $NODE + ci-postdeploy-tests.sh --node $NODE"
  exit 0
fi

# --- repin the deploy branch ------------------------------------------------------
BRANCH="deploy/$NODE"
# Force-update the remote branch. deploy/* is unprotected by design: pegs move
# backwards on rollback, and history lives in pegs.env, not branch log.
git push -q --force origin "${TARGET_SHA}:refs/heads/$BRANCH" \
  || die "failed to repin refs/heads/$BRANCH at $SHORT"
log "repointed refs/heads/$BRANCH -> $SHORT"

# Verify the remote actually moved (guards credential-proxy weirdness).
REMOTE_SHA="$(git ls-remote origin "refs/heads/$BRANCH" | cut -f1)"
[[ "$REMOTE_SHA" == "$TARGET_SHA" ]] || die "refs/heads/$BRANCH is $REMOTE_SHA after push — expected $TARGET_SHA"

# --- record the peg ----------------------------------------------------------------
# Rewrite the node's line IN PLACE (append only when absent): keeping the line
# position stable means two concurrent promotes for different nodes touch
# disjoint regions of pegs.env, so rebase/push races stay mergeable.
mkdir -p "$REPO_ROOT/deployments"
# Sync with origin/main first (another promote may have pushed meanwhile) so
# the one-line record edit stays mergeable.
if ! git diff --quiet -- deployments/pegs.env 2>/dev/null || [[ -n "$(git status --porcelain -- deployments/pegs.env 2>/dev/null)" ]]; then
  die "local pegs.env has uncommitted changes — refusing to record over them"
fi
if [[ -f "$PEGS_FILE" ]]; then
  tmp="$(mktemp)"
  if grep -qE "^${NODE}=" "$PEGS_FILE"; then
    sed "s|^${NODE}=.*|${NODE}=${RECORD_SHA}|" "$PEGS_FILE" >"$tmp"
  else
    cat "$PEGS_FILE" >"$tmp"
    echo "${NODE}=${RECORD_SHA}" >>"$tmp"
  fi
  mv "$tmp" "$PEGS_FILE"
else
  echo "${NODE}=${RECORD_SHA}" >"$PEGS_FILE"
fi
log "recorded ${NODE}=${RECORD_SHA} in deployments/pegs.env"

# commit + push the peg record (paths-ignored from every trigger workflow, so
# recording never re-enters a pipeline)
git config user.name  "$(git config user.name  || echo lab-ci)"
git config user.email "$(git config user.email || echo ci@robotics-lab.local)"
git add deployments/pegs.env
if git diff --cached --quiet deployments/pegs.env; then
  log "pegs.env unchanged"
else
  if [[ "$RECORD_MODE" == "main" ]]; then
    git commit -q -m "chore(ci): promote ${NODE} to ${SHORT} (mode=main)" || die "commit failed"
  else
    git commit -q -m "chore(ci): promote ${NODE} to ${SHORT}" || die "commit failed"
  fi
  # main may have moved (another node's promote pushed); one-line edit rebases.
  pushed=0
  for i in 1 2 3; do
    if git push -q origin HEAD:main; then pushed=1; break; fi
    git fetch -q origin
    git rebase -q origin/main || { git rebase --abort; break; }
  done
  [[ "$pushed" == "1" ]] || die "pushed the branch repin but FAILED to push pegs.env to main — peg and record are out of sync; fix by hand"
  log "pushed peg record to main ($(git rev-parse --short HEAD))"
fi

# --- deploy + probe -----------------------------------------------------------------
if [[ "$DO_DEPLOY" == "1" ]]; then
  log "deploying $NODE (ci-redeploy.sh)"
  if ! bash "$SCRIPT_DIR/ci-redeploy.sh" "$NODE"; then
    die "deploy FAILED for $NODE at $SHORT — peg left at the new sha; roll back with: scripts/ci-rollback.sh $NODE"
  fi
  log "deploy settled; probing $NODE"
  if ! PATH="/usr/local/bin:$PATH" bash "$SCRIPT_DIR/ci-postdeploy-tests.sh" --node "$NODE"; then
    die "probes FAILED for $NODE at $SHORT — peg left at the new sha; roll back with: scripts/ci-rollback.sh $NODE"
  fi
  log "promote $NODE -> $SHORT complete: repinned, deployed, probes green"
else
  log "peg-only promote complete (--no-deploy): $NODE -> $SHORT"
fi
