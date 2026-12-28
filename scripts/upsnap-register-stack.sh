#!/usr/bin/env bash
# =============================================================================
# upsnap-register-stack — Sync the PLANNED service stack into Upsnap's monitor DB
# -----------------------------------------------------------------------------
# For each managed device record this script (idempotent full-sync):
#   * rebuilds its `ports` relation  → every planned service shows up on the
#     dashboard immediately and flips offline→online as hosts come online;
#   * sets ping_cmd where ICMP is unreliable (data NICs / .108) using a TCP probe:
#       timeout 3 nc -z <ip> 22        (upsnap container has nc + ssh, no bash);
#   * sets shutdown_cmd so power-off works from the dashboard via the mounted
#     break-glass key (/keys/maint — see hosts/shannon/docker-compose.yml upsnap svc);
#   * sets wake_cmd so WoL works from the dashboard. The UPSNap container runs in
#     Colima's NAT (shared-mode) VM (broadcast domain 192.168.5.0/24) and CANNOT
#     broadcast onto the lab VLAN, so wake_cmd shells out to /Users/labadmin/bin/lab-wol
#     on the Mac (shannon .15 — the always-up host that IS on 192.168.0.0/24) over the
#     mounted break-glass key; lab-wol sends the 102-byte magic packet to 192.168.0.255.
#     See docs/upssnap-power-monitoring.md "WoL path (2026-10-05)".
#
# Device row identity (ip/mac/name/description) is set ONCE out-of-band via direct
# SQLite edits (2026-10-05 migration: /Users/labadmin/tmp-ops/upsnap-wol-migrate-20261005.sql;
# re-seeded after the 2026-12-21 Portainer data wipe via
# ~/gateway-data/upsnap-seed/seed_sqlite.py + devices.tsv/ports.tsv). This script
# only keeps ports/ping_cmd/shutdown_cmd/wake_cmd converged — it never resets
# ip/mac/name. Do not add ip/mac writes here. Device ids below are the LIVE ids
# assigned by that re-seed; if the store is ever wiped and re-seeded again, the
# ids change and this script must be updated to match.
#
# Direct SQLite writes are used because this custom PocketBase build returns
# intermittent 403/404 on API updates. Safe to re-run after adding services.
# Usage: scripts/upsnap-register-stack.sh [--dry-run]
# =============================================================================
set -euo pipefail

DOCKER_HOST="${DOCKER_HOST:-unix://$HOME/.colima/default/docker.sock}"
# Live store = the HOST BIND /Users/labadmin/gateway-data/upsnap → /app/pb_data
# (hosts/shannon/docker-compose.yml upsnap svc). It replaced the old named volume
# `gateway-stack_upsnap_data` in the 2026-12-21 wipe recovery — that named volume no
# longer exists, and the pre-wipe /var/gateway-data/upsnap bind was long gone. This is
# the virtiofs tree that has stayed durable; do NOT switch back to a named volume.
# Note: mounting with :ro breaks SQLite ATTACH on Colima/VirtioFS — use rw mode.
DB_DIR="$HOME/gateway-data/upsnap"            # host bind holding /app/pb_data → data.db
DRY=false; [[ "${1:-}" == "--dry-run" ]] && DRY=true

[[ -f "$DB_DIR/data.db" ]] || { echo "FATAL: $DB_DIR/data.db not found — wrong host? (run on shannon)" >&2; exit 1; }

sql_exec() { local stmt="$1"; docker run --rm -v "$DB_DIR":/d alpine sh -c "for i in 1 2 3 4 5; do if command -v sqlite3 >/dev/null 2>&1; then break; fi; apk add --no-cache sqlite >/dev/null 2>&1 || sleep 2; done; if ! command -v sqlite3 >/dev/null 2>&1; then exit 9; fi; sqlite3 /d/data.db \"$stmt\""; }
q()      { sql_exec "$*"; }
gen_id() { echo "r$(openssl rand -hex 7)"; }   # matches PocketBase id format ('r' + randomblob(7))
sq()     { printf "%s" "$1"; }          # pass-through; avoid embedding single-quoted strings in SQL values (bash 3.2 mangles \-escapes)

