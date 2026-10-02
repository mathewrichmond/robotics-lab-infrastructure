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
#     break-glass key (/keys/maint — see hosts/shannon/docker-compose.yml upsnap svc).
# Direct SQLite writes are used because this custom PocketBase build returns
# intermittent 403/404 on API updates. Safe to re-run after adding services.
# Usage: scripts/upsnap-register-stack.sh [--dry-run]
# =============================================================================
set -euo pipefail

DOCKER_HOST="${DOCKER_HOST:-unix://$HOME/.colima/default/docker.sock}"
# Live store = the NAMED VOLUME `gateway-stack_upsnap_data` — confirmed via
# `docker inspect upsnap --format '{{json .Mounts}}'`: Type=volume, Destination=/app/pb_data.
# The bind path /var/gateway-data/upsnap (Colima-VM-local) was a desynced SECOND copy that had
# diverged from this one; it was reconciled into this single canonical store on 2026-09-13 and its
# orphan file renamed aside as data.db.pre-merge-backup.<ts> under that directory. Do NOT target
# the bind path here anymore. Note: mounting with :ro breaks SQLite ATTACH on Colima/VirtioFS —
# use rw mode for any multi-database query work.
DB_VOL="gateway-stack_upsnap_data"            # named volume holding /app/pb_data → data.db (what docker actually mounts)
DRY=false; [[ "${1:-}" == "--dry-run" ]] && DRY=true

sql_exec() { local stmt="$1"; docker run --rm -v "$DB_VOL":/d alpine sh -c "for i in 1 2 3 4 5; do if command -v sqlite3 >/dev/null 2>&1; then break; fi; apk add --no-cache sqlite >/dev/null 2>&1 || sleep 2; done; if ! command -v sqlite3 >/dev/null 2>&1; then exit 9; fi; sqlite3 /d/data.db \"$stmt\""; }
q()      { sql_exec "$*"; }
gen_id() { echo "r$(openssl rand -hex 7)"; }   # matches PocketBase id format ('r' + randomblob(7))
sq()     { printf "%s" "$1"; }          # pass-through; avoid embedding single-quoted strings in SQL values (bash 3.2 mangles \-escapes)

# register_device <device_id> [ping_cmd|-] [shutdown_cmd|-] [Name:port ...]
register_device() {
    local dev="$1" ping="${2}" down="${3}"; shift 3 || true
    [[ "$dev" == "-" ]] && return 0
    # --- remove previously-synced port rows (only if not shared with other devices)
    local old_ids pid others
    old_ids=$(q "SELECT ports FROM devices WHERE id='$dev'" | tr -d '[]"' | tr ',' '\n' | sed '/^$/d')
    for pid in $old_ids; do
        others=$(sql_exec "SELECT count(*) FROM devices WHERE id != '$dev' AND ports LIKE '%$pid%'")
        [[ "${others:-0}" == "0" ]] && SQL_LINES+=("DELETE FROM ports WHERE id='$pid';")
    done
    # --- insert planned ports + relink
    local links=() line name num
    for spec in "$@"; do
        name="${spec%%:*}"; num="${spec##*:}"
        local newid; newid=$(gen_id)
        SQL_LINES+=("INSERT INTO ports (id,name,number,status,created,updated) VALUES ('$newid','$(sq "$name")',$num,FALSE,strftime('%Y-%m-%dT%H:%M:%SZ','now'),strftime('%Y-%m-%dT%H:%M:%SZ','now'));")
        links+=("\"$newid\"")
    done
    local ping_sql="''" down_sql="''"
    [[ -n "${ping:-}" && "$ping" != "-" ]]  && ping_sql="'$(sq "$ping")'"
    [[ -n "${down:-}" && "$down" != "-" ]]  && down_sql="'$(sq "$down")'"
    SQL_LINES+=("UPDATE devices SET ports='[$(IFS=,; echo "${links[*]:-}")]', ping_cmd=$ping_sql, shutdown_cmd=$down_sql, updated=strftime('%Y-%m-%dT%H:%M:%SZ','now') WHERE id='$dev';")
}

SSH_OPTS="-i /keys/maint -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
SQL_LINES=("BEGIN TRANSACTION;")

