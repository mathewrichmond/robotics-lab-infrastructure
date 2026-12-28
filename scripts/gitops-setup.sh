#!/usr/bin/env bash
# =============================================================================
# gitops-setup.sh — Idempotent Portainer GitOps wiring (run from SHANNON)
# -----------------------------------------------------------------------------
# Ensures, against the local Portainer CE instance (default http://localhost:9000):
#   1. A GitOps source "lab-infra" pointing at the lab repo (created only if
#      missing — creation requires GITOPS_GITHUB_TOKEN, a fine-grained PAT with
#      Contents: Read on the repo; an existing healthy source needs no token).
#   2. One Edge endpoint per requested node (delegates to portainer-edge-setup.sh).
#   3. One GitOps workflow per requested node:
#        artifact = hosts/<hostdir>/docker-compose.yml @ refs/heads/deploy/<node> in source lab-infra
#        target   = the node's edge endpoint
#
# MECHANISM (Portainer CE 2.45, verified 2026-10-06): the GitOps workflows API
# (GET /api/gitops/workflows*) is READ-ONLY — there is no workflow-create route.
# A workflow IS a git-backed compose stack, created with
#   POST /api/stacks/create/standalone/repository?endpointId=<N>
#   { Name, RepositoryURL, RepositoryReferenceName: "refs/heads/deploy/<node>",
#     ComposeFile, AdditionalFiles: [], AutoUpdate: {"Interval": "60s"},
#     SourceID: <lab-infra source id> }
# The stack name becomes the workflow name (must equal the compose top-level
# `name:` field — D5). SourceID reuses the source's stored token credentials,
# so no repo auth lives in the workflow. The stack tracks the node's peg branch
# (deploy/<node>). The stack-level 60s interval is REQUIRED by Portainer 2.45
# validation ("Webhook or Interval must be provided" on empty) and is
# deploy-inert: the source poll interval is "" (PAUSED), so the tracked ref is
# never refreshed from GitHub on a timer — deploys only happen via forced
# redeploy from a promote, ci-promote.sh / ci-redeploy.sh (peg model v2).
#
# ⚠ CUTOVER CONTRACT (docs/gitops-central-ops-plan.md §6): creating the workflow
# ARMS auto-deploy (60 s source sync). Before a node's workflow is created, that
# node must already have: (a) its edge agent refreshed with the printed
# EDGE_KEY, (b) the canonical env file seeded (gitops-env-seed.sh), (c) its old
# compose project stopped. Order matters — this script prints the checklist.
# (2026-12-29: the source poll is paused, so the timer is deploy-inert, but the
# ordering rule still stands for bring-up.)
#
# Usage:
#   ./scripts/gitops-setup.sh <node> [<node> ...]     # nodes: spark fermi oppy shannon
#   ./scripts/gitops-setup.sh --status                # list sources/workflows/endpoints
#
# shannon is special: its workflow targets Portainer's LOCAL endpoint (no edge
# agent provisioning), and the host-side swap (env seed, image mirror, project
# rename gateway-stack -> shannon-stack) is done by
# scripts/shannon-gitops-cutover.sh BEFORE this script creates the workflow.
#
# Env overrides: PORTAINER_URL, PORTAINER_ADMIN_USER, PORTAINER_ADMIN_PASSWORD
# (otherwise read from ~/gateway-stack/.env on the gateway).
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATEWAY_ENV="${GATEWAY_ENV:-$HOME/gateway-stack/.env}"

log() { echo "[gitops-setup] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

command -v curl >/dev/null || die "curl required"
command -v python3 >/dev/null || die "python3 required"

# --- Load Portainer credentials ---------------------------------------------
if [[ -f "$GATEWAY_ENV" ]]; then
    while IFS='=' read -r k v; do
        case "$k" in
            PORTAINER_URL|PORTAINER_ADMIN_USER|PORTAINER_ADMIN_PASSWORD)
                export "$k=${v%\"}" ;;
        esac
    done < <(grep -E '^(PORTAINER_URL|PORTAINER_ADMIN_USER|PORTAINER_ADMIN_PASSWORD)=' "$GATEWAY_ENV" 2>/dev/null || true)
