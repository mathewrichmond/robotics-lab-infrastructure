#!/usr/bin/env bash
# =============================================================================
# gitops-autoupdate.sh — pause/resume Portainer GitOps auto-deploy per host.
# Runs on shannon (the gateway). Operator-run (the DAG never calls it —
# while paused, Portainer simply does not poll).
# -----------------------------------------------------------------------------
# WHY: in the CI DAG model the GitHub Actions pipeline owns every redeploy —
# it builds and pushes images FIRST, then triggers ci-redeploy.sh. If
# Portainer's 60 s source poll redeploys a host right after a merge (before
# the CI build leg finishes), the host comes up on STALE images. So host
# workflows must be paused while the DAG is the deploy path.
#
# HOW (Portainer CE 2.45): the poll interval lives on the GitOps SOURCE, not
# on individual stacks — the source scheduler ticks every src.Interval and
# redeploys every artifact whose compose hash advanced (artifact-level
# AutoUpdate.Interval is NOT consulted by the scheduler; verified against
# api/gitops/scheduling/scheduler.go @ 2.45.1). A source with interval ""
# is never scheduled. So "pause" = set the 'lab-infra' source interval to ""
# (poll job stops; stacks KEEP their source credentials, so forced redeploys
# via ci-redeploy.sh / the DAG still clone fine) and "resume" = back to 60s.
# NOTE: this pauses polling for EVERY stack on the source, including the
# gitops-selftest canary — while the DAG is the deploy path that is intended.
# (An earlier design repointed stacks to a second unpolled source; that needs
# duplicate repo credentials in Portainer and breaks forced redeploys — do
# not reintroduce it.)
#
# Usage:
#   ./scripts/gitops-autoupdate.sh status                 # sources + per-stack mapping
#   ./scripts/gitops-autoupdate.sh pause  [node ...]      # verify nodes are on the source, then stop its poll
#   ./scripts/gitops-autoupdate.sh resume [node ...]      # restore the 60s poll
#   nodes: spark fermi oppy shannon
#
# Env overrides: PORTAINER_URL, PORTAINER_ADMIN_USER, PORTAINER_ADMIN_PASSWORD
# (same resolution as ci-redeploy.sh: ~/gateway-stack/.env).
# Exit: 0 = action completed and verified, 1 = any failure.
# =============================================================================

set -euo pipefail

GATEWAY_ENV="${GATEWAY_ENV:-$HOME/gateway-stack/.env}"
POLLED_SOURCE="${POLLED_SOURCE:-lab-infra}"
POLLED_INTERVAL="${POLLED_INTERVAL:-60s}"

