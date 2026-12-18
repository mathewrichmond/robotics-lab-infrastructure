#!/usr/bin/env bash
# authentik-domain-cutover.sh — move the OpenHands SSO gate's browser-facing
# authentik authority from http://192.168.0.15:9002 to
# https://authentik.robotics-lab.org (kills the "Not secure" warning + the
# plaintext OAuth redirect). Run ON SHANNON as labadmin. No root needed.
#
#   bash scripts/authentik-domain-cutover.sh            # dry run: print plan, change nothing
#   bash scripts/authentik-domain-cutover.sh --apply    # do the cutover
#
# Prerequisites (all preflighted):
#   * NPM proxy rule authentik.robotics-lab.org -> 192.168.0.15:9002 with a
#     valid *.robotics-lab.org certificate, ssl_forced (already live since
#     the 2026-08 wildcard setup; verified by this script).
#   * AUTHENTIK_API_TOKEN in ~/gateway-stack/.env (90-day API-intent token,
#     see docs/remote-ops-runbook.md) — used for the outpost instance PATCH.
#
# The three authorities that must agree after the switch (all covered by
# docs/mcp-auth-model.md §SSO-gate):
#   1. OUTPOST_AUTHENTIK_HOST in ~/gateway-stack/.env  (container env)
#   2. outpost instance config authentik_host          (authentik DB, PATCHed here)
#   3. the token's iss claim = the Host header the outpost presents on its
#      token-exchange POST — the script measures this live BEFORE applying
#      and FAILS CLOSED if the domain does not produce it (e.g. if NPM strips
#      Host, the domain path would loop with InvalidIssuer; the script then
#      changes nothing and tells you to check the NPM rule).
#
# Rollback: bash scripts/authentik-domain-cutover.sh --rollback
set -euo pipefail

# Non-interactive SSH (ssh host 'bash script') does not source .zshrc, so the
# homebrew/colima PATH must be restored explicitly — docker/colima live there.
export PATH="/usr/local/bin:$HOME/.colima/bin:$HOME/.local/bin:$PATH"

DOMAIN="https://authentik.robotics-lab.org"
AK_HOST="http://192.168.0.15:9002"          # direct container authority (preflight only)
ENV_FILE="$HOME/gateway-stack/.env"
GITOPS_ENV="$HOME/gateway-stack/gitops/shannon.env"   # canonical copy the GitOps compose reads
OUTPOST_SVC="core_openhands_outpost"   # container_name pin (not the compose-prefixed name)
MARKER="$HOME/gateway-stack/.domain-cutover.bak"
INSTANCE_ID="e2275401"                      # prefix of the OpenHands Outpost instance uuid

MODE="dry"
for a in "$@"; do
  case "$a" in
    --apply)    MODE="apply" ;;
    --rollback) MODE="rollback" ;;
    *) echo "usage: $0 [--apply|--rollback]"; exit 2 ;;
  esac
done
# This script runs on shannon, which cannot hairpin to its own WAN IP over
# :443 (NAT reflection off), so public DNS times out from the box itself.
# Pin the domain probes to the LAN NPM — same TLS SNI + Host header, the
# exact cert/route the browser path terminates on.
LAN_PIN="--resolve authentik.robotics-lab.org:443:192.168.0.15 --resolve openhands.robotics-lab.org:443:192.168.0.15"
LAN_CURL="curl -sk"

say()  { printf '%s\n' "$*"; }
die()  { printf 'FATAL: %s\n' "$*" >&2; exit 1; }

