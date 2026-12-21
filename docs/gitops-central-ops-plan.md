# Central GitOps & Identity Architecture — Plan

> **DEPLOYMENT MODEL SUPERSEDED (2026-12):** this plan's core premise —
> "merge to `main` → automatic deploy" — was retired by the deploy-branch peg
> model. Merging now deploys **nothing**; deploys are deliberate promotes of a
> sha onto a node. The live contract, runbook, and rollback semantics are in
> [ci-dag-deployment.md](ci-dag-deployment.md). Everything else in this plan
> (authentik, Vault, portal, onboarding) is unaffected.

**Status:** Phase 1 LIVE (spark cutover 2026-10-06), Phase 2 mostly live (oppy 2026-10-06; fermi cutover pending user-sudo step), all other phases pending
**Scope:** Replace per-host SSH + manual `git pull && docker compose up` with a
centrally managed lab: GitOps deploys from `main` via Portainer, centralized
authentication (authentik), centralized secrets (Vault), a user onboarding
flow + landing portal, and full agent-driven development/ops through MCP +
skills — with the maintenance SSH key retained as break-glass only.

---

## 1. Goals

1. **Merge to `main` → automatic deploy** to the affected host(s), trackable and
   debuggable from the gateway (no SSH).
2. **Centralized auth:** every user onboarded through authentik; per-service
   access from centralized group permissions; no per-service local accounts.
3. **Self-service onboarding:** a user creates an account, lands on a portal,
   requests/joins services; provisioning is automated.
4. **No-SSH development:** web IDE / agent IDEs (code-server, OpenHands,
   OpenWebUI) pre-loaded with the lab's MCP endpoints + skills.
5. **Centralized admin tooling** (remote sudo-equivalent for host-level changes)
   runnable from the gateway and from agents.
6. **Break-glass preserved:** `labadmin` + maintenance key stay for emergencies
   (including UPSNap remote power-off).

Non-goals (for now): Windows hosts, multi-gateway HA, Kubernetes, public
internet exposure of anything beyond NPM TLS-fronted services.

## 1.5 Re-audit + P1 cutover (verified 2026-12-17)

