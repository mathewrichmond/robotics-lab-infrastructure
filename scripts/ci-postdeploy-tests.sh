#!/usr/bin/env bash
# =============================================================================
# ci-postdeploy-tests.sh — CI test step: probe every host after a deploy.
# Runs on shannon (the gateway). Invoked by .github/workflows/ci-deploy.yml
# after ci-redeploy.sh, or by hand.
# -----------------------------------------------------------------------------
# Two probe kinds (ci/probes.yml):
#   http      — curl the URL; 2xx/3xx passes, optionally + expect_body match
#               and forbid_body (body must NOT contain a marker). With
#               fail_on_status: false the status code is advisory and
#               expect_body alone decides (used by the vault probe, which
#               answers 403 without a token).
#   container — the named container is Running on its host, and HEALTHY when
#               the container defines a docker healthcheck (a bare running
#               check waves crash loops through: oppy_vllm read as running
#               between restart attempts while down for two days, 2026-12)
# `host: gateway` probes run on this machine; `host: <endpoint-name>` probes
# list the node's containers through the Portainer edge API (proven path:
# GET /api/endpoints/<id>/docker/containers/json). Endpoint NAMES are resolved
# to live ids via /api/endpoints — ids are not stable across Portainer
# rebuilds (the 2026-12-20 wipe re-id'd every endpoint). Node HTTP probes run
# via `docker exec` in an existing container on that node (create at
# /api/endpoints/<id>/docker/containers/<name>/exec, start at
# /docker/exec/<id>/start) — fermi's firewall blocks LAN-inbound, so
# node-local probes are the only portable ones.
#
# Usage:
#   ./scripts/ci-postdeploy-tests.sh            # all probes
#   ./scripts/ci-postdeploy-tests.sh --quick    # gateway-only probes (pre-gate)
#   ./scripts/ci-postdeploy-tests.sh --node <node>   # only that node's probes
#     (host-scoped probes + "<node>-"-named gateway probes). Generic gateway
#     probes are excluded for edge nodes: shannon deploys bounce
#     portainer/vault/npm, so they would false-fail a spark/fermi/oppy promote
#     mid-redeploy. Shannon promotes gate on all gateway probes.
#
# Env overrides: PORTAINER_URL, PORTAINER_ADMIN_USER, PORTAINER_ADMIN_PASSWORD
# (same resolution as gitops-setup.sh / ci-redeploy.sh).
# Exit: 0 = all probes passed, 1 = at least one failed.
# =============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GATEWAY_ENV="${GATEWAY_ENV:-$HOME/gateway-stack/.env}"
PROBES="${PROBES:-$REPO_ROOT/ci/probes.yml}"

log()  { echo "[ci-test] $*"; }
fail() { echo "::error::ci-test: $*" >&2; FAILED=1; }

command -v curl >/dev/null || { echo "curl required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 required" >&2; exit 1; }
[[ -f "$PROBES" ]] || { echo "missing probes file $PROBES" >&2; exit 1; }

# gateway-container probes inspect containers via the local docker CLI. When
# this script runs on a REMOTE host (workstation-driven recovery, or any
# runner that is not shannon), the local docker is the wrong daemon — the
# gateway's containers are visible through the Portainer API instead.
GATEWAY_LOCAL=1
if ! command -v docker >/dev/null 2>&1 || \
   ! docker info >/dev/null 2>&1; then
    GATEWAY_LOCAL=0
fi

# --- Portainer credentials + API (same pattern as ci-redeploy.sh) ------------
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

portainer_api() { # portainer_api <method> <path> [json-body] -> body on stdout
    # Portainer rejects bodyless POSTs with 400 "Invalid request payload: EOF",
    # so every call must carry an explicit JSON body (default "{}").
    python3 - "$1" "$2" "${3:-{}}" <<'PY'
import json, os, sys, urllib.request, urllib.error
method, path, body = sys.argv[1], sys.argv[2], sys.argv[3]
data = body.encode() if method != "GET" else None
req = urllib.request.Request(os.environ["BASE_URL"] + path, data=data, method=method)
req.add_header("Content-Type", "application/json")
tok = os.environ.get("PORTAINER_TOKEN", "")
if tok: req.add_header("Authorization", "Bearer " + tok)
try:
    with urllib.request.urlopen(req, timeout=60) as r:
        print(r.read().decode())
except urllib.error.HTTPError as e:
    sys.stderr.write("ERR %s %s\n" % (e.code, e.read().decode()[:200]))
    sys.exit(1)
except Exception as e:
    sys.stderr.write("ERR %s\n" % e)
    sys.exit(1)
PY
}

