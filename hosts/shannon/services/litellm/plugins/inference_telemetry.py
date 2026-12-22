"""Inference telemetry capture — LiteLLM proxy custom callback (Phase 1: metadata).

Why: every inference query through the gateway is a potential in-house
training/eval sample. Phase 1 captures per-query METADATA ONLY (no prompt or
response text) into fermi's nas_postgres — database `litellm`, day-partitioned
`inference_telemetry` table — as the lab's first high-quality dataset source.
Phase 2 will add raw prompt/response artifacts to fermi MinIO and record their
refs in the `prompt_ref` / `response_ref` columns (already reserved in the DDL).

Design rules (from the telemetry design review):
  * FAIL-OPEN — telemetry must never break inference. All DB work happens on a
    daemon worker thread with a bounded queue; callback hooks only enqueue and
    swallow every exception. If the DB is unreachable, rows are dropped with a
    counter (logged periodically) and inference proceeds untouched.
  * BOUNDED MEMORY — queue is capped (default 5000 rows ≈ <10 MB); when full,
    the OLDEST pending rows are dropped (LRU in-memory, mirroring the on-disk
    retention policy that rolls off old day-partitions at the 50 GiB budget).
  * NO EXTRA DEPS — uses psycopg2, which the litellm image already ships (it
    is a Prisma dependency); stdlib threading only, no asyncio DB drivers.

Wiring: mounted read-only at /app/config/inference_telemetry.py (individual
bind mount in hosts/shannon/docker-compose.yml) and referenced from config.yaml:
    litellm_settings:
      callbacks: [..., inference_telemetry.inference_telemetry_logger]
The proxy's config callback loader resolves dotted names relative to the
config file's directory.

Credentials: DATABASE_URL (and POSTGRES_PASSWORD) come from
/var/lab/gitops/shannon.env via the litellm service env_file — true secrets
never live in git. If DATABASE_URL is unset the logger stays inert (telemetry
off) rather than crashing startup.

Retention (drop old partitions at budget): scripts/telemetry-retention.sh,
hourly cron on fermi — same host as the database, loopback psql, no firewall
involvement. Schema + policy: docs/inference-telemetry.md.

Delivery: scripts/model-update/router-sync.sh copies
hosts/shannon/services/litellm/plugins/ -> ~/gateway-stack/services/litellm/plugins/.
"""

import datetime
import os
import queue
import threading
import time

from litellm.integrations.custom_logger import CustomLogger

try:
    import psycopg2  # shipped in the litellm image (Prisma dependency)
    import psycopg2.extras  # noqa: F401  (explicit: we rely on it being there)

    _PSYCOPG2_OK = True
except Exception:  # pragma: no cover - image without psycopg2
    _PSYCOPG2_OK = False

_QUEUE_MAX = int(os.environ.get("TELEMETRY_QUEUE_MAX", "5000"))
_FLUSH_BATCH = int(os.environ.get("TELEMETRY_FLUSH_BATCH", "20"))
_FLUSH_INTERVAL_SEC = float(os.environ.get("TELEMETRY_FLUSH_INTERVAL", "5"))
_LOG_EVERY_N_FAILURES = int(os.environ.get("TELEMETRY_LOG_EVERY", "20"))

_COLUMNS = (
    "ts, request_id, call_id, session_id, model_name, deployment_id, "
    "upstream_model, upstream_node, api_key_alias, prompt_tokens, "
    "completion_tokens, total_tokens, latency_ms, ttft_ms, finish_reason, "
    "success, status_code, error_class"
)
_INSERT_SQL = (
    f"INSERT INTO inference_telemetry ({_COLUMNS}) "
    "VALUES (" + ", ".join(["%s"] * 18) + ")"
)
_PARTITION_SQL = (
    "CREATE TABLE IF NOT EXISTS inference_telemetry_p_{day} "
    "PARTITION OF inference_telemetry "
    "FOR VALUES FROM ('{day}') TO ('{next_day}')"
)
_RETENTION_LOG_SQL = (
    "INSERT INTO telemetry_retention_log "
    "(ts, dropped_partitions, expired_partitions, partitions_total, "
    "size_bytes, budget_bytes, note) VALUES (%s,%s,%s,%s,%s,%s,%s)"
)


def _first(mapping, *keys):
    for k in keys:
        if isinstance(mapping, dict) and mapping.get(k) is not None:
            return mapping.get(k)
    return None


def _ms_between(start, end):
    try:
        return int((end - start).total_seconds() * 1000)
    except Exception:
        return None