This is a dated audit snapshot, not the current health report. On 2026-12-18,
CI Deploy DAG run [50365580172](https://github.com/mathewrichmond/robotics-lab-infrastructure/actions/runs/50365580172)
completed successfully: all four host deploys and all 15 post-deploy probes
passed. This supersedes the fermi-frozen and missing-env conditions recorded
below; those remain as incident history.

The table below is the 2026-10-02 audit; much has changed. Verified-live status as of 2026-12-17 (GitOps P1):

| Area | State (2026-12-17) |
|---|---|
| Workflows | **All five LIVE** at `main` = `03532d4`: `spark-stack` (wf 10), `oppy-stack` (wf 11), `shannon-stack` (wf 13, stack 22) healthy; `gitops-selftest` (wf 8) healthy. **`fermi-stack` (wf 12) was frozen** — edge agent lost `portainer` hostname resolution (see below); **un-sticked 2026-12-17, now healthy**. |
| fermi edge agent fragility | The host-net agent resolves `portainer` (EdgeKeys serveraddr `http://portainer:9000`) via an `/etc/hosts` line `192.168.0.15 portainer` on the Asustor. **ADM regenerated `/etc/hosts` and dropped it** → tunnel fails → workflow frozen. **RESOLVED 2026-12-17:** line re-added + agent restarted; workflow 12 back to healthy at `03532d4`. A second ADM-reset casualty surfaced during the un-stick: `/etc/docker/daemon.json` (insecure-registries for `192.168.0.15:5000`) was also gone → image pulls failed with "HTTP response to HTTPS client"; fixed with `scripts/fermi-registry-insecure.sh`. The agent-compose header says to persist the hosts line via a boot unit — **that unit is still not built** (P2 roadmap; now should also guard `daemon.json`). Host-side `192.168.0.15:9000` reachability is fine; only the hostname was lost. |
| fermi D3 env | Node copy `/var/lab/gitops/fermi.env` was **missing**; **seeded 2026-12-17** (gateway copy `~/gateway-stack/gitops/fermi.env` was intact). **`gitops-env-seed.sh` cannot run on fermi — ADM has no bash** (busybox `sh` chokes on `[[`/herestrings); use the docker-CLI seed instead: `sudo docker run --rm -v /home/LabAdmin/robotics-lab-infrastructure:/src:ro -v /var/lab/gitops:/dst alpine:3.19 sh -c 'cp /src/hosts/fermi/.env /dst/fermi.env && chmod 600 /dst/fermi.env && chown 1000:1000 /dst/fermi.env'` |
| CI | **Was 100% broken** (pinned nonexistent `moby/moby:20.10-cli` buildx driver — every run failed, no compose validation happened). Fixed in P1: `scripts/validate-composes.sh` + rewritten `lifecycle-validate.yml` (real `docker compose config` validation of every host compose, shellcheck on changed scripts, ansible syntax check). |
| Node GitHub auth | spark/oppy/fermi clones cannot pull from GitHub (no creds by design — deploys come from the gateway). fermi clone is at `03532d4` (manual push 2026-12-17). shannon's clone `/Users/labadmin/robotics-lab-infrastructure` is now HTTPS + `credential.helper store` (repo-local credential file seeded from the PAT) and tracks `origin/main` — see [remote-ops-runbook.md](remote-ops-runbook.md). |
| oppy | **Exited containers** on the node: `oppy_gateway_proxy`, `oppy_openhands`, `oppy_litellm`, `oppy_gateway_npm_db`, `oppy_dockge`, `oppy_code_server` (all exited ~32 h before 2026-12-17 audit). Only `oppy_vllm` + netdata + agent run. Uninvestigated — confirm whether intentional retirement or deploy casualty before the next oppy redeploy. Also: oppy has **two clones** (`/home/labadmin/robotics-lab-infrastructure` and one more) and an **empty** `/var/lab/gitops/` — its boot unit path and D3 file need verifying in P2. |
| Drift detection | **None.** Nothing compares node `git rev-parse HEAD` vs `origin/main`, and nothing detects running-container vs compose-file divergence. P2 roadmap: node textfile-collector metric + Prometheus alert (existing `lab-mcp` rules pattern), plus a container-labels-vs-git probe. |

### P2/P3 roadmap (decided 2026-12-17, not yet built)

1. **fermi-relay auth** — nodes can't reach GitHub; a relay (fetch-on-fermi → mirror, or shannon-side push) gives every node an authentic `origin` to poll/compare against. Decide per-host pull vs shannon-initiated push before building drift detection.
2. **`converge-node.sh <host>`** — one-command convergence: clone sync (via relay), env-file check (node + gateway copies), boot-unit compose check, endpoint/workflow health.
3. **Drift alerting** — Prometheus alerts for workflow `target: error` and node HEAD ≠ `origin/main`.
4. **fermi `/etc/hosts` boot unit** — systemd-less Asustor equivalent (AppCentral init script or cron `@reboot`) re-adding the portainer line idempotently — and checking `/etc/docker/daemon.json` insecure-registries survived too (both were ADM-reset casualties on 2026-12-17).
5. **Cleanup** — oppy exited-container investigation, oppy dual-clone consolidation, spark `.env.template` refresh (clone `.env` files carry stale qwen3.8-era values; D3 means the canonical env is `/var/lab/gitops/*.env` + compose defaults, but the stale templates invite downgrades).
6. **`gitops-env-seed.sh` POSIX port** — it's bash-only (`[[`, herestring) and fermi has no bash; port to POSIX sh or keep using the docker-CLI seed (see §1.5) on any bash-less node.

## 2. Current-state audit (verified 2026-10-02)

| Area | State | Evidence / notes |
|---|---|---|
| Repo | `mathewrichmond/robotics-lab-infrastructure`, branch `main`. Repo == live for Shannon (29/29 `.env` keys render-match). | memory: GitOps drift reconciliation 2026-10-02 |
| Hosts | shannon `.15` (gateway, Mac mini + Colima VM), fermi `.148` (Asustor NAS), spark-902f `.163` (DGX Spark aarch64), oppy `.17` (x86_64 vLLM node) | `provisioning/ansible/inventory.ini`, `mgmt-inventory.ini` |
| Deploy today | Manual SSH + `setup.sh` / `manage.sh converge` (ansible over SSH from the **laptop**). `mgmt-stack` role: clone → `reset --hard origin/main` → `docker compose up -d` when compose changed. | `docs/ansible-central-management.md`, `roles/mgmt-stack/` |
| Portainer | CE 2.45.1 on shannon `:9000` (edge tunnel `:8000`). **Native GitOps feature present and working:** source `lab-infra` (id 2) → this repo, token auth, 60 s sync, healthy; workflow `gitops-selftest` (id 8) → alpine canary container on `local` endpoint, 8 days up. **Edge endpoints for spark/fermi/oppy DO NOT EXIST** (Portainer data dir was wiped 2026-09-16; agents on hosts still hold stale keys). | live API probe 2026-10-02 |
| Ansible mesh | `manage.sh` (bootstrap/converge/status/health) + roles `mgmt-access`, `mgmt-stack`, `gateway`, `mgmt-monitoring`. Runs from the laptop; `.vault_pass.txt` is still the **inert sentinel** on shannon → vault-gated deploys skip here. | `mgmt-converge.yml`, recon |
| Authentik | 2026.8.2 server+worker+postgres+redis + LDAP outpost `:389`. Users `matr`, `labadmin`; group `lab-admins`. **No apps, providers, outposts (besides LDAP), self-signup, or flows.** | `docs/mcp-auth-model.md`, live |
| Vault | 2.0.3 single-node, auto-unseal (`auto_unseal.py`), KV v2 `secret/`. All **gateway** secrets live in `vars/vault.yml` (ansible-encrypted) → `env.j2` → `~/gateway-stack/.env`. **Compute-host secrets (fermi/spark `.env`) are NOT in Vault** — they sit in hand-filled `.env` files on each node. | `hosts/shannon/docker-compose.yml`, `.env.template`s |
| MCP / agents | `lab_mcp` `:9100` (19 tools: Vault/Portainer/authentik/UPSnap/Prometheus/NPM + `lab_http_get`), bearer token + LDAP login, group→role env mapping (`mcp-users/mcp-operators/lab-admins`). Skills in `.claude/skills/`. Copilot Chat registered. | memory: lab-mcp-server |
| Web UIs | NPM fronts `*.robotics-lab.org`: `code` (code-server `:8443`, password), `docker` (Dockge `:5001`), `authentik`, `portainer`, `vault`, `llm` (LiteLLM router, **2026-10-07 update**: on shannon `:4000`), `openhands`/`hands` (agent, **on shannon `:3001`**, re-homed from spark 2026-10-06), … Spark: OpenWebUI `ui.robotics-lab.org :3000` (local auth), netdata `:19999`, vLLM `:8000` (no auth). Fermi: pgAdmin `:8080`, MinIO console `:9001`, MLflow. **No SSO anywhere yet.** | `docs/proxy-mapping.md`, composes |
| Agent tooling | **2026-10-07 update:** OpenHands 0.59 **re-homed to shannon** (`dev_openhands` :3001 → `openhands.robotics-lab.org`, retired on spark 2026-10-06); both OpenHands and OpenWebUI (v0.11.4, still on spark `ui.robotics-lab.org`) now talk to the **shannon LiteLLM router** (`llm.robotics-lab.org` :4000, qwen3.8 via spark+oppy vLLM). OpenHands ships an agent-tools sandbox mount (`mcp.py` + lab_mcp token → 27 tools) and pushes this repo (GitOps deploy loop). code-server on shannon (admin IDE, Cline/Roo/Continue pre-seeded). | `hosts/spark-902f/docker-compose.yml` (retired block), `docs/remote-ops-runbook.md` |
| Monitoring | Prometheus `:9090` (scrapes netdata on fermi/spark, self). No Grafana. UPSNap for power (28 devices; `wake_cmd` still unconfigured). | live |
| Access keys | Laptop holds the canonical `labadmin-maintenance` keypair; **shannon's copy of the maintenance key does NOT authenticate to spark** (stale/divergent keypair). `known_hosts` on shannon lacked spark (fixed 2026-10-02 via accept-new). **RESOLVED 2026-10-05:** shannon's current pubkey installed into spark + oppy `authorized_keys` (`scripts/install-maintenance-key.sh`); all four lab aliases on shannon now authenticate key-only (fermi uses its ADM keypair). | recon |

### Gaps this plan closes

1. No automated deploy on merge (manual converge today).
2. Edge endpoints lost → remote container management of spark/fermi/oppy via Portainer is currently dead.
3. No centralized auth for any service; no onboarding; no portal.
4. Compute-host secrets duplicated in local `.env` files, not in Vault.
5. Control plane (ansible + vault passphrase) lives on the laptop, not the gateway.
6. Agents (OpenHands/OpenWebUI/Copilot/code-server) have no standardized lab tooling (MCP+skills) preload.

## 3. Target architecture

```
                         ┌────────────────────────────── GitHub ──────────────────────────────┐
                         │  repo: robotics-lab-infrastructure  (branch: main = deployable)     │
                         └───────────────┬────────────────────────────────────────────────────┘
                                          │ poll every 60 s (native Portainer GitOps source, token-auth)
┌────────────────────────────── SHANNON (gateway, 192.168.0.15) ───────────────────────────────┐
│  ┌────────────────────┐   ┌──────────────────────────────┐   ┌───────────────────────────┐   │
│  │ Portainer CE :9000 │◄──┤  GitOps: source lab-infra +  │──►│  Workflows (one per host) │   │
│  │  edge tunnel :8000 │   │  per-host stack workflows    │   │  spark-stack, fermi-…,    │   │
│  └───────▲────────────┘   └──────────────────────────────┘   │  oppy-…, (canary on local)│   │
│          │ edge agent tunnels (outbound)                     └───────────────────────────┘   │
│  ┌───────┴────────────┐  ┌──────────────────┐  ┌─────────────┐  ┌────────────────────────┐   │
│  │ lab-mcp :9100      │  │ authentik :9002  │  │ Vault :8200 │  │ NPM :443 (public edge) │   │
│  │ + skills (agents)  │  │ SSO, groups,     │  │ per-service │  │ portal.gitops code…    │   │
│  └────────────────────┘  │ flows, outposts  │  │ AppRole KV  │  └────────────────────────┘   │
│  ┌─────────────────────────────────────────────────────────────────────────────────────┐    │
│  │ ansible control plane (manage.sh + mgmt-converge) — runs HERE (Phase 7)              │    │
│  │ /var/lab/gitops/<host>.env rendered from Vault (Phase 4)                             │    │
│  └─────────────────────────────────────────────────────────────────────────────────────┘    │
└──────────────┬──────────────────────┬──────────────────────┬────────────────────────────────┘
               │ edge deploy          │ edge deploy          │ edge deploy
        ┌──────▼──────┐         ┌─────▼─────┐          ┌─────▼─────┐
        │ SPARK .163  │         │ FERMI .148│          │ OPPY .17  │
        │ agent-compose│        │ agent-…   │          │ agent-…   │
        │ spark-stack │         │ fermi-…   │          │ oppy-…    │
        │ (vllm, webui│         │ (db, minio│          │ (vllm …)  │
        │  openhands) │         │  mlflow)  │          │           │
        └─────────────┘         └───────────┘          └───────────┘
   (gateway stack stays ansible-driven for now — Colima path quirks)
```

## 4. Key design decisions

**D1 — Deploy engine: Portainer *native* GitOps (verified in CE 2.45.1).**
Portainer 2.45 ships first-class GitOps: **sources** (repo connection, token auth,
sync interval) + **workflows** (artifact = compose file(s) at path+ref in a source;
target = endpoint; per-artifact status source/artifact/target). A 60 s sync on the
source means "merged to main" deploys within ~1 minute with zero webhook plumbing.
The `gitops-selftest` canary (alpine container on the `local` endpoint) has proven
the full loop end-to-end for 8 days.
*Rejected alternative:* custom webhook receiver on shannon → Portainer update API.
More moving parts; native sync covers it. Revisit only if sub-minute deploy or
conditional/rollback automation is needed (the Portainer API still allows programmatic
workflow control).

> **Amendment (CI DAG, 2026-12):** the 60 s poll is no longer the deploy trigger.
> `.github/workflows/ci-deploy.yml` (validate → build → forced redeploy → probes →
> record-good/rollback) owns deploys; Portainer AutoUpdate polling is paused by
> setting the `lab-infra` source's interval to `""` via
> `scripts/gitops-autoupdate.sh` (forced redeploys — the DAG's deploy path —
> keep working because stacks keep their source credentials). Native GitOps
> remains the checkout/deploy engine.
> Contract: [docs/ci-dag-deployment.md](ci-dag-deployment.md).

**D2 — Gateway stack is not a GitOps workflow (yet).**
`hosts/shannon/docker-compose.yml` has Colima/Mac-specific absolute paths
(build context `/Users/labadmin/mcp`, volumes under `/Users/labadmin/gateway-stack`,
host-network services, LaunchAgents). It stays on the ansible-driven path
(`manage.sh converge` → `gateway` role). A later phase can port it by making paths
env-driven. Everything else (spark/fermi/oppy workload stacks) goes GitOps.

**D3 — Secrets never enter git; every `${VAR}` in a GitOps stack has a git-safe default.**
Portainer GitOps fetches only the compose file(s) — no `.env` travels with it — so a
deploy must be reproducible from git alone. Rules:
- Every `${VAR}` in a workload compose carries `${VAR:-<production value>}` (the
default IS the production value; overrides happen by editing git, the GitOps way).
- The compose spec has **no top-level `env_file`** (verified against v5.1.3 + spec),
  so true secrets use a **per-service `env_file:`** pointing at a canonical host
  path (`/var/lab/gitops/<hostname>.env`, mode 600; absolute paths resolve on the
  host FS whatever runs compose). Caveat: compose `environment:` entries OVERRIDE
  env_file values — a variable fed by env_file must not also be declared in
  `environment:`. Spark's only such secret is `MINIO_ROOT_PASSWORD` (vector-shipper).
- The canonical file is (a) seeded once from the existing `.env` (Phase 1),
  (b) rendered by ansible from `vars/vault.yml` (Phase 4), (c) later by a vault
  render step (a compose `pre_start` hook or `vault-agent-template` sidecar in the
  agent compose, Phase 4b).

**D4 — The edge agent is never part of a GitOps stack.**
Chicken-and-egg: the agent that deploys a stack must not be deployed by that stack
(it also needs the per-endpoint `EDGE_KEY`, a secret not in git). Each host gets a
tiny `agent-compose.yml` (only `portainer_edge_agent`), deployed by ansible
(`mgmt-stack`), reading `EDGE_ID`/`EDGE_KEY` from the host `.env`. Workload stacks
referenced by GitOps workflows contain only services.

**D5 — One workflow per host, named `<host>-stack`, artifact path `hosts/<host>/docker-compose.yml`, ref `main`.**
Stable project naming: each workload compose gets a top-level `name:` equal to the
workflow name so local/manual deploys and Portainer deploys manage the *same*
compose project (avoids duplicate containers on re-cutover).

> **Amendment (CI DAG, 2026-12):** deploys of these workflows are now forced by
> `ci-deploy.yml` (shannon last), not by the 60 s poll — see
> [docs/ci-dag-deployment.md](ci-dag-deployment.md). `gitops-selftest` stays
> poll-driven on purpose (canary for the GitOps path itself).

**D6 — Authentik is the only IdP; access = groups.**
Group model: `lab-admins` (exists) ⊃ `lab-devs` ⊃ `lab-users` (base, granted by
onboarding approval). Per-service authorization via **app group policies** (no
per-service groups). Service strategy:

| Service | Auth model | Mechanism |
|---|---|---|
| OpenWebUI (spark) | native OIDC | authentik OIDC provider + app; env via stack env file (Phase 3) |
| OpenHands (shannon) | SSO gate now, native later | authentik **proxy outpost** in front of `openhands.robotics-lab.org`; revisit native OIDC if supported in pinned version |
| code-server (shannon) | admin-only for now | keep password (lab-admins); optional outpost gate |
| Portainer UI | SSO gate, lab-admins | authentik **proxy outpost** (no native OIDC in CE) |
| Dockge, MinIO console, MLflow, pgAdmin, netdata, Prometheus | SSO gate, tiered groups | **proxy outpost** per service (admin vs users) |
| NPM UI, Vault UI, authentik admin | lab-admins only | outpost (admin group) |
| lab-mcp (agents) | OIDC per-user | fastmcp OAuth2 vs authentik provider; group→role mapping already wired (`MCP_GROUP_*`) |
| vLLM / internal APIs | no user auth | network-scoped + NPM not exposed; keep internal |

Outposts are code-managed (tokens in Vault, rendered into gateway `.env` like the
existing `AUTHENTIK_LDAP_TOKEN`).

**D7 — Vault is the only secret store; per-service AppRoles.**
Phase 4 moves every compute-host secret into `secret/<host>/<service>` with a KV
policy + AppRole per service (or per host). `vault-agent-template` (in the agent
compose) renders `/var/lab/gitops/<host>.env` at boot + on secret change; ansible
rendering is the bridge until AppRoles exist. Gateway keeps the existing
`env.j2` path initially, migrates to the same pattern later.

**D8 — Onboarding flow (authentik-native).**
1. Self-signup (built-in CE flow) with email confirmation → user created in
   `lab-users-pending` (not in `lab-users`).
2. Admin approves (authentik admin UI or portal) → flow actions:
   move to `lab-users`, provision service identities: Portainer user (API),
   OpenWebUI admin API user, Vault AppRole credentials, (later) host-level LDAP
   bind for service logins.
3. Provisioning actions are **HTTP calls to lab-mcp tools** (add `portainer_user_create`
   + `lab_http_post`-style write tools, gated by `MCP_ALLOW_WRITES` + confirm) —
   the IdP and the ops plane share one automation surface.
4. **Portal** (`lab-portal`, tiny Flask app, gateway stack, behind an authentik
   proxy outpost): service catalog filtered by the user's groups (outpost injects
   `AK-User`/`AK-Group-Names` headers), pending-approval status, links to each
   service, "request access" (creates an authentik approval request).

