#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# ci-check-deploy-group.sh — deploy-group preflight for dispatch workflows
#
# Refuses to run unless the dispatching actor is listed in
# deployments/deploy-group.txt ON THE DEFAULT BRANCH (origin/main). Reading
# the allowlist from main (not the dispatching ref) means a workflow cannot
# authorize itself by editing the file on its own branch; membership changes
# require a merged PR.
#
# Usage: ci-check-deploy-group.sh <actor> [allowlist-path]
#   <actor>          github.actor from the dispatch event
#   [allowlist-path] override for tests; default deployments/deploy-group.txt
#
# Exit 0 = allowed, 1 = refused, 2 = cannot verify (fail closed).
# -----------------------------------------------------------------------------
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ACTOR="${1:?usage: ci-check-deploy-group.sh <actor> [allowlist-path]}"
ALLOWLIST_PATH="${2:-deployments/deploy-group.txt}"

git -C "${REPO_ROOT}" fetch --quiet origin main

if ! ALLOWLIST="$(git -C "${REPO_ROOT}" show "origin/main:${ALLOWLIST_PATH}" 2>/dev/null)"; then
  echo "ERROR: cannot read ${ALLOWLIST_PATH} from origin/main — deploy-group policy is" >&2
  echo "unverifiable; refusing the dispatch (fail closed)." >&2
  exit 2
fi

# One login per line; '#' comments and blank lines ignored; case-insensitive.
MEMBERS="$(printf '%s\n' "${ALLOWLIST}" | grep -viE '^\s*(#|$)' | tr -d '[:space:]' || true)"
if [ -n "${MEMBERS}" ] && grep -qixF "${ACTOR}" <<< "${MEMBERS}"; then
  echo "deploy-group preflight: '${ACTOR}' is in ${ALLOWLIST_PATH} (origin/main) — allowed."
  exit 0
fi

echo "ERROR: '${ACTOR}' is not in the deploy group (${ALLOWLIST_PATH} on origin/main)." >&2
echo "Deploy deploys are restricted to deploy-group members. Ask an operator to" >&2
echo "add the account via a reviewed PR to ${ALLOWLIST_PATH} on main." >&2
exit 1