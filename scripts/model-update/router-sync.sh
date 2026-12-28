#!/usr/bin/env bash
# router-sync.sh — deploy the repo's LiteLLM router config to shannon's
# gateway stack, reconcile the router's model list with the live vLLM nodes,
# and restart the router container only when something actually changed.
# Run ON shannon as labadmin. Idempotent; safe to run by hand or from CI.
#
#   [REPO_DIR=/Users/labadmin/robotics-lab-infrastructure] \
#   [GATEWAY_STACK_DIR=/Users/labadmin/gateway-stack] \
#   [INSTALL_SCHEDULE=1] ./router-sync.sh
#
# shannon layout:
#   /Users/labadmin/robotics-lab-infrastructure — git clone (source of truth
#     for the hand-managed router config: hosts/shannon/services/litellm/)
#   /Users/labadmin/gateway-stack               — Colima docker-stack dir,
#     NOT a git repo: compose files, .env (LITELLM_MASTER_KEY), and
#     services/litellm/config.yaml, which core_litellm bind-mounts.
#
# Steps:
#   1. git pull the repo clone
#   2. if the repo's config.yaml differs from the stack dir's copy (the
#      auto-generated lab_router_sync block ignored), deploy it
#   3. litellm-model-sync.py --apply --no-restart: regenerate the managed
#      model block from each node's live /v1/models (key-free; the block
#      only adds models the hand-managed section does not already name,
#      and a down node can never shrink the list)
#   4. restart core_litellm ONCE, only if step 2 or 3 changed the file;
#      wait for liveliness
#   5. print the router's resulting model list (key from the stack .env)
#   6. INSTALL_SCHEDULE=1 -> install + load the 15-min LaunchDaemon
#      (hosts/shannon/launchd/com.shannon.router-model-sync.plist; sudo once)
#
# macOS bash 3.2 safe (no functions, no local, no arrays).

REPO="${REPO_DIR:-/Users/labadmin/robotics-lab-infrastructure}"
STACK="${GATEWAY_STACK_DIR:-/Users/labadmin/gateway-stack}"
SYNC="$REPO/scripts/model-update/litellm-model-sync.py"
CFG_REPO="$REPO/hosts/shannon/services/litellm/config.yaml"
CFG_TARGET="$STACK/services/litellm/config.yaml"
PLG_REPO="$REPO/hosts/shannon/services/litellm/plugins"
PLG_TARGET="$STACK/services/litellm/plugins"
KEY_SRC="$STACK/.env"

echo "== router-sync: repo=$REPO stack=$STACK"

cd "$REPO" || { echo "ERROR: repo clone $REPO not found"; exit 1; }
# Drop askpass/IPC env inherited from VS Code (or other) terminals: a stale
# VSCODE_GIT_ASKPASS socket makes git try a dead askpass helper, credential
# lookup fails, and the fetch silently degrades to anonymous ("Repository not
# found" on this private repo). Persistent credential setup on shannon:
#   git config --global credential.helper osxkeychain   (or: store)
# then one authenticated `git pull` in Terminal.app caches the PAT.
unset GIT_ASKPASS SSH_ASKPASS \
      VSCODE_GIT_ASKPASS_MAIN VSCODE_GIT_ASKPASS_EXTRA_HEADER \
      VSCODE_GIT_ASKPASS_TOKEN VSCODE_GIT_ASKPASS_NODE \
      VSCODE_GIT_IPC_HANDLE GIT_CONFIG_PARAMETERS 2>/dev/null || true
# Allow the credential prompt in an interactive terminal (launchd runs never
# reach the git pull — the schedule path re-runs steps 2/3 only).
git pull --ff-only || {
  echo "ERROR: git pull failed."
  echo "  - If you see ECONNREFUSED on a vscode-git-*.sock, you are in a VS Code"
  echo "    terminal with a stale askpass socket — re-open Terminal.app and retry."
  echo "  - If auth fails outright, store a PAT once: git pull (enter PAT when"
  echo "    prompted) after: git config --global credential.helper osxkeychain"
  exit 1;
}

[ -f "$CFG_REPO" ] || { echo "ERROR: $CFG_REPO missing"; exit 1; }
[ -f "$KEY_SRC" ]  || { echo "ERROR: $KEY_SRC missing (LITELLM_MASTER_KEY source)"; exit 1; }

