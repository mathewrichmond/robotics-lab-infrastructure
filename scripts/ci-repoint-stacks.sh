#!/usr/bin/env bash
# =============================================================================
# ci-repoint-stacks.sh — one-time cutover: repoint GitOps stacks off main
# -----------------------------------------------------------------------------
# The deploy-branch model (docs/ci-dag-deployment.md) makes each host's stack
# track refs/heads/deploy/<node> instead of refs/heads/main. This script does
# the one-time repoint. Steady-state deploys NEVER use it — ci-promote.sh
# moves the branch and forces a redeploy, no API edit needed.
#
# WHAT IT DOES, per stack:
#   PUT /api/stacks/<id>/git/redeploy?endpointId=<N> with
#   {RepositoryReferenceName: refs/heads/deploy/<node>} — the only API route
#   that moves a git stack's ref in Portainer CE 2.45 (the generic
#   PUT /api/stacks/{id} route is inline-stacks-only and rejects git stacks).
#   The route redeploys the stack, but since the deploy branch is seeded at
#   the exact hash the stack ALREADY runs, the compose content is identical —
#   docker compose applies it as a no-op (no container churn). It also
#   persists the new ref + hash into the gitops artifact.
#   Before acting, the script verifies the stack's stored ConfigHash matches
#   the deploy branch's actual head: a mismatch means the branch was NOT
#   seeded at the hash the stack currently runs, and repointing would move
#   the host to different content — the script refuses in that case.
#
# SAFETY: the source poll is expected to be PAUSED (gitops-autoupdate.sh
# pause). A repoint moves the branch ref; a polling source would redeploy on
# the next tick. The script warns if the source still polls but continues
# (with the hash check as the guard).
#
# Usage:  ./scripts/ci-repoint-stacks.sh [--dry-run] [--node <node>]...
# Env:    PORTAINER_URL, PORTAINER_ADMIN_USER, PORTAINER_ADMIN_PASSWORD
#         (else read from ~/gateway-stack/.env on the gateway)
# =============================================================================
set -euo pipefail

GATEWAY_ENV="${GATEWAY_ENV:-$HOME/gateway-stack/.env}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_URL="https://github.com/mathewrichmond/robotics-lab-infrastructure"
DRY_RUN=0
NODES=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --node)    NODES="$NODES ${2:?--node needs a value}"; shift 2 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "[repoint] unknown arg: $1" >&2; exit 2 ;;
  esac
done
# default: all four hosts
[ -n "$NODES" ] || NODES=" spark fermi oppy shannon "

node_endpoint_id() {
  case "$1" in
    spark) echo 4 ;; fermi) echo 5 ;; oppy) echo 6 ;; shannon) echo 3 ;;
    *) return 1 ;;
  esac
}
node_stack_name() {
  case "$1" in
    spark) echo "spark-stack" ;; fermi) echo "fermi-stack" ;;
    oppy)  echo "oppy-stack"  ;; shannon) echo "shannon-stack" ;;
    *) return 1 ;;
  esac
}

log() { echo "[repoint] $*"; }
die() { log "ERROR: $*"; exit 1; }

command -v curl >/dev/null || die "curl required"
command -v python3 >/dev/null || die "python3 required"

# --- Portainer credentials (same resolution as ci-redeploy.sh) ---------------
if [[ -f "$GATEWAY_ENV" ]]; then
    while IFS='=' read -r k v; do
        case "$k" in
            PORTAINER_URL|PORTAINER_ADMIN_USER|PORTAINER_ADMIN_PASSWORD)
                export "$k=${v%\"}" ;;
        esac
    done < <(grep -E '^(PORTAINER_URL|PORTAINER_ADMIN_USER|PORTAINER_ADMIN_PASSWORD)=' "$GATEWAY_ENV" 2>/dev/null || true)
fi
if [[ -z "${PORTAINER_ADMIN_USER:-}" ]] && grep -q '^PORTAINER_USERNAME=' "$GATEWAY_ENV" 2>/dev/null; then
    export PORTAINER_ADMIN_USER="$(grep -E '^PORTAINER_USERNAME=' "$GATEWAY_ENV" | cut -d= -f2- | tr -d '"')"
    export PORTAINER_ADMIN_PASSWORD="${PORTAINER_ADMIN_PASSWORD:-$(grep -E '^PORTAINER_PASSWORD=' "$GATEWAY_ENV" | cut -d= -f2- | tr -d '"')}"
