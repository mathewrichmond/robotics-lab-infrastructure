#!/usr/bin/env bash
# =============================================================================
# Portainer CE Bootstrap + Edge Endpoint Provisioning (idempotent)
# -----------------------------------------------------------------------------
# Ensures a Portainer CE instance is correctly configured for lab edge agents,
# then creates one Edge endpoint per requested node and prints its EDGE_KEY.
#
# Why this exists (hard-won lessons baked into the flow):
#   1. The API login payload MUST use lowercase keys: {"username","password"}.
#      Capitalized "Username"/"Password" silently fails with HTTP 422 — the
#      same error the UI shows as "Failure / Unauthorized".
#   2. settings.EnforceEdgeID must be FALSE so endpoints are created WITHOUT a
#      forced UUID; the agent then self-registers its own EDGE_ID via the
#      X-PortainerAgent-EdgeID header on first poll. If EnforceEdgeID is true,
#      Portainer mints a random EdgeID at creation that can NEVER be changed
#      afterwards (PUT ignores it), and agents configured with stable names
#      like "<host>-edge-node-01" fail every poll with the misleading
#      "the device has not been trusted yet" error.
#   3. PUT /api/settings requires the FULL settings object — we GET, flip one
#      field in Python, and PUT the whole thing back.
#   4. POST /api/endpoints must be MULTIPART FORM (not JSON) with:
#        Name=<node-name>            (must be unique across endpoints!)
#        EndpointCreationType=4     (Edge Agent environment; NOT a "Type" field)
#        URL=http://portainer:9000  (non-empty required for edge type)
#        ContainerEngine=docker     # CRITICAL: empty value makes Portainer create the
#                                   endpoint as EdgeAgentOnKUBERNETES (type 7), which
#                                   Docker-based agents will never match!
#
# Usage:
#   ./scripts/portainer-edge-setup.sh [options] <NODE_NAME> [<NODE_NAME> ...]
#
# Options:
#   -u, --url BASE_URL      Portainer base URL (default: $PORTAINER_URL or http://localhost:9000)
#       --admin-user NAME   Admin username (default: admin)
#       --admin-pass PASS   Admin password (default: $PORTAINER_ADMIN_PASSWORD).
#                           If login fails and the instance has no users yet,
#                           this value is used to CREATE the admin account.
#   --candidate-env F  Extra dotenv file(s) to try as admin-password fallbacks
#                           (repeatable). Use for canonical credential stores
#                           that may have drifted ahead of the vault (see the
#                           GATEWAY_ENV fallback below).
#   -h, --help              Show help
#
# Environment: PORTAINER_URL / PORTAINER_ADMIN_USER / PORTAINER_ADMIN_PASSWORD overrides.
# Output (stdout): one machine-readable line per node on success: <NODE_NAME>\t<EDGE_KEY>
# Human diagnostics go to stderr. Exit 0 only if every node was provisioned.
# =============================================================================

set -euo pipefail

BASE_URL="${PORTAINER_URL:-http://localhost:9000}"
ADMIN_USER="admin"
ADMIN_PASS="${PORTAINER_ADMIN_PASSWORD:-}"
NODES=()

# If no explicit PORTAINER_ADMIN_PASSWORD was provided, fall back to the
# gateway's ~/gateway-stack/.env (PORTAINER_USERNAME / PORTAINER_PASSWORD) —
# the same mapping gitops-setup.sh performs when it delegates here. (The
# .env keys are unquoted in this lab's file; tr -d '"' is defensive.)
GATEWAY_ENV="${GATEWAY_ENV:-$HOME/gateway-stack/.env}"
if [[ -z "$ADMIN_PASS" && -f "$GATEWAY_ENV" ]]; then
    ADMIN_PASS="$(grep -E '^PORTAINER_PASSWORD=' "$GATEWAY_ENV" 2>/dev/null | cut -d= -f2- | tr -d '"' | head -1 || true)"
    _pt_user="$(grep -E '^PORTAINER_USERNAME=' "$GATEWAY_ENV" 2>/dev/null | cut -d= -f2- | tr -d '"' | head -1 || true)"
    if [[ -n "$_pt_user" ]]; then
        ADMIN_USER="$_pt_user"
    fi
fi

# Extra candidate env files (repeatable --candidate-env). Password CANDIDATES are
# tried in order — primary, then candidates — and the first that authenticates
# wins (candidates never override an explicit --admin-pass / env password that
# works). This covers credential drift: e.g. the live Portainer admin password
# was rotated by hand into gitops/shannon.env (2026-09-16, after the original
# was lost) while the vault still held the stale value; without a candidate
# fallback every automation that passes the vault password failed to log in.
CANDIDATE_ENVS=()
# Prints the PORTAINER_PASSWORD value from an env file, or nothing. Env files
# carry comments, so uncommented assignments only are considered, and the
# LAST one wins (rotations are appended by the gitops env tooling, so the
# newest rotation sits at the bottom).
_extract_password() { # file -> value or empty
    grep -E '^PORTAINER_PASSWORD=' "$1" 2>/dev/null \
        | grep -vE '^[[:space:]]*#' | cut -d= -f2- | tr -d '"' | tail -1 || true
}