class InferenceTelemetryLogger(CustomLogger):
    """Metadata-only capture of every completed/failed inference query."""

    def __init__(self):
        super().__init__()
        self._db_url = os.environ.get("DATABASE_URL") or ""
        self._queue = None  # created lazily so import never blocks
        self._thread = None
        self._lock = threading.Lock()
        self._ensured_days = set()
        # Counters (visible via periodic log line; phase-2 can export these).
        self.enqueued = 0
        self.inserted = 0
        self.dropped_queue_full = 0
        self.failed_db = 0
        self._consecutive_failures = 0
        self._disabled_reason = None

    # ------------------------------------------------------------------ hooks

    def _enqueue(self, row):
        # Hot path: never block, never raise.
        try:
            if not self._db_url:
                return
            if not _PSYCOPG2_OK:
                return
            with self._lock:
                if self._thread is None or not self._thread.is_alive():
                    self._queue = queue.Queue(maxsize=_QUEUE_MAX)
                    self._thread = threading.Thread(
                        target=self._worker, name="telemetry-flusher", daemon=True
                    )
                    self._thread.start()
                q = self._queue
            try:
                q.put_nowait(row)
            except queue.Full:
                # LRU: make room by dropping the oldest pending row.
                try:
                    q.get_nowait()
                except queue.Empty:
                    pass
                try:
                    q.put_nowait(row)
                    self.dropped_queue_full += 1
                except queue.Full:
                    self.dropped_queue_full += 1
            self.enqueued += 1
        except Exception:
            pass

    def _extract(self, kwargs, response_obj, start_time, end_time, success):
        kwargs = kwargs if isinstance(kwargs, dict) else {}
        meta = kwargs.get("litellm_metadata") or kwargs.get("metadata") or {}
        usage = getattr(response_obj, "usage", None)
        resp_model = getattr(response_obj, "model", None)
        model_info = kwargs.get("model_info") or {}

        # finish_reason (chat responses expose choices; some shapes don't)
        finish_reason = None
        choices = getattr(response_obj, "choices", None)
        if choices:
            try:
                finish_reason = getattr(choices[0], "finish_reason", None)
            except Exception:
                finish_reason = None

        # status code / error class on failure
        status_code = None
        error_class = None
        if not success:
            err = kwargs.get("response_exception")
            if err is None and response_obj is not None and not isinstance(response_obj, dict):
                err = response_obj
            if err is not None:
                status_code = getattr(err, "status_code", None) or getattr(
                    err, "http_status", None
                )
                if status_code is None:
                    resp = getattr(err, "response", None)
                    status_code = getattr(resp, "status_code", None)
                error_class = type(err).__name__

        call_id = kwargs.get("litellm_call_id") or kwargs.get("call_id")
        request_id = kwargs.get("litellm_trace_id") or call_id
        upstream_node = _first(
            model_info if isinstance(model_info, dict) else {}, "node", "upstream_node"
        )
        deployment_id = kwargs.get("litellm_deployment_id") or kwargs.get(
            "deployment"
        ) or _first(meta, "deployment_id", "deployment")

        api_key_alias = None
        user_key = kwargs.get("user_api_key") or kwargs.get("user_api_key_dict")
        if user_key is not None:
            api_key_alias = getattr(user_key, "user_alias", None) or getattr(
                user_key, "key_alias", None
            )

        return (
            datetime.datetime.now(datetime.timezone.utc),
            request_id,
            call_id,
            _first(meta, "session_id", "session"),
            kwargs.get("model") or _first(meta, "model"),
            deployment_id,
            resp_model,
            upstream_node,
            api_key_alias,
            getattr(usage, "prompt_tokens", None),
            getattr(usage, "completion_tokens", None),
            getattr(usage, "total_tokens", None),
            _ms_between(start_time, end_time),
            None,  # ttft_ms — phase 2 (needs streaming-hook timing)
            finish_reason,
            success,
            status_code,
            error_class,
            # prompt_ref / response_ref: phase-2 MinIO artifact refs (stay NULL)
        )

    async def async_log_success_event(self, kwargs, response_obj, start_time, end_time):
        self._enqueue(
            self._extract(kwargs, response_obj, start_time, end_time, success=True)
        )

    async def async_log_failure_event(self, kwargs, response_obj, start_time, end_time):
        self._enqueue(
            self._extract(kwargs, response_obj, start_time, end_time, success=False)
        )

    # ----------------------------------------------------------------- worker

    def _ensure_partition(self, cur, day):
        if day in self._ensured_days:
            return
        next_day = (day + datetime.timedelta(days=1)).isoformat()
        cur.execute(
            _PARTITION_SQL.format(day=day.isoformat(), next_day=next_day)
        )
        self._ensured_days.add(day)

    def _worker(self):
        conn = None
        while True:
            rows = []
            try:
                first = self._queue.get(timeout=_FLUSH_INTERVAL_SEC)
                rows.append(first)
            except queue.Empty:
                if conn is None and self._queue.empty():
                    # Idle: keep thread alive but let DB retries settle.
                    time.sleep(_FLUSH_INTERVAL_SEC)
                continue
            # Drain up to a batch without blocking.
            while len(rows) < _FLUSH_BATCH:
                try:
                    rows.append(self._queue.get_nowait())
                except queue.Empty:
                    break

            try:
                if conn is None or conn.closed:
                    conn = psycopg2.connect(self._db_url, connect_timeout=5)
                    conn.autocommit = False
                cur = conn.cursor()
                days = {r[0].date() for r in rows}
                for d in sorted(days):
                    self._ensure_partition(cur, d)
                psycopg2.extras.execute_batch(cur, _INSERT_SQL, rows, page_size=_FLUSH_BATCH)
                conn.commit()
                self.inserted += len(rows)
                self._consecutive_failures = 0
            except Exception as exc:
                self.failed_db += len(rows)
                self._consecutive_failures += 1
                try:
                    if conn is not None and not conn.closed:
                        conn.rollback()
                except Exception:
                    pass
                try:
                    if conn is not None:
                        conn.close()
                except Exception:
                    pass
                conn = None
                if self._consecutive_failures % _LOG_EVERY_N_FAILURES == 1:
                    print(
                        f"[inference_telemetry] DB flush failed "
                        f"({len(rows)} rows dropped, consecutive={self._consecutive_failures}): "
                        f"{type(exc).__name__}: {exc}",
                        flush=True,
                    )
                # Back off before hammering a down DB.
                time.sleep(min(30.0, 2.0 * self._consecutive_failures))


inference_telemetry_logger = InferenceTelemetryLogger()