**D9 — Agent tooling standard.**
`mcp/` + `.claude/skills/` are the canonical agent interfaces. A `skills/` copy is
shipped to: Copilot (`.copilot/mcp.json` + skills dir), code-server (extensions +
`.claude`), OpenHands (MCP config + skills dir via its env mounts), OpenWebUI
(functions/MCP). All agents authenticate to lab-mcp **as the end user** (OIDC token
passthrough) so RBAC applies per user.

**D10 — Control plane moves to shannon.**
`manage.sh` + ansible + `.vault_pass.txt` run from the gateway (Colima VM or a
container). shannon's maintenance key is re-distributed to all nodes (one
`manage.sh bootstrap` pass) so the gateway — not the laptop — is the writer. The
laptop becomes a dev host like any other. The *original* maintenance keypair stays
on the laptop as **break-glass** (and the UPSNap copy for remote power-off).
Normal admin actions flow through the mesh as `labadmin` (bound to the `matr`
authentik identity for audit).

**D11 — Lab registry on the gateway; GitOps image refs are LAN-served only.**
A `registry:2` container (`lab_registry`, port 5000, storage
`/Users/labadmin/gateway-data/registry`, commit `fa208a4`) fronts every image a
GitOps stack pulls: `lab/minio`, `lab/fermi-mlflow`, `lab/fermi-model-dispatcher`,
`lab/postgres:16-alpine`, `lab/pgadmin4`, `lab/mariadb:10.11`,
`lab/netdata:v2.0.3` (catalog as of the fermi cutover). Rationale: every
GitOps auto-redeploy force-pulls EVERY ref (`compose pull` is hard-coded,
no skip), and Docker Hub's unauthenticated pull quota (`toomanyrequests`) plus
the quay.io minio delisting made external registries a deploy-time failure
mode. Node daemons carry `insecure-registries: ["192.168.0.15:5000"]`
(HTTP on the trusted LAN — no TLS; `fermi-registry-insecure.sh` writes
`/etc/docker/daemon.json` and restarts the daemon the OS-appropriate way). No
GitOps compose may reference an external registry: build + push the workload
images to the lab registry FIRST (`scripts/fermi-gitops-cutover.sh` step 3,
`scripts/registry-push.py` for the one-shot mirror path). Rebuild + re-push
after any Dockerfile change, before the next GitOps deploy.

