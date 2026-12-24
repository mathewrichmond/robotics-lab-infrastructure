# Inference Telemetry — Design & Runbook

**Status: Phase 1 (metadata capture) — implemented 2026-12-22.**
Phase 2 (raw prompt/response artifacts for training) is reserved but not built.

## Goal

Every inference query that passes through the LiteLLM gateway on shannon is
logged to **fermi** as the lab's first in-house dataset source. Phase 1
captures **metadata only** (no prompt or response text); phase 2 will add raw
artifact capture with storage refs recorded in the already-reserved
`prompt_ref` / `response_ref` columns.

Storage-tier decisions (see also [storage-architecture.md](storage-architecture.md)):

- **Metadata → Postgres on fermi's SSD** (`/volume2/postgres-data`, database
  `litellm` in the `nas_postgres` container). Metadata is small,
  write-heavy-per-row, and queried by time/model/session — an in-memory
  working set fits the SSD tier's role in fermi's two-memory design.
- **Phase-2 raw artifacts → fermi MinIO / HDD-backed buckets** (volume1
  tier). Raw prompt/response bodies are large, append-once, read in bulk —
  they belong on the HD consolidation tier, not in the database.
- **No dedicated TSDB** was adopted: the lab's peak volume (~327 requests/7d
  historically, single-digit rows/s worst case) is trivial for Postgres.

## Budget & retention policy (LRU)

- **Budget: 50 GiB** for the whole `inference_telemetry` table
  (`BUDGET_BYTES` in the retention script).
- **Hard expiration: 90 days** — day-partitions older than that are dropped
  regardless of budget.
- **LRU roll-off:** if the table exceeds the budget after expiration, the
  oldest day-partitions are dropped until it fits. Newer sessions roll in,
  older sessions roll off. This mirrors the in-memory queue policy in the
  capture plugin (bounded queue, oldest rows dropped when full).
- Every retention run writes a row to `telemetry_retention_log` for usage
  monitoring (partition count, table size, budget, drops).

## Schema (created by the `telemetry-init` one-shot)

The `telemetry-init` service in [hosts/fermi/docker-compose.yml](../hosts/fermi/docker-compose.yml)
runs once per deploy and idempotently creates (inline DDL — GitOps delivers
only the compose file):

```sql
CREATE TABLE inference_telemetry (
  ts                 TIMESTAMPTZ NOT NULL,
  request_id         TEXT,
  call_id            TEXT,
  session_id         TEXT,          -- client-supplied (metadata.session_id / x-litellm-session-id)
  model_name         TEXT,          -- requested model (client-visible)
  deployment_id      TEXT,
  upstream_model     TEXT,          -- model string reported by the engine
  upstream_node      TEXT,          -- 'oppy' | 'spark-902f' (from model_info.node)
  api_key_alias      TEXT,
  prompt_tokens      INTEGER,
  completion_tokens  INTEGER,
  total_tokens       INTEGER,
  latency_ms         INTEGER,
  ttft_ms            INTEGER,       -- phase 2 (streaming timing)
  finish_reason      TEXT,
  success            BOOLEAN,
  status_code        INTEGER,
  error_class        TEXT,
  prompt_ref         TEXT,          -- phase 2: MinIO object ref for raw prompt
  response_ref       TEXT           -- phase 2: MinIO object ref for raw response
) PARTITION BY RANGE (ts);
-- default partition inference_telemetry_p_default catches out-of-range rows
```

Partitions are **per UTC day** (`inference_telemetry_p_YYYY-MM-DD`). The
capture plugin creates each day lazily; the retention script guarantees
today + tomorrow exist and drops the rest per policy.

## Capture path (shannon)

[hosts/shannon/services/litellm/plugins/inference_telemetry.py](../hosts/shannon/services/litellm/plugins/inference_telemetry.py)
is a `CustomLogger` callback registered in
[config.yaml](../hosts/shannon/services/litellm/config.yaml) as
`inference_telemetry.inference_telemetry_logger`. Design rules:

- **Fail-open.** All DB work runs on a daemon worker thread fed by a bounded
  queue (default 5000 rows). Callback hooks only enqueue and swallow
  exceptions — a fermi/DB outage is a telemetry gap, never an inference
  outage. Failures are counted and logged to the litellm container log every
  20th consecutive flush failure.
- **Bounded memory.** When the queue is full, the OLDEST pending row is
  dropped (in-memory LRU, same contract as disk retention).
