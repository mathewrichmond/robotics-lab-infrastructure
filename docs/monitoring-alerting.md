# Monitoring, Uptime, and Deployment Visibility

This is the lab's current monitoring map (2026-12-21 checkup snapshot), the
known gaps, and the proposed low-cost path to close them. It answers three
operator questions:

1. **Was a service down, and when?** (uptime visibility)
2. **What is deployed on each node right now?** (deploy-state visibility)
3. **How will I find out next time, instead of discovering it by accident?**
   (alert delivery)

## What exists today

### Scrape layer — Prometheus on shannon (`.15:9090`)

Rendered by Ansible from
[prometheus.yml.j2](../provisioning/ansible/templates/prometheus.yml.j2),
deployed by the shannon stack (`core_prometheus`, 15 d retention / 4 GB cap
after the 2026-12-18 near-full-disk scare). All targets were UP at the
checkup.

| Job | Source | Coverage |
|---|---|---|
| `gateway`, `prometheus`, `lab-mcp` | shannon localhost | Prometheus self + MCP plane |
| `fermi`, `spark`, `oppy` | netdata `:19999` on each node | host-level + whatever netdata exports |
| `vllm` | vLLM `/metrics` on spark `.163` + oppy `.17` | inference endpoints only |

Not scraped: everything else (NPM, authentik, UPSNap, MinIO, MLflow,
FiftyOne, Triton, Open WebUI...). Host up/down for those is UPSNap's job.

### Alert layer — rules only, no delivery

[lab-target-rules.yml](../hosts/shannon/services/prometheus/lab-target-rules.yml)
defines 4 rules, all evaluating healthy with zero firing at the checkup:

| Rule | Fires when | Notes |
|---|---|---|
| `LabTargetDown` | any scraped target `up == 0` for 5 m (excludes `job="vllm"`) | the workhorse |
| `LabJobMissing` | a stable scrape job disappears entirely | scrape-config regression |
| `LabTargetDownVllm` | a vLLM target down for 25 m | deliberately long: cold-start (model load) can exceed 5 m; tuned after oppy's 2-day crash loop |
| `LabMCPBreakGlassAuth` | static break-glass token used at :9100 | fires after every lab_mcp deploy by design (smoke test), clears in 15 m |

**There is no Alertmanager and no notification path.** The Prometheus config
template says it explicitly ("No Alertmanager yet (P2 follow-up)"). Alerts are
only visible if a human opens `/alerts` — which is why recent incidents (the
2026-12-21 NPM outage on shannon, the MCP token churn during in-flight
promotes, the vLLM down windows below) were discovered by accident.

### Uptime layer — UPSNap port probes

UPSNap probes ~70 planned service ports every few minutes and is the only
component with **history** of host-level and service-level outages
(`upsnap_ports` MCP tool + dashboard). It has no delivery either — you have to
look at it.

## Checkup findings (2026-12-21)

**vLLM 7-day uptime** (Prometheus range query, 15 m steps,
`up{job="vllm"}`; recompute with:

```
python3 scripts/lab-mcp-proxy.py  # or any MCP client
promql_query_range(promql='avg by (instance) (up{job="vllm"})',
                   start='<ISO>', end='<ISO>', step_seconds=900)
```

):

| Instance | Availability | Outage windows (UTC) |
|---|---|---|
| spark `.163:9005` | **94.0 %** | 12-18 14:45–15:15, 18:00–18:15, 18:45–19:15, 20:30–20:45 (deploy churn) |
| oppy `.17:9005` | **28.4 %** | 12-18 17:15–19:45 + a continuous **41.2 h crash loop** 12-19 02:00 → 12-20 19:15 |

The oppy crash loop ran ~2 days unnoticed — exactly the class of incident
this doc is about. (It is resolved; vLLM on both nodes is up as of the
checkup.)

**Deployment state has no metrics.** Nothing in Prometheus records which sha
each node is pinned at or whether the last promote succeeded. The peg model
(`deployments/pegs.env` + per-node `deploy/<node>` branch tips) is the only
record, and it is only correct if promotes complete cleanly — the revert-leg
desync fixed by PR #21 was invisible until someone diffed pegs by hand.