# register_device <device_id> [ping_cmd|-] [shutdown_cmd|-] [wake_cmd|-] [Name:port ...]
register_device() {
    local dev="$1" ping="${2}" down="${3}" wake="${4}"; shift 4 || true
    [[ "$dev" == "-" ]] && return 0
    # --- remove previously-synced port rows (only if not shared with other devices)
    local old_ids pid others
    old_ids=$(q "SELECT ports FROM devices WHERE id='$dev'" | tr -d '[]"' | tr ',' '\n' | sed '/^$/d')
    for pid in $old_ids; do
        others=$(sql_exec "SELECT count(*) FROM devices WHERE id != '$dev' AND ports LIKE '%$pid%'")
        [[ "${others:-0}" == "0" ]] && SQL_LINES+=("DELETE FROM ports WHERE id='$pid';")
    done
    # --- insert planned ports + relink
    local links=() name num
    for spec in "$@"; do
        name="${spec%%:*}"; num="${spec##*:}"
        local newid; newid=$(gen_id)
        SQL_LINES+=("INSERT INTO ports (id,name,number,status,created,updated) VALUES ('$newid','$(sq "$name")',$num,FALSE,strftime('%Y-%m-%dT%H:%M:%SZ','now'),strftime('%Y-%m-%dT%H:%M:%SZ','now'));")
        links+=("\"$newid\"")
    done
    local ping_sql="''" down_sql="''" wake_sql="''"
    [[ -n "${ping:-}" && "$ping" != "-" ]]  && ping_sql="'$(sq "$ping")'"
    [[ -n "${down:-}" && "$down" != "-" ]]  && down_sql="'$(sq "$down")'"
    [[ -n "${wake:-}" && "$wake" != "-" ]]  && wake_sql="'$(sq "$wake")'"
    SQL_LINES+=("UPDATE devices SET ports='[$(IFS=,; echo "${links[*]:-}")]', ping_cmd=$ping_sql, shutdown_cmd=$down_sql, wake_cmd=$wake_sql, updated=strftime('%Y-%m-%dT%H:%M:%SZ','now') WHERE id='$dev';")
}

# --- Break-glass + WoL plumbing ------------------------------------------------
# shutdown_cmd and wake_cmd both run inside the UPSNap container via /bin/sh and
# authenticate to targets with the mounted break-glass key (/keys/maint, ro).
SSH_OPTS="-i /keys/maint -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
# WoL: the UPSNap container (Colima NAT VM, 192.168.5.0/24) cannot broadcast onto
# the lab VLAN, so wake_cmd SSHes to the Mac (shannon .15, on 192.168.0.0/24) and
# runs lab-wol there, which broadcasts the 102-byte magic packet to 192.168.0.255.
WOL_MAC_HOST="labadmin@192.168.0.15"
WOL_BIN="/Users/labadmin/bin/lab-wol"
WOL_BCAST="192.168.0.255"
wol_cmd() { echo "ssh $SSH_OPTS $WOL_MAC_HOST $WOL_BIN $1 $WOL_BCAST"; }

SQL_LINES=("BEGIN TRANSACTION;")

# Live device ids assigned by the 2026-12-26 re-seed (devices.tsv):
#   shannon=re52cc3835bf2ffe fermi=r906fadb62f84bfa spark-ctl=r326f60dc56d2e88
#   spark-a=r959bd0e7cdbe819 spark-b=rd13f9f4d74eebee oppy-ctl=rc98f1211e3dacfc
#   oppy-10g=r5a4f7383d3e275f oppy-100g=reb5be4f882cbc29
# ---- Shannon (.15) — gateway core + dev plane (no remote power control: it IS the host) ----
register_device "re52cc3835bf2ffe" - - - \
    Nginx-proxy-TLS:80 NPM-admin-ui:81 Vault:8200 Prometheus:9090 Portainer-CE:9000 Portainer-TLS:9443 Portainer-Edge:8000 Authentik:9002 LDAP-outpost:389 Homebridge-HAP:8510 code-server:8443 Dockge:5001 lab-mcp:9100