fi
# .env holds PORTAINER_USERNAME/PORTAINER_PASSWORD — map to the vars the edge script expects
if [[ -z "${PORTAINER_ADMIN_USER:-}" && -f "$GATEWAY_ENV" ]] && grep -q '^PORTAINER_USERNAME=' "$GATEWAY_ENV"; then
    export PORTAINER_ADMIN_USER="$(grep -E '^PORTAINER_USERNAME=' "$GATEWAY_ENV" | cut -d= -f2- | tr -d '"')"
    export PORTAINER_ADMIN_PASSWORD="${PORTAINER_ADMIN_PASSWORD:-$(grep -E '^PORTAINER_PASSWORD=' "$GATEWAY_ENV" | cut -d= -f2- | tr -d '"')}"
fi
BASE_URL="${PORTAINER_URL:-http://localhost:9000}"; BASE_URL="${BASE_URL%/}"
export BASE_URL

# --- Node table ---------------------------------------------------------------
# bash 3.2-compatible lookup functions (no associative arrays): this script must
# run on shannon, where /usr/bin/env bash is Apple's bash 3.2 (declare -A needs 4+).
node_endpoint() { # node -> Portainer edge endpoint name
    case "$1" in
        spark) echo "spark-edge-node-01" ;;
        fermi) echo "fermi-edge-node-01" ;;
        oppy)  echo "oppy-edge-node-01" ;;
        shannon) echo "shannon-local" ;;   # Edge endpoint "shannon-local" (gateway edge agent, restored 2026-12-29 — the wiped Portainer has no built-in local endpoint)
        *) return 1 ;;
    esac
}
node_path() { # node -> compose artifact path in the repo
    case "$1" in
        spark) echo "hosts/spark-902f/docker-compose.yml" ;;
        fermi) echo "hosts/fermi/docker-compose.yml" ;;
        oppy)  echo "hosts/oppy/docker-compose.yml" ;;
        shannon) echo "hosts/shannon/docker-compose.yml" ;;
        *) return 1 ;;
    esac
}
node_workflow() { # node -> GitOps workflow name
    case "$1" in
        spark) echo "spark-stack" ;;
        fermi) echo "fermi-stack" ;;
        oppy)  echo "oppy-stack" ;;
        shannon) echo "shannon-stack" ;;
        *) return 1 ;;
    esac
}
node_is_local() { # node -> 0 when the node targets the local endpoint (no edge provisioning)
    [[ "$1" == "shannon" ]]
}

