#!/usr/bin/env bash
# shannon-gitops-cutover.sh — move the shannon gateway stack onto Portainer GitOps
# (workflow "shannon-stack", tracked file hosts/shannon/docker-compose.yml @ main,
# target = shannon's local endpoint). Run ON SHANNON as labadmin. No root needed.
#
# Phases (run in order; each is idempotent):
#   bash scripts/shannon-gitops-cutover.sh                  # preflight + prep (no downtime)
#   bash scripts/shannon-gitops-cutover.sh --swap           # the downtime window (asks to confirm)
#   bash scripts/shannon-gitops-cutover.sh --mirror-only    # refresh image mirrors only
#   bash scripts/shannon-gitops-cutover.sh --rollback       # undo: old project back, shannon-stack gone
#
# What preflight does (all safe while the stack runs):
#   1. sanity: colima up, docker reachable, repo clone, ~/gateway-stack/.env present
#   2. docker daemon trusts the lab registry (insecure-registries
#      192.168.0.15:5000). Colima regenerates the VM's daemon.json from the
#      `docker:` section of ~/.colima/default/colima.yaml on every start, so
#      the script patches THAT (with a .bak-cutover backup) and restarts
#      colima — containers bounce, named volumes and binds survive, GitOps
#      syncs may blip ~1 min.
#   3. seeds the GitOps env files the compose references:
#        ~/gateway-stack/gitops/shannon.env          (copy of .env + derived aliases)
#        ~/gateway-stack/gitops/shannon-outpost.env  (dedicated outpost token)
#      The portainer container bind-mounts this dir as /var/lab/gitops:ro, which is
#      the canonical path the GitOps compose uses — one seed feeds both local and
#      GitOps deploys (D3 gateway-side resolution).
#   4. verifies the pinned gateway-stack_* named volumes exist (data safety)
#   5. validates both compose files parse (temp copy with env_file paths rewritten
#      to the gateway dir, since /var/lab/gitops does not exist on the Mac host)
#   6. mirrors every stack image into the lab registry (D11: no GitOps ref may
#      point at Docker Hub/ghcr — auto-redeploy force-pulls every ref)
#
# What --swap does (gateway downtime ~2-5 min; type "cutover" to proceed):
#   7. stop + remove the old ansible-managed project (named volumes are NOT removed)
#   8. start the standalone lab-registry project (the registry can't live inside
#      the GitOps stack: it would have to pull its own image)
#   9. bootstrap shannon-stack through a short-lived "migrator" container that
#      mounts the gitops dir at /var/lab/gitops so the env_file paths resolve
#      EXACTLY as Portainer will see them — the first GitOps deploy is then a
#      no-op (no portainer self-recreate mid-deploy)
#  10. wait for containers, auto-unseal Vault, smoke-test key endpoints
#  11. write the cutover marker + install the GitOps-aware boot-bringup.sh
#  12. offer to create the workflow (scripts/gitops-setup.sh shannon)
#
# Rollback contract (also in docs/gitops-central-ops-plan.md §6.2): pause or
# delete the shannon-stack workflow in Portainer FIRST (UI), then run --rollback.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
STACK_DIR="$HOME/gateway-stack"
GITOPS_DIR="$STACK_DIR/gitops"
COMPOSE_NEW="$REPO/hosts/shannon/docker-compose.yml"
COMPOSE_REGISTRY="$REPO/hosts/shannon/registry-compose.yml"
MARKER="$STACK_DIR/.gitops-cutover-done"
REGISTRY="192.168.0.15:5000"
# Services in shannon-stack (post control-plane split 2026-12-17 — portainer +
# portainer_edge_agent moved to controller-compose.yml, project
# "shannon-controller", outside GitOps):
EXPECTED_SERVICES=16

MODE="preflight"
case "${1:-}" in
  "") ;;
  --swap) MODE="swap" ;;
  --mirror-only) MODE="mirror-only" ;;
  --rollback) MODE="rollback" ;;
  -h|--help) sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
esac