CHANGED=0

# 1) deploy the hand-managed config when the repo's section differs from the
#    target's (the generated lab_router_sync block is ignored on both sides)
mkdir -p "$(dirname "$CFG_TARGET")"
if [ -f "$CFG_TARGET" ] && ! python3 - "$CFG_REPO" "$CFG_TARGET" "$SYNC" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("lmsync", sys.argv[3])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
repo = m.strip_block(open(sys.argv[1]).read())
tgt = m.strip_block(open(sys.argv[2]).read())
sys.exit(0 if repo == tgt else 1)
PY
then
  cp "$CFG_REPO" "$CFG_TARGET"
  echo "deployed hand-managed config: $CFG_REPO -> $CFG_TARGET"
  CHANGED=1
fi

# 1b) deploy the proxy callback plugins (bind-mounted into core_litellm by the
#     compose file; the config's litellm_settings.callbacks reference them)
if [ -d "$PLG_REPO" ] && ! diff -rq "$PLG_REPO" "$PLG_TARGET" >/dev/null 2>&1; then
  mkdir -p "$PLG_TARGET"
  cp -R "$PLG_REPO"/. "$PLG_TARGET"/
  echo "deployed proxy plugins: $PLG_REPO -> $PLG_TARGET"
  CHANGED=1
fi

# 2) regenerate the managed model block (no restart here; we batch it)
SYNC_OUT="$(LITELLM_CONFIG_TARGET="$CFG_TARGET" LITELLM_ENV_FILE="$KEY_SRC" python3 "$SYNC" --apply --no-restart 2>&1)"
printf '%s\n' "$SYNC_OUT" | sed 's/^/  /'
case "$SYNC_OUT" in
  *"APPLY=CHANGED"*) CHANGED=1 ;;
esac

# 3) restart the router container once, only if the config actually changed
if [ "$CHANGED" = "1" ]; then
  docker restart core_litellm
  echo "restarted core_litellm — waiting for liveliness"
  LIVENESS=0
  for i in $(seq 1 40); do
    if curl -s --max-time 5 http://192.168.0.15:4000/health/liveliness | grep -q alive; then
      echo "router is live"
      LIVENESS=1
      break
    fi
    sleep 3
  done
  [ "$LIVENESS" = "1" ] || { echo "ERROR: router not live after restart"; exit 1; }
else
  echo "config unchanged — skipping container restart"
fi

# 4) show the router's resulting model list
echo "== router model list now (manual + auto-generated entries):"
curl -s -H "Authorization: Bearer $(sed -n 's/^LITELLM_MASTER_KEY=//p' "$KEY_SRC" | head -1)" \
  http://192.168.0.15:4000/v1/model/info | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    for dep in sorted(d.get('data', []), key=lambda x: (x.get('model_name') or '', (x.get('litellm_params') or {}).get('api_base') or '')):
        lp = dep.get('litellm_params') or {}
        mi = dep.get('model_info') or {}
        tag = 'auto   ' if mi.get('lab_router_sync') else 'manual '
        up = mi.get('upstream', '-')
        print(f\"  [{tag}] {dep.get('model_name')} -> {lp.get('model')} @ {lp.get('api_base')} (upstream: {up})\")
except Exception as e:
    print('  (could not parse /v1/model/info:', e, ')')
"

# 5) optional: install the 15-min LaunchDaemon (re-runs step 2/3 without the
#    git pull or the hand-managed deploy — live model tracking only)
if [ "$INSTALL_SCHEDULE" = "1" ]; then
  PLIST="$REPO/hosts/shannon/launchd/com.shannon.router-model-sync.plist"
  [ -f "$PLIST" ] || { echo "WARN: $PLIST missing; skipping schedule install"; exit 0; }
  mkdir -p "$STACK/logs"
  sudo cp "$PLIST" /Library/LaunchDaemons/com.shannon.router-model-sync.plist
  sudo launchctl bootout system/com.shannon.router-model-sync 2>/dev/null
  sudo launchctl bootstrap system /Library/LaunchDaemons/com.shannon.router-model-sync.plist
  echo "installed + loaded com.shannon.router-model-sync (15 min, log: $STACK/logs/router-model-sync.log)"
fi
echo "== router-sync done"