- **No new dependencies.** Uses `psycopg` (v3, already shipped in the
  litellm image) and stdlib threading. The URL is sanitized at init: any
  query params psycopg rejects (e.g. litellm's own `connection_limit`) are
  stripped; only `sslmode`, `connect_timeout`, `application_name`, `options`
  survive.
- **Inert without config.** If `DATABASE_URL` is unset the logger does
  nothing — safe to deploy before the env wiring below exists.

Tunables (litellm service env, all git-safe defaults): `TELEMETRY_QUEUE_MAX`
(5000), `TELEMETRY_FLUSH_BATCH` (20), `TELEMETRY_FLUSH_INTERVAL` (5s).

## Credentials & env wiring (operator, one-time)

True secrets never live in git. The litellm service reads
`DATABASE_URL` + `POSTGRES_PASSWORD` from `/var/lab/gitops/shannon.env` —
which must be updated in **both** copies (see the env model in
[ci-dag-deployment.md](ci-dag-deployment.md)):

1. On shannon (gateway host): `~/gateway-stack/gitops/shannon.env`
2. In the portainer container view: `/var/lab/gitops/shannon.env`

Add (password = the `POSTGRES_PASSWORD` already in
`/var/lab/gitops/fermi.env`, value from the operator, do not commit):

```sh
DATABASE_URL=postgresql://labadmin:<POSTGRES_PASSWORD>@192.168.0.148:5432/litellm
```

Restart `core_litellm` after editing. Verify with:

```sh
curl -s http://localhost:4000/v1/models -H "Authorization: Bearer $KEY" -d ... # any completion
# then on fermi:
psql -h 127.0.0.1 -U labadmin -d litellm -c \
  "SELECT ts, model_name, upstream_node, total_tokens FROM inference_telemetry ORDER BY ts DESC LIMIT 5"
```

## Retention cron (operator, one-time, on fermi)

fermi's ADM host has **no bash, no psql, and no python3**, so the script
cannot run natively there — it routes all work through the lab postgres
image (`192.168.0.15:5000/lab/postgres:16-alpine`, which carries bash 5.3 +
psql). Date math is pure bash (Howard Hinnant civil-calendar), and partition
identifiers are quoted (`inference_telemetry_p_<date>` contains dashes).

```sh
# install the script (root cron calls it from this path):
cd /home/LabAdmin/robotics-lab-infrastructure && git pull
sudo tee /usr/local/sbin/telemetry-retention.sh < scripts/telemetry-retention.sh
sudo chmod 755 /usr/local/sbin/telemetry-retention.sh

# manual pass, in-container (what cron runs):
sudo docker run --rm --network host -v /:/host -v /volume1:/volume1 \
  -e TELEMETRY_RETENTION_ROOT=/host \
  192.168.0.15:5000/lab/postgres:16-alpine \
  bash /host/usr/local/sbin/telemetry-retention.sh --run

# install hourly root cron (ADM root crontab; do not use --install on fermi —
# there is no host bash, so the script's own installer can't run natively):
sudo sh -c '(crontab -l 2>/dev/null | grep -v telemetry-retention; echo \
  "7 * * * * /usr/local/bin/docker run --rm --network host -v /:/host \
  -v /volume1:/volume1 -e TELEMETRY_RETENTION_ROOT=/host \
  192.168.0.15:5000/lab/postgres:16-alpine \
  bash /host/usr/local/sbin/telemetry-retention.sh --run \
  >> /var/log/telemetry-retention.log 2>&1") | crontab -'
```

Notes:
- `/volume1` must be mounted too: on ADM `/usr/local` is a symlink into
  `/volume1/.@plugins`, which a bare `-v /:/host` mount does not resolve.
- `TELEMETRY_RETENTION_ROOT=/host` switches the script into container mode:
  every host path is re-rooted under `/host` and `sudo` calls are elided.
- The script also works as a plain host script on Linux nodes with bash.

The script:

1. Ensures today + tomorrow partitions exist.
2. Drops partitions older than 90 days (DETACH + DROP).
3. Drops oldest partitions until under the 50 GiB budget (LRU).
4. Logs a row to `telemetry_retention_log`; exits non-zero on failure.

Manual modes: `--run` (one pass), `--check` (db reachability + schema probe).

## Monitoring

- **Scrape job:** `litellm` (shannon :4000 `/metrics/`) added to
  [prometheus.yml.j2](../provisioning/ansible/templates/prometheus.yml.j2).
  The endpoint exists only because `"prometheus"` is registered in
  `litellm_settings.callbacks` (litellm 1.114 mounts `/metrics` via a
  Starlette `Mount` — hence the trailing slash; Prometheus does not follow
  the 307 redirect). The `/metrics` auth gate is disabled via
  `litellm_settings.require_auth_for_metrics_endpoint: false` in config.yaml
  (:4000 is LAN-internal, never proxied through NPM, and exposes counters
  only). Gives `litellm_requests_total` and friends.
- **Alert rules:**
  [inference-telemetry-rules.yml](../hosts/shannon/services/prometheus/inference-telemetry-rules.yml)
  — `LiteLLMTargetDown` (proxy down ⇒ capture stopped) and
  `InferenceTelemetryQuiet` (engines serving but gateway request metrics
  flat ⇒ capture suspect). Rendered by
  [onboard-gateway-node.yml](../provisioning/ansible/onboard-gateway-node.yml).
- **Usage history:** query `telemetry_retention_log` on fermi for table size
  vs budget over time (row per hourly retention pass).

## Rollout order

1. Merge to `main`; **promote fermi first** (runs `telemetry-init`, creates
   the schema). Shannon's compose change (plugin mount + `LITELLM_DATABASE_URL`)
   deploys safely before or after — the plugin is inert without `DATABASE_URL`.
2. Operator: wire `DATABASE_URL` in both `shannon.env` copies; run
   `scripts/model-update/router-sync.sh` on shannon (deploys config.yaml +
   plugins and restarts the router); install the retention cron on fermi.
3. **Promote shannon last** (fleet rule).
4. Verify: one completion → one telemetry row; retention `--check` passes;
   Prometheus `up{job="litellm"}` is 1.

## Phase 2 reservation

Raw prompt/response capture writes artifacts to fermi MinIO (HDD tier,
`dataset-library`-adjacent bucket) and records object refs in
`prompt_ref` / `response_ref`. The mining system builds on top of the
metadata table: queryable by `session_id`, `model_name`, `upstream_node`,
token counts, latency, and success — without touching artifact storage.