log()  { printf '\n== %s ==\n' "$*"; }
ok()   { printf '  OK   %s\n' "$*"; }
bad()  { printf '  FAIL %s\n' "$*" >&2; exit 1; }
warn() { printf '  WARN %s\n' "$*"; }

# image mirror table: "<old-ref> <new-ref>" — one per line. Old refs match the
# pre-cutover compose (git HEAD~ of hosts/shannon/docker-compose.yml); the
# locally-built image (mcp) exists on shannon as a bare tag.
# NOTE (2026-12-17): code-server retired from shannon (disk recovery);
# openhands + outpost STAY (openhands.robotics-lab.org still routes here).
IMAGE_MAP="
mariadb:10.11 $REGISTRY/lab/mariadb:10.11
jc21/nginx-proxy-manager:2.15.1 $REGISTRY/lab/nginx-proxy-manager:2.15.1
hashicorp/vault:2.0.3 $REGISTRY/lab/vault:2.0.3
prom/prometheus:v3.12.0 $REGISTRY/lab/prometheus:v3.12.0
portainer/portainer-ce:2.45.1 $REGISTRY/lab/portainer-ce:2.45.1
postgres:16-alpine $REGISTRY/lab/postgres:16-alpine
redis:7-alpine $REGISTRY/lab/redis:7-alpine
ghcr.io/goauthentik/server:2026.8.2 $REGISTRY/lab/authentik-server:2026.8.2
ghcr.io/goauthentik/ldap:2026.8.2 $REGISTRY/lab/authentik-ldap:2026.8.2
ghcr.io/goauthentik/proxy:2026.8.2 $REGISTRY/lab/authentik-proxy:2026.8.2
ghcr.io/seriousm4x/upsnap:5 $REGISTRY/lab/upsnap:5
ghcr.io/homebridge/homebridge:latest $REGISTRY/lab/homebridge:latest
portainer/agent:2.21.5 $REGISTRY/lab/portainer-agent:2.21.5
lab-mcp-server:latest $REGISTRY/lab/lab-mcp-server:v1
louislam/dockge:1 $REGISTRY/lab/dockge:1
ghcr.io/berriai/litellm@sha256:67831417c1415ec704b62b1fd75fa5efecd9b3dcec0ad15450e8e5ce4a3333e6 $REGISTRY/lab/litellm:1.105.0
ghcr.io/all-hands-ai/openhands:0.59.0 $REGISTRY/lab/openhands:0.59.0
"

compose_cli() {
  # Prefer the v2 plugin: v1 ignores the top-level `name:` key, which would
  # break project pinning (shannon-stack / lab-registry) on the host side.
  if docker compose version >/dev/null 2>&1; then
    docker compose "$@"
  elif command -v docker-compose >/dev/null 2>&1; then
    warn "only docker-compose v1 found — top-level name: will be IGNORED; consider 'brew install docker-compose' (v2 plugin)"
    docker-compose "$@"
  else
    bad "no docker compose (v2 plugin or v1 binary) available"
  fi
}

require_colima_docker() {
  command -v colima >/dev/null 2>&1 || bad "colima not on PATH — run on shannon."
  # colima status can false-negative ("error retrieving current runtime:
  # empty value", seen on colima 0.10.3 with a healthy running instance) —
  # the running daemon is the real signal.
  if ! colima status >/dev/null 2>&1; then
    docker info >/dev/null 2>&1 \
      || bad "colima is not running and docker is unreachable — 'colima start' first."
    warn "colima status errors but the docker daemon is reachable — continuing."
  fi
  docker info >/dev/null 2>&1 || bad "docker daemon not reachable (DOCKER_HOST/context wrong?)."
  ok "colima + docker reachable"
  docker compose version >/dev/null 2>&1 \
    && ok "docker compose v2 plugin available" \
    || warn "docker compose v2 plugin missing — install before --swap:
         brew install docker-compose
         mkdir -p ~/.docker/cli-plugins && ln -sf \"\$(which docker-compose)\" ~/.docker/cli-plugins/docker-compose"
}

