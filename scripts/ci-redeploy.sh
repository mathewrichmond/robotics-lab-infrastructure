#!/usr/bin/env bash
# =============================================================================
# ci-redeploy.sh — CI deploy step: force-redeploy GitOps workflows on Portainer
# and verify each target host's stack actually came up. Runs on shannon (the
# gateway) — invoked by .github/workflows/ci-deploy.yml or by hand.
# -----------------------------------------------------------------------------
# WHY a forced redeploy instead of waiting for Portainer's 60 s auto-update:
# the auto-update only redeploys when the tracked ref hash ADVANCES, and in
# DAG mode auto-update is paused on the host workflows (scripts/
# gitops-autoupdate.sh). A forced redeploy also force-pulls every image ref
# (D11) — which is what the CI build step just pushed.
#
# SHANNON SEMANTICS: the gateway stack bounces (~30-60 s) and Vault comes back
# SEALED after any forced redeploy; this script runs
# python3 ~/gateway-stack/auto_unseal.py after the redeploy and waits for
# Vault to report unsealed. (boot-bringup.sh does the same at boot.)
#
# Usage:
#   ./scripts/ci-redeploy.sh <node> [<node> ...]      # nodes: spark fermi oppy shannon
#   ./scripts/ci-redeploy.sh --all                    # spark fermi oppy shannon
#   ./scripts/ci-redeploy.sh --status                 # list workflows + endpoint health
#
# Env overrides: PORTAINER_URL, PORTAINER_ADMIN_USER, PORTAINER_ADMIN_PASSWORD
# (same credential resolution as gitops-setup.sh: ~/gateway-stack/.env).
# On a failed primary login, candidate password fallbacks are tried (extra
# --candidate-env files via PORTAINER_CANDIDATE_ENVS, then the canonical
# gitops credential stores) — the promote leg must survive a stale primary .env.
# Exit: 0 = every redeployed stack is running, 1 = any failed/timed out.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GATEWAY_ENV="${GATEWAY_ENV:-$HOME/gateway-stack/.env}"

REDEPLOY_TIMEOUT="${REDEPLOY_TIMEOUT:-300}"   # seconds to wait for a stack to finish deploying
# Per-node overrides for slow starters (vLLM engine load is 3-4 min):
REDEPLOY_TIMEOUT_OPPY="${REDEPLOY_TIMEOUT_OPPY:-900}"
REDEPLOY_TIMEOUT_SPARK="${REDEPLOY_TIMEOUT_SPARK:-600}"
REDEPLOY_TIMEOUT_SHANNON="${REDEPLOY_TIMEOUT_SHANNON:-900}"
# Shannon total deploy-leg budget (unseal AND container settle share it; see
# redeploy_node). History: 600s timed out with Vault still sealed (run
# 50734494551); the gateway bounce leaves Vault unreachable ~60-90s before
# auto_unseal.py can post shares, and run 51474139197 spent 3+ min before the
# vault container even reappeared (Portainer recreates a ~16-container stack
# sequentially). The unseal is fail-loud: a still-sealed Vault fails the
# redeploy leg here rather than being waved through.
UNSEAL_TIMEOUT="${UNSEAL_TIMEOUT:-900}"       # seconds to wait for Vault unsealed on shannon
# Wedge preflight: while the vault container is still MISSING from the host,
# give the sequential stack recreation this long to (re)create it before
# declaring the redeploy sick. Separate from UNSEAL_TIMEOUT because the two
# phases used to burn serially (16-container recreate, THEN the full unseal
# budget) — runs 51469443482 / 51474139197 spent ~11 min EACH on two dead-wait
# legs (promote + revert) against a wedged stack.
VAULT_CONTAINER_TIMEOUT="${VAULT_CONTAINER_TIMEOUT:-360}"  # seconds to wait for the core_vault container to be (re)created by Portainer
# Early-abort window: once the vault container exists, a container that is
# still missing or non-running (running/created/exited-without-healthcheck/
# restarting) this long AFTER the redeploy trigger is a wedged Portainer
# recreate, not a slow starter — every healthy container comes up within ~60-90s
# (only healthchecks like vLLM engine load take minutes, and those are covered
# by the settle gate's health check, not this state check). Abort there instead
# of burning the remaining unseal/settle budgets (2026-12-25 hardening: the
# 20+ min failed promotes were 2 x ~11 min dead waits against a wedged stack).
# Applies to shannon's vault phase AND edge nodes (2027-01 false-fail: oppy
# run 53232501971 burned the full 900s settle budget while Portainer's async
# recreation stalled behind an edge-agent disconnect — the container listing
# was mid-teardown and "missing" for 2h+; the wedge check aborts that early
# with a diagnosable message instead).
WEDGE_ABORT_SECONDS="${WEDGE_ABORT_SECONDS:-180}"

log() { echo "[ci-redeploy] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# The self-hosted runner service ships a minimal PATH without /usr/local/bin,
# where shannon's docker CLI lives (same workaround as ci-build-images.sh in
# promote.yml). Without this, ensure_vault_running's docker calls silently
# miss and core_vault is left unstarted/sealed — the 2026-12-24 promote
# failure mode (runs 51469443482 / 51474139197).
export PATH="/usr/local/bin:$PATH"

command -v curl >/dev/null || die "curl required"
command -v python3 >/dev/null || die "python3 required"

# --- Load Portainer credentials (same file/format as gitops-setup.sh) --------
if [[ -f "$GATEWAY_ENV" ]]; then
    while IFS='=' read -r k v; do
        case "$k" in
            PORTAINER_ADMIN_USER|PORTAINER_ADMIN_PASSWORD)
                # never clobber an explicitly-exported caller override
                export "$k=${v%\"}" ;;
            PORTAINER_URL)
                [[ -z "${PORTAINER_URL:-}" ]] && export PORTAINER_URL="${v%\"}" ;;
        esac
    done < <(grep -E '^(PORTAINER_URL|PORTAINER_ADMIN_USER|PORTAINER_ADMIN_PASSWORD)=' "$GATEWAY_ENV" 2>/dev/null || true)
