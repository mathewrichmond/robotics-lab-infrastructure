# Deploy + Monitoring Integration — Design (Phase 4)

Status: **PROPOSED** (design only — nothing here is implemented or wired yet).
Re-verified 2027-01: still unimplemented; the deployed-vs-monitored gap is
unchanged. What *is* live today: deploys are MCP-triggerable and the outcome
is auditable through `gh run list` + the Portainer gitops tools + the probe
suite; deploy *authorization* is now two-gated (MCP role tier + the
`deployments/deploy-group.txt` preflight — [deploy-group.md](deploy-group.md)).
Companion contract: [ci-dag-deployment.md](ci-dag-deployment.md) (the peg-model
v2 deploy runbook). This doc covers closing the loop: making every promote
visible in Prometheus/Grafana, alerting on deploy outcomes, and letting the
deploy pipeline consult health signals before/after it deploys.

## Goal

Today the promote pipeline already produces the raw facts (GitHub Actions
runs, `deploy-outage` issues, probe pass/fail logs) but the monitoring plane
does not know about them: Prometheus alerts on symptoms without knowing a
deploy just happened, and deploys cannot see metrics to decide whether a
redeploy was healthy beyond the built-in probe suite. This design connects
the two so that:

1. **Deploys are visible in monitoring** — a metric per promote episode
   (start, result, duration) queryable in Grafana next to host metrics.
2. **Alerts are deploy-aware** — an alert on a node's service can be silenced
   or annotated during that node's announced outage window, and a
   *failed* promote pages instead of being a silent issue.
3. **Deploys are health-gated** — probes are extended (optional promotion
   gate) to watch a small set of Prometheus signals for a settle window after
   a redeploy, so a "came up, then fell over" deploy fails the pipeline
   instead of passing.

Non-goals: automatic rollback on metric regression (rollback stays a
deliberate operator action per the v2 contract), replacing the GitHub Actions
trigger, and any change to the GitOps/Portainer deploy engine itself.

## Current surfaces (what exists today)

| Surface | What it gives us | Where |
|---|---|---|
| Promote workflow runs | Authoritative record: node, target sha, mode, per-leg status, duration | `gh run list --workflow promote.yml` |
| `deploy-outage` issues | Timestamped per-episode outage windows, open→close = downtime | `is:issue label:deploy-outage` (scripts/ci-announce.sh) |
| Probe suite | Per-node container + HTTP probes right after redeploy | `scripts/ci-postdeploy-tests.sh --node <node>` |
| Prometheus on shannon | Node/container/service metrics, existing alert rules | `promql_query*`, `prometheus_rules` (MCP) |
| Vault seal state | The one gateway-specific failure mode the unseal leg covers | `ci-redeploy.sh` (fail-loud unseal wait) |
| pegasus/uptime probes | Service availability from outside | (existing scrape targets) |

Gaps this design fills: deploys emit no Prometheus metrics; Prometheus alerts
fire during deploys with no deploy context; the probe suite checks
"container is running", not "service is healthy for the next N minutes".

## Design

### 1. Deploy episode metrics (pushgateway)

The gateway already runs Prometheus. Add a **pushgateway** container to
`hosts/shannon/docker-compose.yml` (port 9091, registry-served image per D11)
and have the promote pipeline push one episode per node:

```
deploy_episode_total{node="spark",result="success|failed|reverted"} 1
deploy_episode_duration_seconds{node="spark",result="..."} <seconds>
deploy_episode_target_sha{node="spark",mode="main|pin"} ...  # label carries sha
deploy_episode_timestamp_seconds{node="spark"} <unix ts>
```

Push points in the pipeline:

- **Episode start** — `ci-announce.sh open` leg already runs before the
  redeploy; alongside it, push `deploy_episode_timestamp_seconds` and an
  in-progress marker (`deploy_in_progress{node=...} 1`).
- **Episode end** — the promote job's success leg pushes `result="success"`;
  the REVERT job pushes `result="reverted"` (it knows the revert redeploy
  happened) or `result="failed"` (revert not reached). All pushes go through a
  small `scripts/ci-deploy-metric.sh push <node> <result> [duration]`
  (curl-only, best-effort, `continue-on-error` — a metrics hiccup must never
  fail a deploy leg, same contract as ci-announce.sh).

