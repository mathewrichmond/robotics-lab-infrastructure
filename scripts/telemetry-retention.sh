#!/usr/bin/env bash
# =============================================================================
# telemetry-retention.sh — LRU retention for the inference-telemetry store
# (run ON FERMI as root to install the hourly cron; safe to run by hand):
#   sudo /home/LabAdmin/robotics-lab-infrastructure/scripts/telemetry-retention.sh --install
#
# Policy (docs/inference-telemetry.md):
#   * HARD EXPIRATION: day-partitions older than 90 days are DETACH+DROPed.
#   * BUDGET (LRU): if the table still exceeds the budget after expiration,
#     the OLDEST partitions are dropped until under budget (newer data rolls
#     in, older sessions roll off — the lab's LRU storage contract).
#   * GUARANTEE: the current day and tomorrow's partition always exist
#     (the litellm callback also creates days lazily, but retention keeps the
#     future partition in place across midnight without depending on traffic).
#   * Every run records a row in telemetry_retention_log for usage monitoring;
#     non-zero exit on failure so cron mail / alerting can catch it.
#
# Defaults (override via env or the installed crontab line):
#   BUDGET_BYTES  = 50 GiB  (42949672960*... see below; 53687091200)
#   MAX_AGE_DAYS  = 90
#
# Credentials: reads POSTGRES_PASSWORD from the env file at
# /var/lab/gitops/fermi.env (same file the compose services use). psql runs
# over host loopback (127.0.0.1) so the ADM firewall is not involved.
#
# Modes: --install | --run | --check   (default: --check)
# =============================================================================
set -eu

# When TELEMETRY_RETENTION_ROOT is set (container mode — the ADM cron runs
# this script inside the postgres image with / bind-mounted at that path),
# every host path and sudo call is re-rooted so the same script works both
# as a host script (other nodes) and inside the container on fermi.
if [[ -n "${TELEMETRY_RETENTION_ROOT:-}" ]]; then
  R() { echo "${TELEMETRY_RETENTION_ROOT}$1"; }
  SUDO_BIN=""                       # root inside the container already
else
  R() { echo "$1"; }
  SUDO_BIN="sudo -n"                # host mode on fermi needs sudo for docker
fi

SBIN=$(R /usr/local/sbin/telemetry-retention.sh)
LOG=$(R /var/log/telemetry-retention.log)
CLONE=/home/LabAdmin/robotics-lab-infrastructure
ENV_FILE=$(R /var/lab/gitops/fermi.env)
DB_HOST=127.0.0.1
DB_NAME=litellm
BUDGET_BYTES="${TELEMETRY_BUDGET_BYTES:-53687091200}"   # 50 GiB
MAX_AGE_DAYS="${TELEMETRY_MAX_AGE_DAYS:-90}"
PSQL_IMAGE="${TELEMETRY_PSQL_IMAGE:-192.168.0.15:5000/lab/postgres:16-alpine}"

# fermi (ADM) has no host psql; route psql through the postgres image
# (throwaway container, host network so loopback reaches the published port —
# the ADM firewall is not involved). In container mode this just execs in the
# already-running container image.
run_psql() {
  if [[ -n "${TELEMETRY_RETENTION_ROOT:-}" ]]; then
    psql "$@"
    return
  fi
  $SUDO_BIN docker run --rm --network host -e PGPASSWORD "$PSQL_IMAGE" \
    psql "$@"
}

psql_q() { # psql_q <sql> [db] — run with trust-free password from env file
  local db="${2:-$DB_NAME}"
  # shellcheck disable=SC1090
  PGPASSWORD="$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" | head -1 | cut -d= -f2- | tr -d '"')" \
    run_psql -h "$DB_HOST" -U "${TELEMETRY_DB_USER:-labadmin}" -d "$db" \
      -v ON_ERROR_STOP=1 -tA -c "$1"
}