fi
if [[ -z "${PORTAINER_ADMIN_USER:-}" ]] && grep -q '^PORTAINER_USERNAME=' "$GATEWAY_ENV" 2>/dev/null; then
    export PORTAINER_ADMIN_USER="$(grep -E '^PORTAINER_USERNAME=' "$GATEWAY_ENV" | cut -d= -f2- | tr -d '"')"
    export PORTAINER_ADMIN_PASSWORD="${PORTAINER_ADMIN_PASSWORD:-$(grep -E '^PORTAINER_PASSWORD=' "$GATEWAY_ENV" | cut -d= -f2- | tr -d '"')}"
fi
# PORTAINER_URL: the caller's environment wins over the file (exported vars
# survive into the while loop, so an env override is already in scope).
BASE_URL="${PORTAINER_URL:-http://localhost:9000}"; BASE_URL="${BASE_URL%/}"
export BASE_URL

# --- Node tables (bash 3.2-safe: functions, no associative arrays) -----------
node_endpoint_id() { # node -> Portainer endpoint id (by NAME, ids resolve live)
    # Endpoint ids are NOT stable across Portainer rebuilds (the 2026-12-20
    # wipe produced spark=1, fermi=2, oppy=4, shannon=<new local id>).
    # Resolve by endpoint NAME against the live API; cached per run.
    local cache_var="__EP_CACHE_$1"
    [[ -n "${!cache_var:-}" ]] && { echo "${!cache_var}"; return 0; }
    local id
    id=$(endpoint_id_by_name "$(node_endpoint_name "$1")") || return 1
    export "${cache_var}=$id"
    echo "$id"
}
node_endpoint_name() { # node -> Portainer endpoint name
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
node_stack_name() { # node -> git-backed stack name
    case "$1" in
        spark) echo "spark-stack" ;;
        fermi) echo "fermi-stack" ;;
        oppy)  echo "oppy-stack" ;;
        shannon) echo "shannon-stack" ;;
        *) return 1 ;;
    esac
}

# Stack ids are NOT stable across Portainer rebuilds — resolve by name on the
# node's own endpoint each run (the endpointId filter is accepted on every
# endpoint; the stack is the same object). Cached in STACK_ID_<node>.
declare_stack_id() { # <node>
    local name; name=$(node_stack_name "$1")
    api GET "/api/stacks?endpointId=$(node_endpoint_id "$1")" | STACK="$name" python3 -c '
import json, os, sys
for s in json.load(sys.stdin):
    if s.get("Name") == os.environ["STACK"]:
        print(s["Id"]); break
else:
    sys.exit(1)
'
}
node_stack_id() { # <node> -> git-backed stack id (resolved live by name)
    node_stack_name "$1" >/dev/null || return 1
    declare_stack_id "$1" || return 1
}
node_is_local() { [[ "$1" == "shannon" ]]; }

# Per-node settle budget. vLLM hosts need far longer than the default: the
# engine takes 3-4 min to load weights + capture graphs before the healthcheck
# flips healthy, on top of Portainer's pull/recreate time (the 2026-12-20
# oppy re-fit measured ~4 min container-start to healthy).
# Shannon needs more still: run 51474139197's redeploy recreated a ~16-container
# stack sequentially — the vault container did not reappear for several minutes
# and the full bounce burned both the 600s settle AND the unseal budgets.
node_settle_timeout() { # <node> -> seconds
    case "$1" in
        oppy)    echo "${REDEPLOY_TIMEOUT_OPPY:-900}" ;;
        spark)   echo "${REDEPLOY_TIMEOUT_SPARK:-600}" ;;
        shannon) echo "${REDEPLOY_TIMEOUT_SHANNON:-900}" ;;
        *)       echo "${REDEPLOY_TIMEOUT:-300}" ;;
    esac
}

# --- Tiny API helper (same shape as gitops-setup.sh) --------------------------
api() { # api <method> <path> [json-body]
    python3 - "$1" "$2" "${3:-}" <<'PY'
import json, os, sys, urllib.request, urllib.error
method, path, body = sys.argv[1], sys.argv[2], sys.argv[3]
base = os.environ["BASE_URL"]
tok = os.environ.get("PORTAINER_TOKEN", "")
# Always send a JSON body — bodyless requests fail with "Invalid request payload: EOF"
req = urllib.request.Request(base + path, method=method,
                             data=(body if body else "{}").encode())
req.add_header("Content-Type", "application/json")
if tok: req.add_header("Authorization", "Bearer " + tok)
try:
    with urllib.request.urlopen(req, timeout=20) as r:
        print(r.read().decode())
except urllib.error.HTTPError as e:
    body = e.read().decode()[:500]
    sys.stderr.write("HTTP %s: %s\n" % (e.code, body))
    # An edge endpoint's tunnel can be dropped by the remote end mid-deploy
    # ("Unable to get the active tunnel" — fermi 2027-01-01, run 53217618073).
    # The endpoint reconnects on its own; signal transient so callers can
    # retry instead of consuming their whole budget on dead requests.
    if "active tunnel" in body:
        sys.exit(2)
    sys.exit(1)
except Exception as e:
    sys.stderr.write("ERR %s\n" % e)
    sys.exit(1)
PY
}