log() { echo "[gitops-autoupdate] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

command -v curl >/dev/null || die "curl required"
command -v python3 >/dev/null || die "python3 required"

# --- credentials (same file/format as ci-redeploy.sh) -------------------------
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
export BASE_URL

api() { # api <method> <path> [json-body]
    python3 - "$1" "$2" "${3:-}" <<'PY'
import json, os, sys, urllib.request, urllib.error
method, path, body = sys.argv[1], sys.argv[2], sys.argv[3]
# Every request carries an explicit JSON body — Portainer rejects bodyless
# requests with 400 "Invalid request payload: EOF".
req = urllib.request.Request(os.environ["BASE_URL"] + path, method=method,
                             data=(body if body else "{}").encode())
req.add_header("Content-Type", "application/json")
tok = os.environ.get("PORTAINER_TOKEN", "")
if tok: req.add_header("Authorization", "Bearer " + tok)
try:
    with urllib.request.urlopen(req, timeout=20) as r:
        print(r.read().decode())
except urllib.error.HTTPError as e:
    sys.stderr.write("HTTP %s: %s\n" % (e.code, e.read().decode()[:500]))
    sys.exit(1)
except Exception as e:
    sys.stderr.write("ERR %s\n" % e)
    sys.exit(1)
PY
}

login() {
    local resp tok
    resp=$(curl -s -m 10 -X POST "$BASE_URL/api/auth" -H 'Content-Type: application/json' \
        -d "{\"username\":\"${PORTAINER_ADMIN_USER:-admin}\",\"password\":\"${PORTAINER_ADMIN_PASSWORD:-}\"}") \
        || die "Portainer API at $BASE_URL unreachable"
    tok=$(python3 -c 'import sys,json;print(json.load(sys.stdin).get("jwt",""))' <<<"$resp" 2>/dev/null || true)
    [[ -n "$tok" ]] || die "Portainer login failed."
    export PORTAINER_TOKEN="$tok"
}

# --- node tables (bash 3.2-safe) ----------------------------------------------
# Endpoint ids are NOT stable across Portainer rebuilds — resolve by NAME
# against the live API (same pattern as ci-redeploy.sh).
node_endpoint_name() {
    case "$1" in
        spark) echo "spark-edge-node-01" ;;
        fermi) echo "fermi-edge-node-01" ;;
        oppy)  echo "oppy-edge-node-01" ;;
        shannon) echo "shannon-local" ;;
        *) return 1 ;;
    esac
}
endpoint_id_by_name() { # endpoint name -> id (queries live API)
    api GET "/api/endpoints?unrestricted=true" | EPNAME="$1" python3 -c '
import json, os, sys
want = os.environ["EPNAME"]
for e in json.load(sys.stdin):
    if e.get("Name") == want:
        print(e["Id"]); break
else:
    sys.exit("endpoint %s not found" % want)
'
}
node_endpoint_id() {
    local cache_var="__EP_CACHE_$1"
    [[ -n "${!cache_var:-}" ]] && { echo "${!cache_var}"; return 0; }
    local id
    id=$(endpoint_id_by_name "$(node_endpoint_name "$1")") || return 1
    export "${cache_var}=$id"
    echo "$id"
}
node_stack_name() {
    case "$1" in
        spark) echo "spark-stack" ;; fermi) echo "fermi-stack" ;;
        oppy) echo "oppy-stack" ;; shannon) echo "shannon-stack" ;;
        *) return 1 ;;
    esac
}
ALL_NODES="spark fermi oppy shannon"

# Stack id by name on the node's endpoint (ids are not stable across
# Portainer rebuilds — always resolve live; same pattern as ci-redeploy.sh).
stack_id_by_name() { # <node>
    api GET "/api/stacks?endpointId=$(node_endpoint_id "$1")" | STACK="$1" python3 -c '
import json, os, sys
name = os.environ["STACK"] + "-stack"
for s in json.load(sys.stdin):
    if s.get("Name") == name:
        print(s["Id"]); break
else:
    sys.exit(1)
'
}

source_id_by_name() { # <name>
    api GET "/api/gitops/sources" | SRC="$1" python3 -c '
import json, os, sys
for s in json.load(sys.stdin):
    if s.get("name") == os.environ["SRC"]:
        print(s["id"]); break
else:
    sys.exit(1)
'
}

