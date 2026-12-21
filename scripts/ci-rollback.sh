#!/usr/bin/env bash
# =============================================================================
# ci-rollback.sh — move a node's deploy peg back and redeploy (deploy-branch model)
# -----------------------------------------------------------------------------
# Under the deploy-branch model (docs/ci-dag-deployment.md) there is nothing
# to "revert" on main — merging never deploys. A rollback moves
# refs/heads/deploy/<node> back to a previously pegged commit and force-redeploys
# that state, so the lab returns to a known-good configuration.
#
#   1. resolve target sha (default: the previous peg from deployments/pegs.env
#      history on main; --to <sha> overrides)
#   2. re-pin refs/heads/deploy/<node> at <sha> (force — pegs move backwards)
#   3. update deployments/pegs.env (NODE=<sha>) and push the record to main
#   4. redeploy: ci-redeploy.sh <node> (handles the shannon Vault unseal)
#   5. probe:    ci-postdeploy-tests.sh --node <node>
#   6. close the node's open `deploy-outage` announcement issue (if any) — a
#      rollback is itself a recovery of the last deploy's outage window.
#
# This is the manual counterpart to promote.yml's automatic REVERT leg (which
# calls the same repin+redeploy logic inline after a failed promote). Use this
# by hand when a promote succeeded technically but the change is bad.
#
# Usage (from a checkout of this repo, on shannon or the shannon-ci runner):
#   scripts/ci-rollback.sh <node> [--to <sha>] [--dry-run] [--no-deploy] [--no-issue]
#     node: spark | fermi | oppy | shannon
#   flags:
#     --to <sha>    roll back to this sha instead of the previous peg
#     --dry-run     print the plan, change nothing
#     --no-deploy   re-pin + record only (no redeploy, no probes)
#     --no-issue    skip the GitHub issue announcing the rollback
#
# Auth: push needs write access to main + the deploy/* branches (actions/checkout
# provides it in CI; interactively run `gh auth setup-git` once or export
# GITHUB_TOKEN). Portainer creds resolve from GATEWAY_ENV as in ci-redeploy.sh.
# Exit: 0 = rolled back (+ redeployed when asked), 1 = failure.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PEGS_FILE="$REPO_ROOT/deployments/pegs.env"

log() { echo "[rollback] $*"; }
die() { echo "[rollback] FATAL: $*" >&2; exit 1; }

command -v git >/dev/null || die "git required"
if [[ -z "${1:-}" ]]; then sed -n '2,38p' "$0"; exit 2; fi
case "${1:-}" in
  -h|--help) sed -n '2,38p' "$0"; exit 0 ;;
esac

NODE="$1"; shift
case "$NODE" in spark|fermi|oppy|shannon) ;; *) die "unknown node '$NODE' (spark fermi oppy shannon)" ;; esac

TARGET=""; DRY_RUN=0; DO_DEPLOY=1; DO_ISSUE=1
while [ $# -gt 0 ]; do
  case "$1" in
    --to)         TARGET="${2:?--to needs a sha}"; shift 2 ;;
    --dry-run)    DRY_RUN=1; shift ;;
    --no-deploy)  DO_DEPLOY=0; shift ;;
    --no-issue)   DO_ISSUE=0; shift ;;
    -h|--help)    sed -n '2,38p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

# --- work inside a checkout ---------------------------------------------------
if [[ ! -d "$REPO_ROOT/.git" ]]; then
  die "$REPO_ROOT is not a git checkout — ci-rollback.sh must run from one"
fi
cd "$REPO_ROOT"
git remote get-url origin >/dev/null 2>&1 || die "no origin remote"
git fetch -q origin || die "git fetch origin failed"

# --- resolve the rollback target -------------------------------------------------
# Default: the previous peg recorded on main. We read deployments/pegs.env as it
# exists on origin/main at the commit BEFORE the current head touched it, so a
# rollback of a just-promoted node lands on the state before that promote.
CURRENT=""
if [[ -f "$PEGS_FILE" ]]; then
  CURRENT="$(grep -E "^${NODE}=" "$PEGS_FILE" 2>/dev/null | cut -d= -f2 | tr -d '[:space:]' || true)"
fi

if [[ -n "$TARGET" ]]; then
  TARGET_SHA="$(git rev-parse --verify --quiet "${TARGET}^{commit}")" \
    || die "target '$TARGET' is not a known commit (fetch origin?)"
  # allow rolling back to any ancestor of main; --any not needed since a
  # rollback target is by definition something that already ran.
else
  # previous peg = the value on the most recent pegs.env commit that is NOT the
  # one that set the current (bad) peg. Walk pegs.env history backwards.
  TARGET_SHA=""
  while read -r c; do
    val="$(git show "$c:deployments/pegs.env" 2>/dev/null \
           | grep -E "^${NODE}=" | cut -d= -f2 | tr -d '[:space:]' || true)"
    if [[ -n "$val" && "$val" != "$CURRENT" ]]; then TARGET_SHA="$val"; break; fi
  done < <(git log --format=%H -n 30 origin/main -- deployments/pegs.env)
  [[ -n "$TARGET_SHA" ]] || die "no previous peg recorded for $NODE — pass --to <sha> explicitly"
fi
SHORT="$(git rev-parse --short "$TARGET_SHA")"