# Prints the PORTAINER_PASSWORD from an env file (uncommented assignments
# only — env files carry comments), or nothing. Same extraction as
# portainer-edge-setup.sh.
env_password() {
    grep -E '^[[:space:]]*PORTAINER_PASSWORD=' "$1" 2>/dev/null \
        | tail -1 | cut -d= -f2- | tr -d '"' || true
}

# Try one password without dying; returns 0 on success and exports the token.
try_login() { # password -> 0/1
    local resp tok
    # NOTE: every curl call must carry an explicit body (-d) — Portainer
    # rejects bodyless requests as "Invalid request payload: EOF".
    resp=$(curl -s -m 10 -X POST "$BASE_URL/api/auth" -H 'Content-Type: application/json' \
        -d "{\"username\":\"${PORTAINER_ADMIN_USER:-admin}\",\"password\":\"$1\"}") \
        || return 1
    tok=$(python3 -c 'import sys,json;print(json.load(sys.stdin).get("jwt",""))' <<<"$resp" 2>/dev/null || true)
    [[ -n "$tok" ]] || return 1
    export PORTAINER_TOKEN="$tok"
    return 0
}

login() {
    # 1) Primary credential from GATEWAY_ENV (already loaded above).
    if try_login "${PORTAINER_ADMIN_PASSWORD:-}"; then
        log "Portainer login OK as ${PORTAINER_ADMIN_USER:-admin}."
        return 0
    fi
    # The API answered but rejected the password — the primary .env is stale
    # (2027-01-01 promote failure: a hand-rotated password lived on in
    # gitops/shannon.env while the primary .env still held the old value).
    # Try candidate sources before giving up: explicit PORTAINER_CANDIDATE_ENVS
    # (space-separated), then the canonical credential stores. Same
    # candidate-fallback contract as portainer-edge-setup.sh --candidate-env.
    local cenv cpass tried=""
    for cenv in ${PORTAINER_CANDIDATE_ENVS:-} \
                "$HOME/gateway-stack/gitops/shannon.env"; do
        [[ -f "$cenv" ]] || continue
        cpass="$(env_password "$cenv")"
        [[ -n "$cpass" && "$cpass" != "${PORTAINER_ADMIN_PASSWORD:-}" ]] || continue
        [[ " $tried " == *" $cpass "* ]] && continue
        tried="$tried $cpass"
        log "Primary password rejected — trying candidate from $cenv ..."
        if try_login "$cpass"; then
            PORTAINER_ADMIN_PASSWORD="$cpass"
            log "Authenticated via candidate $cenv (primary .env is stale)."
            return 0
        fi
    done
    die "Portainer login failed as ${PORTAINER_ADMIN_USER:-admin} (primary and all candidate sources rejected)."
}

# --- helpers -------------------------------------------------------------------
# Success signal = every container the compose declares (container_name pins)
# is Running on the node — and HEALTHY when it declares a docker healthcheck
# (a running-only check passes mid-crash-loop; see the 2026-12 oppy vLLM
# incident). The stack's own Error/Status fields proved unreliable
# in testing (Error absent after a clean deploy, Status stale), and a blanket
# "all running" check races the redeploy — before Portainer recreates a
# service the OLD container is still up. Expected names come from the compose
# file at the stack's EntryPoint path — fetched FROM THE DEPLOY BRANCH (the ref
# Portainer actually deployed), NOT from the local checkout: the promote revert
# job checks out main, and when main carries services the reverted peg's compose
# lacks, checking-out main's compose false-fails a successful revert
# ("core_sso_outpost(missing)" on the fc20274 revert, run 51146347136).
stack_error() { # <node> <stack-id> -> error message ("" when clean/absent)
    api GET "/api/stacks/$2?endpointId=$(node_endpoint_id "$1")" \
        | python3 -c 'import sys,json;print(json.load(sys.stdin).get("Error","") or "")' 2>/dev/null || true
}

# True when the edge endpoint's tunnel is up (endpoint Status == connected).
# Used to tell "the listing came back empty because the tunnel just dropped"
# (keep waiting) from "a healthy tunnel returned a list without our container"
# (the recreation is genuinely stalled — wedge signal).
endpoint_tunnel_up() { # <node>
    local st
    st=$(api GET "/api/endpoints/$(node_endpoint_id "$1")" 2>/dev/null \
        | python3 -c 'import sys,json;print(json.load(sys.stdin).get("Status","")=="connected")' 2>/dev/null) || return 1
    [[ "$st" == "True" ]]
}

stack_entrypoint() { # <node> -> repo-relative compose path from the stack record
    api GET "/api/stacks?endpointId=$(node_endpoint_id "$1")" \
        | STACK_NAME="$(node_stack_name "$1")" python3 -c '
import json, os, sys
for s in json.load(sys.stdin):
    if s.get("Name") == os.environ["STACK_NAME"]:
        print(s.get("EntryPoint", "")); break
' 2>/dev/null
}