login() {
    local resp tok
    resp=$(curl -s -m 10 -X POST "$BASE_URL/api/auth" -H 'Content-Type: application/json' \
        -d "{\"username\":\"${PORTAINER_ADMIN_USER:-admin}\",\"password\":\"${PORTAINER_ADMIN_PASSWORD:-}\"}") || return 1
    tok=$(python3 -c 'import sys,json;print(json.load(sys.stdin).get("jwt",""))' <<<"$resp" 2>/dev/null || true)
    [[ -n "$tok" ]] || return 1
    export PORTAINER_TOKEN="$tok"
}

# --- node helpers via Portainer edge API --------------------------------------
# Container health gate: $1 endpoint-id, $2 container name. Passes when the
# container is Running AND (no healthcheck OR Health.Status == "healthy").
# Prints the failing reason on stdout for the probe log.
node_container_health() {
    portainer_api GET "/api/endpoints/$1/docker/containers/json" \
        | NAME="$2" python3 -c 'import json, os, sys
name = os.environ["NAME"]
try:
    data = json.load(sys.stdin)
except Exception:
    print("listing failed"); sys.exit(1)
for c in data:
    if name in [n.lstrip("/") for n in (c.get("Names") or [])]:
        st = c.get("State")
        if st != "running":
            print("state=%s" % st); sys.exit(1)
        h = ((c.get("Health") or {}).get("Status") or "")
        if h not in ("", "none", "healthy"):
            print("health=%s" % h); sys.exit(1)
        sys.exit(0)
print("missing"); sys.exit(1)
' 2>/dev/null
}

# Run a command inside an EXISTING container on a node; command output lands
# on stdout. Docker exec is container-scoped: create at
# /containers/<name>/exec, then start at /exec/<id>/start (the stream comes
# back from the start call — verified live on fermi 2026-12-18).
# $1 endpoint-id, $2 container name, $3 shell command string.
node_exec() { # <endpoint-id> <container> <command>
    local ep="$1" cont="$2" cmd="$3" execid create_resp
    create_resp=$(portainer_api POST "/api/endpoints/$ep/docker/containers/$cont/exec" \
        "$(python3 -c 'import json,sys; print(json.dumps({"AttachStdout":True,"AttachStderr":True,"Cmd":["/bin/sh","-c",sys.argv[1]]}))' "$cmd")") || {
        echo "node_exec: exec create failed on $ep/$cont" >&2; return 1; }
    execid=$(printf '%s' "$create_resp" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("Id",""))' 2>/dev/null)
    [[ -n "$execid" ]] || { echo "node_exec: exec create failed on $ep/$cont" >&2; return 1; }
    portainer_api POST "/api/endpoints/$ep/docker/exec/$execid/start" \
        "$(python3 -c 'import json,sys; print(json.dumps({"Detach":False,"Tty":False}))')"
}

# --- endpoint name -> id resolution --------------------------------------------
# Endpoint ids are NOT stable across Portainer rebuilds: the 2026-12-20 data
# wipe re-assigned every id (spark 4->1, fermi 5->2, oppy 6->4) and probes
# pinning numeric ids silently stopped matching their nodes. probes.yml
# therefore carries endpoint NAMES; resolve them to live ids via the API
# (cached per run). Numeric host values pass through unchanged (compat).
node_endpoint_name() { # node -> Portainer endpoint name
    case "$1" in
        spark)   echo "spark-edge-node-01" ;;
        fermi)   echo "fermi-edge-node-01" ;;
        oppy)    echo "oppy-edge-node-01" ;;
        shannon) echo "shannon-local" ;;
        *) return 1 ;;
    esac
}