fi
BASE_URL="${PORTAINER_URL:-http://localhost:9000}"; BASE_URL="${BASE_URL%/}"

api() { # api <method> <path> [json-body]
    BASE_URL="$BASE_URL" PORTAINER_TOKEN="${PORTAINER_TOKEN:-}" python3 - "$1" "$2" "${3:-}" <<'PY'
import json, os, sys, urllib.request, urllib.error
method, path, body = sys.argv[1], sys.argv[2], sys.argv[3]
base = os.environ["BASE_URL"]
tok = os.environ.get("PORTAINER_TOKEN", "")
# Always send a JSON body — bodyless requests fail with "Invalid request payload: EOF"
req = urllib.request.Request(base + path,
                             method=method,
                             data=(body if body else "{}").encode())
req.add_header("Content-Type", "application/json")
if tok: req.add_header("Authorization", "Bearer " + tok)
try:
    with urllib.request.urlopen(req, timeout=20) as r:
        print(r.read().decode())
except urllib.error.HTTPError as e:
    sys.stderr.write("HTTP %s: %s\n" % (e.code, e.read().decode()[:500]))
    sys.exit(1)
PY
}

login() {
    local resp tok
    # NOTE: every curl call must carry an explicit body (-d) — Portainer
    # rejects bodyless requests as "Invalid request payload: EOF".
    resp=$(curl -s -m 10 -X POST "$BASE_URL/api/auth" -H 'Content-Type: application/json' \
        -d "{\"username\":\"${PORTAINER_ADMIN_USER:-admin}\",\"password\":\"${PORTAINER_ADMIN_PASSWORD:-}\"}") \
        || die "Portainer API at $BASE_URL unreachable"
    tok=$(python3 -c 'import sys,json;print(json.load(sys.stdin).get("jwt",""))' <<<"$resp" 2>/dev/null || true)
    [[ -n "$tok" ]] || die "Portainer login failed as ${PORTAINER_ADMIN_USER:-admin}."
    export PORTAINER_TOKEN="$tok"
}

login

# --- Warn if the source still polls ------------------------------------------
# The poll interval lives on the SOURCE (Config.Interval); a non-empty value
# means Portainer will redeploy any stack whose content hash advanced — on the
# next tick the repoint becomes a real redeploy. Warn, don't block: the
# hash-match check below is the actual safety guard.
SRC_STATUS="$(api GET /api/gitops/sources 2>/dev/null || true)"
POLLING="$(python3 -c '
import json, sys
try:
    srcs = json.loads(sys.stdin.read() or "[]")
except Exception:
    sys.exit(0)
def interval(s):
    iv = (s.get("Config") or {}).get("Interval")
    if not iv: iv = s.get("Interval")
    return iv or ""
on = [s.get("Name") for s in srcs if interval(s)]
print(",".join(on))' <<<"$SRC_STATUS" 2>/dev/null || true)"
if [[ -n "$POLLING" ]]; then
    log "WARN: source(s) with an active poll interval: $POLLING — run"
    log "      gitops-autoupdate.sh pause FIRST. Repoint + poll = instant redeploy."
fi

# Deploy-branch heads are resolved via `git ls-remote` below, so no local
# checkout or fetch is required — a bare script dir is enough. Prefer the
# repo's own origin remote when running inside a checkout; otherwise use the
# canonical URL.
if [[ -d "$REPO_ROOT/.git" ]]; then
    GIT_CTX="$REPO_ROOT"
    GIT_REMOTE="$(git -C "$GIT_CTX" remote get-url origin 2>/dev/null || echo "$REPO_URL")"
elif [[ -d "$HOME/robotics-lab-infrastructure/.git" ]]; then
    # Fallback for running the script's copy on the gateway: use the gateway's
    # clone as the CREDENTIAL context (its credential helper can reach the
    # private repo) but query the REMOTE it tracks, not the clone's own refs.
    GIT_CTX="$HOME/robotics-lab-infrastructure"
    GIT_REMOTE="$(git -C "$GIT_CTX" remote get-url origin)"