# ---- Fermi (.148 control bond; the .149 data row was DELETED 2026-10-05 — no such NIC
#      exists on the host and .149:22 is closed; control row now carries its own ping). ----
register_device "r906fadb62f84bfa" "timeout 3 nc -z 192.168.0.148 22" \
    "ssh $SSH_OPTS labadmin@192.168.0.148 sudo systemctl poweroff" \
    "$(wol_cmd 78:72:64:44:5c:91)" \
    SSH:22 NFS:2049 PostgreSQL:5432 pgAdmin:8080 MariaDB-NPM-db:3306 MinIO-API:9000 MinIO-console:9001 MLflow:5000 Model-dispatcher:5050 FiftyOne:5151 Netdata:19999 ADM-portal:8000

# ---- Spark (.163 control / .166 + .167 data uplinks; IPs corrected 2026-10-05, were .164/.165) ----
register_device "r326f60dc56d2e88" - "ssh $SSH_OPTS labadmin@192.168.0.163 sudo systemctl poweroff" \
    "$(wol_cmd 4c:bb:47:2a:90:2f)" \
    SSH:22 VLLM-http:8000 VLLM-metrics:9005 Triton-http:9000 Triton-grpc:9001 Triton-metrics:9002 OpenWebUI:3000 OpenHands:3001 Vector-syslog:514 Netdata:19999
register_device "r959bd0e7cdbe819" "timeout 3 nc -z 192.168.0.166 22" - -
register_device "rd13f9f4d74eebee" "timeout 3 nc -z 192.168.0.167 22" - -

# ---- Oppy (.17 control / .52 10gbe / .156 100gbe uplinks) — Ubuntu inference node.
#      Re-imaged Windows→Ubuntu 2026-10-01; rows re-created by the 2026-12-26 re-seed
#      (.17 control enp1s0, .52 Mellanox 10GbE uplink, .156 Mellanox 100GbE uplink). ----
register_device "rc98f1211e3dacfc" "timeout 3 nc -z 192.168.0.17 22" \
    "ssh $SSH_OPTS labadmin@192.168.0.17 sudo systemctl poweroff" \
    "$(wol_cmd 04:7b:cb:a9:3b:30)" \
    SSH:22 VLLM-http:8000 VLLM-metrics:9005 VLLM-A2000:8001 LiteLLM-router:4000 Netdata:19999
register_device "r5a4f7383d3e275f" "timeout 3 nc -z 192.168.0.52 22" - -
register_device "reb5be4f882cbc29" "timeout 3 nc -z 192.168.0.156 22" - -

SQL_LINES+=("COMMIT;")

if [[ "$DRY" == true ]]; then
    echo "--- DRY RUN — SQL that would be applied to upsnap data.db ---"; printf '%s\n' "${SQL_LINES[@]}"; exit 0
fi

TMP="$HOME/.upsnap-plan.$$"; mkdir -p "$TMP"
printf '%s\n' "${SQL_LINES[@]}" > "$TMP/plan.sql"
docker run --rm -v "$DB_DIR":/d -v "$TMP":/s alpine sh -c "for i in 1 2 3 4 5; do if command -v sqlite3 >/dev/null 2>&1; then break; fi; apk add --no-cache sqlite >/dev/null 2>&1 || sleep 2; done; if ! command -v sqlite3 >/dev/null 2>&1; then exit 9; fi; sqlite3 /d/data.db '.read /s/plan.sql'"
rm -rf "$TMP"
echo "--- Applied. Read-back verification: ---"
sql_exec "SELECT d.name || ' | ports=' || length(d.ports) || 'B | ping=[' || coalesce(d.ping_cmd,'') || '] | down=[' || coalesce(d.shutdown_cmd,'') || '] | wake=[' || coalesce(d.wake_cmd,'') || ']' FROM devices d WHERE d.id IN ('re52cc3835bf2ffe','r906fadb62f84bfa','r326f60dc56d2e88','r959bd0e7cdbe819','rd13f9f4d74eebee','rc98f1211e3dacfc','r5a4f7383d3e275f','reb5be4f882cbc29')"
sql_exec "SELECT name, number FROM ports ORDER BY number" | head -60