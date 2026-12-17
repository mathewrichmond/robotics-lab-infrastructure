#!/usr/bin/env bash
# router-sync.sh — one-shot router deploy + model-list sync. Run ON shannon
# (as labadmin). Idempotent; safe to run by hand or from CI.
#
#   [GATEWAY_STACK_DIR=~/gateway-stack] [INSTALL_SCHEDULE=1] ./router-sync.sh
#
# Steps:
#   1. git pull the gateway-stack copy (where the core_litellm container is
#      bound to ./services/litellm/config.yaml)
#   2. restart core_litellm so the bind-mounted config.yaml is reloaded
#      (seconds of router downtime — routine, per runbook ~60 s redeploy norm)
#   3. litellm-model-sync.py --apply: reconcile the router's deployments with
#      each vLLM node's live /v1/models (creates the lab_router_sync-managed
#      entries; hand-managed aliases are untouched; down nodes can't shrink
#      the list)
#   4. print the router's resulting model list (no keys echoed)
#
# INSTALL_SCHEDULE=1 additionally installs the system LaunchDaemon
# (hosts/shannon/launchd/com.shannon.router-model-sync.plist) that re-runs
# step 3 every 15 min WITHOUT restarting the container (needs sudo once).
#
# macOS bash 3.2 safe (no functions, no local, printf-built args).

STACK="${GATEWAY_STACK_DIR:-$HOME/gateway-stack}"
echo "== router-sync: stack=$STACK"

cd "$STACK" || { echo "ERROR: $STACK not found"; exit 1; }
git pull --ff-only || { echo "ERROR: git pull failed"; exit 1; }

KEY_SRC="$STACK/.env"
[ -f "$KEY_SRC" ] || { echo "ERROR: $KEY_SRC missing (LITELLM_MASTER_KEY source)"; exit 1; }

if docker ps -a --format '{{.Names}}' | grep -qx core_litellm; then
  docker restart core_litellm
  echo "restarted core_litellm (reloaded $STACK/services/litellm/config.yaml)"
else
  echo "WARN: core_litellm not present — creating it via compose"
  docker compose up -d litellm
fi

SYNC="$STACK/scripts/model-update/litellm-model-sync.py"
[ -f "$SYNC" ] || { echo "ERROR: $SYNC missing after pull"; exit 1; }

# key stays in env only; the sync script never prints it
LITELLM_ENV_FILE="$KEY_SRC" python3 "$SYNC" --apply || { echo "ERROR: sync failed"; exit 1; }

echo "== router model list now (managed + hand-managed):"
curl -s -H "Authorization: Bearer $(sed -n 's/^LITELLM_MASTER_KEY=//p' "$KEY_SRC" | head -1)" \
  http://192.168.0.15:4000/v1/model/info | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    for dep in sorted(d.get('data', []), key=lambda x: (x.get('model_name') or '', (x.get('litellm_params') or {}).get('api_base') or '')):
        lp = dep.get('litellm_params') or {}
        mi = dep.get('model_info') or {}
        tag = 'managed' if mi.get('lab_router_sync') else 'hand   '
        print(f\"  [{tag}] {dep.get('model_name')} -> {lp.get('model')} @ {lp.get('api_base')}\")
except Exception as e:
    print('  (could not parse /model/info:', e, ')')
"

if [ "$INSTALL_SCHEDULE" = "1" ]; then
  PLIST="$STACK/hosts/shannon/launchd/com.shannon.router-model-sync.plist"
  [ -f "$PLIST" ] || { echo "WARN: $PLIST missing; skipping schedule install"; exit 0; }
  sudo cp "$PLIST" /Library/LaunchDaemons/com.shannon.router-model-sync.plist
  sudo launchctl bootout system/com.shannon.router-model-sync 2>/dev/null
  sudo launchctl bootstrap system /Library/LaunchDaemons/com.shannon.router-model-sync.plist
  echo "installed + loaded com.shannon.router-model-sync (15 min, /Users/labadmin/gateway-stack/logs/router-model-sync.log)"
fi
echo "== router-sync done"