expected_containers() { # <node> [<mode>] -> container names (one per line)
    # mode=long (default): "name<TAB>state" per line, state is the raw compose
    # `restart:` value ("" = default unless-stopped). Callers that only need
    # names can cut -f1.
    local entry compose; entry=$(stack_entrypoint "$1")
    [[ -n "$entry" ]] || return 0
    # Read the compose from the DEPLOY BRANCH, not the checkout: workflows
    # track refs/heads/deploy/<node>, so that is what Portainer deployed; the
    # local checkout may carry services the deployed peg's compose lacks (the
    # promote revert job checks out main, and main's compose false-failed the
    # fc20274 revert with "core_sso_outpost(missing)" — run 51146347136).
    # Refresh the ref first: promote force-pushes the branch before the
    # redeploy, and the revert job's checkout predates that push.
    git fetch -q origin "+refs/heads/deploy/$1:refs/remotes/origin/deploy/$1" 2>/dev/null || true
    compose=$(git show "origin/deploy/$1:$entry" 2>/dev/null) || return 0
    # Skip services behind compose profiles — they are opt-in (e.g.
    # spark_triton, oppy_vllm_a2000, oppy_litellm) and never run in a plain
    # GitOps deploy. Shannon's system python3 has no PyYAML, so this is a
    # dependency-free awk: emit "container_name<TAB>restart" for services with
    # no profiles: key, drop those with one. restart is captured so the settle
    # gate can treat one-shot services (restart: "no") as satisfied by a
    # clean exit — 2026-12-22 fermi incident: telemetry-init exited 0 but the
    # running-only gate false-failed the settle with "nas_telemetry_init(missing)"
    # after Portainer GC'd the dead container.
    printf '%s\n' "$compose" | awk '
        function flush() { if (svc != "" && !hasprofile && cn != "") print cn "\t" restart; cn=""; restart="" }
        /^[[:space:]]{2}[A-Za-z0-9_-]+:[[:space:]]*$/ { flush(); svc=$0; hasprofile=0; next }
        /^[[:space:]]+profiles:/                     { if (svc != "") hasprofile=1; next }
        /^[[:space:]]+container_name:/ {
            if (svc != "" && !hasprofile) {
                cn=$0; gsub(/.*container_name:[[:space:]]*/, "", cn);
                gsub(/["'"'"']/, "", cn); gsub(/[[:space:]]*#.*/, "", cn);
                gsub(/[[:space:]]+$/, "", cn)
            }
            next
        }
        /^[[:space:]]+restart:/ {
            if (svc != "" && !hasprofile) {
                restart=$0; gsub(/.*restart:[[:space:]]*/, "", restart);
                gsub(/["'"'"']/, "", restart); gsub(/[[:space:]]*#.*/, "", restart);
                gsub(/[[:space:]]+$/, "", restart)
            }
            next
        }
        END { flush() }
    '
}

wait_stack_settled() { # <node> <stack-id>
    local node="$1" stack="$2" timeout waited=0 detail names n
    timeout=$(node_settle_timeout "$node")
    # A tunneled endpoint (fermi/oppy/spark edge nodes) can refuse container
    # listings with a transient "Unable to get the active tunnel" 500 — api()
    # exits 2 for that. Those ticks are connectivity noise, not deploy time:
    # don't count them against the settle budget (run 53217618073 burned
    # fermi's full 300s on dead requests while the stack was recreating).
    local api_blips=0
    names=$(expected_containers "$node")
    # One-shot services (compose restart: "no" — e.g. fermi's telemetry-init /
    # minio-init) legitimately exit after the stack is up, and Portainer GCs the
    # dead container, so the plain running-gate can never see them (2026-12-22
    # fermi incident: run 51166089494 false-failed on "nas_telemetry_init(missing)"
    # even though the schema init had exited 0). Track them separately and
    # require "exited cleanly" or "already GC'd" instead of "running".
    local long oneshots; long="$names"
    oneshots=$(printf '%s\n' "$long" | awk -F'\t' '$2 == "\"no\"" || $2 == "no" { print $1 }')
    # The running-gate list MUST exclude the one-shot names — cut -f1 alone
    # keeps them, which false-fails the running gate on the exited/GC'd
    # one-shot container ("nas_telemetry_init(missing)") and the loop then
    # never consults the one-shot leg below (2026-12-26 fermi promote run
    # 52021198937 false-failed exactly this way; #60 added the one-shot leg
    # but left the names list unfiltered here).
    names=$(printf '%s\n' "$long" | awk -F'\t' '!( $2 == "\"no\"" || $2 == "no" ) { print $1 }' | grep -v '^$' || true)
    while (( waited < timeout )); do
        # surface any stack-level error first
        local err; err=$(stack_error "$node" "$stack")
        if [[ -n "$err" ]]; then STACK_ERROR="$err"; return 1; fi
        if [[ -z "$names" ]]; then
            # no deploy-branch compose to derive names — fall back to all-running check
            if detail=$(endpoint_containers_ok "$(node_endpoint_id "$node")"); then
                CONTAINERS_DETAIL="$detail"; return 0
            fi
        else
            n=$(printf '%s\n' "$names" | grep -v '^$' | wc -l | tr -d ' ')
            if detail=$(EXPECTED_NAMES="$names" endpoint_running_names "$(node_endpoint_id "$node")"); then
                if [[ -n "$oneshots" ]]; then
                    if ! detail=$(ONE_SHOT_NAMES="$oneshots" endpoint_one_shots_done "$(node_endpoint_id "$node")"); then
                        if [[ "$detail" == api-unreachable* ]] && (( api_blips++ >= 6 )); then
                            STACK_ERROR="endpoint API unreachable after $((api_blips * 5))s of retries: $detail"
                            return 1
                        fi
                        CONTAINERS_DETAIL="$detail"
                        sleep 5; continue   # transient blip — do not burn budget
                    fi
                fi
                CONTAINERS_DETAIL="all $n expected containers running (+healthy where healthchecked)"; return 0
            fi
            # The running-gate itself hit an unreachable API (tunnel blip):
            # retry without counting the tick — but cap consecutive blips so a
            # genuinely dead endpoint still fails instead of idling to timeout.
            if [[ "$detail" == api-unreachable* ]] && (( api_blips++ < 6 )); then
                CONTAINERS_DETAIL="$detail (retrying — endpoint tunnel reconnecting)"
                sleep 5; continue
            fi
        fi
        api_blips=0
        # Wedge early-abort for the async recreation: past the grace window,
        # an expected container MISSING from a SUCCESSFUL listing taken while
        # the endpoint tunnel is up is not a slow starter — Portainer's
        # recreate stalled (2027-01 oppy run 53232501971: the agent dropped
        # mid-redeploy and the recreation sat torn-down for 2h+; without this
        # check the loop burned the full 900s and the failure message
        # "oppy_vllm(missing)" hid the real problem). The endpoint status is
        # re-checked so a mid-teardown listing behind a just-dropped tunnel
        # stays a wait, not an abort. stack_wedge_detail also covers
        # non-running states (created/exited/restarting) here.
        if (( waited >= WEDGE_ABORT_SECONDS )); then
            local wedge; wedge=$(stack_wedge_detail "$node") || true
            if [[ -n "$wedge" ]] && endpoint_tunnel_up "$node"; then
                STACK_ERROR="stack recreation wedged: $wedge missing/stopped >$((WEDGE_ABORT_SECONDS))s after the trigger with the endpoint tunnel up — aborting after ${waited}s (would otherwise burn the full ${timeout}s budget); check the edge agent and re-deploy"
                return 1
            fi
        fi
        CONTAINERS_DETAIL="$detail"
        sleep 5; waited=$((waited + 5))
    done
    STACK_ERROR="timed out after ${timeout}s"
    return 1
}

# Portainer recreates stack containers ASYNCHRONOUSLY after the redeploy API
# returns, so "all expected containers running" can be satisfied by the OLD
# generation while teardown/recreate is still in flight — the probe suite that
# follows then hits a connection-refused window. Require the settle success to
# persist for STABLE seconds AND every expected container to have been created
# AFTER the redeploy trigger time (CreatedAt strictly newer = the NEW
# generation is up, not the old one still running).
#
# The reference is the wall clock captured right BEFORE the redeploy trigger
# (pass it as $3), NOT a container-listing snapshot: on shannon the gateway
# bounces through the trigger, so a snapshot taken immediately afterwards comes
# back empty (Portainer API mid-restart) and the check silently degraded —
# run 50746021413 logged "generation check degraded — no snapshot" and
# false-failed gateway-mcp-health mid-recreation. A non-local node may omit
# $3, in which case the check degrades to the plain persisting-running check.
wait_stack_stable() { # <node> <stack-id> [trigger-epoch] — wraps wait_stack_settled
    local node="$1" stack="$2" stable_for="${STACK_STABLE_SECONDS:-45}" trigger="${3:-}"
    local since=0
    while (( stable_for > 0 )); do
        wait_stack_settled "$node" "$stack" || {
            STACK_ERROR="not settled: $CONTAINERS_DETAIL"
            return 1
        }
        if [[ -n "$trigger" ]]; then
            if ! generations_advanced "$trigger" "$node"; then
                # still the old generation — keep waiting
                since=$((since + 5)); sleep 5
                (( since >= stable_for )) || continue
                CONTAINERS_DETAIL="$CONTAINERS_DETAIL (generation check degraded — API never answered)"
                return 0
            fi
        fi
        stable_for=$((stable_for - 5)); sleep 5
    done
    return 0
}

# True when every expected container on the endpoint has a CreatedAt strictly
# NEWER than the trigger epoch. Exit 1 while any is missing or still old;
# exit 1 when the API is unreachable (caller keeps waiting — do NOT treat an
# unreachable API as success, that is how run 50746021413 degraded).
generations_advanced() { # <trigger-epoch> <node>
    local trigger="$1" node="$2"
    local long; long=$(expected_containers "$node")
    [[ -n "$long" ]] || return 0
    # One-shot services are excluded: they exit (and get GC'd) so their
    # CreatedAt-vs-trigger comparison is meaningless — the settle gate's
    # one-shot leg (endpoint_one_shots_done) covers them.
    local names; names=$(printf '%s\n' "$long" | awk -F'\t' '!( $2 == "\"no\"" || $2 == "no" ) { print $1 }')
    [[ -n "$names" ]] || return 0
    local listing
    listing=$(api GET "/api/endpoints/$(node_endpoint_id "$node")/docker/containers/json" 2>/dev/null) || return 1
    printf '%s' "$listing" | TRIGGER="$trigger" EXPECTED_NAMES="$names" python3 -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
trigger = int(os.environ["TRIGGER"])
now = {}
for c in data:
    for nm in c.get("Names") or []:
        now[nm.lstrip("/")] = c.get("Created") or 0
for n in os.environ.get("EXPECTED_NAMES", "").split():
    if n not in now:
        sys.exit(1)
    if now[n] <= trigger:
        sys.exit(1)   # still the old generation
sys.exit(0)
' 2>/dev/null
}
STACK_ERROR=""
CONTAINERS_DETAIL=""

# Running container names on an endpoint, one per line (for the diff above).
# Health-gated: a container that declares a docker healthcheck must report
# Health.Status == "healthy", not merely State == "running" — vLLM stacks read
# as running while crash-looping between engine-load attempts (oppy 2026-12
# incident), which let a broken deploy pass the settle check.
# Runs the node's compose inside its own container, so the container
# LISTING itself travels over the edge tunnel — fermi's agent has dropped
# tunnels mid-deploy before (run 53217618073), which is transient, not a
# failed deploy.
endpoint_running_names() { # <endpoint-id>
    local listing rc=0
    listing=$(api GET "/api/endpoints/$1/docker/containers/json") || rc=$?
    if (( rc != 0 )); then
        # Portainer/gateway is itself one of the bounced containers — an
        # unreachable API here means "not yet ready", keep the wait loop going
        if (( rc == 2 )); then
            printf 'api-unreachable (endpoint tunnel dropped — retrying)\n'
        else
            printf 'api-unreachable (gateway mid-bounce?)\n'
        fi
        return 1
    fi
    printf '%s' "$listing" | EXPECTED_NAMES="${EXPECTED_NAMES:-}" python3 -c '
import json, os, sys
raw = sys.stdin.read().strip()
if not raw.startswith("["):
    print("not-ready: container listing unavailable (empty/non-JSON response — gateway may be restarting)")
    sys.exit(1)
data = json.loads(raw)
expected = [n for n in os.environ.get("EXPECTED_NAMES", "").split() if n]
by_name = {}
for c in data:
    for nm in c.get("Names") or []:
        by_name[nm.lstrip("/")] = c
problems = []
for n in expected:
    c = by_name.get(n)
    if c is None:
        problems.append("%s(missing)" % n); continue
    if c.get("State") != "running":
        problems.append("%s(state=%s)" % (n, c.get("State"))); continue
    h = ((c.get("Health") or {}).get("Status") or "")
    if h not in ("", "none", "healthy"):
        problems.append("%s(health=%s)" % (n, h))
if problems:
    print("not-ready: " + ", ".join(problems)); sys.exit(1)
print("ok")
'
}

# One-shot services (restart: "no") satisfied? Each expected one-shot container
# is either ABSENT (already GC'd by Portainer after a clean run — fine) or
# present in state=exited with exit code 0 (clean run — fine). Present but
# running (mid-init, keep waiting) or exited non-zero (init FAILED) blocks.
endpoint_one_shots_done() { # <endpoint-id>
    local listing rc=0
    listing=$(api GET "/api/endpoints/$1/docker/containers/json?all=1") || rc=$?
    if (( rc != 0 )); then
        if (( rc == 2 )); then
            printf 'api-unreachable (endpoint tunnel dropped — retrying)\n'
        else
            printf 'api-unreachable (gateway mid-bounce?)\n'
        fi
        return 1
    fi
    printf '%s' "$listing" | ONE_SHOT_NAMES="${ONE_SHOT_NAMES:-}" python3 -c '
import json, os, re, sys
raw = sys.stdin.read().strip()
if not raw.startswith("["):
    print("not-ready: container listing unavailable")
    sys.exit(1)
data = json.loads(raw)
expected = [n for n in os.environ.get("ONE_SHOT_NAMES", "").split() if n]
by_name = {}
for c in data:
    for nm in c.get("Names") or []:
        by_name[nm.lstrip("/")] = c
problems = []
for n in expected:
    c = by_name.get(n)
    if c is None:
        continue  # gone: Portainer GCd it after a clean one-shot run
    st = (c.get("State") or "").lower()
    if st == "running":
        problems.append("%s(still-running)" % n); continue
    # `docker ps -a` rows carry a top-level ExitCode; the plain listing does
    # not, but its Status reads like "Exited (0) 3 hours ago" — accept both.
    code = c.get("ExitCode")
    if code is None:
        # no backslashes: the python block is single-quoted, so \d would be eaten
        m = re.search("Exited [(]([0-9]+)[)]", c.get("Status") or "")
        code = int(m.group(1)) if m else None
    if code != 0:
        problems.append("%s(state=%s,exit=%s)" % (n, st, code))
if problems:
    print("not-ready: " + ", ".join(problems)); sys.exit(1)
print("one-shots done")
'
}

# Every container on a target endpoint running? (fallback when compose unknown)
endpoint_containers_ok() { # <endpoint-id>
    api GET "/api/endpoints/$1/docker/containers/json" \
        | python3 -c '
import sys, json
data = json.load(sys.stdin)
bad = [c for c in data if not (c.get("State") == "running")]
if bad:
    print("not-running: " + ", ".join(
        "%s(%s)" % (c.get("Names", ["?"])[0].lstrip("/"), c.get("State")) for c in bad))
    sys.exit(1)
print("%d running" % len(data))
'
}

# --- shannon: vault unseal ----------------------------------------------------
# A forced redeploy can leave core_vault in state=created (never started) —
# Portainer recreates containers sequentially and the vault container ended up
# created-but-stopped during the 2026-12-23 promote (run 51469443482) — or even
# MISSING for minutes while a multi-container stack recreates (run 51474139197:
# docker inspect answered 'missing' from 35s into the redeploy for ~4 min).
# `ensure_vault_running` starts whatever state exists; callers treat a non-zero
# return (container absent) as "retry — it may still appear".
ensure_vault_running() {
    local status
    status="$(docker inspect -f '{{.State.Status}}' core_vault 2>/dev/null)" || true
    case "$status" in
        running) return 0 ;;
        created|exited|restarting)
            log "shannon: core_vault is '$status' — starting it before unseal"
            docker start core_vault || true
            return 0
            ;;
        "")
            # No docker binary / unreachable daemon / removed container — the
            # caller retries; stay quiet (this can be normal for minutes).
            return 1
            ;;
        *)
            log "WARN: shannon: core_vault status '$status' — cannot start; unseal will retry"
            ;;
    esac
    return 1
}