# --- Tiny API helper (python, prints JSON or exits 1) --------------------------
api() { # api <method> <path> [json-body]
    python3 - "$1" "$2" "${3:-}" <<'PY'
import json, os, sys, urllib.request, urllib.error
method, path, body = sys.argv[1], sys.argv[2], sys.argv[3]
base = os.environ["BASE_URL"]
tok = os.environ.get("PORTAINER_TOKEN", "")
req = urllib.request.Request(base + path, method=method,
                             data=json.dumps(json.loads(body)).encode() if body else None)
req.add_header("Content-Type", "application/json")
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

# --- Login ---------------------------------------------------------------------
login() {
    local resp
    resp=$(curl -s -m 10 -X POST "$BASE_URL/api/auth" -H 'Content-Type: application/json' \
        -d "{\"username\":\"${PORTAINER_ADMIN_USER:-admin}\",\"password\":\"${PORTAINER_ADMIN_PASSWORD}\"}") \
        || die "Portainer API at $BASE_URL unreachable"
    local tok
    tok=$(python3 -c 'import sys,json;print(json.load(sys.stdin).get("jwt",""))' <<<"$resp" 2>/dev/null || true)
    [[ -n "$tok" ]] || die "Portainer login failed as ${PORTAINER_ADMIN_USER:-admin}. Set PORTAINER_ADMIN_USER/PASSWORD or fix $GATEWAY_ENV."
    export PORTAINER_TOKEN="$tok"
}

# --- --status -------------------------------------------------------------------
# NOTE: inline python here must be macOS system-python compatible (3.9 — no
# backslashes inside f-string expressions; use %-formatting / pre-extracted vars).
if [[ "${1:-}" == "--status" ]]; then
    login
    echo "== GitOps sources =="
    api GET "/api/gitops/sources" | python3 -c 'import sys,json
for s in json.load(sys.stdin):
    i, n, st, iv, ub = s.get("id"), s.get("name"), s.get("status"), s.get("interval"), s.get("usedBy")
    print("  id=%s name=%r status=%s interval=%s usedBy=%s" % (i, n, st, iv, ub))'
    echo "== GitOps workflows =="
    api GET "/api/gitops/workflows" | python3 -c 'import sys,json
for w in json.load(sys.stdin):
    st = w.get("status", {})
    ws, wa, wt = st.get("source", {}).get("status"), st.get("artifact", {}).get("status"), st.get("target", {}).get("status")
    print("  id=%s name=%r src=%s art=%s tgt=%s" % (w.get("id"), w.get("name"), ws, wa, wt))
    for a in w.get("artifacts", []):
        t = a.get("target", {})
        for f in a.get("files", []):
            print("      artifact %r -> endpointId=%s %s @ %s (pathStatus=%s)" % (a.get("name"), t.get("endpointId"), f.get("path"), f.get("ref"), f.get("pathStatus")))
'
    echo "== Endpoints =="
    api GET "/api/endpoints?unrestricted=true" | python3 -c 'import sys,json
for e in json.load(sys.stdin):
    i, n, ty, st = e.get("Id"), e.get("Name"), e.get("Type"), e.get("Status")
    print("  Id=%s Name=%r Type=%s Status=%s" % (i, n, ty, st))'
    exit 0
fi

[[ $# -ge 1 ]] || die "usage: $0 <node>... | --status   (nodes: spark fermi oppy shannon)"

login

# --- Step 1: source ----------------------------------------------------------------
SOURCE_JSON=$(api GET "/api/gitops/sources")
# NOTE: pipe SOURCE_JSON into python — a bare $(python3 -c '...load(sys.stdin)') with no
# piped input blocks forever waiting on the terminal. (The 2026-10-06 gitops bring-up
# hung here for 3+ minutes before the bug was spotted.)
SOURCE_ID=$(python3 -c 'import sys,json
srcs = json.load(sys.stdin)
s = next((x for x in srcs if x["name"] == "lab-infra"), None)
print(s["id"] if s else "")' <<<"$SOURCE_JSON")
if [[ -z "$SOURCE_ID" ]]; then
    : "${GITOPS_GITHUB_TOKEN:?create the lab-infra source needs GITOPS_GITHUB_TOKEN (fine-grained PAT, Contents:Read on the lab repo)}"
    log "Creating GitOps source lab-infra ..."
    api POST "/api/gitops/sources/git" "$(python3 - <<PY
import json, os
print(json.dumps({"name": "lab-infra",
  "url": "https://github.com/mathewrichmond/robotics-lab-infrastructure",
  "interval": "60s",
  "connection": {"tlsSkipVerify": False,
                 "authentication": {"username": "x-access-token",
                                    "password": os.environ["GITOPS_GITHUB_TOKEN"]}},
  "access": {}}))
PY
)" >/dev/null
    SOURCE_JSON=$(api GET "/api/gitops/sources")
    SOURCE_ID=$(python3 -c 'import sys,json
srcs = json.load(sys.stdin)
s = next((x for x in srcs if x["name"] == "lab-infra"), None)
print(s["id"] if s else "")' <<<"$SOURCE_JSON")
    [[ -n "$SOURCE_ID" ]] || die "source creation failed"
    log "Created source lab-infra (id=$SOURCE_ID)."
else
    log "Source lab-infra already present (id=$SOURCE_ID)."
fi

# --- Steps 2+3 per node --------------------------------------------------------------
FAIL=0
for NODE in "$@"; do
    EP=$(node_endpoint "$NODE") || die "unknown node '$NODE' (known: spark fermi oppy)"
    WF=$(node_workflow "$NODE")
    PATH_IN_REPO=$(node_path "$NODE")
    log "=== node: $NODE (endpoint=$EP workflow=$WF) ==="

    # Edge endpoint (delegates to the battle-tested provisioning script).
    # Shannon uses its OWN edge endpoint ("shannon-local", the gateway edge
    # agent in controller-compose.yml) — 2026-12-29: the wiped Portainer has
    # no built-in local endpoint, so shannon is provisioned exactly like the
    # node agents.
    EDGE_KEY=""
    if [[ -x "$SCRIPT_DIR/portainer-edge-setup.sh" ]]; then
        EDGE_KEY=$("$SCRIPT_DIR/portainer-edge-setup.sh" "$EP" 2>/dev/null | awk -F'\t' -v n="$EP" '$1==n{print $2}')
        [[ -n "$EDGE_KEY" ]] || { log "FAILED: could not provision/resolve edge endpoint '$EP'"; FAIL=1; continue; }
    fi

    EP_ID=$(api GET "/api/endpoints?unrestricted=true" | python3 -c 'import sys,json
eps = json.load(sys.stdin)
e = next((x for x in eps if x["Name"] == "'"$EP"'"), None)
print(e["Id"] if e else "")')
    [[ -n "$EP_ID" ]] || { log "FAILED: endpoint '$EP' not found after provisioning"; FAIL=1; continue; }

    # Workflow (idempotent by name). Portainer 2.45: the GitOps workflows API is
    # READ-ONLY; a workflow is created by deploying a git-backed compose stack
    # (see header "MECHANISM"). Existence is checked via the read-only API.
    WF_EXISTS=$(api GET "/api/gitops/workflows" | python3 -c 'import sys,json
ws = json.load(sys.stdin)
w = next((x for x in ws if x["name"] == "'"$WF"'"), None)
print(w["id"] if w else "")')
    if [[ -n "$WF_EXISTS" ]]; then
        log "Workflow $WF already present (id=$WF_EXISTS) — leaving as-is."
    else
        log "Creating workflow $WF (artifact $PATH_IN_REPO @ refs/heads/deploy/$NODE -> endpointId $EP_ID) ..."
        if ! api POST "/api/stacks/create/standalone/repository?endpointId=$EP_ID" "$(python3 - <<PY
import json
print(json.dumps({"Name": "$WF",
  "RepositoryURL": "https://github.com/mathewrichmond/robotics-lab-infrastructure",
  "RepositoryReferenceName": "refs/heads/deploy/$NODE",
  "ComposeFile": "$PATH_IN_REPO",
  "AdditionalFiles": [],
  # Portainer 2.45 REJECTS an empty AutoUpdate interval on stack creation
  # ("Webhook or Interval must be provided") — every existing workflow on this
  # instance carries Interval "60s" (the read-only /api/gitops/workflows view
  # hides it as null). It is deploy-inert: the source poll is paused (source
  # Interval ""), so the tracked ref never refreshes on a timer; deploys only
  # happen via forced redeploy from a promote (peg model v2).
  "AutoUpdate": {"Interval": "60s"},
  "SourceID": $SOURCE_ID}))
PY
)" >/dev/null; then
            log "FAILED: workflow creation for $WF — see error above (common causes: source $SOURCE_ID unhealthy, endpoint $EP_ID missing, duplicate stack name, or the node's env files not seeded yet: deploys fail fast with 'env file not found')."
            FAIL=1
            continue
        fi
        log "Created workflow $WF (verify via '$0 --status')."
    fi

    FERMI_NOTES=""
    SHANNON_NOTES=""
    case "$NODE" in
        fermi) FERMI_NOTES="   NOTE (fermi): docker is root-only on this host — every step below runs with sudo.
   NOTE (fermi): the canonical env file needs two ALIAS keys beyond the .env copy
   (mlflow's boto3 wants AWS_SECRET_ACCESS_KEY; its Postgres URI is password-less,
   so libpq falls back to PGPASSWORD) — append to /var/lab/gitops/fermi.env:
        AWS_SECRET_ACCESS_KEY=<minio root password>
        PGPASSWORD=<postgres password>
   NOTE (fermi): workload images fermi-mlflow + fermi-model-dispatcher must exist
   on the host before the first GitOps deploy (GitOps cannot build): sudo docker
   compose -f <clone>/hosts/fermi/docker-compose.yml build."
        ;;
        shannon) SHANNON_NOTES="   NOTE (shannon): this workflow targets the edge endpoint
   'shannon-local' — the gateway edge agent (portainer_edge_agent in
   controller-compose.yml, restored 2026-12-29; the wiped Portainer has no
   built-in local endpoint). The checklist above applies from step 4 onward,
   with shannon specifics:
     * env files live ONLY in the gateway copy (the portainer container mounts
       ~/gateway-stack/gitops as /var/lab/gitops:ro):
         /Users/labadmin/gateway-stack/gitops/shannon.env          (shared + derived aliases)
         /Users/labadmin/gateway-stack/gitops/shannon-outpost.env  (outpost AUTHENTIK_TOKEN)
       Both are (re)generated from ~/gateway-stack/.env by
       scripts/shannon-gitops-cutover.sh — do not hand-edit. EXCEPTION:
       PORTAINER_EDGE_AGENT_ID / PORTAINER_EDGE_KEY are minted by
       scripts/portainer-edge-setup.sh shannon-local and must be written into
       shannon.env by hand (the cutover script does not manage them).
     * the agent container itself comes up with the shannon-controller project
       (controller-compose.yml), NOT this script; portainer restart: always
       keeps it alive across reboots.
     * the standalone lab-registry project (hosts/shannon/registry-compose.yml)
       must be up — every image ref in the stack is pulled from
       192.168.0.15:5000.
     * rollback: pause/delete this workflow, then
       scripts/shannon-gitops-cutover.sh --rollback (see plan doc §6.2)."
        ;;
    esac
    echo
    echo "=============================================================================="
    echo " CUTOVER CHECKLIST for $NODE (docs/gitops-central-ops-plan.md §6):"
    echo "   1. In the node's agent compose dir, set:"
    echo "        PORTAINER_EDGE_AGENT_ID=$EP"
    echo "        PORTAINER_EDGE_KEY=$EDGE_KEY"
    echo "   2. On the node: docker compose -f agent-compose.yml up -d   (refresh agent)"
    echo "      (fermi: with sudo; oppy: the agent also lives at ~/oppy-agent when"
    echo "       the repo clone is stale/uncredentialed)"
    echo "   3. Verify the endpoint shows connected ('$0 --status' / Portainer UI)"
    echo "   4. Seed the canonical env file IDENTICALLY to BOTH locations:"
    echo "        node:    /var/lab/gitops/<hostdir>.env   (gitops-env-seed.sh)"
    echo "        gateway: /Users/labadmin/gateway-stack/gitops/<hostdir>.env"
    echo "      Portainer runs the node's compose INSIDE ITS OWN CONTAINER, so D3"
    echo "      env_file host paths resolve against the GATEWAY filesystem (the"
    echo "      portainer container bind-mounts gateway-stack/gitops as /var/lab/gitops:ro)."
    echo "   5. On the node: docker compose version   (must be >= 2.24)"
    echo "   6. On the node: docker compose -p <OLD-PROJECT> down   (stop the pre-GitOps project)"
    echo "   7. Within ~60s the $WF workflow deploys the stack. Verify via"
    echo "      '$0 --status' (all three layers healthy) + docker ps on the node."
    echo "      NOTE: the first deploys may need a forced redeploy"
    echo "      (PUT /api/stacks/<id>/git/redeploy?endpointId=<EP_ID>) if a name"
    echo "      conflict or env-file gap blocks the auto cycle."
    echo "$FERMI_NOTES"
    echo "$SHANNON_NOTES"
    echo "=============================================================================="
done

exit "$FAIL"
