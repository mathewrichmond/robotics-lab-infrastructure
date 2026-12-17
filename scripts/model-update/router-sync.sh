#!/usr/bin/env bash
# router-sync.sh — one-shot: push the repo's router config into shannon's
# gateway stack, then reconcile the router's model list with the live vLLM
# nodes. Run ON shannon as labadmin. Idempotent; safe to run by hand or from CI.
#
#   [REPO_DIR=/Users/labadmin/robotics-lab-infrastructure] \
#   [GATEWAY_STACK_DIR=/Users/labadmin/gateway-stack] \
#   [INSTALL_SCHEDULE=1] ./router-sync.sh
#
# shannon layout:
#   /Users/labadmin/robotics-lab-infrastructure  — git clone (source of truth)
#   /Users/labadmin/gateway-stack                — Colima docker-stack dir, NOT a
#                                                   git repo: compose files, .env
#                                                   (LITELLM_MASTER_KEY), and
#                                                   services/litellm/config.yaml
#                                                   which core_litellm bind-mounts
#
# Steps:
#   1. git pull the repo clone
#   2. if the repo's hosts/shannon/services/litellm/config.yaml differs from the
#      stack dir's copy, copy it over and restart core_litellm (seconds of
#      router downtime — routine). Identical config -> NO restart.
#   3. run litellm-model-sync.py --apply from the freshly pulled repo (reads the
#      key from the stack dir's .env; never echoed)
#   4. print the router's resulting model list
#   5. INSTALL_SCHEDULE=1 -> install + load the 15-min LaunchDaemon
#      (hosts/shannon/launchd/com.shannon.router-model-sync.plist; sudo once)
#
# macOS bash 3.2 safe (no functions, no local).

REPO="${REPO_DIR:-/Users/labadmin/robotics-lab-infrastructure}"
STACK="${GATEWAY_STACK_DIR:-/Users/labadmin/gateway-stack}"
echo "== router-sync: repo=$REPO stack=$STACK"

cd "$REPO" || { echo "ERROR: repo clone $REPO not found"; exit 1; }
git pull --ff-only || { echo "ERROR: git pull failed"; exit 1; }

CFG_REPO="$REPO/hosts/shannon/services/litellm/config.yaml"
CFG_STACK="$STACK/services/litellm/config.yaml"
[ -f "$CFG_REPO" ] || { echo "ERROR: $CFG_REPO missing"; exit 1; }

if [ -f "$CFG_STACK" ]; then
  if cmp -s "$CFG_REPO" "$CFG_STACK"; then
    echo "router config unchanged — skipping container restart"
  else
    cp "$CFG_REPO" "$CFG_STACK"
    docker restart core_litellm
    echo "updated $CFG_STACK and restarted core_litellm"
  fi
else
  echo "WARN: $CFG_STACK not found — skipping config deploy/restart (is the stack running from elsewhere?)"
fi

KEY_SRC="$STACK/.env"
[ -f "$KEY_SRC" ] || { echo "ERROR: $KEY_SRC missing (LITELLM_MASTER_KEY source)"; exit 1; }

SYNC="$REPO/scripts/model-update/litellm-model-sync.py"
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
  PLIST="$REPO/hosts/shannon/launchd/com.shannon.router-model-sync.plist"
  [ -f "$PLIST" ] || { echo "WARN: $PLIST missing; skipping schedule install"; exit 0; }
  sudo cp "$PLIST" /Library/LaunchDaemons/com.shannon.router-model-sync.plist
  sudo launchctl bootout system/com.shannon.router-model-sync 2>/dev/null
  sudo launchctl bootstrap system /Library/LaunchDaemons/com.shannon.router-model-sync.plist
  echo "installed + loaded com.shannon.router-model-sync (15 min, log: $STACK/logs/router-model-sync.log)"
fi
echo "== router-sync done"