## 5. Phases

### Phase 1 — GitOps deploy pipeline, pilot = spark (THIS SESSION, repo-side done)

Done (repo):
- `hosts/spark-902f/agent-compose.yml` — edge agent split out (D4).
- `hosts/spark-902f/docker-compose.yml` — top-level `name: spark-stack` (D5);
  git-safe defaults on every `${VAR}`; the only secret fed by a per-service
  `env_file: /var/lab/gitops/spark-902f.env` (vector-shipper, D3). Validated with
  `docker compose config` (v5.1.3).
- `roles/mgmt-stack` — also converges `agent-compose.yml` when present; seeds the
  canonical env file once (never overwrites).
- `scripts/gitops-setup.sh` — idempotent Portainer wiring: source → edge endpoints
  → workflows; prints EDGE_KEY lines for `.env` + cutover checklist.
- `scripts/gitops-env-seed.sh` — one-time per host: copy existing `.env` →
  `/var/lab/gitops/<hostname>.env` (600).
- MCP: read-only tools `gitops_sources`, `gitops_workflows`, `gitops_workflow`
  (in `mcp/mcp_server.py`) + `lab-gitops` skill in `.claude/skills/` (+ entry in
  `lab-services-mcp` tool table) for tracking/debugging.
- This document + updated README section.

Live cutover DONE (2026-10-06, see §6.1 log):
- Endpoints recreated (`spark-edge-node-01` Id=4; `fermi-edge-node-01` Id=5;
  `oppy-edge-node-01` Id=6 — the 2026-09-16 data wipe had lost all edge state).