date_to_epoch() { # date_to_epoch <ISO-date> — portable across GNU date, busybox
                 # date (both support `date -u -d @E`), and BSD date (fallback)
  local y m d yy era yoe doy doe
  IFS=- read -r y m d <<< "$1"
  # days since epoch via Howard Hinnant's civil algorithm — no date binary needed
  yy=$y
  if (( m <= 2 )); then yy=$((yy - 1)); fi
  era=$(( yy / 400 ))
  yoe=$(( yy - era * 400 ))
  doy=$(( (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1 ))
  doe=$(( yoe * 365 + yoe / 4 - yoe / 100 ))
  echo $(( (era * 146097 + doe - 719468 + doy) * 86400 ))
}

epoch_to_date() { # epoch_to_date <epoch> — render epoch as ISO date with
                  # whichever date dialect is present (GNU busybox/GNU/BSD)
  local e=$1
  if date -u -d "@$e" +%F >/dev/null 2>&1; then
    date -u -d "@$e" +%F
  else
    date -u -r "$e" +%F 2>/dev/null \
      || date -u -j -f "%s" "$e" +%F \
      || { echo "cannot render epoch $e" >&2; return 1; }
  fi
}

day_plus1() { # day_plus1 <ISO-date> → next ISO date, pure bash (no python3;
              # neither the ADM host nor the alpine postgres image has one)
  epoch_to_date $(( $(date_to_epoch "$1") + 86400 ))
}

date_days_ago() { # date_days_ago <N> — N days before today (UTC), pure bash
  epoch_to_date $(( $(date_to_epoch "$(date -u +%F)") - $1 * 86400 ))
}

ensure_partitions() {
  local today next tomorrow
  today=$(date -u +%F)
  tomorrow=$(day_plus1 "$today")
  for day in "$today" "$tomorrow"; do
    next=$(day_plus1 "$day")
    psql_q "CREATE TABLE IF NOT EXISTS \"inference_telemetry_p_${day}\" PARTITION OF inference_telemetry FOR VALUES FROM ('${day}') TO ('${next}')" >/dev/null
  done
}

enforce() {
  # 1) expire by age --------------------------------------------------------
  local cutoff expired
  cutoff=$(date_days_ago "$MAX_AGE_DAYS")
  local parts dropped=0
  parts=$(psql_q "SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.relkind='r' AND n.nspname='public' AND c.relname LIKE 'inference_telemetry_p_%' ORDER BY 1")
  local p from to
  for p in $parts; do
    [[ "$p" == \"inference_telemetry_p_default\" ]] && continue
    # partition child holds rows whose ts falls in its range; compare range start
    from=$(psql_q "SELECT pg_get_expr(c.relpartbound, c.oid) FROM pg_class c JOIN pg_inherits i ON i.inhrelid=c.oid JOIN pg_class t ON t.oid=i.inhparent WHERE t.relname='inference_telemetry' AND c.relname='$p'")
    # relpartbound text looks like: FOR VALUES FROM ('2026-12-20') TO ('2026-12-21')
    to=$(echo "$from" | sed -n "s/.*TO ('\([^']*\)').*/\1/p")
    if [[ -n "$to" && "$to" < "$cutoff" ]]; then
      psql_q "ALTER TABLE inference_telemetry DETACH PARTITION \"$p\"" >/dev/null
      psql_q "DROP TABLE \"$p\"" >/dev/null
      dropped=$((dropped+1))
    fi
  done

  # 2) budget LRU ------------------------------------------------------------
  local total_kb oldest parts_now
  parts_now=$(psql_q "SELECT count(*) FROM pg_tables WHERE tablename LIKE 'inference_telemetry_p_%'")
  total_kb=$(psql_q "SELECT COALESCE(SUM(pg_total_relation_size(c.oid))::bigint/1024,0)::bigint FROM pg_class c WHERE c.relname LIKE 'inference_telemetry_p_%'")
  while (( total_kb * 1024 > BUDGET_BYTES )); do
    oldest=$(psql_q "SELECT c.relname FROM pg_class c WHERE c.relname LIKE 'inference_telemetry_p_%' AND c.relname <> 'inference_telemetry_p_default' ORDER BY c.relname LIMIT 1")
    [[ -z "$oldest" ]] && break
    psql_q "ALTER TABLE inference_telemetry DETACH PARTITION $oldest" >/dev/null
    psql_q "DROP TABLE $oldest" >/dev/null
    dropped=$((dropped+1))
    total_kb=$(psql_q "SELECT COALESCE(SUM(pg_total_relation_size(c.oid))::bigint/1024,0)::bigint FROM pg_class c WHERE c.relname LIKE 'inference_telemetry_p_%'")
  done
  parts_now=$(psql_q "SELECT count(*) FROM pg_tables WHERE tablename LIKE 'inference_telemetry_p_%'")

  # 3) retention log ---------------------------------------------------------
  local note="ok"
  psql_q "INSERT INTO telemetry_retention_log (ts, dropped_partitions, expired_partitions, partitions_total, size_bytes, budget_bytes, note) VALUES (now(), $dropped, 0, $parts_now, $((total_kb*1024)), $BUDGET_BYTES, '$note')" >/dev/null
  echo "$(date -u +%FT%TZ) retention ok: dropped=$dropped partitions=$parts_now size=$((total_kb/1024/1024))MiB budget=$((BUDGET_BYTES/1024/1024/1024))GiB"
}

run() {
  ensure_partitions
  enforce
}

check() {
  [[ -f "$ENV_FILE" ]] || { echo "missing $ENV_FILE"; return 1; }
  psql_q "SELECT 1" postgres >/dev/null && echo "db reachable"
  psql_q "SELECT count(*) FROM inference_telemetry" >/dev/null && echo "schema present"
}

install_cron() {
  # ADM (fermi) has no host bash: run the script inside the postgres image
  # (bash + psql included). The ADM rootfs re-exposes /volume1 at /hostdata
  # too — without that second mount, /usr/local (a symlink into
  # /volume1/.@plugins) resolves to the container's own empty dir.
  local line="7 * * * * $SUDO_BIN docker run --rm --network host -v /:/host -v /volume1:/host/volume1 -e TELEMETRY_RETENTION_ROOT=/host $PSQL_IMAGE bash /host$SBIN --run >> $LOG 2>&1"
  ( crontab -l 2>/dev/null | grep -v telemetry-retention.sh; echo "$line" ) | crontab -
  echo "installed: hourly cron -> docker $PSQL_IMAGE bash $SBIN --run (log: $LOG)"
}

case "${1:---check}" in
  --install) install_cron ;;
  --run) run ;;
  --check) check ;;
  *) echo "usage: $0 --install|--run|--check"; exit 2 ;;
esac