---
name: lab-prometheus-monitoring
description: Query Prometheus metrics, scrape target health, and alert rules for the robotics lab via MCP tools promql_query, promql_query_range, prometheus_targets, prometheus_rules — use when diagnosing host/service health or pulling time-series data from any LAN host without SSH access to shannon's :9090.
---

# Lab Prometheus Monitoring (via MCP)

Endpoint/auth setup is covered by the `lab-services-mcp` skill (`http://shannon.local:9100/mcp`, Bearer token). This skill covers Prometheus-specific usage. All four tools are read-only; no backend credential needed beyond network reachability of `http://localhost:9090` on shannon.

## Tools

| Tool | Purpose | Key args |
|---|---|---|
| `promql_query(promql, time_iso8601?)` | Instant query → `{status, data:[...]}` result vector | RFC3339 timestamp optional (defaults to now) |
| `promql_query_range(promql, start?, end?, step_seconds=300)` | Range query → matrix results. Defaults: last 1 hour UTC at 5-min steps | min step is 5s; keep ranges ≤ a few hours for sane payload size (~20 KB truncation applies server-side on error text only — large matrices still return fully) |
| `prometheus_targets()` | All active scrape targets with job/instance/health/last_error — fastest way to see which exporters are up or down | none |
| `prometheus_rules()` | Alerting + recording rules grouped by group name, with state and health | none |

## Patterns

- **First stop when something looks wrong**: `prometheus_targets()` → find the affected instance/job and its `last_error` (e.g. "connection refused" vs timeout tells you network vs process failure).
- **CPU/memory trend for a host**: e.g. `promql_query_range("100 - (avg by(instance)(rate(node_cpu_seconds_total{mode='idle'}[5m])) * 100)", step_seconds=60)` after confirming the exact metric/labels exist via an instant query first (`promql_query('node_cpu_seconds_total')`).
- **Alert state check**: `prometheus_rules()` filtered to type="alerting", look at `state` ("ok"/"pending"/"firing") and `health`.

## Gotchas

- Metric names vary per exporter version — always probe with a small instant query before building range queries, since a typo just returns empty results rather than an error.
- The Prometheus instance is v3; standard `/api/v1/query*` HTTP API used here remains compatible.
- Targets marked "down" in the lab are often expected (e.g. fermi/spark node exporters when those hosts are powered off) — cross-check with UPSNap (`upsnap_devices`) or Portainer container state before escalating as an incident.