# ---- Shannon (.15) — gateway core stack (no remote power control: it IS the host) ----
register_device "eu4w365cquk6d3a" - - \
    Nginx-proxy-TLS:80 NPM-admin-ui:81 Vault:8200 Prometheus:9090 Portainer-CE:9000 Portainer-TLS:9443 Authentik:9002 LDAP-outpost:389 Homebridge-HAP:8510

# ---- Fermi (.148 control / .149 data uplink) ----
register_device "0yajgox3vmkol1j" - "ssh $SSH_OPTS labadmin@192.168.0.148 sudo systemctl poweroff" \
    SSH:22 PostgreSQL:5432 pgAdmin:8080 MariaDB-NPM-db:3306 MinIO-API:9000 MinIO-console:9001 MLflow:5000 FiftyOne:5151 Model-dispatcher:5050 Netdata:19999 ADM-portal:8000 NFS:2049
register_device "y26yvsitfrbe87j" "timeout 3 nc -z 192.168.0.149 22" -

# ---- Spark (.163 control / .164 + .165 data uplinks) ----
register_device "p11wghbgr6yfbfu" - "ssh $SSH_OPTS labadmin@192.168.0.163 sudo systemctl poweroff" \
    SSH:22 VLLM-http:8000 VLLM-metrics:9005 Triton-http:9000 Triton-grpc:9001 Triton-metrics:9002 OpenWebUI:3000 OpenHands:3001 Vector-syslog:514 Netdata:19999
register_device "2uow6y91ocf3qn2" "timeout 3 nc -z 192.168.0.164 22" -
register_device "aev80greddj78vg" "timeout 3 nc -z 192.168.0.165 22" -

# ---- Oppy (.17 control / .156 data uplink) — Ubuntu inference node (re-imaged from
#      Windows 2026-10-01). NOTE: the stored UPSNap device rows for oppy still hold the
#      Windows-era .108 address; if the device ROW IP itself must change, update it in
#      the UPSNap UI/API first — this script updates ports/ping/shutdown on the EXISTING
#      rows (ids below) only. The .156 data NIC is DOWN (Mellanox switches overheating;
#      replacement fan pending) so its ping check will read down until then. ----
register_device "ngmbu1mhbpzijqu" "timeout 3 nc -z 192.168.0.17 22" "ssh $SSH_OPTS labadmin@192.168.0.17 sudo systemctl poweroff" \
    SSH:22 VLLM-http:8000 VLLM-metrics:9005 LiteLLM-router:4000 Netdata:19999
register_device "n255m479kbt6j0t" "timeout 3 nc -z 192.168.0.156 22" -

SQL_LINES+=("COMMIT;")

if [[ "$DRY" == true ]]; then
    echo "--- DRY RUN — SQL that would be applied to upsnap data.db ---"; printf '%s\n' "${SQL_LINES[@]}"; exit 0
fi

TMP="$HOME/.upsnap-plan.$$"; mkdir -p "$TMP"
printf '%s\n' "${SQL_LINES[@]}" > "$TMP/plan.sql"
docker run --rm -v "$DB_VOL":/d -v "$TMP":/s alpine sh -c "for i in 1 2 3 4 5; do if command -v sqlite3 >/dev/null 2>&1; then break; fi; apk add --no-cache sqlite >/dev/null 2>&1 || sleep 2; done; if ! command -v sqlite3 >/dev/null 2>&1; then exit 9; fi; sqlite3 /d/data.db '.read /s/plan.sql'"
rm -rf "$TMP"
echo "--- Applied. Read-back verification: ---"
sql_exec "SELECT d.name || ' | ports=' || length(d.ports) || 'B | ping=[' || coalesce(d.ping_cmd,'') || '] | down=[' || coalesce(d.shutdown_cmd,'') || ']' FROM devices d WHERE d.id IN ('eu4w365cquk6d3a','0yajgox3vmkol1j','y26yvsitfrbe87j','p11wghbgr6yfbfu','2uow6y91ocf3qn2','aev80greddj78vg','ngmbu1mhbpzijqu','n255m479kbt6j0t')"
sql_exec "SELECT name, number FROM ports ORDER BY number" | head -60