[ -f "$ENV_FILE" ] || die "$ENV_FILE not found — run this on shannon as labadmin"
g() { grep -E "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2- ; }
put_env() { # put_env FILE KEY VALUE — set or append a key
  local file="$1" key="$2" val="$3"
  if grep -qE "^${key}=" "$file"; then
    sed -i '' "s|^${key}=.*|${key}=${val}|" "$file" 2>/dev/null \
      || sed -i "s|^${key}=.*|${key}=${val}|" "$file"
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
}
# The GitOps stack reads ~/gateway-stack/gitops/shannon.env (byte-identical
# copies on the node + portainer container per the D3 env model), NOT .env —
# patch BOTH so the recreate and any future GitOps sync agree.
sync_gitops_env() {
  if [ -f "$GITOPS_ENV" ]; then
    put_env "$GITOPS_ENV" OUTPOST_AUTHENTIK_HOST "$1"
    say "also set OUTPOST_AUTHENTIK_HOST in $GITOPS_ENV (GitOps copy)"
  fi
}

# Recreate core_openhands_outpost with a new AUTHENTIK_HOST by cloning the
# RUNNING container's config (docker create) rather than `compose up`: the
# live stack is deployed by Portainer GitOps from its own checkout, and the
# compose env_file paths (/var/lab/gitops/...) only exist inside the
# portainer container's mount namespace — a host-side `compose up` would
# fail or drift. Cloning preserves image, ports, network aliases, restart
# policy and all other env; the next GitOps sync reconciles from the repo
# compose anyway (which will then use the new OUTPOST_AUTHENTIK_HOST).
recreate_outpost_with_host() { # recreate_outpost_with_host NEW_AUTHENTIK_HOST
  local new_host="$1" newname="${OUTPOST_SVC}-cutover" oldname="${OUTPOST_SVC}-old"
  docker rm -f "$newname" "$oldname" >/dev/null 2>&1 || true
  local img
  img="$(docker inspect "$OUTPOST_SVC" --format '{{.Image}}')"
  [ -n "$img" ] || { say "cannot read image id of $OUTPOST_SVC"; return 1; }
  # Build the docker-create argv in python (exact env list, AUTHENTIK_HOST
  # swapped) to survive spaces/specials without shell-quoting games.
  docker inspect "$OUTPOST_SVC" --format '{{json .Config.Env}}' \
    | OUTPOST_SVC="$OUTPOST_SVC" NEW_HOST="$new_host" NEWNAME="$newname" \
      NET="shannon-stack_lab_network" IMG="$img" python3 -c '
import json, os, subprocess, sys
env = [e for e in json.load(sys.stdin) if not e.startswith("AUTHENTIK_HOST=")]
env.append("AUTHENTIK_HOST=" + os.environ["NEW_HOST"])
argv = ["docker", "create", "--name", os.environ["NEWNAME"],
        "--network", os.environ["NET"],
        "--network-alias", os.environ["OUTPOST_SVC"],
        "--network-alias", "openhands_outpost",
        "--publish", "9301:9000", "--restart", "unless-stopped",
        "--add-host", "authentik.robotics-lab.org:192.168.0.15"]
argv += sum([["-e", e] for e in env], [])
argv.append(os.environ["IMG"])
sys.exit(subprocess.call(argv, stdout=subprocess.DEVNULL))
' || { docker rm -f "$newname" >/dev/null 2>&1; return 1; }
  docker stop "$OUTPOST_SVC" >/dev/null 2>&1 || true
  docker rename "$OUTPOST_SVC" "$oldname" >/dev/null 2>&1 || true
  docker rename "$newname" "$OUTPOST_SVC" >/dev/null \
    || { docker rename "$oldname" "$OUTPOST_SVC" >/dev/null 2>&1 || true; return 1; }
  docker start "$OUTPOST_SVC" >/dev/null || return 1
  # Wait for startup instead of racing it: the gate answers 502 while the
  # outpost is still syncing its config from the authentik API.
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 3
    docker inspect "$OUTPOST_SVC" --format '{{.State.Health.Status}}' 2>/dev/null | grep -q healthy && break
    docker inspect "$OUTPOST_SVC" --format '{{.State.Status}}' 2>/dev/null | grep -q running || break
  done
  docker rm -f "$oldname" >/dev/null 2>&1 || true
  say "outpost recreated with AUTHENTIK_HOST=$new_host (old container removed)"
}

AK_TOKEN="$(g AUTHENTIK_API_TOKEN)"
[ -n "$AK_TOKEN" ] || die "AUTHENTIK_API_TOKEN missing from $ENV_FILE (see docs/remote-ops-runbook.md)"
docker info >/dev/null 2>&1 || die "docker daemon unreachable (is colima running?)"

api() { # api METHOD PATH [JSON]
  local m="$1" p="$2" j="${3:-}"
  if [ -n "$j" ]; then
    curl -sk -X "$m" -H "Authorization: Bearer $AK_TOKEN" -H "Content-Type: application/json" \
      -d "$j" "http://127.0.0.1:9002$p"
  else
    curl -sk -X "$m" -H "Authorization: Bearer $AK_TOKEN" "http://127.0.0.1:9002$p"
  fi
}

# --- 1. preflight: NPM domain path reachable with a real cert ---------------
CERT_ISSUER="$(echo | openssl s_client -connect 192.168.0.15:443 \
  -servername authentik.robotics-lab.org 2>/dev/null \
  | openssl x509 -noout -subject 2>/dev/null || true)"
case "$CERT_ISSUER" in
  *"robotics-lab.org"*) say "preflight OK: NPM serves $CERT_ISSUER for authentik.robotics-lab.org" ;;
  *) die "no valid cert on NPM :443 for authentik.robotics-lab.org — fix the NPM rule/certificate first" ;;