The runner reaches pushgateway at `192.168.0.15:9091` (LAN); no auth (LAN,
read-only-ish data) — pushgateway accepts any push, and Prometheus scrapes it
every 15 s like any other target.

Grafana: one "Deploys" panel row — `increase(deploy_episode_total[24h])` by
node/result, `deploy_episode_duration_seconds` over time, and a
`deploy_in_progress` state timeline overlaid on host dashboards.

### 2. Deploy-aware alerting

Two rules, both in the existing Prometheus rule files on shannon:

- **Deploy silence helper**: alert rules for node services gain
  `unless on() (deploy_in_progress{node="<node>"} == 1)` where an in-deploy
  restart is *expected* (spark/oppy/fermi workload containers bounce on every
  promote). Shannon rules stay deploy-aware but NOT silenced — a shannon
  promote failing its own probes must still be visible (the pipeline is loud
  enough that suppressing its symptoms would hide real problems).
- **Failed-deploy page**: `deploy_episode_total{result!="success"}` — any
  promote that did not end in `success` fires `DeployFailed` immediately
  (severity: critical, routed like today's `ci-deployment` issues but as a
  real alert). The revert path sets `result="reverted"`, which fires a
  lower-severity `DeployReverted` (informational page — the node is back, but
  main has a change that broke a deploy).

Annotation: both rules annotate with the run URL — the promote pushes
`deploy_episode_run_url` as a separate label-free push (pushgateway labels
must stay bounded; keep the URL in an accompanying info metric or embed in
the issue, not as a label).

### 3. Health-gated deploys (post-deploy settle window)

Extend `ci-postdeploy-tests.sh` with an optional `--settle <seconds>`
(default off; the promote workflow passes `--settle 120`):

1. Run the existing container/HTTP probe suite (fast checks, unchanged).
2. If `--settle` is set, query Prometheus (shannon :9090, unauthenticated
   LAN read) for a small per-node **health set** and require it green for the
   settle window:
   - `up{job=...}` for the node's exporters (spark/oppy/fermi: node
     exporter + service endpoints already scraped).
   - Node-specific: spark/oppy vLLM API 2xx probe (already in the suite,
     re-checked at settle end); shannon: Vault unsealed (already gated by
     ci-redeploy.sh, re-checked here for free).
3. A red signal at settle end fails the leg → the pipeline's REVERT path runs
   (pin to previous sha, redeploy, alert) exactly as a probe failure does
   today.

Why a window and not continuous watching: continuous gate = a monitoring
outage blocks all deploys; a 2-minute settle only catches the common
"comes up, falls over" pattern (image pull ok, config drift, missing env).
Full soak-time rollout is explicitly out.

### 4. Pre-deploy health gate (optional, same mechanism)

`ci-promote.sh --precheck` (workflow input, default off): before repinning,
query the same Prometheus health set for the target node; refuse to deploy a
node that is already red (deploys during an incident make post-mortems
ambiguous). Failure mode is a hard stop with a named signal, not an auto-fix.

## Rollout (when approved)

1. Add pushgateway to `hosts/shannon/docker-compose.yml` (registry image;
   env_file defaults git-safe) + Prometheus scrape config + Grafana row.
2. `scripts/ci-deploy-metric.sh` (curl-only push helper) + wire into the
   promote workflow legs (announce-open, success, revert).
3. Prometheus rules (`DeployFailed`, `DeployReverted`, deploy-aware silences
   on edge-node service alerts).
4. `--settle` flag in ci-postdeploy-tests.sh + promote workflow input;
   default off, enable fleet-wide after one drill.
5. Drill on spark first (cheapest node), then fleet.

Each step is a normal PR (ci-pr-validate gates); none of them change the
peg-model v2 deploy contract — they observe and gate it.

## Open questions

- Pushgateway vs. a tiny metrics file Prometheus scrapes (textfile collector
  via node_exporter): pushgateway is stateless per-episode and matches the
  existing pattern; textfile avoids a new container but couples episode
  state to shannon's disk. Leaning pushgateway.
- Should `deploy_episode_total` carry the target sha as a label? Shas are
  unbounded but low-cardinality in practice (one per promote, ~dozens/month);
  acceptable, but revisit if promote frequency grows.
- Silence scope: suppress the node's *service* alerts only, or host alerts
  too (a forced redeploy may restart the node exporter itself). Edge nodes:
  services only. Shannon: nothing silenced.
