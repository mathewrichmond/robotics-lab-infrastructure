#!/usr/bin/env bash
# =============================================================================
# ci-rollback.sh — revert main to the last known-good deployment point
# -----------------------------------------------------------------------------
# Revert-only rollback (never reset/force-push): git-reverts every commit on
# main since deployments/last-good.sha, pushes the revert, force-redeploys the
# affected host stacks (ci-redeploy.sh) and re-runs the probe suite
# (ci-postdeploy-tests.sh). Conflicts, missing markers or test failures fail
# LOUD — a half-rolled-back lab is worse than a broken one.
#
# Usage (from a checkout of this repo, on shannon or the shannon-ci runner):
#   scripts/ci-rollback.sh [--to <sha>] [--dry-run] [--no-redeploy] [--no-issue]
#
#   --to <sha>       revert commits newer than <sha> (default: contents of
#                    deployments/last-good.sha)
#   --dry-run        print the plan, change nothing
#   --no-redeploy    revert+push only (stacks left as-is)
#   --no-issue       skip the GitHub issue that announces the rollback
#
# Auth: push needs write access to main (actions/checkout provides it in CI;
# interactively run `gh auth setup-git` once, or export GITHUB_TOKEN).
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

LAST_GOOD_FILE="deployments/last-good.sha"
DRY_RUN=0; DO_REDEPLOY=1; DO_ISSUE=1; TARGET=""

while [ $# -gt 0 ]; do
  case "$1" in
    --to)          TARGET="${2:?--to needs a sha}"; shift 2 ;;
    --dry-run)     DRY_RUN=1; shift ;;
    --no-redeploy) DO_REDEPLOY=0; shift ;;
    --no-issue)    DO_ISSUE=0; shift ;;
    -h|--help)     sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "[rollback] unknown arg: $1" >&2; exit 2 ;;
  esac
done

log() { echo "[rollback] $*"; }
die() { echo "[rollback] FATAL: $*" >&2; exit 1; }

# --- resolve the rollback target ---------------------------------------------
if [ -z "$TARGET" ]; then
  [ -f "$LAST_GOOD_FILE" ] || die "$LAST_GOOD_FILE missing — cannot resolve rollback target"
  TARGET="$(tr -d '[:space:]' < "$LAST_GOOD_FILE")"
fi
[ -n "$TARGET" ] || die "empty rollback target"
git rev-parse --verify --quiet "${TARGET}^{commit}" >/dev/null \
  || die "target '$TARGET' is not a known commit (fetch origin?)"
git fetch -q origin main
git checkout -q main 2>/dev/null || die "cannot check out main"
git pull -q --ff-only origin main || die "main is not fast-forwardable — resolve manually"

HEAD_SHA="$(git rev-parse HEAD)"
if [ "$HEAD_SHA" = "$TARGET" ]; then
  log "HEAD ($HEAD_SHA) is already the rollback target — nothing to do"
  exit 0
fi

# commits to revert — git log lists newest-first, which is the right revert
# order (newest-first avoids most conflicts)
REVERTS=($(git log --format=%H "${TARGET}..HEAD"))
[ "${#REVERTS[@]}" -gt 0 ] || die "no commits between $TARGET and HEAD — nothing to roll back"

CHANGED="$(git diff --name-only "${TARGET}..HEAD")"
# affected hosts: any change under hosts/<node>/ needs that stack redeployed
AFFECTED="$(echo "$CHANGED" | grep -E '^hosts/(spark|fermi|oppy|shannon)/' \
  | cut -d/ -f2 | sort -u || true)"

log "rollback target : $TARGET"
log "current HEAD    : $HEAD_SHA"
log "commits to revert (${#REVERTS[@]}):"
for c in "${REVERTS[@]}"; do
  log "  $(git log -1 --format='%h %s' "$c")"
done
log "affected hosts  : ${AFFECTED:-<none — compose not touched>}"

if [ "$DRY_RUN" = 1 ]; then
  log "dry-run: no changes made"
  exit 0
