#!/bin/sh
# =============================================================================
# fermi-edge-hostnet-fix.sh — diagnose + fix the fermi edge-agent tunnel (run ONCE
# as root ON FERMi):
#   sudo /home/LabAdmin/fermi-edge-hostnet-fix.sh
# -----------------------------------------------------------------------------
# Context: the fermi edge agent (fermi-portainer-edge-agent) is Up but cannot
# open its tunnel to the gateway — its short-poll to http://portainer:9000/...
# (== 192.168.0.15:9000) times out while the fermi HOST reaches that address
# instantly. Suspect: Asustor's docker bridge NAT does not reach the LAN.
#
# What this does:
#   [1] probes TCP 8000/9000 from the AGENT's netns (the bridge-NAT path)
#   [2] if that path is broken: probes a host-net control container (LAN path),
#       adds `192.168.0.15 portainer` to /etc/hosts (idempotent), and redeploys
#       the agent with network_mode: host (agent-compose.yml here is the
#       host-net variant staged by shannon)
#   [3] waits one poll cycle and prints the agent log — expect `client: Connected`
#
# NEXT (on shannon, no sudo):  bash scripts/gitops-setup.sh fermi
# THEN (on fermi, root — one-time reboot persistence, see that script):
#   sudo /home/LabAdmin/robotics-lab-infrastructure/scripts/fermi-agent-boot-guard.sh --install
# =============================================================================
set -eu

CLONE=/home/LabAdmin/robotics-lab-infrastructure
FDIR="$CLONE/hosts/fermi"
T=/home/LabAdmin/tcp-test.py
cd "$FDIR"

[ -f "$T" ] || { echo "ABORT: $T missing — stage it first"; exit 1; }
[ -f agent-compose.yml ] || { echo "ABORT: $FDIR/agent-compose.yml missing"; exit 1; }

IMG=fermi-mlflow
docker images -q fermi-mlflow 2>/dev/null | grep -q . || IMG=fermi-model-dispatcher
docker images -q "$IMG" 2>/dev/null | grep -q . \
  || { echo "ABORT: no probe image (neither fermi-mlflow nor fermi-model-dispatcher present)"; exit 1; }
echo "probe image: $IMG"

run_probe() { # $1=PROBE_HOST  $2=docker --network value
    docker run --rm -e PROBE_HOST="$1" -v "$T":/t.py:ro \
        --network="$2" --entrypoint=python3 "$IMG" /t.py 2>&1 || true
}

echo "== [1/3] TCP probe from agent netns (bridge-NAT path; PROBE_HOST=portainer)"
A=$(run_probe portainer container:fermi-portainer-edge-agent)
printf '%s\n' "$A"
echo "-- agent /etc/hosts (extra_hosts mapping):"
docker exec fermi-portainer-edge-agent cat /etc/hosts 2>/dev/null | grep -E 'portainer|192\.168\.0\.15' || echo "(no portainer mapping in agent /etc/hosts!)"

if printf '%s\n' "$A" | grep -q "edge-tunnel (8000) OK" && printf '%s\n' "$A" | grep -q "edge-status (9000) OK"; then
    echo "== bridge-NAT path is FINE — no host-net fix needed."
    echo "   The agent's failure is elsewhere: check the agent log tail below"
    echo "   and the Portainer-side endpoint 5 state, then report back."
    docker logs --tail 8 fermi-portainer-edge-agent 2>&1
    exit 0
fi

echo "== bridge-NAT path BROKEN (or probe failed) — applying host-networking fix"
echo "== [2/3] TCP probe control from host net (PROBE_HOST=192.168.0.15, expect both OK)"
C=$(run_probe 192.168.0.15 host)
printf '%s\n' "$C"
printf '%s\n' "$C" | grep -q "edge-tunnel (8000) OK" \
  || { echo "ABORT: host-net control FAILED — the gateway is unreachable even via the host path. Do NOT apply the fix; report this output to shannon."; exit 1; }

echo "== /etc/hosts: map portainer -> 192.168.0.15 (idempotent)"
grep -q '192\.168\.0\.15[[:space:]]*portainer' /etc/hosts || echo "192.168.0.15 portainer" >> /etc/hosts
grep portainer /etc/hosts

echo "== [3/3] redeploy agent (host networking) + wait one poll cycle (~70 s)"
docker compose -f agent-compose.yml up -d
sleep 70
docker ps --filter name=fermi-portainer-edge-agent --format '{{.Names}} {{.Status}}'
echo "-- agent log tail:"
docker logs --tail 10 fermi-portainer-edge-agent 2>&1
echo
if docker logs --tail 10 fermi-portainer-edge-agent 2>&1 | grep -q "client: Connected"; then
    echo "SUCCESS: agent connected to the gateway."
    echo "NEXT (on shannon):  bash scripts/gitops-setup.sh fermi"
    echo "THEN (on fermi, root):  sudo /home/LabAdmin/robotics-lab-infrastructure/scripts/fermi-agent-boot-guard.sh --install"
else
    echo "NOT CONNECTED YET: the agent may need one more poll cycle (~1 min)."
    echo "In ~60 s rerun:  sudo docker logs --tail 10 fermi-portainer-edge-agent"
    echo "If still failing, paste that log tail back to shannon."
fi