# ---------------------------------------------------------------- preflight 1: sanity
preflight_sanity() {
  log "preflight 1/6: sanity"
  require_colima_docker
  [[ -f "$COMPOSE_NEW" ]] || bad "repo compose missing: $COMPOSE_NEW"
  [[ -f "$STACK_DIR/docker-compose.yml" ]] || bad "$STACK_DIR/docker-compose.yml missing — is the legacy stack deployed?"
  [[ -f "$STACK_DIR/.env" ]] || bad "$STACK_DIR/.env missing — cannot seed env files."
  [[ -f "$STACK_DIR/auto_unseal.py" ]] || warn "$STACK_DIR/auto_unseal.py missing (vault auto-unseal may be manual)."
  if [[ -f "$MARKER" ]]; then
    warn "cutover marker already present ($MARKER) — preflight is a no-op; use --rollback first for a redo."
  fi
  ok "repo clone, legacy stack dir, and .env present"
}

# ---------------------------------------------------------------- preflight 2: daemon trusts registry
preflight_daemon() {
  log "preflight 2/6: docker daemon insecure-registries ($REGISTRY)"
  # Source of truth is the RUNNING daemon (docker info), not any file.
  # NOTE: never use `docker info | grep -q` under `set -o pipefail` — grep -q
  # exits on first match and SIGPIPEs docker mid-write, making the pipeline
  # report failure even on a match. Capture first, match with [[ == ]].
  local info
  info="$(docker info 2>/dev/null || true)"
  if [[ "$info" == *"$REGISTRY"* ]]; then
    ok "daemon already trusts $REGISTRY"
    return
  fi
  # NOTE: do NOT hand-edit /etc/docker/daemon.json inside the VM — colima
  # (v0.4.0+) regenerates it from the `docker:` section of
  # ~/.colima/default/colima.yaml on every start, wiping manual edits
  # (verified 2026-12-17 on shannon). Patch colima.yaml instead.
  local cfg="$HOME/.colima/default/colima.yaml"
  [[ -f "$cfg" ]] || bad "colima config not found at $cfg — run 'colima start --edit' manually, add '$REGISTRY' under the docker: section, then re-run."
  if grep -qF "$REGISTRY" "$cfg"; then
    ok "colima.yaml already lists $REGISTRY — restarting colima to apply"
  else
    cp "$cfg" "$cfg.bak-cutover"
    if grep -qE '^docker: *\{\}[[:space:]]*$' "$cfg"; then
      python3 - "$cfg" "$REGISTRY" <<'PYEOF'
import sys
path, reg = sys.argv[1], sys.argv[2]
with open(path) as f:
    text = f.read()
block = "docker:\n  insecure-registries:\n    - %s" % reg
text = text.replace("docker: {}", block, 1)
with open(path, "w") as f:
    f.write(text)
PYEOF
      ok "set docker.insecure-registries in $cfg (backup: $cfg.bak-cutover)"
    elif grep -qE '^docker:' "$cfg"; then
      bad "colima.yaml has a non-empty docker: section without $REGISTRY — edit manually ('colima start --edit') and add it under docker:, then re-run."
    else
      {
        echo ""
        echo "# added by shannon-gitops-cutover.sh"
        echo "docker:"
        echo "  insecure-registries:"
        echo "    - $REGISTRY"
      } >> "$cfg"
      ok "appended docker.insecure-registries to $cfg (backup: $cfg.bak-cutover)"
    fi
  fi
  warn "restarting colima so provisioning regenerates the daemon config"
  warn "(all containers bounce; restart policies bring them back; GitOps may blip ~1 min)"
  colima restart
  local i
  for i in $(seq 1 60); do
    docker info >/dev/null 2>&1 && break
    sleep 5
  done
  docker info >/dev/null 2>&1 || bad "docker did not come back after colima restart"
  info="$(docker info 2>/dev/null || true)"
  [[ "$info" == *"$REGISTRY"* ]] \
    || bad "registry still not trusted after restart — inspect: colima ssh -- sh -c 'cat /etc/docker/daemon.json' and 'docker info | grep -iA3 insecure'"
  ok "daemon trusts $REGISTRY"
}