# Deploy-leg reference epoch: the wall clock captured right BEFORE the redeploy
# trigger (redeploy_node sets it). Container states are compared against it for
# the wedge early-abort (see vault_unseal_phase).
DEPLOY_TRIGGER_EPOCH=""

# One-line health of the expected containers vs the deploy trigger, for the
# wedge early-abort. Echoes a detail string and returns 1 when the stack is
# provably wedged: any expected container (one-shots excluded — they exit by
# design) that, more than WEDGE_ABORT_SECONDS after the trigger, is still
# MISSING, non-running, or restarting. "created" counts as non-running: it is
# the pre-start state that wedged run 51469443482. A healthy-but-slow starter
# (running + healthcheck pending, e.g. vLLM) is NOT wedged — the settle gate
# owns that window; here we only look at container STATE, and only past the
# generous WEDGE_ABORT_SECONDS grace.
# NOTE: a plain return 1 signals "degraded / keep waiting" (no trigger, no
# compose, API blip, still inside the grace window) — it is NOT a wedge verdict.
# Only a non-empty detail string on stdout is the abort signal; callers rely on
# that distinction, so keep any new early-exit on the return-0 path.
stack_wedge_detail() { # <node> -> "" when healthy/unknown, else the problem list
    local node="$1" ep listing long names
    ep=$(node_endpoint_id "$node") || return 0
    # Degrade to "unknown" (return 0, no detail) whenever the input is not
    # fully available: no trigger, no deploy-branch compose, or an API blip —
    # the abort must only fire on a POSITIVE wedge reading.
    [[ -n "$DEPLOY_TRIGGER_EPOCH" ]] || return 0
    long=$(expected_containers "$node") || return 0
    [[ -n "$long" ]] || return 0
    names=$(printf '%s\n' "$long" | awk -F'\t' '!( $2 == "\"no\"" || $2 == "no" ) { print $1 }')
    [[ -n "$names" ]] || return 0
    if ! listing=$(api GET "/api/endpoints/$ep/docker/containers/json?all=1" 2>/dev/null); then
        return 0   # gateway mid-bounce — keep waiting, not wedged
    fi
    printf '%s' "$listing" | TRIGGER="$DEPLOY_TRIGGER_EPOCH" \
        EXPECTED_NAMES="$names" WEDGE_AFTER="$WEDGE_ABORT_SECONDS" python3 -c '
import json, os, sys, time
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)   # not-ready response — keep waiting
if not isinstance(data, list):
    sys.exit(0)