resolve_endpoint_id() { # <endpoint-name | numeric-id> -> endpoint id on stdout
    local want="$1" cache_var id
    [[ "$want" =~ ^[0-9]+$ ]] && { echo "$want"; return 0; }
    cache_var="__EPCACHE_${want//[!a-zA-Z0-9]/_}"
    [[ -n "${!cache_var:-}" ]] && { echo "${!cache_var}"; return 0; }
    id=$(portainer_api GET "/api/endpoints?unrestricted=true" \
        | EPNAME="$want" python3 -c 'import json, os, sys
want = os.environ["EPNAME"]
try:
    eps = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for e in eps:
    if e.get("Name") == want:
        print(e["Id"]); sys.exit(0)
sys.exit(1)' 2>/dev/null) || {
        echo "resolve: endpoint '$want' not found on this Portainer" >&2; return 1; }
    export "${cache_var}=$id"
    echo "$id"
}

# --- probe implementations -----------------------------------------------------
probe_http_gateway() { # <url> <expect_body> <timeout> <retries> <fail_on_status> <expect_any> <forbid_body> [interval_s]
    local url="$1" expect="$2" t="${3:-10}" n="${4:-3}" fos="${5:-true}" any="${6:--}" forbid="${7:--}" iv="${8:-5}" i code body
    for i in $(seq 1 "$n"); do
        body=$(curl -s -w '\n%{http_code}' --max-time "$t" "$url" 2>/dev/null) || body=$'\n000'
        code="${body##*$'\n'}"
        body="${body%$'\n'*}"
        # fail fast (no retry) on a forbidden body marker
        if [[ -n "$forbid" && "$forbid" != "-" && "$body" == *"$forbid"* ]]; then
            return 2
        fi
        # pass if: status listed in expect_any, or (2xx/3xx or advisory-status
        # with a matching expect_body), or plain 2xx/3xx with no expect
        if [[ ",${any}," == *",${code},"* ]]; then
            return 0
        fi
        if [[ -n "$expect" && "$expect" != "-" ]]; then
            if { [[ "$code" =~ ^(2|3) ]] || [[ "$fos" == "false" ]]; } && [[ "$body" == *"$expect"* ]]; then
                return 0
            fi
        else
            [[ "$code" =~ ^(2|3) ]] && return 0
        fi
        sleep "${iv}"
    done
    return 1
}

probe_container_gateway() { # <container> — Running + healthy when healthchecked
    local st hc
    st=$(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null) || return 1
    [[ "$st" == "running" ]] || { echo "state=$st"; return 1; }
    hc=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2>/dev/null) || hc=none
    case "$hc" in
        none|"") return 0 ;;
        healthy) return 0 ;;
        *) echo "health=$hc"; return 1 ;;
    esac
}

FAILED=0
PASSED=0
QUICK=0
NODE_FILTER=""
NODE_PROBE_HOSTS=""   # must be initialized: set -u + full-suite runs never set it
[[ "${1:-}" == "--quick" ]] && QUICK=1
if [[ "${1:-}" == "--node" ]]; then
    NODE_FILTER="${2:-}"
    [[ -n "$NODE_FILTER" ]] || { echo "usage: $0 --node <spark|fermi|oppy|shannon>" >&2; exit 1; }
    case "$NODE_FILTER" in
        spark)  NODE_PROBE_HOSTS="$(node_endpoint_name spark)" ;;
        fermi)  NODE_PROBE_HOSTS="$(node_endpoint_name fermi)" ;;
        oppy)   NODE_PROBE_HOSTS="$(node_endpoint_name oppy)" ;;
        shannon) NODE_PROBE_HOSTS="gateway" ;;
        *) echo "unknown node '$NODE_FILTER' (spark fermi oppy shannon)" >&2; exit 1 ;;
    esac
fi
export QUICK NODE_FILTER NODE_PROBE_HOSTS