- spark agent refreshed; cutover ran (old project `spark-902f` stopped, new
  project `spark-stack` owns all 6 containers; vLLM 200 with qwen3.8).
- `gitops_workflows` shows `healthy/healthy/healthy` for `gitops-selftest`,
  `spark-stack`, `oppy-stack`; canary unaffected.

Key findings from the live cutover (2026-10-06) — now encoded in
`scripts/gitops-setup.sh` + §6:
1. **Workflows have no create API.** `GET /api/gitops/workflows*` is the only
   workflow surface in Portainer CE 2.45. A workflow = a git-backed compose
   stack, created with `POST /api/stacks/create/standalone/repository?endpointId=N`
   (payload `Name/RepositoryURL/RepositoryReferenceName/ComposeFile/AdditionalFiles/
   AutoUpdate{Interval:60s}/SourceID`). The stack name becomes the workflow name.
2. **env_file paths resolve against the GATEWAY, not the node.** Portainer runs
   the node's compose inside its own container (docker CLI over the edge docker
   proxy). D3 `env_file: /var/lab/gitops/<host>.env` therefore needs a copy at
   that path IN THE PORTAINER CONTAINER: bind-mount
   `/Users/labadmin/gateway-stack/gitops:/var/lab/gitops:ro` (done in
   `hosts/shannon/docker-compose.yml`); keep it byte-identical to the node's
   `/var/lab/gitops/<host>.env`.
3. **No relative binds in node composes.** GitOps staging places only the
   compose file, so `./file` binds resolve against nonexistent files: each sync
   tears down the running project then fails to recreate it (incident 2026-10-06
   on oppy: vLLM down ~hours). Use absolute `${LAB_REPO_DIR:-<host clone>}/...`
   binds (pattern already used for spark's vector config + entrypoint).
4. **Boot-unit consistency:** each node's boot systemd unit force-recreates the
   stack from its local clone. Keep the clone's compose in step with git so the
   boot unit converges the SAME pinned project GitOps owns (spark: `spark-stack`,
   oppy: `oppy-stack` — oppy's clone was synced 2026-10-06; spark's host file
   already equals git). A stale clone that starts a DIFFERENT project will
   name-conflict the GitOps deploy after every reboot.

### Phase 2 — Extend GitOps to fermi + oppy
Same treatment as spark (agent split, `name:` + `env_file`, workflow, cutover).
- **oppy: DONE 2026-10-06** (workflow `oppy-stack` healthy; container project
  `oppy-stack`; vLLM serving qwen3.8 NVFP4 @ 262144 from local weights; agent
  at `~/oppy-agent` because the host clone is stale/uncredentialed; compose
  defaults aligned with the live 2026-10-05 verified config — commit log
  `oppy: align compose defaults...`).
- **fermi: DONE 2026-10-06 (LIVE)** — workflow `fermi-stack` (id 12) target
  healthy; all 8 services under project `fermi-stack`; mlflow serving on :5000
  (gunicorn up, S3 artifact path verified via boto3 against the three minio
  buckets), minio-init creates `datasets`/`models`/`telemetry-mcap`, pgadmin
  stable as root, dispatcher healthy; E2E comment-only no-op push with zero
  container recreates (see §6.1). Path taken: `scripts/fermi-edge-hostnet-fix.sh`
  (bridge-NAT broken → agent on host networking, AGENT_PORT 29001, `/etc/hosts`
  `192.168.0.15 portainer` line) → `scripts/fermi-registry-insecure.sh`
  (daemon `insecure-registries` + Asustor AppCentral `start-stop.sh reload`; no
  systemctl/service on this OS) → `scripts/registry-push.py` (one-shot over the
  edge API: 7 repos into the gateway lab registry, D11) → `scripts/
  fermi-gitops-cutover.sh` (env seed with D3 alias keys, build + push workload
  images, stop old project) → `./scripts/gitops-setup.sh fermi`. Two Asustor
  deviations were found + mitigated in git (documented in the compose header):
  embedded DNS (127.0.0.11:53) non-functional on ADM bridges → pinned IPAM IPs
  + `extra_hosts` name→IP; ADM firewall blocks LAN inbound to published ports
  (host loopback/bridge fine; edge agent is outbound so GitOps unaffected).
Deliverable MET 2026-10-06: all four hosts converge from `main` automatically;
rollback = revert
in git (next sync redeploys) or `workflow pause` + local `compose up` from clone.

### Phase 3 — Centralized auth (authentik)
- Enable self-signup + approval flow (D8.1–2); create `lab-users`/`lab-devs`
  groups; keep `lab-admins`.
- OIDC provider + apps for native-OIDC services (OpenWebUI first).
- Proxy outposts (code-managed, tokens in Vault): Portainer, Dockge, MinIO, MLflow,
  pgAdmin, netdata, Prometheus, NPM UI, Vault UI, code-server (admin), OpenHands.
- lab-mcp: OIDC login (fastmcp OAuth2) replacing static bearer; keep LDAP login as
  fallback during transition; verify group→role mapping end-to-end
  (note: authentik LDAP cache gotcha — restart `authentik_server` after group changes).
- NPM: all user-facing rules behind SSO; direct LAN access to raw ports tightened
  (UCG-Max firewall rules per host — new).
Verification: user in `lab-users` can log into portal + OpenWebUI with authentik
credentials only; `lab-admins` can reach Portainer UI via outpost; agents work with
user-scoped MCP tokens.

### Phase 4 — Secrets in Vault
- Inventory compute secrets → `vars/vault.yml` (real passphrase; set
  `.vault_pass.txt` on the control host — Phase 7 ordering: do this once the
  control plane is on shannon).
- `secret/<host>/stack` KV + per-host AppRole; `stack-env.j2` template in
  `mgmt-stack` renders `/var/lab/gitops/<host>.env` (replaces the seeded file).
- `vault-agent-template` sidecar in each `agent-compose.yml` for continuous
  refresh (no compose restart needed: env is read at container start — refresh
  triggers a workflow redeploy via MCP when needed).
- Remove secrets from all `.env` files; `.env` becomes a non-secret override file.
Verification: delete a seeded env file, run converge, stack comes up from Vault.

### Phase 5 — Portal + onboarding
- `lab-portal` service (gateway stack) + NPM rule `portal.robotics-lab.org`.
- Catalog data file in repo (`services/catalog.json`: name, url, group, mcp tools,
  blurb) — the repo remains source of truth; portal renders from it.
- Approval UX: pending users see status; admin approves from portal or authentik.
- Write tools in lab-mcp: `portainer_user_create`, `openwebui_user_create`
  (`MCP_ALLOW_WRITES` + `confirm=true`, admin role only).
Verification: end-to-end signup → approval → user reaches 2 services.

### Phase 6 — Web dev portal (no-SSH development)
- Pre-load MCP + skills into OpenHands (MCP server config + `skills/` mount),
  OpenWebUI (MCP/functions), code-server (already partial).
- Per-user agent identity: OpenHands/OpenWebUI pass the user's OIDC token to
  lab-mcp so agent actions are attributed + RBAC-scoped.
- code-server stays the admin IDE; extend to `lab-devs` via outpost + per-user
  workspaces when needed.
- Repo edit→merge→deploy loop demonstrated fully from the browser (agent does it).
Verification: a `lab-devs` user changes a compose file in OpenHands, agent opens PR,
merge → auto-deploy, user sees new version via portal/MCP — zero SSH.

### Phase 7 — Control plane on shannon + remote admin
- Install ansible in Colima VM (or container); set real `.vault_pass.txt` on
  shannon (`git update-index --skip-worktree`); re-run `manage.sh bootstrap`
  **from shannon** so shannon's maintenance key lands on all nodes (one-time sudo
  prompts).