# ---------------------------------------------------------------- preflight 3: seed env files
preflight_env_seed() {
  log "preflight 3/6: seed GitOps env files into $GITOPS_DIR"
  mkdir -p "$GITOPS_DIR"
  python3 - "$STACK_DIR/.env" "$GITOPS_DIR/shannon.env" "$GITOPS_DIR/shannon-outpost.env" <<'PYEOF'
import sys, os

src_path, out_path, outpost_path = sys.argv[1], sys.argv[2], sys.argv[3]

def unquote(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        return v[1:-1]
    return v

vals = {}
with open(src_path) as f:
    for line in f:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        vals[k.strip()] = unquote(v)

required = [
    "NPM_DB_ROOT_PASSWORD", "NPM_DB_PASSWORD",
    "AUTHENTIK_POSTGRESQL__PASSWORD", "AUTHENTIK_SECRET_KEY",
    "AUTHENTIK_LDAP_TOKEN", "AK_OUTPOST_TOKEN",
    "HOMEBRIDGE_ACCESSORY_PIN", "MCP_AUTH_TOKEN", "CODE_SERVER_PASSWORD",
    "LITELLM_MASTER_KEY", "PORTAINER_EDGE_AGENT_ID", "PORTAINER_EDGE_KEY",
]
missing = [k for k in required if not vals.get(k)]
if missing:
    sys.stderr.write("  FAIL missing required keys in %s: %s\n" % (src_path, ", ".join(missing)))
    sys.exit(1)

def g(key, default=""):
    return vals.get(key, default)

# derived aliases: the GitOps compose uses generic per-service names; map them
# onto the real values already in .env (single source of truth stays .env)
aliases = [
    ("MYSQL_ROOT_PASSWORD", g("NPM_DB_ROOT_PASSWORD")),
    ("MYSQL_DATABASE",      g("NPM_DB_NAME", "npm")),
    ("MYSQL_USER",          g("NPM_DB_USER", "npm_user")),
    ("MYSQL_PASSWORD",      g("NPM_DB_PASSWORD")),
    ("DB_MYSQL_NAME",       g("NPM_DB_NAME", "npm")),
    ("DB_MYSQL_USER",       g("NPM_DB_USER", "npm_user")),
    ("DB_MYSQL_PASSWORD",   g("NPM_DB_PASSWORD")),
    ("POSTGRES_PASSWORD",   g("AUTHENTIK_POSTGRESQL__PASSWORD")),
    ("POSTGRES_USER",       g("AUTHENTIK_POSTGRESQL__USER", "authentik")),
    ("POSTGRES_DB",         g("AUTHENTIK_POSTGRESQL__NAME", "authentik")),
    ("AUTHENTIK_TOKEN",     g("AUTHENTIK_LDAP_TOKEN")),
    ("EDGE_ID",             g("PORTAINER_EDGE_AGENT_ID")),
    ("EDGE_KEY",            g("PORTAINER_EDGE_KEY")),
    ("LLM_API_KEY",         g("LITELLM_MASTER_KEY")),
    ("PASSWORD",            g("CODE_SERVER_PASSWORD")),
    ("PORTAINER_ADMIN_USERNAME", g("PORTAINER_USERNAME", "admin@robotics-lab.org")),
    ("PORTAINER_ADMIN_PASSWORD", g("PORTAINER_PASSWORD")),
]

with open(src_path) as f:
    original = f.read()
header = (
    "# GENERATED by scripts/shannon-gitops-cutover.sh — do not edit by hand;\n"
    "# re-run the script after rotating any secret in ~/gateway-stack/.env.\n"
    "# Consumed by the shannon-stack GitOps compose via env_file:\n"
    "#   /var/lab/gitops/shannon.env (bind-mounted from here into the portainer container)\n\n"
)
with open(out_path, "w") as f:
    f.write(header + original.rstrip("\n") + "\n\n# --- derived aliases for the GitOps compose ---\n")
    for k, v in aliases:
        f.write("%s=%s\n" % (k, v))

with open(outpost_path, "w") as f:
    f.write(
        "# GENERATED by scripts/shannon-gitops-cutover.sh — dedicated token for the\n"
        "# ldap outpost service (separate from AUTHENTIK_LDAP_TOKEN used by the server).\n"
        "AUTHENTIK_TOKEN=%s\n" % g("AK_OUTPOST_TOKEN")
    )
os.chmod(out_path, 0o600)
os.chmod(outpost_path, 0o600)
print("  OK   seeded %s and %s (chmod 600)" % (out_path, outpost_path))
PYEOF
  [[ -s "$GITOPS_DIR/shannon.env" ]] || bad "env seed produced an empty shannon.env"
  ok "env files ready (portainer sees them at /var/lab/gitops via its bind mount)"
}

# ---------------------------------------------------------------- preflight 4: volumes
preflight_volumes() {
  log "preflight 4/6: pinned volumes exist"
  local missing=0 v
  for v in gateway-stack_portainer_data gateway-stack_portainer_edge_data \
           gateway-stack_npm_db_data gateway-stack_prometheus_data \
           gateway-stack_upsnap_data gateway-stack_upsnap_keys; do
    if docker volume inspect "$v" >/dev/null 2>&1; then
      ok "$v"
    else
      warn "$v MISSING — swap would lose this volume's data!"
      missing=1
    fi
  done
  [[ "$missing" == "0" ]] || bad "pinned volumes missing — do NOT swap; investigate first."
}

# ---------------------------------------------------------------- preflight 5: parse validation
preflight_validate() {
  log "preflight 5/6: compose parse validation"
  local tmp
  tmp="$(mktemp -d)"
  # /var/lab/gitops does not exist on the Mac host; rewrite to the gateway copy
  # purely so `config` can resolve env_file. The REAL deploy uses the original paths.
  sed "s|/var/lab/gitops/|$GITOPS_DIR/|g" "$COMPOSE_NEW" > "$tmp/docker-compose.yml"
  sed "s|/var/lab/gitops/|$GITOPS_DIR/|g" "$COMPOSE_REGISTRY" > "$tmp/registry-compose.yml"
  (cd "$tmp" && compose_cli -f docker-compose.yml config --quiet) \
    || bad "shannon compose failed to parse (see error above)"
  (cd "$tmp" && compose_cli -f registry-compose.yml config --quiet) \
    || bad "registry compose failed to parse"
  rm -rf "$tmp"
  ok "both compose files parse cleanly"
}

# ---------------------------------------------------------------- image mirror
mirror_images() {
  log "$1: mirroring images to $REGISTRY"
  # registry must be reachable (old project provides it pre-swap; lab-registry post-swap)
  curl -sf "http://127.0.0.1:5000/v2/" >/dev/null 2>&1 \
    || bad "lab registry not reachable at 127.0.0.1:5000 — is it running?"
  local pair old new failures=0
  while read -r pair; do
    [[ -z "$pair" ]] && continue
    old="$(echo "$pair" | awk '{print $1}')"
    new="$(echo "$pair" | awk '{print $2}')"
    if ! docker image inspect "$old" >/dev/null 2>&1; then
      log "  pulling $old ..."
      docker pull "$old" >/dev/null 2>&1 || { warn "pull failed: $old"; failures=1; continue; }
    fi
    docker tag "$old" "$new"
    # retries: registry storage is a virtiofs bind on the Mac side; manifest
    # commits occasionally fail transiently (blobs dedupe, so retries are cheap)
    local attempt push_ok=0
    for attempt in 1 2 3; do
      if docker push "$new" >/dev/null 2>&1; then
        push_ok=1
        break
      fi
      warn "push attempt $attempt failed: $new — retrying"
      sleep 3
    done
    if [[ "$push_ok" == "1" ]]; then
      ok "$old -> $new"
    else
      warn "push failed after 3 attempts: $new"
      failures=1
    fi
  done <<EOF
$IMAGE_MAP
EOF
  [[ "$failures" == "0" ]] || bad "one or more images failed to mirror — fix before swapping"
  ok "all stack images available in the lab registry"
}

check_http() {
  local name="$1" url="$2" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url" || echo 000)"
  if [[ "$code" == "200" || "$code" == "301" || "$code" == "302" || "$code" == "401" || "$code" == "429" ]]; then
    ok "$name responds (HTTP $code)"
    return 0
  fi
  warn "$name did not respond as expected (HTTP $code) at $url"
  return 1
}

# ---------------------------------------------------------------- swap
do_swap() {
  log "swap: gateway downtime window begins here"
  [[ -f "$MARKER" ]] && bad "already cut over (marker exists). --rollback first if this is a redo."
  printf 'Type "cutover" to proceed with the swap (stack goes down for ~2-5 min): '
  read -r answer
  [[ "$answer" == "cutover" ]] || bad "aborted (answer was not 'cutover')"

  # 7. stop the legacy project WITHOUT -v (named volumes carry the data)
  log "swap 7: stopping legacy gateway-stack project (volumes kept)"
  (cd "$STACK_DIR" && compose_cli -f docker-compose.yml down --remove-orphans) \
    || bad "legacy project down failed — stack may be partially down; inspect with: docker ps -a"

  # 8. standalone registry first (chicken-and-egg: the stack's images live in it)
  log "swap 8: starting standalone lab-registry project"
  compose_cli -f "$COMPOSE_REGISTRY" -p lab-registry up -d || bad "lab-registry failed to start"
  local i
  for i in $(seq 1 30); do
    curl -sf "http://127.0.0.1:5000/v2/" >/dev/null 2>&1 && break
    sleep 2
  done
  curl -sf "http://127.0.0.1:5000/v2/" >/dev/null 2>&1 || bad "lab-registry not answering on :5000"
  ok "lab-registry up"

  # 9. bootstrap shannon-stack via migrator (env_file paths resolve as portainer sees them)
  log "swap 9: bootstrapping shannon-stack (migrator container)"
  docker rm -f shannon-stack-migrator >/dev/null 2>&1 || true
  docker image inspect docker:dind >/dev/null 2>&1 || docker pull docker:dind
  docker run -d --name shannon-stack-migrator \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "$GITOPS_DIR:/var/lab/gitops:ro" \
    -v "$REPO:/repo:ro" \
    --entrypoint sleep docker:dind 7200 >/dev/null \
    || bad "migrator container failed to start"
  if ! docker exec shannon-stack-migrator docker compose \
        -f /repo/hosts/shannon/docker-compose.yml up -d; then
    docker logs shannon-stack-migrator 2>&1 | tail -20 || true
    bad "shannon-stack bootstrap failed — see migrator output above"
  fi
  docker rm -f shannon-stack-migrator >/dev/null
  ok "shannon-stack containers created (project name pinned by compose 'name:')"

  # 10. wait for containers + vault unseal + smoke
  log "swap 10: verifying"
  local running
  running=0
  for i in $(seq 1 36); do
    running="$(docker ps --filter label=com.docker.compose.project=shannon-stack --filter status=running -q | wc -l | tr -d ' ')"
    [[ "$running" -ge "$EXPECTED_SERVICES" ]] && break
    sleep 5
  done
  docker ps --filter label=com.docker.compose.project=shannon-stack --filter status=running \
    --format '{{.Names}}' | sort | sed 's/^/    running: /'
  [[ "$running" -ge "$EXPECTED_SERVICES" ]] \
    || bad "only $running/$EXPECTED_SERVICES containers running — check: docker ps -a --filter label=com.docker.compose.project=shannon-stack"
  ok "$running/$EXPECTED_SERVICES containers running"

  if [[ -f "$STACK_DIR/auto_unseal.py" && -f "$HOME/gateway-data/vault-unseal-keys.json" ]]; then
    python3 "$STACK_DIR/auto_unseal.py" && ok "vault unsealed" || warn "vault auto-unseal failed — run $STACK_DIR/auto_unseal.py manually"
  fi

  local failures=0
  check_http "portainer" "http://localhost:9000/" || failures=1
  check_http "litellm"   "http://localhost:4000/health/liveliness" || failures=1
  check_http "vault"     "http://localhost:8200/v1/sys/health" || failures=1
  check_http "npm"       "http://localhost:81/" || failures=1
  check_http "mcp"       "http://localhost:9100/mcp" || failures=1   # 401 expected = alive
  [[ "$failures" == "0" ]] || warn "some smoke checks failed — investigate before creating the workflow"

  # 11. marker + GitOps-aware boot script
  log "swap 11: marker + boot-bringup.sh"
  touch "$MARKER"
  if [[ -f "$REPO/hosts/shannon/boot-bringup.sh" ]]; then
    cp "$REPO/hosts/shannon/boot-bringup.sh" "$STACK_DIR/boot-bringup.sh"
    chmod +x "$STACK_DIR/boot-bringup.sh"
    ok "installed GitOps-aware boot-bringup.sh (LaunchDaemon picks it up at next boot)"
  else
    warn "repo boot-bringup.sh not found — boot will still run the legacy path; update it manually"
  fi

  # 12. workflow creation
  log "swap 12: create the GitOps workflow?"
  printf 'Run scripts/gitops-setup.sh shannon now to create+activate the workflow? [y/N] '
  read -r do_wf
  if [[ "$do_wf" == "y" || "$do_wf" == "Y" ]]; then
    bash "$REPO/scripts/gitops-setup.sh" shannon
  else
    warn "workflow NOT created — shannon-stack is running but NOT yet GitOps-managed."
    warn "Run later: bash $REPO/scripts/gitops-setup.sh shannon"
  fi

  log "cutover complete. For a bad merge later: git revert on main (next sync redeploys)."
}

# ---------------------------------------------------------------- rollback
do_rollback() {
  log "rollback: returning to the legacy ansible-managed project"
  warn "FIRST pause or delete the shannon-stack workflow in the Portainer UI,"
  warn "otherwise GitOps will redeploy it over the rollback within ~60 s."
  printf 'Type "rollback" once the workflow is paused/deleted: '
  read -r answer
  [[ "$answer" == "rollback" ]] || bad "aborted"

  # tear down shannon-stack (temp copy: env_file paths must resolve on the Mac host)
  local tmp
  tmp="$(mktemp -d)"
  sed "s|/var/lab/gitops/|$GITOPS_DIR/|g" "$COMPOSE_NEW" > "$tmp/docker-compose.yml"
  (cd "$tmp" && compose_cli -f docker-compose.yml -p shannon-stack down --remove-orphans) || true
  rm -rf "$tmp"
  compose_cli -f "$COMPOSE_REGISTRY" -p lab-registry down || true
  rm -f "$MARKER"

  log "rollback: starting legacy project (volumes were never touched)"
  (cd "$STACK_DIR" && compose_cli -f docker-compose.yml up -d --remove-orphans) \
    || bad "legacy stack failed to start — inspect: docker ps -a"
  if [[ -f "$STACK_DIR/auto_unseal.py" ]]; then
    python3 "$STACK_DIR/auto_unseal.py" && ok "vault unsealed" || warn "vault auto-unseal failed — run manually"
  fi
  ok "rollback complete — legacy project restored"
}

# ---------------------------------------------------------------- main
case "$MODE" in
  preflight)
    preflight_sanity
    preflight_daemon
    preflight_env_seed
    preflight_volumes
    preflight_validate
    mirror_images "preflight 6/6"
    log "preflight complete. Next: bash $0 --swap"
    ;;
  mirror-only)
    require_colima_docker
    mirror_images "mirror-only"
    ;;
  swap)
    require_colima_docker
    docker compose version >/dev/null 2>&1 || bad "docker compose v2 plugin required for --swap (project name pinning) — install it first."
    [[ -f "$GITOPS_DIR/shannon.env" ]] || bad "env files not seeded — run preflight first."
    do_swap
    ;;
  rollback)
    require_colima_docker
    do_rollback
    ;;
esac