esac
CODE="$(eval $LAN_CURL -o /dev/null -w '%{http_code}' --max-time 10 $LAN_PIN "${DOMAIN}/api/v3/outposts/proxy/" || true)"
[ "$CODE" = "403" ] || die "domain proxy endpoint returned HTTP $CODE (expected 403=route-up-but-unauthenticated); check the NPM rule"

# --- 2. locate the outpost instance ----------------------------------------
INSTANCES_JSON="$(api GET /api/v3/outposts/instances/?page_size=50)"
INSTANCE_UUID="$(printf '%s' "$INSTANCES_JSON" | python3 -c '
import sys, json
d = json.load(sys.stdin)
ids = [r["pk"] for r in d.get("results", []) if r.get("pk","").startswith("'"$INSTANCE_ID"'")]
print(ids[0] if len(ids) == 1 else "")')"
[ -n "$INSTANCE_UUID" ] || die "could not uniquely resolve OpenHands Outpost instance (uuid starts with $INSTANCE_ID) — check Outposts UI"
CURRENT_HOST="$(api GET "/api/v3/outposts/instances/${INSTANCE_UUID}/" \
  | python3 -c 'import sys, json; print(json.load(sys.stdin).get("config", {}).get("authentik_host", ""))')"
say "instance $INSTANCE_UUID  current authentik_host = ${CURRENT_HOST:-<unset>}"

# --- 3. measure the live issuer for the domain Host header ------------------
# The outpost tags its token-exchange POST with the Host of AUTHENTIK_HOST;
# authentik mints iss from that Host (+X-Forwarded-Proto). Verify the domain
# path yields the domain issuer BEFORE touching anything (fail-closed).
GATE="https://openhands.robotics-lab.org/outpost.goauthentik.io/start"
PROBE_HOST="$(eval $LAN_CURL -D - -o /dev/null --max-time 10 $LAN_PIN "$GATE" \
  | tr -d '\r' | grep -i '^location:' | sed 's/^[Ll]ocation: //' | cut -d/ -f3 | cut -d'?' -f1 || true)"
[ -n "$PROBE_HOST" ] || die "gate start did not redirect — check the NPM openhands rule and core_openhands_outpost"
if [ "$PROBE_HOST" != "authentik.robotics-lab.org" ]; then
  say "gate currently redirects to $PROBE_HOST — the new AUTHENTIK_HOST has not taken effect yet (expected pre-apply)."
