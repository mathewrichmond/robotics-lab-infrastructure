#!/usr/bin/env bash
# =============================================================================
# ci-release-deploy.sh — deploy ONE node at a tagged release (safe fleet rolls)
# -----------------------------------------------------------------------------
# Peg-model v2 (docs/ci-dag-deployment.md): a release tag is cut off main and
# recorded by release.yml. A release deploy ROLLS that exact commit out to
# hosts, one node at a time, in fleet order spark -> fermi -> oppy -> shannon
# (shannon LAST: a shannon redeploy bounces the gateway ~30-60s).
#
# Safety contract (this is what makes it a "release" deploy, not a promote):
#   - the tag MUST exist and point at a commit on origin/main
#   - the deploy branch is force-pushed to the release sha ONLY; if the redeploy
#     or probes fail, the branch is RESTORED to the sha the node ran before
#     (the node then serves the old code — nothing to hand-rollback)
#   - pegs.env is only advanced on success; on failure the previous peg
#     recording is restored too, so the record of truth matches the host
#   - on fleet scope, a failing node STOPS the sequence: fix or roll back that
#     node (scripts/ci-rollback.sh — operator-only) before advancing the next
#
# A failed release deploy therefore leaves the fleet exactly where it was:
# either fully on the previous state, or advanced only through the nodes that
# verified green — never half-updated on a bad node.
#
# Usage (from a checkout with push access — the shannon-ci runner or shannon):
#   scripts/ci-release-deploy.sh <tag> <scope> [flags]
#     tag:    release tag, e.g. v0.2.0 (must exist and be on main's history)
#     scope:  all | spark | fermi | oppy | shannon
#             all = fleet in order spark,fermi,oppy,shannon (shannon last)
#   flags:
#     --dry-run   print the plan, change nothing
#     --no-deploy record the pegs only (no redeploy, no probes)
#
# Env: GATEWAY_ENV (default ~/gateway-stack/.env) for Portainer creds, as in
#      ci-redeploy.sh. Exit: 0 = every targeted node deployed+verified,
#      1 = a node failed (sequence stopped; that node is back at its old sha).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PEGS_FILE="$REPO_ROOT/deployments/pegs.env"

log() { echo "[release-deploy] $*"; }
die() { log "ERROR: $*"; exit 1; }

command -v git >/dev/null || die "git required"
if [[ -z "${1:-}" ]]; then sed -n '2,32p' "$0"; exit 2; fi
case "${1:-}" in
  -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
esac

TAG="$1"; shift
SCOPE="${1:-}"; shift || true

DRY_RUN=0; DO_DEPLOY=1
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY_RUN=1 ;;
    --no-deploy) DO_DEPLOY=0 ;;
    -h|--help)   sed -n '2,32p' "$0"; exit 0 ;;
    *) die "unknown flag: $1" ;;
  esac; shift
done

# Set by the workflow (GitHub Actions run URL for the announcement issue);
# empty for local runs — ci-announce.sh handles a missing URL fine.
RUN_URL="${RUN_URL:-}"

[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || die "'$TAG' is not a release tag (expected vX.Y.Z, e.g. v0.2.0)"
case "$SCOPE" in
  all|spark|fermi|oppy|shannon) ;;
  *) die "scope must be 'all' or one of: spark fermi oppy shannon (got '${SCOPE}')" ;;
esac
# Fleet order: shannon last, always.
if [[ "$SCOPE" == "all" ]]; then NODES=(spark fermi oppy shannon); else NODES=("$SCOPE"); fi

# --- work inside a checkout ---------------------------------------------------
if [[ ! -d "$REPO_ROOT/.git" ]]; then
  die "$REPO_ROOT is not a git checkout — ci-release-deploy.sh must run from one"
fi
cd "$REPO_ROOT"
git fetch -q origin --tags || die "git fetch origin --tags failed"
git fetch -q origin main || die "git fetch origin main failed"

# --- resolve + validate the release --------------------------------------------
git rev-parse --verify --quiet "refs/tags/${TAG}^{commit}" >/dev/null \
  || die "tag '$TAG' does not exist — cut it first (release.yml creates the GitHub Release from a tag on main)"
RELEASE_SHA="$(git rev-parse "refs/tags/${TAG}^{commit}")"
SHORT="$(git rev-parse --short "$RELEASE_SHA")"
git merge-base --is-ancestor "$RELEASE_SHA" origin/main \
  || die "tag '$TAG' ($SHORT) is not on origin/main — releases are cut off main only"
log "release $TAG -> $SHORT (scope=$SCOPE, order=${NODES[*]})"

current_mode() { # node -> recorded mode/sha on origin/main ("" when unset)
  git show origin/main:deployments/pegs.env 2>/dev/null \
    | grep -E "^$1=" | cut -d= -f2 | tr -d '[:space:]' || true
}
remote_deploy_tip() { # node -> sha of refs/heads/deploy/<node> ("" when unset)
  git ls-remote origin "refs/heads/deploy/$1" | cut -f1 || true
}