log "node=$NODE current-peg=${CURRENT:-<unset>} -> rollback target=$SHORT"
# The promote/revert machinery may have already re-pinned the branch (or this
# run is a re-pin), so the branch ref is not authoritative for "is this a no-op".
# The authoritative record is the peg in pegs.env on main; if that already matches
# the target, there is nothing to roll back.
if [[ "$TARGET_SHA" == "$CURRENT" ]]; then
  log "peg record on main already at $SHORT — nothing to roll back"
  exit 0
fi

if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY-RUN: would re-pin refs/heads/deploy/$NODE -> $SHORT"
  log "DRY-RUN: would set ${NODE}=$TARGET_SHA in deployments/pegs.env"
  [[ "$DO_DEPLOY" == "1" ]] && log "DRY-RUN: would run ci-redeploy.sh $NODE + ci-postdeploy-tests.sh --node $NODE"
  exit 0
fi

# --- fire the alert FIRST (issue survives even if the redeploy half-fails) -----
ISSUE_URL=""
if [[ "$DO_ISSUE" == "1" ]] && command -v gh >/dev/null 2>&1; then
  BODY="ci-rollback fired for \`$NODE\`: peg moved \`$(git rev-parse --short "$CURRENT" 2>/dev/null || echo '<unset>')\` -> \`$SHORT\`.

Rollback target: \`$TARGET_SHA\`
Triggered by: ${ROLLBACK_TRIGGER:-manual run} on $(hostname)

Investigate the failed state, fix forward, then re-promote once green."
  gh label create ci-deployment --color D93F0B --description "CI deployment failures" 2>/dev/null || true
  ISSUE_URL="$(gh issue create \
    --title "CI: rollback fired — deploy/$NODE moved back to $(git rev-parse --short "$TARGET_SHA")" \
    --body "$BODY" --label ci-deployment 2>/dev/null)" || ISSUE_URL=""
  [[ -n "$ISSUE_URL" ]] && log "alert issue: $ISSUE_URL" || log "WARN: could not create alert issue (gh auth?) — continuing"
fi

# --- re-pin the deploy branch ------------------------------------------------------
BRANCH="deploy/$NODE"
git push -q --force origin "${TARGET_SHA}:refs/heads/$BRANCH" \
  || die "failed to re-pin refs/heads/$BRANCH at $SHORT"
REMOTE_SHA="$(git ls-remote origin "refs/heads/$BRANCH" | cut -f1)"
[[ "$REMOTE_SHA" == "$TARGET_SHA" ]] || die "refs/heads/$BRANCH is $REMOTE_SHA after push — expected $TARGET_SHA"
log "re-pinned refs/heads/$BRANCH -> $SHORT"

# --- record the peg ----------------------------------------------------------------
# Rewrite the node's line IN PLACE (append only when absent) — keeps
# concurrent node updates to pegs.env mergeable (see ci-promote.sh).
mkdir -p "$REPO_ROOT/deployments"
if [[ -f "$PEGS_FILE" ]]; then
  tmp="$(mktemp)"
  if grep -qE "^${NODE}=" "$PEGS_FILE"; then
    sed "s|^${NODE}=.*|${NODE}=${TARGET_SHA}|" "$PEGS_FILE" >"$tmp"
  else
    cat "$PEGS_FILE" >"$tmp"
    echo "${NODE}=${TARGET_SHA}" >>"$tmp"
  fi
  mv "$tmp" "$PEGS_FILE"
else
  echo "${NODE}=${TARGET_SHA}" >"$PEGS_FILE"
fi
log "recorded ${NODE}=${TARGET_SHA} in deployments/pegs.env"

git config user.name  "$(git config user.name  || echo lab-ci)"
git config user.email "$(git config user.email || echo ci@robotics-lab.local)"
git add deployments/pegs.env
if git diff --cached --quiet deployments/pegs.env; then
  log "pegs.env unchanged"
else
  git commit -q -m "chore(ci): rollback ${NODE} to ${SHORT}" \
    || die "commit failed"
  git push -q origin HEAD:main \
    || die "re-pinned the branch but FAILED to push pegs.env to main; fix by hand"
  log "pushed peg record to main ($(git rev-parse --short HEAD))"
fi

# --- redeploy + probe -----------------------------------------------------------------
if [[ "$DO_DEPLOY" == "1" ]]; then
  log "redeploying $NODE (ci-redeploy.sh)"
  if ! bash "$REPO_ROOT/scripts/ci-redeploy.sh" "$NODE"; then
    msg="rollback re-pinned $NODE to $SHORT but redeploy FAILED"
    [[ -n "$ISSUE_URL" ]] && gh issue comment "$ISSUE_URL" --body "ESCALATE — $msg" 2>/dev/null || true
    die "$msg"
  fi
  log "testing $NODE"
  if ! PATH="/usr/local/bin:$PATH" bash "$REPO_ROOT/scripts/ci-postdeploy-tests.sh" --node "$NODE"; then
    msg="rollback re-pinned $NODE to $SHORT but probes FAILED"
    [[ -n "$ISSUE_URL" ]] && gh issue comment "$ISSUE_URL" --body "ESCALATE — $msg" 2>/dev/null || true
    die "$msg"
  fi
  log "rollback complete — $NODE is back at $SHORT and probes are green"
  # Close any open deploy-outage announcement: the rollback restored service,
  # so the previous deploy's outage window is over. Best-effort.
  bash "$REPO_ROOT/scripts/ci-announce.sh" close "$NODE" \
    || log "WARN: could not close deploy-outage issue (continuing)"
else
  log "peg-only rollback complete (--no-deploy): $NODE -> $SHORT"
fi