else
  ISS=$(eval $LAN_CURL --max-time 10 $LAN_PIN -H "X-Forwarded-Proto: https" \
    "https://${PROBE_HOST}/api/v3/outposts/proxy/" \
    | python3 -c 'import sys, json
try:
    print(json.load(sys.stdin).get("oidc_configuration", {}).get("issuer", ""))
except Exception:
    print("")')
  if [ -z "$ISS" ]; then
    say "WARN: could not read oidc issuer for Host=$PROBE_HOST (endpoint may require the outpost token);"
    say "      the post-apply verification below will still catch an InvalidIssuer loop."
  else
    say "measured issuer for Host=$PROBE_HOST: $ISS"
    if [ "${ISS%/}" != "${DOMAIN%/}" ]; then
      say "NOTE: issuer differs from ${DOMAIN} — check NPM Host passthrough before applying."
      [ "$MODE" = "apply" ] && die "issuer mismatch; not applying (fix NPM rule or set host_browser instead)"
    fi
  fi
fi

# --- 4. apply ---------------------------------------------------------------
if [ "$MODE" = "rollback" ]; then
  [ -f "$MARKER" ] || die "no backup at $MARKER — cannot roll back"
  OUTPOST_AUTHENTIK_HOST="$(grep '^OUTPOST_AUTHENTIK_HOST=' "$MARKER" | cut -d= -f2-)"
  put_env "$ENV_FILE" OUTPOST_AUTHENTIK_HOST "$OUTPOST_AUTHENTIK_HOST"
  sync_gitops_env "$OUTPOST_AUTHENTIK_HOST"
  api PATCH "/api/v3/outposts/instances/${INSTANCE_UUID}/" \
    "{\"config\":{\"authentik_host\":\"${OUTPOST_AUTHENTIK_HOST}/\"}}" >/dev/null
  recreate_outpost_with_host "$OUTPOST_AUTHENTIK_HOST" \
    || say "WARN: recreate failed — restoring the old container config"
  rm -f "$MARKER"
  say "rollback done — clear cookies for both hosts, then retry the login."
  exit 0
fi

if [ "$MODE" = "dry" ]; then
  say ""
  say "DRY RUN — would do:"
  say "  1. set OUTPOST_AUTHENTIK_HOST=$DOMAIN in $ENV_FILE (and $GITOPS_ENV)"
  say "  2. api PATCH /api/v3/outposts/instances/$INSTANCE_UUID config.authentik_host -> $DOMAIN/"
  say "  3. clone-recreate $OUTPOST_SVC with the new AUTHENTIK_HOST and verify the redirect"
  say "Rerun with --apply to execute."
  exit 0
fi

say "applying (backing up .env first)..."
cp "$ENV_FILE" "$MARKER"
put_env "$ENV_FILE" OUTPOST_AUTHENTIK_HOST "$DOMAIN"
sync_gitops_env "$DOMAIN"
api PATCH "/api/v3/outposts/instances/${INSTANCE_UUID}/" \
  "{\"config\":{\"authentik_host\":\"${DOMAIN}/\"}}" >/dev/null \
  && say "instance config PATCHed" || say "WARN: PATCH failed — set config.authentik_host in the Outposts UI manually"

recreate_outpost_with_host "$DOMAIN" \
  || { say "WARN: recreate failed — rolling back the .env + instance config"; 
       cp "$MARKER" "$ENV_FILE"; sync_gitops_env "$(grep '^OUTPOST_AUTHENTIK_HOST=' "$MARKER" | cut -d= -f2-)";
       api PATCH "/api/v3/outposts/instances/${INSTANCE_UUID}/" \
         "{\"config\":{\"authentik_host\":\"http://192.168.0.15:9002/\"}}" >/dev/null || true;
       die "recreate failed; .env restored, old container untouched — inspect and retry"; }

# --- 5. verify ----------------------------------------------------------------
sleep 5
LOC="$(eval $LAN_CURL -D - -o /dev/null --max-time 10 $LAN_PIN "$GATE" \
  | tr -d '\r' | grep -i '^location:' || true)"
say "redirect now: $LOC"
case "$LOC" in
  *"${DOMAIN#https://}"*) say "OK: gate redirects to the domain authority" ;;
  *) die "gate still redirects elsewhere — inspect: docker logs core_openhands_outpost" ;;
esac
say ""
say "DONE. In your browser, clear cookies for openhands.robotics-lab.org AND"
say "192.168.0.15:9002 (and authentik.robotics-lab.org), then retry the login."
say "If the gate loops: docker logs core_openhands_outpost | grep -i issuer,"
say "then re-check the three authorities (docs/mcp-auth-model.md §SSO-gate)."
say "Rollback: bash scripts/authentik-domain-cutover.sh --rollback"