- `manage.sh converge` becomes the non-container path (systemd, NFS, host files,
  LaunchAgents) — triggered manually, by agents via a new read/gated MCP tool
  (`lab_ansible_converge`), or on a schedule for drift (daily).
- Optional later: Ansible Semaphore (UI+API+RBAC) on shannon if humans want a web
  job runner; MCP tool stays the agent path.
- Break-glass doc: `BREAKGLASS.md` updated — who holds what (laptop keypair =
  break-glass; shannon keypair = control plane; UPSNap keys = power).
Verification: full `converge` from shannon with laptop asleep.

### Phase 8 — Observability + hardening
- Prometheus: Portainer/workflow status exporter (tiny scraper of the GitOps API)
  + alerts: workflow not-healthy > 5 min, edge endpoint offline, container
  restart-loop; authentik + UPSNap scrapes.
- Grafana (optional) behind outpost for dashboards.
- Tighten: UCG-Max firewall (LAN-only raw ports; public only NPM 80/443),
  NPM rate-limiting, Portainer admin 2FA via authentik, Vault audit log on.
- Decommission: laptop-side ansible as control plane, static MCP bearer token,
  per-service local passwords.

## 6. Phase 1 cutover runbook (spark)

Prereqs: repo pushed to `main` (contains agent split + `name:` + `env_file`),
shannon can reach Portainer `127.0.0.1:9000`, a host that can SSH to spark
(laptop has the working maintenance key).

1. **Wire Portainer** (on shannon, from repo checkout):
   ```
   ./scripts/gitops-setup.sh spark        # idempotent; prints EDGE_ID/EDGE_KEY
   ```
   - Recreates the `spark-edge-node-01` endpoint, ensures source `lab-infra`,
     creates workflow `spark-stack` via `POST /api/stacks/create/standalone/
     repository?endpointId=N` (workflows API is read-only in 2.45 — see the
     Phase 1 "Key findings" above), artifact `hosts/spark-902f/docker-compose.yml`
     @ `refs/heads/main`, target = spark endpoint, 60 s auto-update.
     **Creating the workflow arms the auto-deploy** — the cutover order below matters.