# --- set the source poll interval ------------------------------------------------
set_source_interval() { # <interval>  ("" = never scheduled)
    local sid cur
    sid=$(source_id_by_name "$POLLED_SOURCE") || { log "ERROR: source '$POLLED_SOURCE' not found"; return 1; }
    cur=$(api GET "/api/gitops/sources" | SRC="$POLLED_SOURCE" python3 -c '
import json, sys, os
for s in json.load(sys.stdin):
    if s.get("name") == os.environ.get("SRC"):
        print(s.get("interval") or ""); break
' 2>/dev/null || true)
    if [[ "$cur" == "$1" ]]; then
        log "source '$POLLED_SOURCE' interval already '$1'"
        return 0
    fi
    SRC="$POLLED_SOURCE" api PUT "/api/gitops/sources/$sid" \
        "$(python3 -c 'import json,sys; print(json.dumps({"interval":sys.argv[1]}))' "$1")" >/dev/null \
        || { log "ERROR: cannot set interval"; return 1; }
    log "source '$POLLED_SOURCE' (id $sid) interval: '$cur' -> '$1'"
}

# --- verify every host stack still points at the polled source -----------------
verify_all_on_source() { # [node ...]
    local pid
    pid=$(source_id_by_name "$POLLED_SOURCE") || { log "ERROR: source not found"; return 1; }
    api GET "/api/gitops/workflows" | WSD="$pid" NODES="${*:-$ALL_NODES}" python3 -c '
import json, os, sys
want = int(os.environ["WSD"])
names = {n + "-stack" for n in os.environ["NODES"].split()}
ok = True
seen = set()
for w in json.load(sys.stdin):
    if w["name"] not in names:
        continue
    seen.add(w["name"])
    for a in w.get("artifacts", []):
        for f in a.get("files", []):
            if f.get("sourceId") != want:
                print("  MISMATCH %s: sourceId=%s want=%s" % (w["name"], f.get("sourceId"), want))
                ok = False
for n in sorted(names - seen):
    print("  MISSING workflow %s" % n)
    ok = False
if not ok:
    sys.exit(1)
print("  verified: %s all on source %s" % (", ".join(sorted(names)), want))
'
}

# --- status ---------------------------------------------------------------------
cmd_status() {
    log "sources:"
    api GET "/api/gitops/sources" | python3 -c '
import json,sys
for s in json.load(sys.stdin):
    print("  id=%-3s %-20s interval=%-8s usedBy=%s" % (s["id"], s["name"], s.get("interval") or "-", s.get("usedBy")))
'
    log "stack -> source mapping:"
    for node in $ALL_NODES gitops-selftest; do
        local name ep sid
        if [[ "$node" == "gitops-selftest" ]]; then name="gitops-selftest"; ep=$(node_endpoint_id shannon); else name="$node-stack"; ep=$(node_endpoint_id "$node"); fi
        sid=$(api GET "/api/stacks?endpointId=$ep" | STACK="$name" python3 -c '
import json, os, sys
for s in json.load(sys.stdin):
    if s.get("Name") == os.environ["STACK"]:
        print(s["Id"]); break
' 2>/dev/null || echo "?")
        # GitSourceId only appears on the detail record, not the list endpoint
        src=$(api GET "/api/stacks/$sid?endpointId=$ep" | python3 -c '
import sys,json
s=json.load(sys.stdin)
print((s.get("GitConfig") or {}).get("SourceId") or s.get("GitSourceId") or "?")
' 2>/dev/null || echo "?")
        echo "  $node: stack $sid -> source $src"
    done
}

# --- pause / resume ---------------------------------------------------------------
cmd_pause() {
    local nodes="${*:-$ALL_NODES}"
    verify_all_on_source $nodes || die "some stacks are not on '$POLLED_SOURCE' — fix the mapping first (redeploy via ci-redeploy.sh after repointing)"
    set_source_interval "" || die "pause failed"
    log "PAUSED: '$POLLED_SOURCE' poll stopped — deploys only via forced redeploy (ci-redeploy.sh / DAG). Canary gitops-selftest also stops syncing while paused."
}

cmd_resume() {
    local nodes="${*:-$ALL_NODES}"
    verify_all_on_source $nodes || die "some stacks are not on '$POLLED_SOURCE' — fix the mapping first"
    set_source_interval "$POLLED_INTERVAL" || die "resume failed"
    log "RESUMED: '$POLLED_SOURCE' polling at $POLLED_INTERVAL — merge-to-main auto-deploy is live again. Do NOT run this while the DAG is also deploying (double-deploy race)."
}

# --- main -------------------------------------------------------------------------
ACTION="${1:-status}"; shift || true
login
case "$ACTION" in
    status) cmd_status ;;
    pause)  cmd_pause "$@" ;;
    resume) cmd_resume "$@" ;;
    *) die "unknown action '$ACTION' (status|pause|resume)" ;;
esac