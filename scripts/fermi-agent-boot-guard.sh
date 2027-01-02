#!/opt/bin/bash
# (Asustor ADM: bash lives at /opt/bin/bash only — `env bash` breaks under
# cron/sudo, and a plain /bin/sh can't parse this script.)
# =============================================================================
# fermi-agent-boot-guard.sh — keep the fermi Portainer edge agent connected
# across reboots (run ONCE as root ON FERMI to install the boot hook):
#   sudo /home/LabAdmin/robotics-lab-infrastructure/scripts/fermi-agent-boot-guard.sh --install
#
# Context: fermi's edge agent must ride the HOST network (Asustor's docker
# bridge NAT does not reach the LAN — see scripts/fermi-edge-hostnet-fix.sh
# and the header of hosts/fermi/agent-compose.yml), and the `portainer`
# hostname resolves via a /etc/hosts line (`192.168.0.15 portainer`) because
# host-mode containers have no extra_hosts mapping. Two reboot-time failure
# modes follow:
#   1. Asustor may regenerate /etc/hosts at boot, dropping the line — the
#      agent (restart: unless-stopped) comes back up but cannot resolve
#      `portainer` and the tunnel dies silently. This is the documented
#      follow-up in agent-compose.yml: "a boot unit should re-add it".
#   2. If the compose project is ever removed/pruned, nothing brings the
#      agent back at boot.
#
# What --install does (idempotent):
#   * copies this script to /usr/local/sbin/fermi-agent-boot-guard.sh
#   * adds a root crontab `@reboot` entry running it with --apply, logging
#     to /var/log/fermi-agent-boot-guard.log
# What --apply does (idempotent, safe to run any time as root):
#   * re-adds `192.168.0.15 portainer` to /etc/hosts if missing
#   * if fermi-portainer-edge-agent is missing or not running, redeploys it
#     from the staged compose project (hosts/fermi/agent-compose.yml, which
#     auto-loads its adjacent .env with EDGE_ID/EDGE_KEY)
#   * logs the outcome; exits 0 in all handled cases
#
# Modes: --install | --apply | --check   (default: --check)
# =============================================================================
set -eu

# Asustor ADM has no /bin or /usr/bin bash — it lives at /opt/bin/bash. A
# bare `env bash` shebang fails under cron/sudo ("can't execute 'bash'"),
# so re-exec under the known location when we're not already running there.
if [[ -x /opt/bin/bash ]] && [[ "$(command -v bash || true)" != /opt/bin/bash ]]; then
    exec /opt/bin/bash "${BASH_SOURCE[0]}" "$@"
fi

SBIN=/usr/local/sbin/fermi-agent-boot-guard.sh
LOG=/var/log/fermi-agent-boot-guard.log
CLONE=/home/LabAdmin/robotics-lab-infrastructure
FDIR="$CLONE/hosts/fermi"
HOSTS_LINE="192.168.0.15 portainer"
CONTAINER=fermi-portainer-edge-agent
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

log() { echo "$(date -u +%FT%TZ) $*" | tee -a "$LOG" >&2; }

apply() {
    local changed=0

    # [1] /etc/hosts line (Asustor may regenerate the file at boot)
    local hosts_fixed=0
    if ! grep -q '^192\.168\.0\.15[[:space:]]\+portainer' /etc/hosts 2>/dev/null; then
        echo "$HOSTS_LINE" >>/etc/hosts
        log "hosts: re-added '$HOSTS_LINE'"
        changed=1
        hosts_fixed=1
    fi

    # [2] agent container present and running (host networking per compose)
    if ! docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
        if [[ ! -f "$FDIR/agent-compose.yml" ]]; then
            log "agent: $CONTAINER not running and $FDIR/agent-compose.yml missing — OPERATOR NEEDED"
            return 0
        fi
        (cd "$FDIR" && docker compose -f agent-compose.yml up -d) >>"$LOG" 2>&1 \
            || { log "agent: compose up FAILED — see $LOG"; return 0; }
        log "agent: redeployed $CONTAINER from $FDIR"
        changed=1
    elif (( hosts_fixed )); then
        # A running container does NOT pick up a newly-added /etc/hosts line —
        # it keeps failing its polls (2026-12-20: hosts line re-added at boot,
        # agent "Up 43 hours", tunnel still down). Recreate so the fresh
        # process resolves `portainer` through the hosts line.
        log "agent: recreating $CONTAINER so it picks up the new hosts line"
        (cd "$FDIR" && docker compose -f agent-compose.yml up -d --force-recreate) >>"$LOG" 2>&1 \
            || { log "agent: force-recreate FAILED — see $LOG"; return 0; }
        changed=1
    fi

    (( changed )) || log "agent: nothing to do (hosts line present, $CONTAINER running)"
    return 0
}

check() {
    local rc=0
    grep -q '^192\.168\.0\.15[[:space:]]\+portainer' /etc/hosts 2>/dev/null \
        || { echo "MISSING: /etc/hosts line '$HOSTS_LINE'"; rc=1; }
    docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true \
        || { echo "MISSING: container $CONTAINER not running"; rc=1; }
    crontab -l 2>/dev/null | grep -q "fermi-agent-boot-guard.sh --apply" \
        || { echo "MISSING: root @reboot crontab entry"; rc=1; }
    (( rc == 0 )) && echo "OK: hosts line, agent container, and boot hook all present"
    return $rc
}

install_hook() {
    [[ "$(id -u)" -eq 0 ]] || { echo "ABORT: --install must run as root"; exit 1; }
    command -v crontab >/dev/null || { echo "ABORT: no crontab on this host — install a boot unit by other means"; exit 1; }
    [[ "$SELF" != "$SBIN" ]] && install -m 0755 "$SELF" "$SBIN"
    touch "$LOG"; chmod 0644 "$LOG"
    # idempotent: drop any previous entry for this script, then append ours
    { crontab -l 2>/dev/null | grep -v "fermi-agent-boot-guard.sh" || true
      echo "@reboot $SBIN --apply >> $LOG 2>&1"
    } | crontab -
    log "installed: root @reboot -> $SBIN --apply"
    echo "Installed. Verify after next reboot with: sudo $SBIN --check"
}

case "${1:---check}" in
    --apply)   apply ;;
    --check)   check ;;
    --install) install_hook ;;
    *) echo "usage: $0 --install | --apply | --check"; exit 2 ;;
esac