log() { echo "[portainer-edge-setup] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }
# Auth-safe diagnostics: the ansible caller runs this with no_log (stdout is
# consumed as machine-readable keys), but its stderr is censored too — a bare
# die leaves zero breadcrumbs. Mirror safe status lines into this log so a
# failed provisioning is diagnosable from the host. Never log passwords/tokens.
DIAG_LOG="${PORTAINER_SETUP_DIAG_LOG:-/tmp/portainer-edge-setup.log}"
diag() { echo "[portainer-edge-setup $(date -u +%Y-%m-%dT%H:%M:%SZ) ${HOSTNAME:-$(hostname -s 2>/dev/null || echo host)}] $*" >>"$DIAG_LOG" 2>/dev/null || true; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        -u|--url) BASE_URL="$2"; shift 2 ;;
        --admin-user) ADMIN_USER="$2"; shift 2 ;;
        --admin-pass) ADMIN_PASS="$2"; shift 2 ;;
        --candidate-env) CANDIDATE_ENVS+=("$2"); shift 2 ;;
        -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//' | head -45; exit 0 ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *) NODES+=("$1"); shift ;;
    esac
done
[[ ${#NODES[@]} -ge 1 ]] || { log "at least one node name is required, e.g. fermi-edge-node-01"; exit 1; }

command -v curl >/dev/null     || die "curl not found"
command -v python3 >/dev/null  || die "python3 not found"
BASE_URL="${BASE_URL%/}"

# --- Step 1: wait for the Portainer API to be up ------------------------------
# Fail fast when there is no password at all: with no --admin-pass and no
# --candidate-env the script could never authenticate, and dying during the
# 120s API wait would mask that as an "API not ready" timeout (a converge on
# a runner without the vault passphrase hit exactly this shape). The live .env
# (GATEWAY_ENV) was already consulted above, so an empty ADMIN_PASS here means
# the caller passed nothing usable.
if [[ -z "$ADMIN_PASS" && ${#CANDIDATE_ENVS[@]} -eq 0 ]]; then
    diag "FAIL: no admin password available (empty ADMIN_PASS, no candidate envs)"
    die "no admin password available: neither --admin-pass/PORTAINER_ADMIN_PASSWORD nor $GATEWAY_ENV (PORTAINER_PASSWORD) provided one, and no --candidate-env was passed"
fi

log "Waiting for $BASE_URL/api/status ..."
diag "start: url=$BASE_URL admin_user=$ADMIN_USER pass_source=$([[ -n $ADMIN_PASS ]] && echo provided || echo empty) candidates=${#CANDIDATE_ENVS[@]} nodes=${NODES[*]}"
READY=0
for _ in $(seq 1 60); do
    if curl -sf -m 5 "$BASE_URL/api/status" >/dev/null 2>&1; then READY=1; break; fi
    sleep 2
done
[[ $READY == 1 ]] || { diag "FAIL: API not ready at $BASE_URL after ~120s"; die "Portainer API at $BASE_URL did not become ready within ~120s"; }
log "API is up."
diag "API is up."

# --- Step 2: authenticate (or bootstrap admin on a fresh instance) ------------
login() { # login <password> -> prints jwt or nothing
    local resp
    resp=$(curl -s -m 10 -X POST "$BASE_URL/api/auth" \
        -H 'Content-Type: application/json' \
        -d "{\"username\":\"$ADMIN_USER\",\"password\":\"$1\"}") && \
    python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("jwt",""))' <<<"$resp" 2>/dev/null || true
}

TOKEN=""
if [[ -n "$ADMIN_PASS" ]]; then TOKEN="$(login "$ADMIN_PASS")"; fi
[[ -n "$TOKEN" ]] || diag "login with primary password failed"
if [[ -z "$TOKEN" && ${#CANDIDATE_ENVS[@]} -gt 0 ]]; then
    # Primary password did not authenticate — try canonical credential stores
    # before giving up (drift fallback; see CANDIDATE_ENVS comment above).
    for _cenv in "${CANDIDATE_ENVS[@]}"; do
        [[ -f "$_cenv" ]] || { log "candidate env file missing: $_cenv"; continue; }
        _cpass="$(_extract_password "$_cenv")"
        [[ -n "$_cpass" ]] || continue
        [[ "$_cpass" == "$ADMIN_PASS" ]] && continue
        log "Login with primary password failed — trying candidate from $_cenv ..."
        TOKEN="$(login "$_cpass")"
        if [[ -n "$TOKEN" ]]; then
            ADMIN_PASS="$_cpass"
            log "Authenticated using the candidate from $_cenv (the primary password is stale)."
            break
        fi
    done
fi
if [[ -z "$TOKEN" && ${#CANDIDATE_ENVS[@]} -gt 0 ]]; then
    log "HINT: the live admin password drifted from every known source. Recover it"
    log "from the canonical store, then either update vars/vault.yml or align the"
    log "store to the vault value (the Portainer admin API allows self-service"
    log "password changes via PUT /api/users/<id> while authenticated)."
fi
if [[ -z "$TOKEN" && -n "$ADMIN_PASS" ]]; then
    # Fresh instance: POST /api/users is allowed unauthenticated ONLY when zero
    # users exist yet, and its payload uses CAPITALIZED keys (Go struct tags),
    # unlike the auth endpoint which requires lowercase. Role 1 = administrator.
    log "Login failed — attempting fresh-instance admin creation via POST /api/users ..."
    CREATION=$(curl -s -m 10 -X POST "$BASE_URL/api/users" \
        -H 'Content-Type: application/json' \
        -d "{\"Username\":\"$ADMIN_USER\",\"Password\":\"$ADMIN_PASS\",\"Role\":1}")
    if python3 -c 'import sys,json;d=json.load(sys.stdin);exit(0 if d.get("Id") else 1)' <<<"$CREATION" 2>/dev/null; then
        log "Created user '$ADMIN_USER'; re-logging in."
        TOKEN="$(login "$ADMIN_PASS")"
    fi
fi
[[ -n "$TOKEN" ]] || { diag "FAIL: cannot authenticate as $ADMIN_USER (primary + ${#CANDIDATE_ENVS[@]} candidates exhausted)"; die "cannot authenticate as $ADMIN_USER. If the account exists with an unknown password, reset it from another admin session (PUT /api/users/<id>) or wipe the portainer data volume and retry."; }
diag "authenticated as $ADMIN_USER."

# --- Step 3: ensure settings.EnforceEdgeID=false ------------------------------
SETTINGS=$(curl -sf -m 10 "$BASE_URL/api/settings" -H "Authorization: Bearer $TOKEN") \
    || die "GET /api/settings failed"
if [[ "$(python3 -c 'import sys,json;print(str(bool(json.load(sys.stdin).get("EnforceEdgeID"))).lower())' <<<"$SETTINGS")" == "false" ]]; then
    log "settings.EnforceEdgeID already false — no change."
else
    NEW_SETTINGS=$(python3 -c 'import sys,json;d=json.load(sys.stdin);d["EnforceEdgeID"]=False;print(json.dumps(d))' <<<"$SETTINGS")
    curl -sf -m 10 -X PUT "$BASE_URL/api/settings" \
        -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
        -d "$NEW_SETTINGS" >/dev/null || die "PUT /api/settings failed (full-object update required)"
    log "Set settings.EnforceEdgeID=false so agents self-register their EDGE_ID on first poll."
fi

# --- Step 4: ensure one Edge endpoint per node, print keys -------------------
FAIL=0
for NODE in "${NODES[@]}"; do
    EXISTING=$(curl -s -m 10 "$BASE_URL/api/endpoints?unrestricted=true" \
        -H "Authorization: Bearer $TOKEN") || die "GET /api/endpoints failed for '$NODE'"
    KEY=$(python3 -c '
import sys, json
eps = json.load(sys.stdin)
ep = next((e for e in eps if e.get("Name") == sys.argv[1]), None)
print(ep.get("EdgeKey", "") or "" if ep else "")' "$NODE" <<<"$EXISTING")

    if [[ -n "$KEY" ]]; then
        log "Endpoint '$NODE' already exists — reusing its key."
    else
        # Multipart form POST is mandatory (JSON bodies fail Name validation).
        CREATION=$(curl -s -m 20 -X POST "$BASE_URL/api/endpoints" \
            -H "Authorization: Bearer $TOKEN" \
            -F "Name=$NODE" \
            -F "EndpointCreationType=4" \
            -F "URL=http://portainer:9000" \
            -F "ContainerEngine=docker")
        KEY=$(python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("EdgeKey","") or "")' <<<"$CREATION" 2>/dev/null || true)
        if [[ -z "$KEY" ]]; then
            log "FAILED to create endpoint '$NODE': $(head -c 300 <<<"$CREATION")"
            FAIL=1; continue
        fi
        log "Created Edge endpoint '$NODE' (self-registering, trusted by default)."
    fi

    # Machine-readable output for .env consumption: <node>\t<key>
    printf '%s\t%s\n' "$NODE" "$KEY"
done

[[ $FAIL == 0 ]] || die "one or more endpoints could not be provisioned."
diag "done: all ${#NODES[@]} node(s) provisioned."
log "Done. Set each agent's EDGE_KEY env var from its line above (EDGE_ID=<same name>). Agents self-trust on first poll — no manual trust step needed."