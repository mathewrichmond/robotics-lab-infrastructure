#!/bin/sh
# =============================================================================
# fermi-registry-insecure.sh — allow fermi's docker daemon to talk to the lab
# registry over HTTP (192.168.0.15:5000), then restart docker. Run ONCE as
# root ON FERMi:
#   sudo /home/LabAdmin/fermi-registry-insecure.sh
# -----------------------------------------------------------------------------
# WHY: the GitOps compose on fermi references 192.168.0.15:5000/lab/<img>
# (the gateway registry); the docker daemon refuses non-TLS registries unless
# they are listed in `insecure-registries` in /etc/docker/daemon.json.
# Idempotent: backs up daemon.json, merges the entry, restarts the service.
# The edge agent (restart: unless-stopped) comes back with the daemon and
# re-tunnels to the gateway within ~30 s.
# =============================================================================
set -eu
REG=192.168.0.15:5000
CFG=/etc/docker/daemon.json

if [ -f "$CFG" ]; then
    cp "$CFG" "$CFG.bak-$(date +%Y%m%d%H%M%S)"
    echo "backed up existing $CFG"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$CFG" "$REG" <<'PY'
import json, os, sys
path, reg = sys.argv[1], sys.argv[2]
cfg = json.load(open(path))
insec = cfg.setdefault("insecure-registries", [])
if reg not in insec:
    insec.append(reg)
tmp = path + ".tmp"
json.dump(cfg, open(tmp, "w"), indent=2)
os.replace(tmp, path)
print("merged insecure-registries into", path)
PY
    else
        echo "ABORT: $CFG has content and python3 is unavailable — merge by hand:"
        echo "  \"insecure-registries\": [\"$REG\"]"
        echo "Current content:"; cat "$CFG"; exit 1
    fi
else
    printf '{\n  "insecure-registries": ["%s"]\n}\n' "$REG" > "$CFG"
    echo "created $CFG"
fi

echo "== restarting docker service"
if [ -x /usr/local/AppCentral/docker-ce/CONTROL/start-stop.sh ]; then
    # Asustor AppCentral docker-ce app: no systemctl, no `service` on this OS.
    # The vendor control script's `reload` action: stop containers -> kill
    # dockerd (pid from /var/run/docker.pid) -> start dockerd -> start the
    # previously running containers (the edge agent comes back with them).
    /usr/local/AppCentral/docker-ce/CONTROL/start-stop.sh reload
elif command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files docker.service >/dev/null 2>&1; then
    systemctl restart docker
elif command -v service >/dev/null 2>&1; then
    service docker restart
else
    echo "ERROR: no known restart mechanism (need AppCentral start-stop.sh, systemctl, or service)"
    exit 1
fi

echo "== waiting for the daemon (up to 30 s)"
i=0
while [ "$i" -lt 30 ]; do
    docker info >/dev/null 2>&1 && break
    i=$((i + 1)); sleep 1
done
docker info 2>/dev/null | grep -A3 -i "insecure" || echo "WARN: insecure-registries not shown in docker info"

echo "== registry probe (expect 'not found'/manifest-unknown UNTIL THE PUSH LANDS,"
echo "==   NOT 'server gave HTTP response to HTTPS client' = unconfigured)"
docker pull "$REG/lab/fermi-mlflow:latest" 2>&1 | tail -3 || true

echo
echo "DONE. The edge agent reconnected (check: docker ps --filter name=fermi-portainer-edge-agent)."
echo "NEXT (tell shannon): run the registry push, then arm the compose switch."