trigger = int(os.environ["TRIGGER"])
after = int(os.environ["WEDGE_AFTER"])
now = int(time.time())
if now - trigger < after:
    sys.exit(0)   # still inside the grace window
by_name = {}
for c in data:
    for nm in c.get("Names") or []:
        by_name[nm.lstrip("/")] = c
problems = []
for n in os.environ.get("EXPECTED_NAMES", "").split():
    c = by_name.get(n)
    if c is None:
        problems.append("%s(missing)" % n)
        continue
    st = (c.get("State") or "").lower()
    if st != "running" or (c.get("Status") or "").lower().startswith("restarting"):
        problems.append("%s(state=%s)" % (n, st or "?"))
if problems:
    print(", ".join(problems))
'
}

# Vault unseal + wedge early-abort as ONE wait loop (2026-12-25 hardening).
# The old shape was three sequential dead-waits — vault-container wait, then a
# single auto_unseal.py call, then a 900s seal poll — and a wedged stack
# burned every budget in series. This loop interleaves the same guards:
#   * every tick: re-ensure core_vault is running (run 51469443482's flip-back)
#     and re-run auto_unseal.py every ~30s (idempotent; exits 0 when already
#     unsealed — its log shows seconds per run, so the retry cost is noise),
#   * every tick past the wedge grace: check container states — a provably
#     wedged recreate aborts in ~WEDGE_ABORT_SECONDS instead of the full
#     UNSEAL_TIMEOUT,
#   * unsealed (sealed == False) returns 0; the full budget expiring still
#     FAILS LOUD (run 50740024058 contract: a sealed Vault must stop the leg).
vault_unseal_phase() {
    local node="$1" waited=0 since_unseal=999 state detail
    # Note: unseal needs ONLY the auto_unseal.py script + python3 — the docker
    # CLI is optional (it drives container startup when reachable). The
    # self-hosted CI runner service ships a minimal PATH without
    # /usr/local/bin, which is where shannon's docker lives; gate on nothing
    # so a missing docker binary degrades to "poll and wait" instead of
    # skipping the unseal entirely (runs 51469443482 / 51474139197).
    if ! command -v python3 >/dev/null 2>&1 || [[ ! -f "$HOME/gateway-stack/auto_unseal.py" ]]; then
        log "shannon: auto_unseal.py not found — skipping unseal (operator needed)"
        return 0
    fi
    local have_docker=0
    if command -v docker >/dev/null 2>&1; then
        have_docker=1
    else
        log "WARN: shannon: docker CLI not on PATH — cannot pre-start core_vault; relying on Portainer to run it"
    fi
    # Poll /v1/sys/health (the public endpoint), NOT /v1/seal-status: on
    # Vault 2.x an unauthenticated seal-status answers 403 "permission
    # denied" with NO "sealed" key, which made this wait time out against
    # an actually-unsealed Vault (2026-12-21 shannon redeploy — the
    # unseal had succeeded per auto_unseal.log). While SEALED, health
    # answers 503 but still carries sealed:true in the body.
    while (( waited < UNSEAL_TIMEOUT )); do
        # Cheap pre-check: already unsealed? (covers the no-reseal case)
        state=$(curl -s -m 5 http://localhost:8200/v1/sys/health 2>/dev/null \
            | python3 -c 'import sys,json;print(json.load(sys.stdin).get("sealed"))' 2>/dev/null || echo "?")
        [[ "$state" == "False" ]] && { log "shannon: vault unsealed"; return 0; }

        # Wedge early-abort: the stack recreation is provably stuck.
        # (|| true: under set -e a bare assignment from a failing
        # command-substitution would kill the script before the abort log.)
        if detail=$(stack_wedge_detail "$node" || true) && [[ -n "$detail" ]]; then
            log "ERROR: shannon: stack wedged — ${detail} unchanged >$((WEDGE_ABORT_SECONDS))s after the trigger; aborting after ${waited}s (would otherwise burn the full ${UNSEAL_TIMEOUT}s budget); deploy FAILED"
            return 1
        fi

        if (( have_docker )); then
            ensure_vault_running || true
        fi
        # Re-run the unseal every ~30s: it posts the Shamir shares when Vault
        # is up and sealed, no-ops when already unsealed, and exits 2 while
        # unreachable. One-shot invocation used to strand a late-coming-up
        # Vault until the poll gave up.
        if (( since_unseal >= 30 )); then
            python3 "$HOME/gateway-stack/auto_unseal.py" \
                >>"$HOME/gateway-stack/auto_unseal.log" 2>&1 || true
            since_unseal=0
        fi
        since_unseal=$((since_unseal + 5))
        sleep 5; waited=$((waited + 5))
    done
    # Fail loud: run 50740024058 gave up at 300s with Vault still sealed and
    # let the deploy leg report success, pushing the failure into the probe
    # suite (where it looked like a lab_mcp flake). A sealed Vault is a real
    # deploy failure — surface it here.
    log "ERROR: vault still sealed after ${UNSEAL_TIMEOUT}s — shannon deploy FAILED (re-run the unseal or investigate auto_unseal.log)"
    return 1
}