2. **Refresh the agent** (on spark, via SSH):
   - In `hosts/spark-902f/.env` (on the node's repo clone): set
     `PORTAINER_EDGE_AGENT_ID` / `PORTAINER_EDGE_KEY` from step 1 output.
   - `git pull` the clone (gets `agent-compose.yml`).
   - `docker compose -f agent-compose.yml up -d` (recreates the agent; watch
     `docker logs spark-portainer-edge-agent` for successful poll).
   - Verify endpoint Status=1 via `portainer_endpoints` MCP tool / Portainer UI.
3. **Seed the env file** (on spark + gateway): `./scripts/gitops-env-seed.sh`
   → copies current `hosts/spark-902f/.env` to `/var/lab/gitops/spark-902f.env`
   (600), AND the identical gateway copy
   `/Users/labadmin/gateway-stack/gitops/spark-902f.env` (Portainer resolves
   `env_file` paths inside its own container — see finding #2 above).
4. **Sanity** (on spark): `docker compose -f docker-compose.yml config --quiet` exits 0
   (needs the env file from step 3 to exist).
5. **Stop the old project** (on spark) — required because `container_name`s are
   pinned and the new project is named `spark-stack`:
   ```
   cd /home/labadmin/robotics-lab-infrastructure/hosts/spark-902f
   docker compose -p spark-902f down        # keeps volumes (netdata_data, etc.)
   ```
   ⚠️ vLLM restart = weight reload from NFS (several minutes).
6. **Let GitOps deploy**: within ~60 s the workflow sync recreates the stack
   under project `spark-stack`. Watch: Portainer UI (GitOps → workflows) or
   `gitops_workflows` MCP tool; on spark `docker ps --filter name=spark_`.
7. **Verify**: vLLM `:8000/v1/models` → 200 with qwen3.8; OpenWebUI `:3000`;
   OpenHands `:3001`; netdata `:19999`; vector-shipper using seeded MinIO creds;
   canary `gitops-selftest` on shannon unaffected.
8. **Drill a merge**: change a comment in `hosts/spark-902f/docker-compose.yml`
   on a branch → PR → merge to `main` → confirm redeploy without any SSH.
   Performed 2026-10-06 as a comment-only probe on all three armed hosts
   (commit `gitops: E2E probe...`): all workflows advanced, zero container
   recreates. ⚠️ append-only edits must NOT break the file's trailing newline:
   the probe initially joined a comment onto the final `netdata_data:` key of
   two newline-less files → valid YAML but invalid compose schema → workflow
   target error (fixed commit `fix: restore trailing newline...`).

**Rollback** (any step after 5): pause/delete workflow `spark-stack` (Portainer UI
or API), then on spark: `docker compose -p spark-902f up -d` from the clone
(pre-cutover compose is still in `main`'s parent commit if needed:
`git checkout <pre-cutover-sha> -- hosts/spark-902f/docker-compose.yml`).

### 6.1 Cutover log
- **2026-10-06 — spark LIVE.** Endpoints 4/5/6 recreated; agent refreshed; old
  project `spark-902f` stopped; workflow `spark-stack` (id 10) target healthy;
  6 containers under project `spark-stack`; vLLM 200. Also converged git to the
  host-prod vLLM config (0.50 utilization after the 10-05 lockup recurrence) and
  wired the D3 `env_file` into openhands (known gap: `${OPENHANDS_*_API_KEY}`
  parse-time interpolation waits for Phase 4 Vault-rendered env).
- **2026-10-06 — oppy LIVE.** Old project `oppy` stopped (brief vLLM downtime,
  restored by operator); workflow `oppy-stack` (id 11) target healthy; project
  `oppy-stack` owns `oppy_vllm`/`oppy_netdata`; vLLM serving qwen3.8 NVFP4
  262144. Same-day incidents (all fixed in git): relative `./vllm-entrypoint.sh`
  binds (commit `fix(oppy): absolute LAB_REPO_DIR binds`), gateway env-file
  mount (commit `shannon: bind .../gitops into portainer`), trailing-newline
  probe fix.
- **2026-10-06 — fermi LIVE.** Asustor box, root-only docker socket reached via
  the edge agent (no sudo on the deploy path; the one sudo step was the
  `insecure-registries` daemon reload, run by the operator). Sequence:
  `fermi-edge-hostnet-fix.sh` (agent → host networking, AGENT_PORT 29001, host
  `/etc/hosts` `192.168.0.15 portainer`) → `fermi-registry-insecure.sh` (AppCentral
  `start-stop.sh reload` restarts dockerd; Asustor has no systemctl/service)
  → `registry-push.py` one-shot (7 repos into `192.168.0.15:5000`, commit
  `fa208a4` had the registry live on the gateway) → all 8 compose refs flipped
  to the lab registry (`7203010`, `b00193c`) → `fermi-gitops-cutover.sh`
  (env seed + alias keys, workload images built + pushed, old project stopped)
  → `gitops-setup.sh fermi` armed workflow `fermi-stack` (id 12). Follow-up
  fixes found by post-deploy verification, all in git: Asustor embedded-DNS
  workaround (pinned IPAM IPs + `extra_hosts`) + pgadmin root fix (`86b5368`),
  minio-init compose-interpolation quoting of `$MINIO_ROOT_PASSWORD`
  (`da2894c`), verification notes (`5601109`). End state: 8/8 services up and
  stable, mlflow serving :5000 with verified S3 artifact path, three buckets
  created, zero-recreate no-op push on the whole 4-host pipeline.

## 6.2 Shannon (gateway) cutover runbook

Shannon is the odd host: macOS + Colima, no root for `labadmin`, stack lives in
`~/gateway-stack` (ansible-driven, project name `gateway-stack` from the
directory name). Goal: the same GitOps contract as the nodes — workflow
`shannon-stack` tracks `hosts/shannon/docker-compose.yml` @ `main` and deploys
to shannon's **local** endpoint. Everything runs as `labadmin`; the only
privileged step is patching the Colima VM's `/etc/docker/daemon.json`, which
`colima ssh -- sudo tee` does for us.

Preconditions (all done in-repo before the operator runs anything):
- `hosts/shannon/docker-compose.yml` restructured: top-level `name: shannon-stack`,
  every image ref points at `192.168.0.15:5000/lab/*` (D11), all binds absolute,
  secrets via `env_file: /var/lab/gitops/shannon.env` (D3), and all six named
  volumes **pinned** to their live `gateway-stack_*` names so the project rename
  reuses existing data (Portainer DB, edge-agent state, NPM MariaDB, Prometheus
  TSDB, UPSNap state + break-glass key).
- `hosts/shannon/registry-compose.yml`: the `registry:2` container moves to a
  standalone `lab-registry` project — the registry can never live inside the
  GitOps stack (it would have to pull its own image to serve the stack). Its
  image stays a Docker Hub ref deliberately; it is never GitOps-deployed.
- `scripts/shannon-gitops-cutover.sh` (preflight / --swap / --rollback) and
  `scripts/gitops-setup.sh shannon` support.

Operator steps (on shannon, Terminal.app, as labadmin):

1. **Preflight (no downtime):** `bash scripts/shannon-gitops-cutover.sh`
   - ensures the docker daemon trusts `192.168.0.15:5000` by adding it under
     the `docker:` section of `~/.colima/default/colima.yaml` (backup
     `.bak-cutover`) and restarting colima **only if** the running daemon
     doesn't already trust it — colima regenerates the VM's
     `/etc/docker/daemon.json` from that config on every start, so manual
     in-VM edits do NOT persist;
   - seeds `~/gateway-stack/gitops/shannon.env` (copy of `.env` + derived
     alias keys) and `shannon-outpost.env` (chmod 600). The portainer container
     already bind-mounts this dir as `/var/lab/gitops:ro`, so one seed feeds
     both the local bootstrap and every future GitOps deploy;
   - verifies all six pinned `gateway-stack_*` volumes exist;
   - parse-validates both compose files (temp copy with env_file paths rewritten
     to the gateway dir — `/var/lab/gitops` does not exist on the Mac host);
   - mirrors all 18 stack images into the lab registry (litellm by pinned
     digest; `lab-mcp-server`/`lab-code-server` from their local build tags).
2. **Swap (~2–5 min gateway downtime; prompts for `cutover`):**
   `bash scripts/shannon-gitops-cutover.sh --swap`
   - stops the legacy project **without** `-v` (named volumes carry the data);
   - starts the standalone `lab-registry` project;
   - bootstraps `shannon-stack` through a short-lived `docker:dind`
     "migrator" container that mounts the gitops dir at `/var/lab/gitops` and
     the repo, so env_file paths resolve **exactly** as Portainer will see them.
     ~~the first GitOps deploy is then a no-op (no portainer self-recreate
     mid-deploy)~~ **DISPROVEN 2026-12-17:** Portainer's in-process compose
     engine does not adopt externally-created containers no matter how
     converged the labels/image ids are — it stops + removes them (including
     its own `portainer` container) and the deploy dies with the gateway
     mostly down. Fix: the control plane (`portainer` +
     `portainer_edge_agent`) moved out of the stack into the standalone
     `shannon-controller` project (`hosts/shannon/controller-compose.yml`);
     Portainer must never be part of the stack it deploys. After the split,
     Portainer creates the 16 stack services itself; the 60 s auto-update is
     then incremental, while a forced API redeploy force-recreates everything
     (Vault returns sealed — run `auto_unseal.py` after one).
   - waits for 19/19 containers, unseals Vault (`auto_unseal.py`), smoke-tests
     portainer :9000 / litellm :4000 / vault :8200 / npm :81 / mcp :9100;
   - writes `~/gateway-stack/.gitops-cutover-done` and installs the
     GitOps-aware `boot-bringup.sh` (LaunchDaemon unchanged; at boot the script
     now only starts `lab-registry` + unseals Vault — `shannon-stack` is owned
     by Portainer + restart policies).
3. **Arm the workflow:** `bash scripts/gitops-setup.sh shannon` (the swap
   offers to run it). Creates endpoint-side workflow `shannon-stack` on the
   local endpoint via the CE 2.45 git-backed-stack API; 60 s auto-update.
4. **Verify:** `gitops_workflows(name="shannon-stack")` shows source/artifact/
   target healthy; canary `gitops-selftest` still healthy; push a trivial
   commit to `main` and watch it redeploy (zero-recreate no-op expected).

Rollback: pause or delete the `shannon-stack` workflow in the Portainer UI
**first** (else GitOps redeploys over it within ~60 s), then
`bash scripts/shannon-gitops-cutover.sh --rollback` — tears down
`shannon-stack`, stops `lab-registry`, removes the marker, and restarts the
legacy project from `~/gateway-stack` (volumes were never touched). Bad merge
after cutover: `git revert` on `main` as usual.

Post-cutover retirements:
- **Ansible gateway converge is retired for the compose file.** The gateway
  role's "copy repo compose → `docker-compose up -d`" step must not run
  anymore (it would fight the GitOps project). Other role tasks are unaffected.
- **`hosts/shannon/deploy-mcp.sh`** detects the marker and switches to the
  registry path: build → push `lab-mcp-server:v1` → force-recreate only
  `lab_mcp` in `shannon-stack`. The legacy build/up path remains for
  pre-cutover hosts.
- Rebuilding any locally-built image (mcp, code-server): build on shannon,
  tag + push to `192.168.0.15:5000/lab/*`, then either force-recreate the
  service or let the next merge's deploy pick it up (D11 contract, same as
  fermi/spark).

## 7. Risks & mitigations

| Risk | Mitigation |
|---|---|
| CI silently failing = no gate before a bad merge (2026-12-17: every run on main failed for the bogus buildx pin, nobody noticed) | RESOLVED in P1: `lifecycle-validate.yml` runs real compose validation (`scripts/validate-composes.sh`) on every PR touching a compose/script/playbook + on pushes to main. Also: an always-on workflow that fails = a red X on main — treat as deploy-blocking |
| fermi `/etc/hosts` line (`192.168.0.15 portainer`) is not boot-persistent — ADM updates regenerate the file and the edge agent silently loses Portainer connectivity (2026-12-17 freeze) | Interim: re-add the line + restart the agent container (`scripts/fermi-edge-hostnet-fix.sh` has the idempotent add). Permanent: P2 boot-unit item in §1.5 |
| Portainer deploys with a different compose project → duplicate/orphan containers | D5 stable `name:`; cutover stops old project first; canary workflow validates behavior first |
| Compose version < 2.24 on a host (top-level `env_file` unsupported) | Runbook step 4; fallback = per-service `env_file` |
| Edge endpoint keys lost again (data volume issues) | `gitops-setup.sh` is idempotent; keys regenerable in seconds; endpoint state in Portainer UI |
| GitOps deploy loop: sync tears down the project, recreate fails (2026-10-06 incidents) | No relative binds in node composes (absolute `${LAB_REPO_DIR}` only); env files seeded on node AND gateway; forced redeploy `PUT /api/stacks/<id>/git/redeploy?endpointId=N` to un-stick; workflow `target` layer is the source of truth |
| Stale node clone's boot unit starts a different project after reboot | Keep the clone's compose in step with git (same pinned `name:`); oppy clone synced 2026-10-06; fermi clone pending (needs creds) |
| 60 s sync window = brief dual-state after a bad merge | Rollback = git revert (auto-redeploys) or workflow pause; Prometheus alert in Phase 8 catches not-healthy workflows |
| Fermi (Asustor) cannot build images in the GitOps path | RESOLVED (2026-10-06): pre-built local images + lab registry (D11); `fermi-gitops-cutover.sh` builds on the host then pushes; rebuild+re-push is the documented re-deploy contract |
| Asustor host deviations break GitOps assumptions (D11-era) | Documented in `hosts/fermi/docker-compose.yml` header + here: embedded DNS non-functional (mitigated: pinned IPAM + `extra_hosts`); ADM firewall blocks LAN inbound to published ports (LAN clients need ADM firewall rules; GitOps itself is unaffected — agent is outbound); daemon restart only via AppCentral `start-stop.sh reload` |
| Vault passphrase currently laptop-only; control plane move requires it | Phase 4/7 ordering: passphrase moves with the control plane; until then vault-gated deploys skip (existing guard) |
| shannon's maintenance key stale on nodes | Phase 7 bootstrap pass re-injects shannon's key; laptop keypair stays break-glass |
| OpenHands/OpenWebUI per-user OIDC token passthrough maturity | Phase 3 ships outpost-gate (works with pinned versions); per-user passthrough in Phase 6 after testing pinned builds |
| authentik LDAP cache staleness after group changes | Documented: `docker restart authentik_server` (~30 s) after group writes (existing gotcha) |

## 8. Repo change map

| Phase | Add | Modify |
|---|---|---|
| 1 | `hosts/spark-902f/agent-compose.yml`, `scripts/gitops-setup.sh`, `scripts/gitops-env-seed.sh`, `.claude/skills/lab-gitops/`, this doc | `hosts/spark-902f/docker-compose.yml`, `roles/mgmt-stack/tasks/main.yml`, `mcp/mcp_server.py`, `.claude/skills/lab-services-mcp/SKILL.md`, `README.md` |
| 2 | `hosts/fermi/agent-compose.yml`, `hosts/oppy/agent-compose.yml`, workflows for fermi/oppy | `hosts/fermi/docker-compose.yml`, `hosts/oppy/docker-compose.yml` |
| 3 | outpost manifests (new `provisioning/authentik/` dir or flow JSON), `services/catalog.json` seed | `hosts/shannon/docker-compose.yml` (outpost env), `env.j2`, `mcp_server.py` (OIDC) |
| 4 | `templates/stack-env.j2`, vault roles/policies script | `roles/mgmt-stack/`, `agent-compose.yml`s (vault-agent sidecar) |
| 5 | `services/portal/` (Flask app), NPM rule | `hosts/shannon/docker-compose.yml`, `mcp_server.py` (write tools) |
| 6 | agent preload configs (openhands/openwebui MCP + skills mounts) | `hosts/spark-902f/docker-compose.yml` |
| 7 | `roles/control-plane/` (ansible-in-VM), updated `BREAKGLASS.md` | `manage.sh`, `mgmt-inventory.ini` |
| 8 | prometheus exporter container, alert rules | `templates/prometheus.yml.j2` |