## Gaps and proposals (ordered by cost/benefit)

### 1. Alert delivery — the single biggest gap

Options, cheapest first:

- **P2a — tiny notifier on the gateway (recommended next step).** A small
  cron/launchd script on shannon polls `GET :9090/api/v1/alerts` every 60 s
  and POSTs newly-firing alerts to a channel (e.g. an NTFY topic, a Matrix
  room, or a webhook). ~50 lines, no new container, catches `LabTargetDown`
  within a minute. No dedup/inhibit semantics, but for a lab of this size
  that is fine.
- **P2b — Alertmanager container.** Correct long-term answer (grouping,
  inhibition, silence windows, repeat intervals). Add to the shannon stack +
  an `alerting:` block in the Prometheus template. Do this when P2a proves
  out which channel you actually want.
- **Dead-gateway detection.** Note the class of failure P2a/P2b *cannot*
  catch: if shannon's own Prometheus or MCP plane goes down, no self-hosted
  alert can fire (this session watched the MCP endpoint 401 during a stack
  bounce and an NPM outage on the same gateway). Mitigation: an
  external-facing heartbeat (healthchecks.io-style ping) from one node, or
  UPSNap's built-in offline notification if it supports one — the UPSNap
  dashboard at least keeps recording the gateway's ports as offline.

### 2. Deploy-state visibility

Proposal — a **file_sd/textfile metric** exported by the promote pipeline:

- `ci-promote.sh` / `ci-rollback.sh` already rewrite `deployments/pegs.env`
  and know the result of each stage. Have them write a tiny textfile
  (`lab_deploy_peg{node="spark"} 1` with a label or recording of the sha,
  plus `lab_deploy_last_promote_ts_seconds` / `lab_deploy_last_promote_ok`)
  into a directory that Prometheus scrapes (a new `deploy-state` file_sd job
  in the Ansible template, or pushgateway-style).
- Companion alert rule: `LabPegStale` — peg sha older than N hours behind
  `main`, or last promote failed, for 30 m.
- Interim freebie (already possible today): `gh run list --workflow
  promote.yml` + the MCP `gitops_workflows()` layered status. The promote
  workflow already files a `ci-deployment`-labeled GitHub issue on failure,
  which is a usable (if passive) alert channel — worth wiring notifications
  for GitHub issues on your phone in the meantime.

### 3. UPSNap integration cleanup

UPSNap is the natural home for cross-plane uptime (it sees hosts the gateway
never scrapes), but its DB has drifted: at the checkup **all 10 DOWN rows
were triaged as stale/misfiled except one real regression**:

- **MLflow (fermi) — real outage**: probe fails on a missing `PGPASSWORD` in
  `/var/lab/gitops/fermi.env`. Operator action: fix the env var in BOTH
  copies (node + gateway mirror at `/Users/labadmin/gateway-stack/gitops/`)
  per the D3 env model.
- Vector-syslog, OpenHands, LiteLLM-router, FiftyOne, VLLM-A2000,
  code-server, Triton-http/grpc/metrics rows: stale expectations from before
  the qwen4/migration changes — they reference services/ports that no longer
  exist or moved. Clean them out of the UPSNap plan (the DB is synced by
  `scripts/upsnap-register-stack.sh`, so fix the plan, not the DB by hand).

Until then, treat `upsnap_ports` DOWN rows as "needs triage", not
"service down".

### 4. Scrape-coverage expansion (optional)

If a service earns an uptime SLO, give Prometheus a target for it (most of
the candidates — MinIO, MLflow, FiftyOne, authentik, NPM — expose metrics or
at least a health endpoint). Each addition should come with a rule
threshold or it just adds noise.

## Quick reference — "is X healthy?" decision tree

1. Host-level? → `upsnap_devices()` / UPSNap dashboard.
2. Gateway services? → `portainer_containers()` (state + health) or
   `lab_http_get` against the service.
3. Scraped service? → `promql_query('up{...}')`, history via
   `promql_query_range`.
4. Deployment state? → `gitops_workflows(name="<node>-stack")` (layered
   source/artifact/target + tracked hash) and `gh run list --workflow
   promote.yml`; peg truth = `deployments/pegs.env` vs `deploy/<node>` tips.