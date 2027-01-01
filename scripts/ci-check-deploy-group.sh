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
#   --self-test      run the built-in allowlist-parsing self-test and exit
#                    (exercises the checker against a fixture repo, no network)
#
# Exit 0 = allowed, 1 = refused, 2 = cannot verify (fail closed).
# -----------------------------------------------------------------------------
set -euo pipefail

if [ "${1:-}" = "--self-test" ]; then
  # Self-test: build a fixture repo whose origin/main carries a known
  # allowlist (last member has NO trailing newline — the exact shape that
  # broke the live preflight in promote run 53204102390), then exercise
  # every branch: member-allowed, last-member-allowed, case-insensitive,
  # non-member-refused, missing-file-fail-closed.
  TMP="$(mktemp -d)"
  trap 'rm -rf "${TMP}"' EXIT
  mkdir -p "${TMP}/upstream/deployments" "${TMP}/checkout/scripts"
  git -C "${TMP}/upstream" init -q -b main
  printf 'matr\nmathewrichmond' > "${TMP}/upstream/deployments/deploy-group.txt"
  git -C "${TMP}/upstream" config user.email "self-test@invalid"
  git -C "${TMP}/upstream" config user.name "deploy-group self-test"
  git -C "${TMP}/upstream" add .
  git -C "${TMP}/upstream" commit -qm "fixture allowlist"
  cp "${BASH_SOURCE[0]}" "${TMP}/checkout/scripts/"
  git -C "${TMP}/checkout" init -q -b main
  git -C "${TMP}/checkout" config user.email "self-test@invalid"
  git -C "${TMP}/checkout" config user.name "deploy-group self-test"
  # file:// is explicit here: git denies the implicit `file` transport for
  # local paths in some configs, which would make the fixture unfetchable.
  git -C "${TMP}/checkout" remote add origin "file://${TMP}/upstream"
  git -C "${TMP}/checkout" fetch -q origin main
  CHECKER="${TMP}/checkout/scripts/$(basename "${BASH_SOURCE[0]}")"
  fails=0
  expect() { # expect <expected-exit> <desc> -- <cmd...>
    local want="$1" desc="$2"; shift 3
    local got=0
    "$@" >/dev/null 2>&1 || got=$?
    if [ "${got}" = "${want}" ]; then
      echo "self-test PASS: ${desc} (exit ${got})"
    else
      echo "self-test FAIL: ${desc} (got ${got}, want ${want})" >&2
      fails=$((fails + 1))
    fi
  }
  expect 0 "first member allowed" -- bash "${CHECKER}" matr deployments/deploy-group.txt
  expect 0 "last member (no trailing newline) allowed" -- bash "${CHECKER}" mathewrichmond deployments/deploy-group.txt
  expect 0 "case-insensitive match" -- bash "${CHECKER}" MATHewRICHMOND deployments/deploy-group.txt
  expect 1 "non-member refused" -- bash "${CHECKER}" mallory deployments/deploy-group.txt
  git -C "${TMP}/upstream" rm -q deployments/deploy-group.txt
  git -C "${TMP}/upstream" commit -qm remove
  expect 2 "missing allowlist fails closed" -- bash "${CHECKER}" matr deployments/deploy-group.txt
  [ "${fails}" = 0 ] || exit 1
  echo "self-test: all checks passed."
  exit 0
fi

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
# NB: delete only spaces/tabs — NOT [:space:], which also eats newlines and
# concatenates every member into one token (that, plus printf's missing
# trailing newline, is why promote run 53204102390 refused a real member).
MEMBERS="$(printf '%s\n' "${ALLOWLIST}"$'\n' | grep -viE '^\s*(#|$)' | tr -d ' \t' || true)"
if [ -n "${MEMBERS}" ] && grep -qixF "${ACTOR}" <<< "${MEMBERS}"; then
  echo "deploy-group preflight: '${ACTOR}' is in ${ALLOWLIST_PATH} (origin/main) — allowed."
  exit 0
fi

echo "ERROR: '${ACTOR}' is not in the deploy group (${ALLOWLIST_PATH} on origin/main)." >&2
echo "Deploy deploys are restricted to deploy-group members. Ask an operator to" >&2
echo "add the account via a reviewed PR to ${ALLOWLIST_PATH} on main." >&2
exit 1