record_pegs() { # node sha  — rewrite pegs.env on a fresh sync of origin/main, commit, push with retry
  local node="$1" sha="$2" tmp pushed i
  git fetch -q origin main
  git checkout -q origin/main -- deployments/pegs.env
  if grep -qE "^${node}=" "$PEGS_FILE"; then
    tmp="$(mktemp)"; sed "s|^${node}=.*|${node}=${sha}|" "$PEGS_FILE" >"$tmp"; mv "$tmp" "$PEGS_FILE"
  else
    echo "${node}=${sha}" >>"$PEGS_FILE"
  fi
  git add deployments/pegs.env
  if git diff --cached --quiet deployments/pegs.env; then
    log "peg record unchanged for $node"; return 0
  fi
  # The runner checkout may have no git identity configured; set one so the
  # commit works on both the CI runner and operator shells.
  git config user.name  "$(git config user.name  || echo lab-ci)"
  git config user.email "$(git config user.email || echo ci@robotics-lab.local)"
  git commit -q -m "chore(ci): release-deploy ${node} to ${TAG} (${SHORT})" || die "peg commit failed"
  pushed=0
  for i in 1 2 3; do
    if git push -q origin HEAD:main; then pushed=1; break; fi
    git fetch -q origin
    git rebase -q origin/main || { git rebase --abort; break; }
  done
  [[ "$pushed" == "1" ]] || die "FAILED to push the peg record for $node — record and host may be out of sync; fix by hand"
}

restore_pegs() { # node prev_sha — best-effort: put the previous record back after a failed node
  local node="$1" prev="$2" tmp
  [[ -n "$prev" ]] || { log "no previous peg recorded for $node — leaving peg at $SHORT (roll back by hand: scripts/ci-rollback.sh $node)"; return 0; }
  git fetch -q origin main
  git checkout -q origin/main -- deployments/pegs.env
  if grep -qE "^${node}=" "$PEGS_FILE"; then
    tmp="$(mktemp)"; sed "s|^${node}=.*|${node}=${prev}|" "$PEGS_FILE" >"$tmp"; mv "$tmp" "$PEGS_FILE"
  fi
  git add deployments/pegs.env
  if git diff --cached --quiet deployments/pegs.env; then return 0; fi
  git config user.name  "$(git config user.name  || echo lab-ci)"
  git config user.email "$(git config user.email || echo ci@robotics-lab.local)"
  git commit -q -m "chore(ci): release-deploy ${node} FAILED — peg restored to ${prev:0:7}" || true
  git push -q origin HEAD:main \
    || { git fetch -q origin; git rebase -q origin/main || git rebase --abort; git push -q origin HEAD:main || log "could not restore the peg record for $node — fix by hand"; }
}

if [[ "$DRY_RUN" == "1" ]]; then
  for n in "${NODES[@]}"; do
    log "DRY-RUN: $n — repin deploy/$n -> $SHORT, peg ${n}=${SHORT}, redeploy + probe"
    log "DRY-RUN:   current mode=$(current_mode "$n" || echo '<unset>') deploy-tip=$(remote_deploy_tip "$n" || echo '<unset>')"
  done
  exit 0
fi

# --- roll node by node; fail-stops the sequence ----------------------------------
announce() { # open|close node reason — best-effort deploy-outage announcement
  local cmd="$1" node="$2" reason="${3:-}"
  bash "$SCRIPT_DIR/ci-announce.sh" "$cmd" "$node" "$reason" || log "announce $cmd $node failed (best-effort)"
}

for n in "${NODES[@]}"; do
  MODE_BEFORE="$(current_mode "$n")"
  TIP_BEFORE="$(remote_deploy_tip "$n")"
  log "=== $n: deploying $TAG ($SHORT) [mode was '${MODE_BEFORE:-<unset>}', deploy tip was '${TIP_BEFORE:-<unset>}']"

  if [[ "$DO_DEPLOY" == "1" ]]; then
    announce open "$n" "release deploy $TAG ($SHORT) (run ${RUN_URL:-local})"
  fi

  # 1. record the peg FIRST (record of truth advances before the host does;
  #    on failure below it is restored, so a crash mid-way is still recoverable
  #    by ci-rollback.sh which reads pegs.env history)
  record_pegs "$n" "$SHORT"

  # 2. repin the deploy branch at the release sha (Portainer artifacts track it)
  git push -q --force origin "${RELEASE_SHA}:refs/heads/deploy/$n" \
    || { restore_pegs "$n" "$TIP_BEFORE"; die "$n: failed to repin deploy/$n — peg restored"; }
  log "$n: deploy/$n -> $SHORT"

  if [[ "$DO_DEPLOY" == "1" ]]; then
    # 3. redeploy + probe; on failure restore branch AND peg to the old state
    if ! bash "$SCRIPT_DIR/ci-redeploy.sh" "$n"; then
      git push -q --force origin "${TIP_BEFORE:-$RELEASE_SHA}:refs/heads/deploy/$n" || log "$n: could not restore deploy/$n — check by hand"
      restore_pegs "$n" "$TIP_BEFORE"
      announce close "$n" "release deploy of $TAG FAILED on $n — node restored to previous state"
      die "$n: redeploy FAILED at $SHORT — $n restored to ${TIP_BEFORE:0:7}; sequence STOPPED. Fix or roll back ($n) before advancing the next node."
    fi
    if ! PATH="/usr/local/bin:$PATH" bash "$SCRIPT_DIR/ci-postdeploy-tests.sh" --node "$n"; then
      git push -q --force origin "${TIP_BEFORE:-$RELEASE_SHA}:refs/heads/deploy/$n" || log "$n: could not restore deploy/$n — check by hand"
      restore_pegs "$n" "$TIP_BEFORE"
      announce close "$n" "release deploy of $TAG FAILED probes on $n — node restored to previous state"
      die "$n: probes FAILED at $SHORT — $n restored to ${TIP_BEFORE:0:7}; sequence STOPPED. Fix or roll back ($n) before advancing the next node."
    fi
    announce close "$n"
    log "$n: $TAG deployed and verified"
  else
    log "$n: peg-only (--no-deploy): $n -> $SHORT"
  fi
done

log "release deploy complete: $TAG ($SHORT) on ${NODES[*]} — all verified"