fi

# --- fire the alert FIRST (issue survives even if the revert half-fails) -----
ISSUE_URL=""
if [ "$DO_ISSUE" = 1 ] && command -v gh >/dev/null 2>&1; then
  BODY="ci-rollback fired: reverting main to \`$(git rev-parse --short "$TARGET")\` (last known good).

Reverted commits:
$(for c in "${REVERTS[@]}"; do echo "- $(git log -1 --format='%h %s' "$c")"; done)

Affected hosts: ${AFFECTED:-none}
Triggered by: ${ROLLBACK_TRIGGER:-manual run} on $(hostname)

Investigate the failed state, fix forward, then update \`$LAST_GOOD_FILE\` once green."
  ISSUE_URL="$(gh issue create \
    --title "CI: rollback fired — main reverted to $(git rev-parse --short "$TARGET")" \
    --body "$BODY" --label ci-deployment 2>/dev/null \
    || gh issue create \
        --title "CI: rollback fired — main reverted to $(git rev-parse --short "$TARGET")" \
        --body "$BODY" 2>/dev/null)" || ISSUE_URL=""
  [ -n "$ISSUE_URL" ] && log "alert issue: $ISSUE_URL" || log "WARN: could not create alert issue (gh auth?) — continuing"
fi

# --- revert + push -------------------------------------------------------------
git config user.email >/dev/null 2>&1 || git config user.email "ci-rollback@robotics-lab.local"
git config user.name  >/dev/null 2>&1 || git config user.name  "lab-ci-rollback"

ORIG="$(git rev-parse HEAD)"
for c in "${REVERTS[@]}"; do
  # merge commits need -m 1 (revert the merge against its first parent —
  # i.e. undo everything the merged branch brought in)
  parents=$(git rev-list --parents -n 1 "$c" | wc -w | tr -d ' ')
  if [ "$parents" -gt 2 ]; then
    git revert --no-edit -m 1 "$c" >/tmp/rollback-revert.log 2>&1 \
      || { cat /tmp/rollback-revert.log >&2; git revert --abort 2>/dev/null || true; git reset --hard -q "$ORIG"; \
           die "revert conflict on merge $c — main left untouched; resolve manually (git revert -m 1 $c)"; }
  else
    git revert --no-edit "$c" >/tmp/rollback-revert.log 2>&1 \
      || { cat /tmp/rollback-revert.log >&2; git revert --abort 2>/dev/null || true; git reset --hard -q "$ORIG"; \
           die "revert conflict on $c — main left untouched; resolve manually (git revert $c)"; }
  fi
done
log "reverted ${#REVERTS[@]} commit(s) locally"

if ! git push origin HEAD:main 2>/tmp/rollback-push.log; then
  cat /tmp/rollback-push.log >&2
  die "push rejected — run 'gh auth setup-git' or export GITHUB_TOKEN, then re-run"
fi
log "revert pushed to main"

if [ "$DO_REDEPLOY" = 0 ] || [ -z "$AFFECTED" ]; then
  log "done (--no-redeploy or no hosts affected)"
  exit 0
fi

# --- redeploy affected hosts + re-test ----------------------------------------
FAILED=""
for h in $AFFECTED; do
  log "redeploying $h ..."
  bash scripts/ci-redeploy.sh "$h" || FAILED="$FAILED redeploy:$h"
done
for h in $AFFECTED; do
  log "testing $h ..."
  bash scripts/ci-postdeploy-tests.sh "$h" || FAILED="$FAILED tests:$h"
done

if [ -n "$FAILED" ]; then
  msg="rollback pushed but follow-up failed:$FAILED"
  log "FATAL: $msg"
  if [ -n "$ISSUE_URL" ] && command -v gh >/dev/null 2>&1; then
    gh issue comment "$ISSUE_URL" --body "ESCALATE — $msg" 2>/dev/null || true
  fi
  die "$msg"
fi
log "rollback complete — lab is back at $(git rev-parse --short "$TARGET") content"