else
    GIT_CTX="$REPO_ROOT"
    GIT_REMOTE="$REPO_URL"   # anonymous https — only works for public repos
fi

for NODE in $NODES; do
    ep=$(node_endpoint_id "$NODE") || die "unknown node $NODE"
    name=$(node_stack_name "$NODE")
    branch="deploy/$NODE"
    ref="refs/heads/$branch"

    # The deploy branch must already exist and be seeded at the hash the
    # stack runs NOW (see ci-promote.sh / the cutover runbook). Resolve the
    # ref on the REMOTE — no local checkout of the branch needed.
    # ls-remote against the gateway clone runs inside its git context so its
    # credential helper (osxkeychain + store file) applies.
    live_sha="$(git -C "${GIT_CTX:-$REPO_ROOT}" ls-remote "$GIT_REMOTE" "refs/heads/$branch" | cut -f1)"
    [[ -n "$live_sha" ]] || die "$branch does not exist on origin — seed it first:
       git push origin <running-sha>:refs/heads/$branch"

    stack_id="$(api GET "/api/stacks?endpointId=$ep" | STACK="$name" python3 -c '
import json, os, sys
for s in json.load(sys.stdin):
    if s.get("Name") == os.environ["STACK"]:
        print(s["Id"]); break
else:
    sys.exit(1)
')" || die "$name not found on endpoint $ep"

    detail="$(api GET "/api/stacks/$stack_id?endpointId=$ep")"
    cur_ref="$(python3 -c '
import json, sys
d = json.load(sys.stdin)
print(((d.get("GitConfig") or {}).get("ReferenceName") or ""))' <<<"$detail")"
    cur_hash="$(python3 -c '
import json, sys
d = json.load(sys.stdin)
print(((d.get("GitConfig") or {}).get("ConfigHash") or ""))' <<<"$detail")"

    if [[ "$cur_ref" == "$ref" ]]; then
        log "$NODE ($name, stack $stack_id): already tracking $ref — skip"
        continue
    fi
    if [[ "$cur_hash" != "$live_sha" ]]; then
        die "$NODE: stack runs $cur_hash but origin/$branch is $live_sha —
       seeding mismatch. Repointing would move the host to different content
       on its next redeploy. Seed the branch at $cur_hash first."
    fi

    log "$NODE ($name, stack $stack_id): $cur_ref ($cur_hash) -> $ref"
    if [[ "$DRY_RUN" == 1 ]]; then
        continue
    fi

    # PUT /api/stacks/{id}/git/redeploy is the only route that moves a git
    # stack's ref (generic stack update is inline-only and 400s for git
    # stacks: "Invalid stack file content"). It redeploys the stack, but the
    # branch is seeded at the hash the stack already runs, so compose sees no
    # content change and applies a no-op. endpointId is required.
    api PUT "/api/stacks/$stack_id/git/redeploy?endpointId=$ep" \
        "$(python3 -c '
import json, sys
print(json.dumps({"RepositoryReferenceName": sys.argv[1], "Prune": True}))' "$ref")" \
        >/dev/null || die "$NODE: git redeploy (repoint) failed — stack left as-is"

    # The redeploy is async; poll the stack detail until GitConfig tracks the
    # new ref (up to ~90s — the route also re-clones the repo).
    for i in $(seq 1 18); do
        sleep 5
        new_ref="$(api GET "/api/stacks/$stack_id?endpointId=$ep" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(((d.get("GitConfig") or {}).get("ReferenceName") or ""))')" || true
        [[ "$new_ref" == "$ref" ]] && break
    done
    [[ "$new_ref" == "$ref" ]] || die "$NODE: repoint did not stick (ref is '$new_ref')"
    log "$NODE: repointed to $ref (compose content unchanged — no-op redeploy)"
done

if [[ "$DRY_RUN" == 1 ]]; then
    log "dry-run complete — no changes made"
else
    log "done. Verify with: gitops-autoupdate.sh status && gitops-setup.sh --status"
fi