# --- shannon gate: Vault must be unsealed before gateway probes run ----------
# A forced shannon redeploy leaves Vault SEALED until auto_unseal.py posts
# shares (ci-redeploy.sh now fails loud on that too, but this script also runs
# standalone). Probing lab_mcp / prometheus rules etc. against a sealed Vault
# produces confusing secondary failures; gate on the root cause first and
# report it as ONE clear failure. Runs for gateway-scoped probe sets: no
# --node filter (all probes), --quick, or --node shannon.
vault_health_body() { # -> vault /v1/sys/health JSON body, or "" if unreachable
    # Vault's port is published by the gateway's Colima VM. On shannon's
    # gateway host that's localhost; from any remote runner (e.g. this
    # workstation driving the 2026-12-21 recovery) the LAN IP is the only
    # path. VAULT_URL overrides; localhost is tried first only when the
    # default is in play, so a remote runner doesn't waste a timeout per
    # poll.
    local body url="${VAULT_URL:-}"
    if [[ -z "$url" ]]; then
        body=$(curl -s -m 3 http://localhost:8200/v1/sys/health 2>/dev/null) || body=""
        [[ -n "$body" ]] && { printf '%s' "$body"; return 0; }
        url="http://192.168.0.15:8200"
    fi
    curl -s -m 5 "$url/v1/sys/health" 2>/dev/null || true
}

wait_vault_unsealed() { # [retries] [interval_s]
    # Poll /v1/sys/health (public), NOT /v1/seal-status: on Vault 2.x an
    # unauthenticated seal-status answers 403 "permission denied" with NO
    # "sealed" key, which false-failed this gate against an unsealed Vault
    # (2026-12-21). While sealed, health answers 503 but the body still
    # carries sealed:true.
    local n="${VAULT_GATE_RETRIES:-36}" iv="${VAULT_GATE_INTERVAL:-5}" i sealed body
    for i in $(seq 1 "$n"); do
        body=$(vault_health_body)
        sealed=$(printf '%s' "$body" \
            | python3 -c 'import sys,json;print(json.load(sys.stdin).get("sealed"))' 2>/dev/null || echo "?")
        if [[ "$sealed" == "False" ]]; then
            log "vault is unsealed — running probes"
            return 0
        fi
        sleep "$iv"
    done
    return 1
}
if [[ -z "$NODE_FILTER" || "$NODE_FILTER" == "shannon" || "$QUICK" == "1" ]]; then
    if ! wait_vault_unsealed; then
        fail "vault still sealed after $(( ${VAULT_GATE_RETRIES:-36} * ${VAULT_GATE_INTERVAL:-5} ))s — shannon gateway services (lab_mcp, vault-backed tools) are degraded; unseal Vault (~/gateway-stack/auto_unseal.py) before trusting probe results"
        log "done: passed=$PASSED failed=$FAILED (vault gate)"
        exit "$FAILED"
    fi
fi

# Parse probes.yml — PyYAML when available, else the minimal indent parser
# below (probes are flat lists of scalar key: value pairs).
parse_probes() {
    python3 - "$PROBES" "$QUICK" "$NODE_PROBE_HOSTS" <<'PY'
import sys, os
probes_file, quick = sys.argv[1], sys.argv[2] == "1"
node_hosts = sys.argv[3] if len(sys.argv) > 3 else ""
try:
    import yaml
    docs = list(yaml.safe_load_all(open(probes_file)))
    probes = docs[0]["probes"]
except ImportError:
    probes = []
    cur = None
    in_probes = False
    for raw in open(probes_file):
        line = raw.rstrip("\n")
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped == "probes:":
            in_probes = True
            continue
        if not in_probes:
            continue
        if stripped.startswith("- "):
            cur = {}
            probes.append(cur)
            stripped = stripped[2:]
        if cur is None:
            continue
        if ":" in stripped:
            k, _, v = stripped.partition(":")
            v = v.strip()
            # strip ONE matched pair of surrounding quotes (single or double).
            # The old strip('"') left YAML single quotes intact, so quoted
            # values like expect_body: '"status":"ok"' kept their ' delimiters
            # and never matched — gateway-mcp-health false-failed every run
            # (2026-12-21) and vault's forbid_body was silently inert.
            if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
                v = v[1:-1]
            cur[k.strip()] = v
for p in probes:
    if quick and p.get("host") != "gateway":
        continue
    # --node keeps the node's probes only: host-scoped container probes on
    # the node's endpoint id, plus gateway http probes whose name starts with
    # "<node>-". Generic gateway probes are NOT included: shannon deploys
    # bounce portainer/vault/npm, so gateway-only probes would false-fail a
    # spark/fermi/oppy promote mid-redeploy. Shannon promotes gate on all of
    # them anyway (node "shannon" has no prefix; everything gateway stays).
    if node_hosts and not quick:
        h = str(p.get("host", "gateway"))
        nm = str(p.get("name", ""))
        if h != "gateway":
            if h != node_hosts:
                continue
        elif node_hosts != "gateway":
            node_prefix = ""
            for npfx, nhosts in (("spark", "spark-edge-node-01"),
                                 ("fermi", "fermi-edge-node-01"),
                                 ("oppy", "oppy-edge-node-01")):
                if nhosts == node_hosts:
                    node_prefix = npfx
            if node_prefix and not nm.startswith(node_prefix + "-"):
                continue
    print("|".join(str(p.get(k, d)) for k, d in [
        ("name", "?"), ("host", "gateway"), ("kind", "http"), ("url", "-"),
        ("container", "-"), ("expect_body", "-"), ("timeout_s", "10"),
        ("retries", "3"), ("fail_on_status", "true"), ("expect_any", "-"),
        ("forbid_body", "-"), ("interval_s", "-")]))
PY
}

login || { log "ERROR: Portainer login failed — node probes need the API"; }

while IFS='|' read -r name host kind url container expect t n fos any forbid iverval; do
    [[ -z "$name" ]] && continue
    # normalize: unset interval ("-" sentinel or empty) -> let per-kind defaults apply
    [[ "$iverval" =~ ^[0-9]+$ ]] || iverval=""
    case "$kind" in
        http)
            if [[ "$host" == "gateway" ]]; then
                probe_http_gateway "$url" "$expect" "$t" "$n" "${fos:-true}" "${any:--}" "${forbid:--}" "${iverval:-5}"
                rc=$?
                if [[ $rc -eq 0 ]]; then
                    log "PASS $name ($url)"
                    PASSED=$((PASSED+1))
                elif [[ $rc -eq 2 ]]; then
                    fail "$name: $url body contains forbidden marker '${forbid}'"
                else
                    fail "$name: $url did not become healthy"
                fi
            else
                # node-local http probe via docker exec in an existing container
                ep_id=$(resolve_endpoint_id "$host") || { fail "$name: endpoint '$host' not found"; continue; }
                out=$(node_exec "$ep_id" "$container" "curl -s -o /dev/null -w '%{http_code}' --max-time $t '$url'" 2>/dev/null)
                if [[ "$out" =~ ^[23] ]]; then
                    log "PASS $name (node $host: $url)"
                    PASSED=$((PASSED+1))
                else
                    fail "$name: node $host probe of $url got '$out'"
                fi
            fi
            ;;
        container)
            # container probes RETRY: the just-finished redeploy may still be
            # recreating containers asynchronously (Portainer pulls then recreates
            # after the redeploy API returns), and edge tunnels flake — a single
            # listing/ps check false-fails (observed live in run 50354207182).
            if [[ "$host" == "gateway" ]]; then
                ok=0; reason=""
                for i in $(seq 1 "${n:-3}"); do
                    reason=$(probe_container_gateway "$container") && { ok=1; break; }
                    [[ $i -lt "${n:-3}" ]] && sleep "${iverval:-15}"
                done
                if [[ $ok -eq 1 ]]; then
                    log "PASS $name (container $container)"
                    PASSED=$((PASSED+1))
                else
                    fail "$name: container $container not healthy on gateway (${reason:-unknown})"
                fi
            else
                # health-gated listing, retrying through edge-tunnel flakes
                ep_id=$(resolve_endpoint_id "$host") || { fail "$name: endpoint '$host' not found"; continue; }
                ok=0; reason=""
                for i in $(seq 1 "${n:-3}"); do
                    reason=$(node_container_health "$ep_id" "$container") && { ok=1; break; }
                    [[ $i -lt "${n:-3}" ]] && sleep "${iverval:-10}"
                done
                if [[ $ok -eq 1 ]]; then
                    log "PASS $name (node $host: container $container)"
                    PASSED=$((PASSED+1))
                else
                    fail "$name: container $container not healthy on node $host (${reason:-unknown})"
                fi
            fi
            ;;
        *)
            fail "$name: unknown probe kind '$kind'"
            ;;
    esac
done < <(parse_probes)

# A parse failure (or an empty probes.yml) used to exit 0 having probed
# NOTHING — silent success (hit for real on 2026-12-21: an unbound
# NODE_PROBE_HOSTS killed parse_probes under set -u and the suite "passed"
# with zero probes). Any run that executed no probes at all is a failure.
if (( PASSED + FAILED == 0 )); then
    fail "no probes ran — parse_probes produced no probes (check ci/probes.yml and the script above)"
fi

log "done: passed=$PASSED failed=$FAILED"
exit "$FAILED"