#!/usr/bin/env bash
# =============================================================================
# gitops-autoupdate.sh — pause/resume Portainer GitOps auto-deploy per host.
# Runs on shannon (the gateway). Invoked by .github/workflows/ci-deploy.yml
# (operator step) or by hand.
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
# is never scheduled. So "pause" = repoint the host stacks to a second
# source ("lab-infra-manual", same repo, NO interval) and "resume" = repoint
# them back to the polled source ("lab-infra", 60 s). The canary workflow
# gitops-selftest stays on the polled source permanently — it is the
# always-on pipeline-health probe.
#
# Usage:
#   ./scripts/gitops-autoupdate.sh status                 # sources + per-stack mapping
#   ./scripts/gitops-autoupdate.sh pause  [node ...]      # default: all four hosts
#   ./scripts/gitops-autoupdate.sh resume [node ...]      # default: all four hosts
#   nodes: spark fermi oppy shannon
#
# Env overrides: PORTAINER_URL, PORTAINER_ADMIN_USER, PORTAINER_ADMIN_PASSWORD
# (same resolution as ci-redeploy.sh: ~/gateway-stack/.env).
# Exit: 0 = action completed and verified, 1 = any failure.
# =============================================================================

set -euo pipefail

GATEWAY_ENV="${GATEWAY_ENV:-$HOME/gateway-stack/.env}"
POLLED_SOURCE="${POLLED_SOURCE:-lab-infra}"
MANUAL_SOURCE="${MANUAL_SOURCE:-lab-infra-manual}"
PAUSED_INTERVAL="${PAUSED_INTERVAL:-87600h}"   # marker on stack-level AutoUpdate while paused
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
node_endpoint_id() {
    case "$1" in
        spark) echo 4 ;; fermi) echo 5 ;; oppy) echo 6 ;; shannon) echo 3 ;;
        *) return 1 ;;
    esac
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

# --- ensure the manual (unpolled) source exists --------------------------------
ensure_manual_source() { # -> source id
    local id url
    if id=$(source_id_by_name "$MANUAL_SOURCE" 2>/dev/null); then
        # make sure it is never scheduled (interval "" = no poll job)
        local cur
        cur=$(api GET "/api/gitops/sources" | SRC="$MANUAL_SOURCE" python3 -c '
import json, os, sys
for s in json.load(sys.stdin):
    if s.get("name") == os.environ["SRC"]:
        print(s.get("interval") or ""); break
')
        if [[ -n "$cur" ]]; then
            log "manual source exists with interval '$cur' — clearing it"
            api PUT "/api/gitops/sources/$id" '{"interval":""}' >/dev/null
        fi
        echo "$id"; return 0
    fi
    url=$(api GET "/api/gitops/sources" | POLLED="$POLLED_SOURCE" python3 -c '
import json, os, sys
for s in json.load(sys.stdin):
    if s.get("name") == os.environ["POLLED"]:
        print(s["url"]); break
else:
    sys.exit(1)
')
    log "creating manual source '$MANUAL_SOURCE' for $url (no interval)"
    api POST "/api/gitops/sources/git" \
        "$(python3 -c 'import json,sys; print(json.dumps({"name":sys.argv[1],"url":sys.argv[2],"tlsSkipVerify":False,"interval":""}))' "$MANUAL_SOURCE" "$url")" \
        | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])'
}

# --- repoint one stack to a source ---------------------------------------------
repoint_stack() { # <node> <source-id> <stack-autoupdate-interval>
    local node="$1" src="$2" interval="$3" sid ref path
    sid=$(stack_id_by_name "$node") || { log "ERROR: cannot resolve stack id for $node"; return 1; }
    # preserve the current branch + compose path
    read -r ref path < <(api GET "/api/stacks/$sid?endpointId=$(node_endpoint_id "$node")" | python3 -c '
import sys,json
s=json.load(sys.stdin)
g=s.get("GitConfig") or {}
print(g.get("ReferenceName","refs/heads/main"), g.get("ConfigFilePath") or s.get("EntryPoint",""))
')
    [[ -n "$ref" && -n "$path" ]] || { log "ERROR: $node: cannot read git config"; return 1; }
    api POST "/api/stacks/$sid/git?endpointId=$(node_endpoint_id "$node")" \
        "$(python3 -c 'import json,sys
print(json.dumps({"SourceID":int(sys.argv[3]),
                  "RepositoryReferenceName":sys.argv[1],
                  "ConfigFilePath":sys.argv[2],
                  "AutoUpdate":{"Interval":sys.argv[4],"Webhook":"","JobID":"","ForceUpdate":False,"ForcePullImage":False}}))' \
          "$ref" "$path" "$src" "$interval")" >/dev/null \
        || { log "ERROR: $node: repoint to source $src failed"; return 1; }
    log "$node: stack $sid -> source $src ($ref, $path)"
}

# --- verify: the requested workflows' artifacts point at the wanted source -----
verify_mapping() { # <wanted-source-id> <node ...>
    api GET "/api/gitops/workflows" | WSD="$1" NODES="${*:2}" python3 -c '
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
print("  verified: %s" % ", ".join(sorted(names)))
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
        if [[ "$node" == "gitops-selftest" ]]; then name="gitops-selftest"; ep=3; else name="$node-stack"; ep=$(node_endpoint_id "$node"); fi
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
    local nodes="${*:-$ALL_NODES}" node
    local mid; mid=$(ensure_manual_source) || die "cannot ensure manual source"
    log "manual source id=$mid (unpolled)"
    local failed=0
    for node in $nodes; do
        repoint_stack "$node" "$mid" "$PAUSED_INTERVAL" || failed=1
    done
    verify_mapping "$mid" $nodes || failed=1
    [[ $failed -eq 0 ]] || die "pause incomplete for: $nodes"
    log "PAUSED: $nodes now deploy only via forced redeploy (ci-redeploy.sh / DAG)"
}

cmd_resume() {
    local nodes="${*:-$ALL_NODES}" node
    local pid; pid=$(source_id_by_name "$POLLED_SOURCE") || die "polled source '$POLLED_SOURCE' not found"
    for node in $nodes; do
        repoint_stack "$node" "$pid" "$POLLED_INTERVAL" || die "resume failed for $node"
    done
    verify_mapping "$pid" $nodes || die "resume verification failed"
    log "RESUMED: $nodes back on '$POLLED_SOURCE' (interval-polled)"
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