# --- redeploy one node ---------------------------------------------------------
redeploy_node() { # <node>
    local node="$1" ep stack trigger
    ep=$(node_endpoint_id "$node") || die "unknown node $node"
    stack=$(node_stack_id "$node") || die "unknown node $node"
    # capture the reference time BEFORE the trigger: every container the new
    # generation creates will have CreatedAt > trigger (see wait_stack_stable),
    # and container STATES older than trigger + WEDGE_ABORT_SECONDS are the
    # wedge early-abort's signal (see stack_wedge_detail).
    trigger=$(date +%s)
    DEPLOY_TRIGGER_EPOCH="$trigger"
    log "redeploying $node (stack $stack, endpoint $ep)"
    api PUT "/api/stacks/$stack/git/redeploy?endpointId=$ep" >/dev/null \
        || die "redeploy trigger failed for $node"
    # Give the deploy a moment to start before settling checks (an old-but-
    # still-running container would otherwise read as success immediately).
    sleep 15
    if node_is_local "$node"; then
        sleep 20   # gateway bounces; give portainer's own containers time to cycle
        # Unseal + wedge early-abort in one loop — a wedged recreate aborts in
        # ~WEDGE_ABORT_SECONDS instead of burning the full settle budget (the
        # 20+ min failed promotes were promote + revert legs each dead-waiting
        # against the same wedge).
        vault_unseal_phase "$node" || {
            log "ERROR: $node: vault unseal did not complete — failing the deploy leg (not deferring to probes)"
            return 1
        }
    fi
    local err
    err=$(stack_error "$node" "$stack")
    if [[ -n "$err" ]]; then
        log "ERROR: $node: stack reports an error: $err"
        return 1
    fi
    # Shorth-circuit the stability window when every container is already from
    # the new generation: the gateway bounce already burned minutes, and the
    # 45s persist window only guards against slow async recreation — which the
    # generation check has now ruled out. (Run 50746021413 wasted the full
    # window here before probes started.)
    if [[ -n "$trigger" ]] && generations_advanced "$trigger" "$node"; then
        wait_stack_settled "$node" "$stack" || {
            STACK_ERROR="not settled: $CONTAINERS_DETAIL"
            return 1
        }
        log "$node: OK — $CONTAINERS_DETAIL (new generation confirmed immediately)"
        return 0
    fi
    if wait_stack_stable "$node" "$stack" "$trigger"; then
        log "$node: OK — $CONTAINERS_DETAIL"
    else
        log "ERROR: $node: containers not healthy after $(node_settle_timeout "$node")s: $CONTAINERS_DETAIL"
        return 1
    fi
}

# --- --status -------------------------------------------------------------------
if [[ "${1:-}" == "--status" ]]; then
    login
    api GET "/api/endpoints" | python3 -c '
import sys, json
for e in json.load(sys.stdin):
    print("endpoint %-2d %-24s %s" % (e["Id"], e["Name"], e.get("Status", "?")))
'
    exit 0
fi

NODES=()
case "${1:-}" in
    --all) NODES=(spark fermi oppy shannon) ;;
    "") NODES=(spark fermi oppy shannon) ;;   # default: every managed host
    *) NODES=("$@") ;;
esac

login
FAILED=0
for node in "${NODES[@]}"; do
    redeploy_node "$node" || FAILED=1
done
exit "$FAILED"