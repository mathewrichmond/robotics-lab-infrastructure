# Remote-ops / Travel Runbook (shannon gateway)

**Audience:** operating the lab from anywhere (phone/laptop over the internet) while the Mac gateway (`shannon.local`, `192.168.0.15`) is unattended.
**Last updated:** 2026-10-07. Companion to [`service-registry.md`](service-registry.md), [`gateway-manual.md`](gateway-manual.md), [`gateway-stack-recovery-plan.md`](gateway-stack-recovery-plan.md).

## TL;DR — the single interface

Everything routes through Nginx Proxy Manager (`*.robotics-lab.org` → shannon). The one place you go to do real work is:

| What | Host | Notes |
| :--- | :--- | :--- |
| **OpenHands root-admin agent** | `https://openhands.robotics-lab.org` | The single ops interface: an LLM agent that edits the infra repo, drives the lab MCP toolchain, and SSHes into spark/fermi/oppy. **Since 2026-12-21 the server runs on oppy** (migration runbook below); the SSO gate stays on shannon. **Since 2026-12-17 it sits behind the authentik SSO gate** (OIDC proxy outpost, port 9301): the browser is redirected to the authentik login at `https://authentik.robotics-lab.org` (domain form since the 2026-12-17 cutover) until a session exists. Also available as `hands.robotics-lab.org` (re-pointed to the same target). |
| LiteLLM router | `https://llm.robotics-lab.org` → `:4000` | OpenAI-compatible front door to qwen4 on spark+oppy (qwen3.8 retired 2026-12-17). |
| Web IDE (code-server) | *RETIRED 2026-12-18* | — | Use OpenHands at `https://openhands.robotics-lab.org` (authentik SSO) or SSH + local editor. The code-server container, proxy host, and authentik app were removed. |
| Open WebUI | `https://ui.robotics-lab.org` → spark `:3000` | Chat UI, also pointed at the router. |
| Portainer | `https://portainer.robotics-lab.org` → `:9000` | Container + GitOps control. |
| NPM admin | `https://shannon.local:81` (LAN only) | Proxy-rule admin. |

**The point of the router:** every LLM tool (OpenHands, Open WebUI, IDE) talks to `http://litellm:4000/v1` (docker-internal) / `http://192.168.0.15:4000/v1` (LAN), which shuffles across spark `.163:8000` + oppy `.17:8000`. One node going down is absorbed by failover. Master key `LITELLM_MASTER_KEY` (`~/gateway-stack/.env`) is the only credential for the router.

## Credentials (where they live — do not commit)

| Secret | Location |
| :--- | :--- |
| `LITELLM_MASTER_KEY` (router auth) | `~/gateway-stack/.env` |
| `NPM_API_TOKEN` (NPM admin API) | `~/gateway-stack/.env` |
| `CODE_SERVER_PASSWORD` (IDE login) | `~/gateway-stack/.env` |
| Portainer user/pass | `~/gateway-stack/.env` (`PORTAINER_USERNAME`/`PORTAINER_PASSWORD`) |
| lab_mcp **OpenHands service** bearer token (admin tier, rotated 2026-12-17) | `~/gateway-stack/services/openhands/agent-tools/mcp-token` |
| lab_mcp **break-glass** admin token (monitored: `/metrics` counter + Prometheus alert `LabMCPBreakGlassAuth` on any use within 15m — see [mcp-auth-model.md](mcp-auth-model.md) P2 step 1) | `~/gateway-stack/.env` (`MCP_AUTH_TOKEN`, first entry) |
| lab_mcp **OAuth2 client** (P1.1 — machine client_credentials + human device_code tokens) | Vault `secret/lab-mcp-oauth`; also `~/gateway-stack/gitops/shannon.env` as `LAB_MCP_OAUTH_CLIENT_ID`/`LAB_MCP_OAUTH_CLIENT_SECRET` |
| `AUTHENTIK_API_TOKEN` (90-day API-intent token, valid to 2027-03-17) | `~/gateway-stack/.env` |
| `VAULT_TOKEN` (30-day lab_mcp token; self-renews, but re-mint on 403) | `~/gateway-stack/.env` |
| Vault root token (re-minting source; unseal-key file, chmod 600) | `/Users/labadmin/gateway-data/vault-unseal-keys.json` |
| `akadmin` password (reset 2026-12-17, stored out-of-band) | Vault `secret/authentik-admin` (via `vault_read_secret`) |
| `mcp-tier-test2` password (reset 2026-12-17 during P1.1 device-flow testing; REST password PATCH no-ops — set via Django shell) | Vault `secret/lab-test` (`mcp_tier_test2_password`) |
| NPM admin password (reset 2026-12-17; login email is `labadmin@robotics-lab.org`, **not** `admin`) | `~/gateway-data/npm-admin-pw.txt` (chmod 600, not in the repo) |
| `AK_OUTPOST_TOKEN` (authentik OIDC outpost token for the OpenHands SSO gate) | `~/gateway-stack/.env` (raw copy: `~/gateway-data/ak-outpost-token.txt`) |
| GitHub PAT (NOT embedded in the clone's remote URL — pass it explicitly) | `/Users/labadmin/tmp-ops/pt-github-token.txt` |
| OpenHands pre-seed (LLM fields) | `~/gateway-stack/services/openhands/state/.openhands/settings.json` |

**Shannon repo clone (fixed 2026-12-17, GitOps P1):** `git pull` on `/Users/labadmin/robotics-lab-infrastructure` now works — remote is plain HTTPS (`https://github.com/mathewrichmond/robotics-lab-infrastructure.git`) with `credential.helper = store --file /Users/labadmin/robotics-lab-infrastructure/.git/gw-credentials` seeded from `~/tmp-ops/pt-github-token.txt` (format: `https://oauth2:<PAT>@github.com`). If pulls start failing (expired PAT), re-seed: `printf "https://oauth2:%s@github.com\n" "$(cat ~/tmp-ops/pt-github-token.txt)" > /Users/labadmin/robotics-lab-infrastructure/.git/gw-credentials && chmod 600 /Users/labadmin/robotics-lab-infrastructure/.git/gw-credentials`.

## Driving the lab without SSH (lab_mcp)

`lab_mcp` (`192.168.0.15:9100/mcp`) exposes Vault/Portainer/authentik/UPSnap/Prometheus/NPM as read-only MCP tools. From OpenHands (or any host) use the mounted helper:

```bash
python3 mcp.py list                                      # 27 tools
python3 mcp.py gitops_workflow '{"id":10}'               # spark workflow status
python3 mcp.py promql_query '{"promql":"count(up)"}'     # scrape target health
python3 mcp.py portainer_containers '{"endpoint_id":4}'  # containers on spark
```
Auth: the `lab-mcp-openhands` OpenHands service bearer token. **Token tier (since the developer-role pilot, 2026-12-19): `mcp-developer`** — the OpenHands machine token can read everything and run deploys (`deploy_promote`) but NOT operator/admin mutations (Vault writes, container actions, UPS power). Developers deploy with their **own** identity: log in via `POST /login` (username/password → short-lived JWT carrying the tier groups from LDAP/authentik), then call `deploy_promote(node, confirm=true)` — see `docs/mcp-auth-model.md` (roles matrix + per-user delegation). Per-call safety: destructive actions still need `confirm=true`, and the server-side `MCP_ALLOW_WRITES` flag must be set for any write tool. GitOps deploys flow through the Promote workflow → Portainer → the workflows, not through the token itself.

> **2026-12-17 incident (access unification P0):** the previous admin MCP token was **leaked publicly** — OpenHands' unauthenticated `GET /api/settings` echoed the MCP `api_key` (the token was mounted into every agent session and registered as an SHTTP server). The token was rotated on 2026-12-17 (old value now 401s), OpenHands re-pointed at a **dedicated service token** (separate from the break-glass admin token in `.env`), and all consumer files updated (`agent-tools/mcp-token`, `mcpconfig/config.toml`, `home/config.toml`, `state/settings.json`). Closing the leak vector (authentik OIDC login gate in front of OpenHands) was delivered and verified on 2026-12-17 — see [OpenHands SSO gate — troubleshooting](#openhands-sso-gateauth-2026-12-17).

## lab_mcp `/login` returns 401 for a non-admin (LDAP app-access gate, 2026-12-17 P1)

If a *valid* username/password still yields `{"error":"invalid_credentials","detail":"LDAP bind failed or server unavailable."}`, it is **not** a bad password — the goauthentik LDAP outpost gates every bind on **access to the `ldap-service` application** (LDAP result 50 `insufficientAccessRights` on the raw bind). The app's policy engine (`any`/OR mode) is bound to the MCP tier groups, so only members of `mcp-users` / `mcp-operators` / `lab-admins` / `mcp-admins` can bind.

- **Fix for a specific user:** add them to a tier group in authentik (Directory → Groups). Because the LDAP provider runs in cached search mode, then `docker restart ldap_outpost` (the Go outpost holds the object cache; restarting `authentik_server` alone won't refresh it).
- **To add a whole new tier group:** append its name to the matching `MCP_GROUP_*` env var **and** to the "MCP LDAP Access — Allow MCP Tier Groups" policy expression (both must agree), so login access and role resolution stay in sync.
- Full detail + the exact policy/binding uuids: [docs/mcp-auth-model.md — P1 section](./mcp-auth-model.md).

## Pushing code to the nodes

Changes go through a **pull request**: open a PR against `robotics-lab-infrastructure` → the `CI PR Validate` check gates it → merge. **Merging deploys nothing** — landing code and deploying it are separate steps. To ship, run a **promote** (GitHub Action "Promote" via workflow_dispatch, or `scripts/ci-promote.sh <node> <sha>` from a checkout): it repins the node's deploy branch (`deploy/<node>`), records `deployments/pegs.env`, force-redeploys the stack via Portainer (spark=19/ep4, fermi=21/ep5, oppy=20/ep6, shannon=22/ep3), and runs the probe suite; failures file a `ci-deployment` alert issue. Portainer's 60 s auto-poll is **paused** permanently. Direct pushes to `main` land code but deploy nothing. Full contract: [docs/ci-dag-deployment.md](ci-dag-deployment.md). **Secrets must travel via `env_file:`** — GitOps edge-deploy compose interpolation does *not* see `${LITELLM_MASTER_KEY}` from Portainer's env (verified). Per-host env files live at `/var/lab/gitops/<host>.env` on the node **and** byte-identical `~/gateway-stack/gitops/<host>.env` on the Mac.

## GitOps deploys via OpenHands (agent loop)

The OpenHands agent can edit the repo, open PRs (the merge half of the loop), **and trigger deploys** via the MCP `deploy_promote` tool (the developer-role pilot, 2026-12-19). Merge still deploys nothing by itself — shipping requires an explicit promote.

**The loop:**
1. **Edit** — the infra repo is mounted read-write in the sandbox at `/home/user/lab-repo` (live virtiofs bind of the Mac clone). Target files: `hosts/spark-902f/docker-compose.yml`, `hosts/oppy/docker-compose.yml`, `hosts/fermi/docker-compose.yml` (+ `agent-compose.yml`, per-service `env_file:` targets).
2. **Commit + push a branch, open a PR** — `git -C /home/user/lab-repo checkout -b <topic> && git commit -am "…" && git push -u origin <topic> && gh pr create …`. Credentials: repo-local helper (`/home/user/lab-repo/.git/gw-credentials`, PAT) + identity from OpenHands settings (`git_user_name` / `git_user_email`).
3. **Merge** (once `CI PR Validate` is green) — code lands on `main`; **nothing deploys yet**. Telling the user "deployed" at this point is wrong.
4. **Deploy (promote)** — preferred path for agents: `python3 mcp.py deploy_promote '{"node":"spark","confirm":true}'` (or `sha` for an exact target). This dispatches the Promote workflow with a least-privilege GitHub token that can only start deploys. Watch with `gh run list --workflow promote.yml`, then `scripts/ci-postdeploy-tests.sh --node <node>`, then spot-check `mcp.py portainer_containers '{"endpoint_id":4}'` (4=spark, 5=fermi, 6=oppy). The GitHub Action "Promote" (Actions → Promote) and `scripts/ci-promote.sh <node> <sha>` remain the operator/manual equivalents.
5. **Roll back** — `scripts/ci-rollback.sh <node>` (previous peg; `--to <sha>` for an exact target). An alert issue fires first; read it for the current incident state. Rollback stays an **operator** action (not exposed over MCP).

**Gotchas:**
- Removing a service from a host compose → the workflow's `up` stops+removes its container. Dynamically-spawned containers (OpenHands runtime sandboxes, ad-hoc `docker run`s) are NOT compose services — remove those over the mounted ssh key instead (`ssh -o BatchMode=yes spark-labadmin 'docker rm …'`).
- `fermi-stack` (workflow 12) was reporting `target: error` as of 2026-10-07 — check `mcp.py gitops_workflow '{"id":12}'` before relying on a fermi deploy. (Superseded 2026-12: fermi deploys now go through `scripts/ci-redeploy.sh fermi` against stack 21 / endpoint 5; the old workflow numbering is stale.)

## Monitor / debug / administer hosts from OpenHands (MCP)

The sandbox mounts `/home/user/agent-tools/` (`mcp.py` + `mcp-token` → `lab_mcp` :9100). 27 tools, grouped by job:

| Task | Tool | Example |
| :--- | :--- | :--- |
| Host/exporter health | `prometheus_targets`, `upsnap_devices`, `upsnap_ports` | `python3 mcp.py prometheus_targets` |
| Metrics | `promql_query`, `promql_query_range` | `python3 mcp.py promql_query '{"promql":"count(up)"}'` |
| Container inventory | `portainer_containers` | `python3 mcp.py portainer_containers '{"endpoint_id":4}'` |
| Debug a container | `portainer_container_logs` | `python3 mcp.py portainer_container_logs '{"container_id":"…","tail_lines":200,"endpoint_id":4}'` |
| GitOps pipeline state | `gitops_sources`, `gitops_workflows`, `gitops_workflow` | `python3 mcp.py gitops_workflow '{"id":10}'` |
| Secrets (read) | `vault_health`, `vault_list_secrets`, `vault_read_secret` | `python3 mcp.py vault_list_secrets` |
| Directory / proxy | `authentik_users/apps/outposts`, `npm_hosts/proxies/certificates` | `python3 mcp.py npm_certificates` |
| Host management (no SSH) | `mgmt_converge` — runs the `mgmt-converge.yml` workflow (Ansible mesh; sudo/sudoers, users, monitoring, mgmt-stack) | `python3 mcp.py mgmt_converge '{"node":"spark","check":true}'` — needs `mcp-developer` + `MCP_GITHUB_DEPLOY_TOKEN`; details: [ansible-central-management.md](ansible-central-management.md) |
| Escape hatch | `lab_http_get` | any JSON endpoint on the lab LAN |

**Writes are gated by design:** `portainer_container_action` (start/stop/restart/remove), `vault_write_secret`, and `upsnap_power_action` need an `mcp-operator`/`mcp-admin` role **and** server-side `MCP_ALLOW_WRITES=1` **and** `confirm:true`. Since the 0.2.0 hardening pass writes are **enabled in production** (`MCP_ALLOW_WRITES=1` in `~/gateway-stack/.env`); dev-mode containers (placeholder token) remain hard read-only regardless of the flag. To disable writes lab-wide (e.g. during an incident): flip `MCP_ALLOW_WRITES=0` in `~/gateway-stack/.env`, sync it to `/var/lab/gitops/shannon.env`, and recreate `lab_mcp` — or reach for the `lab_mcp` container directly. Unauthenticated liveness + config readout: `GET http://shannon.local:9100/health`.

## APFS-disk watch (the recurring incident)

The Colima **datadisk is a sparse file on the Mac's APFS volume. When APFS runs out of space, the ext4 journal aborts and the whole gateway stack (in the VM) dies.** This has happened **4× in ~24h** (see `memories/repo/apfs-full-datadisk-incident-2026-10-06.md`).

**Status (2026-10-06):** `Docker.app` deleted; `com.shannon.diskguard` installed (prunes the ~12GB build-cache loop + fstrims every 30 min). **Still outstanding:** `sudo rm -rf /usr/local/var/homebrew/tmp/.caskroom/docker-desktop` (~4.2G) for durable base headroom. **Do not let APFS free drop back below ~5Gi** (target ≥8Gi while unattended).

**Check it** (any host with access to the Mac, or the OpenHands terminal):
```bash
df -h /System/Volumes/Data            # keep "Avail" comfortably above ~5Gi
du -sh /Users/labadmin/.colima/_lima/_disks/colima/datadisk   # re-allocated size
```

**Reclaim space without sudo** (safe, returns trimmed blocks to APFS):
```bash
export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"
docker builder prune -f            # reclaims ~9G build cache
colima ssh sudo sh -c 'fstrim /mnt/lima-colima'   # trim datadisk -> APFS
```

**Recovery when the stack dies from a full APFS** (VM still boots off its 20G root disk):
```bash
colima start
# in-VM:
printf '%s\n' '#!/bin/sh' 'systemctl stop docker; systemctl stop containerd' \
 'umount /var/lib/docker /var/lib/containerd /var/lib/rancher /var/lib/cni /var/lib/ramalama; umount /mnt/lima-colima' \
 'e2fsck -f -y /dev/vdb1; echo RC=$?' \
 'mount /dev/vdb1 /mnt/lima-colima; mount --bind /mnt/lima-colima/docker /var/lib/docker; mount --bind /mnt/lima-colima/containerd /var/lib/containerd; mount --bind /mnt/lima-colima/rancher /var/lib/rancher; mount --bind /mnt/lima-colima/cni /var/lib/cni; mount --bind /mnt/lima-colima/ramalama /var/lib/ramalama' \
 'systemctl start containerd; systemctl start docker' | colima ssh sudo tee /tmp/f.sh
colima ssh sudo sh /tmp/f.sh
# then: docker builder prune -f && fstrim, docker compose up -d, verify :4000 ROUTER-OK
```
Gotchas: `colima ssh` swallows multi-line/flags (use the `printf|tee` pattern); `rm -rf` of a bind-mount point fails busy (use `find -mindepth 1 -delete`); recreating the portainer container rotates the lab_mcp cached JWT (401s) → force-recreate `lab_mcp`.

## The automated APFS-space guard (installed 2026-10-06)

`com.shannon.diskguard` (system LaunchDaemon, runs as labadmin) runs `scripts/diskguard.sh` every 30 min and at boot. Each pass:

1. `docker builder prune -f` — the key countermeasure: **OpenHands runtime builds accumulate ~12GB of in-VM docker build cache** (verified 2026-10-06: the cache alone grew the datadisk 17G→29G and re-consumed all APFS headroom). Pruning keeps it at ~0.
2. `fstrim /mnt/lima-colima` (via the `colima ssh sudo tee` pattern) — returns unallocated ext4 blocks to APFS.
3. Logs APFS-free + datadisk size to `~/gateway-stack/logs/diskguard.log`; macOS-notifies at **<5Gi (warn)** / **<1Gi (critical)**.

Install (repeat after a repo clone elsewhere):
```bash
sudo cp /Users/labadmin/robotics-lab-infrastructure/hosts/shannon/launchagents/com.shannon.diskguard.plist /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/com.shannon.diskguard.plist
sudo launchctl list | grep diskguard        # verify
tail /Users/labadmin/gateway-stack/logs/diskguard.log
```

**Known limitation:** the guard reclaims Docker-side space only. If the Mac base volume fills from user data/other apps, free space manually — the one-time reclaim is `sudo rm -rf /usr/local/var/homebrew/tmp/.caskroom/docker-desktop` (4.2G Docker Desktop remnant, still present as of 2026-10-06). Keep APFS free ≥ ~8Gi for a month unattended; below that, the next OpenHands pull/build hits the wall again. For a harder guarantee, add a Prometheus `node_filesystem_avail_bytes` alert on the Mac (needs a node_exporter) or an UPSNap dashboard tile.

## LiteLLM router — client gotchas (2026-10-06)

- **One canonical model name per family:** `qwen3.8` (oppy-preferred + spark pool) and `qwen4` (spark during rollout). The old `qwen3.8-long` alias was removed 2026-12-17 (no separate long model is hosted; both engines serve 262K) — see [`model-naming-scheme.md`](model-naming-scheme.md).
- **Cap `max_tokens` client-side (≈8192).** `/v1/models` advertises `max_output_tokens: 262144` (= the whole context budget). Extensions that auto-fill "max tokens" from the model list send it as `max_tokens`, and vLLM then rejects **every** chat call with 400 `ContextWindowExceeded` (prompt + 262144 > 262144). Symptom: model list works, all chats error (observed 2026-10-06 on the laptop VS Code).
- `GET /key/info` / `/user/daily/activity` return 500 without a LiteLLM database — only matters for clients that validate keys over those admin endpoints; chat/completions is unaffected.
- Short probes: `max_tokens:200` + `"reasoning_effort":"low"` (qwen3.8 emits `reasoning_content` before `content`).

## After any gateway recovery

1. `df -h /System/Volumes/Data` — confirm headroom.
2. `docker ps` — 19 containers up (17 shannon-stack GitOps services incl. `core_sso_outpost` since SSO wave 1 + 2 shannon-controller: portainer, edge agent; since the 2026-12-17 control-plane split).
3. Router: `curl :4000/v1/chat/completions` with `LITELLM_MASTER_KEY`, `model:qwen4`, `max_tokens:200`, `reasoning_effort:low` → expect `content:"…ROUTER-OK"`.
4. OpenHands: `curl :3001/api/settings` → `llm_model=openai/qwen4`; if empty or stale, re-POST the 3 LLM fields. The durable seed is the pre-seeded file `~/gateway-stack/services/openhands/state/.openhands/settings.json` — the OpenHands server loads it at conversation creation and env vars do NOT override it. Both fields matter: `llm_model` must be a live LiteLLM alias (`openai/qwen4` since 2026-12-17 — `openai/qwen3.8` was retired and now 400s every chat) and `llm_base_url` must be the LAN router `http://192.168.0.15:4000/v1` (the docker-internal `http://litellm:4000/v1` does NOT resolve inside the oppy container — oppy's local litellm profile is retired — so a `litellm`-hostname base URL makes every agent turn fail silently behind the UI's "Loading…" spinner). Verify with `curl -s -H "Authorization: Bearer <key>" http://192.168.0.15:4000/v1/models` from inside `oppy_openhands`.
5. lab_mcp: if `gitops_*` tools 401, `docker compose up -d --force-recreate lab_mcp`.
6. SSO gate: `curl -D - http://192.168.0.15:9301/outpost.goauthentik.io/start | grep -i location` → must be a 302 to the configured authentik authority (`https://authentik.robotics-lab.org/` since the 2026-12-17 domain cutover; formerly `http://192.168.0.15:9002/`).
7. Admin-plane SSO outpost (wave 1, landed in git; live once the operator runbook below completes): `curl -D - http://192.168.0.15:9302/ | grep -i location` → 302; and MCP `sso_status(app="")` → `all_ok: true` (reports the wave-1 apps as missing until the authentik objects + NPM reroute are done — expected).

## NPM 2.15 (cutover 2026-12-17) — operational notes

Nginx Proxy Manager was upgraded to **v2.15.1** on 2026-12-17. Deltas that matter operationally:

- **API is Bearer-token only** for programmatic access; the UI login still works with the NPM admin password (email `labadmin@robotics-lab.org`). Tokens are minted via `POST /api/tokens` (short JWT with identity+secret) then `GET /api/tokens?expiry=365d&scope=user` — there is no tokens section in the UI. The current 365-day token is in `~/gateway-stack/.env` (`NPM_API_TOKEN`) + `~/gateway-data/npm-api-token.txt`.
- **Proxy-host edits are `GET`/`PUT` only — there is no `PATCH /api/nginx/proxy-hosts/{id}`.** Send the full host object.
- **Plain-443 (SNI-less) connections are rejected by design:** NPM 2.15's default server has `ssl_reject_handshake on`, so `openssl s_client -connect ip:443` without SNI fails with TLS alert 112. Test a host with SNI: `curl --resolve host:443:192.168.0.15 https://host/`.
- **The "hosts 12 & 19 vanished" incident (2026-12-17):** two proxy hosts' `advanced_config` had duplicated the shared `/data/nginx/custom/server_proxy.conf` timeout block → `nginx -t` emerg inside `gateway_proxy` → NPM discarded the regenerated site configs and the hosts looked "deleted" (they weren't — the DB was fine). **Never duplicate the shared custom-conf contents into a host's `advanced_config`; clear it via `PUT` with `advanced_config: ""` if it drifted.** `advanced_config` appends *after* the shared conf, so any overlap breaks the build.
- ak-router quirk (same generation of incident): requests whose `Host` header equals a docker-network sibling service name (e.g. `authentik_server:9000`) 404 with an empty body before reaching Django — use the LAN IP / `localhost` forms for direct probes.
- **Rows inserted directly into MariaDB do NOT render vhosts (2026-12-24 wipe-restore):** NPM regenerates `/data/nginx/proxy_host/<id>.conf` only on its own object lifecycle events. After inserting cert/host rows via the knex models (or raw SQL), trigger generation with a no-op `PUT /api/nginx/proxy-hosts/<id>` (e.g. `{"meta":{"dns_challenge":false}}`) for each host, then `nginx -s reload`. Verify with `grep -l 'set $port *9302' /data/nginx/proxy_host/*.conf`. Orphan `.conf` files with no DB row are silently loaded and shadow regenerated hosts with duplicate-`server_name` warnings — delete them.
- **HTTPS upstreams need explicit SNI in `advanced_config`:** when `forward_scheme` is `https` and the upstream serves TLS with SNI-based vhosts (e.g. `nas` → 192.168.0.148:8001), NPM's proxy.conf does not set `proxy_ssl_server_name`; the upstream hangs (502/timeout) without it. Add `proxy_ssl_server_name on; proxy_ssl_name <domain>;` to the host's `advanced_config`.

## NPM API outage — every DB-backed endpoint failing (diagnosed 2026-12-22; recovered by 2026-12-31)

**Symptom:** all four `npm_*` MCP tools and direct `curl` calls to
`/api/nginx/proxy-hosts/`, `/api/nginx/certificates/`, etc. fail — `500` with a
*validly signed* token (and `404`/`Permission Denied` without one) — while
`/api/`, `/api/version/check`, and `POST /api/tokens` answer fine. The NPM UI
and live proxy traffic are unaffected: the boot log shows all 20
`/data/nginx/proxy_host/*.conf` loaded and serving.

**Root cause (verified 2026-12-22 from `gateway_proxy` logs + NPM 2.15.1
source):** NPM's MySQL `user` table is missing its admin user row — collateral
from the 2026-12-21 control-plane wipe. The pieces that survived
(`~/gateway-data/nginx/data/keys.json`, the MariaDB volume) still hold the
proxy-host/certificate rows and the signing keypair, so:

- `backend/models/token.js` `load()` is pure `jwt.verify` — tokens verify ✔.
- `backend/lib/access.js` then looks up the user row for the token's
  `attrs.id` and throws `AuthError("User cannot be loaded for Token")` when it
  is missing/disabled/deleted → the repeated
  `[Access] error proxy_hosts:list undefined User cannot be loaded for Token`
  lines in the container log.
- `POST /api/tokens` login attempts fail with 400 "Invalid email or password"
  because there is no matching user row to authenticate against.
- `/api/` reporting `setup:false` is misleading — `setup.js isSetup()` only
  checks that *some* user row exists, which apparently no longer gates the
  routes we care about.

This is the same failure class as the 2026-10-05 incident (see
[`backup-restore.md`](backup-restore.md) §5.3a), but inverted: then,
`keys.json` died while the user row survived; now the user row died while
`keys.json` survived.

**Operator recovery (SSH to shannon required — agents must not run these):**

1. Read the NPM DB credentials from `~/gateway-stack/.env`
   (`DB_MYSQL_HOST/PORT/NAME/USER/PASSWORD`; host is `gateway_npm_db`).
2. Inspect: `SELECT id, email, is_deleted, disabled FROM user;` inside the
   `gateway_npm_db` container (`docker exec -it gateway_npm_db mariadb …`).
3. If the admin row is absent (or `is_deleted=1`): either un-delete it, or
   recreate it following the 2026-10-05 procedure — insert a row with
   `level=255` (admin), `is_deleted=0`, `disabled=0`, `email` =
   `labadmin@robotics-lab.org`, and an argon2 password hash matching the
   password in `~/gateway-data/npm-admin-pw.txt` (or reset the password the
   same way §5.3a did and save the plaintext to the 0600 file).
4. If step 3 restores the *same* user id the old tokens reference, the
   existing `NPM_API_TOKEN` in `~/gateway-stack/.env` may start working
   immediately (`keys.json` survived). Verify with
   `curl -H "Authorization: Bearer $NPM_API_TOKEN" http://localhost:81/api/nginx/proxy-hosts/`.
5. If the user id changed (or is unknown), re-mint a token with the
   two-call flow from [`mcp-auth-model.md`](mcp-auth-model.md) §NPM API &
   token setup and replace `NPM_API_TOKEN` in `.env` +
   `~/gateway-data/npm-api-token.txt`, then `docker compose up -d --force-recreate lab_mcp`.
6. Re-verify the MCP tools: `npm_hosts()` should return the proxy-host list.

**Until recovered:** the `npm_*` MCP tools degrade to error strings; nothing
else in the wave-1 SSO work depends on them (the `sso_outpost` cutover uses
NPM UI edits, not the API).

**Recovered (verified 2026-12-31):** DB-backed endpoints work again — rule
reroutes for the SSO wave-1 completion were executed through
`PUT /api/nginx/proxy-hosts/<id>` with the existing `NPM_API_TOKEN`
(partial-object PUT with `forward_host`/`forward_port`/`forward_scheme` is
accepted on this NPM version). If the endpoints fail again, the diagnosis
above still applies.

## Admin-plane SSO — wave 1 (cutover runbook; COMPLETE — verified 2026-12-31)

**Progress (verified 2026-12-31):** steps 1–9 are done. Final NPM state:
rules 3 (portainer), 4 (prometheus), 5 (dockge), 6 (proxy), 9 (upsnap) →
`192.168.0.15:9302` (302 → authentik verified on each). `vault.robotics-lab.org`
(rule 1) deliberately stays **raw** to :8200 — Vault uses its native OIDC
client against authentik, and routing it through the proxy outpost would break
the `/ui/callback` flow (the outpost's "no app for hostname" 400 for vault is
structurally correct). `docker.robotics-lab.org` (rule 14) stays raw :5001 as
an ungated break-glass alias — authentik's proxy-provider API accepts only ONE
`external_host` per provider, so the gated path is the `dockge` domain (rule
5). Issue #102 resolved. Enforcement level: the outpost gate requires a
successful authentik login, but no group-binding is possible via the
bindings API (bindings target apps/flows, never providers) — so ANY
authenticated lab user currently passes the proxy gate; group-gating is
enforced in-app instead (e.g. Vault OIDC roles use `bound_claims`). Details
and the full matrix: [security-auth.md](security-auth.md) §SSO matrix.

**Goal:** authentik proxy SSO in front of Portainer, Dockge, and Prometheus
(`portainer.robotics-lab.org`, `dockge.robotics-lab.org`,
`prometheus.robotics-lab.org`), gated to the `lab-admins` group via a binding
policy. **Note:** Dockge lives at `dockge.robotics-lab.org` (matching its
authentik app slug and launch URL), NOT `docker.robotics-lab.org` — the
latter is a distinct legacy NPM host that must be left alone. Repo side is done (`sso_outpost` service in
`hosts/shannon/docker-compose.yml` — published port **9302**; the `sso_status`
MCP tool; CI probes). Everything below is operator-only (agents must not run
these steps). Design rationale: [security-auth.md](security-auth.md) §SSO
matrix. **Break-glass invariant:** raw ports (9443/5001/9090) stay reachable on
the LAN throughout — never firewall them as part of this work.

1. **Create the outpost instance + service connection + token** (authentik UI
   or API as akadmin):
   - Outposts → Instances → Create: name `Admin Plane Outpost`, type
     **Proxy** — create a **standalone** (local) instance, NOT embedded.
     A standalone instance runs its own `sso_outpost` container (which is
     what `hosts/shannon/docker-compose.yml` starts on port 9302); an
     embedded instance shares the authentik core process and would never
     bind 9302. Note the instance UUID (`f1176d1f-…` on this lab).
   - The standalone instance's service account is created automatically
     (`ak-outpost-<uuid>`); mint its token under Users → that account →
     Tokens → Create (`AK_OUTPOST_TOKEN`). This is the value seeded in
     step 2.
2. **Seed the env file on shannon — ONE copy on the Mac host** (shannon is the
   exception to the D3 dual-copy rule): the canonical `/var/lab/gitops/` path
   does NOT exist on the macOS host — it only exists INSIDE the portainer
   container, via the `~/gateway-stack/gitops:/var/lab/gitops:ro` bind mount
   (`hosts/shannon/controller-compose.yml`). Since Portainer resolves the
   compose's `env_file:` through that mount, the single copy at
   `~/gateway-stack/gitops/shannon-sso-outpost.env` is what the deploy reads:

   ```bash
   printf 'AUTHENTIK_TOKEN=<token>\n' > /tmp/sso-outpost.env
   install -m 600 /tmp/sso-outpost.env \
     ~/gateway-stack/gitops/shannon-sso-outpost.env
   rm -f /tmp/sso-outpost.env
   ```

   No `sudo` needed (labadmin owns the directory). Two gotchas that bit the
   2026-12-22 operator: BSD `install` on macOS rejects `/dev/stdin` as a
   source ("Inappropriate file type or format"), and `sudo install` to
   `/var/lab/gitops/…` fails because the directory doesn't exist on the host.
   `<token>` is the value minted in step 1 — substitute the real token, not
   the literal `<token>`.
3. **Fix the `iss` lockstep BEFORE first start** (the known redirect-loop
   trap from 2026-12-17, same fix as the OpenHands outpost):
   `PATCH /api/v3/outposts/instances/<uuid>/ {"config":{"authentik_host":"https://authentik.robotics-lab.org/"}}`
4. **Promote shannon** — merge to `main`, then the Promote workflow (or
   `scripts/ci-promote.sh shannon <sha>`). Verify from shannon against the
   outpost's Host-agnostic health path, NOT `GET /` (the multi-tenant proxy
   routes by virtual hostname; `GET /` with no Host matches no app and
   returns 400 — that is correct, not a failure):
   `curl -s -o /dev/null -w '%{http_code}\n' http://localhost:9302/outpost.goauthentik.io/ping`
   → 204 (any HTTP reply = outpost proxy live; refused connection =
   container didn't start). To confirm per-app routing, send a Host header:
   `curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: portainer.robotics-lab.org' http://localhost:9302/`
   → 302 to `/outpost.goauthentik.io/start`.
5. **Create the three applications + proxy providers in authentik** (UI is
   fine): for each of portainer / dockge / prometheus — application with the
   exact slug `portainer` / `dockge` / `prometheus` (the `sso_status` tool
   matches on slug), a Proxy provider bound to it, `external_host` = the
   domain, internal host per app: `https://192.168.0.15:9443` (Portainer,
   self-signed — check "Verify upstream" OFF), `http://192.168.0.15:5001`,
   `http://192.168.0.15:9090`; **signing key = `authentik Internal JWT
   Certificate`**; launch URL = the domain. Bind all three providers to the
   Admin Plane Outpost service connection.
6. **Add the access gate** — DONE 2026-12-31, with a correction: authentik
   policy **bindings cannot target proxy providers** (the bindings API
   targets applications and flows only), so a per-provider "lab-admins only"
   binding is not achievable in this authentik version. The outpost gate
   enforces a successful authentik login; **any** authenticated lab user
   passes. Group-gating, where required, must be enforced in-app (Vault does
   this via OIDC-role `bound_claims`) or via an application-level policy
   binding, which does not gate proxy redirects.
7. **Reroute NPM** (GET/PUT-only API, Bearer token; full object required —
   see the NPM 2.15 notes above; do NOT duplicate `server_proxy.conf` into
   `advanced_config`): for each domain's proxy host, change the forward target
   to `192.168.0.15` port `9302`, scheme **http** (the outpost speaks plain
   HTTP; TLS terminates at NPM). Keep websocket upgrade ON (Portainer exec).
   Test before trusting the UI:
   `curl --resolve portainer.robotics-lab.org:443:192.168.0.15 https://portainer.robotics-lab.org/`
   → 302 to `authentik.robotics-lab.org`.
8. **Verify**: MCP `sso_status(app="")` → `all_ok: true` for all three apps
   (app exists, provider bound, external_host matches, signing key, service
   connection, NPM port 9302). Browser: each domain → authentik login as a
   non-lab-admin member → denied; as akadmin → app loads.
9. **Rollback** if anything misbehaves: revert the three NPM PUTs to the raw
   targets (9443/5001/9090 — raw ports were never touched). The
   `sso_outpost` container can stay up harmlessly; delete it only with
   `docker compose` semantics (a promote), never an ad-hoc `docker rm`.

## Upsnap — bring-up + authentik integration (done 2026-12-27)

Upsnap (gateway compose service `upsnap`, PocketBase-based UPS/NIC monitor on
`:8090`, data volume `upsnap_data`) is now fully up: store re-seeded (8
devices + 8 service ports), bootstrap superuser created, MCP tools
`upsnap_devices`/`upsnap_ports`/`upsnap_power_action` verified end-to-end
(wake dispatched + "Wake triggered" in container logs), and the domain is
behind the Admin Plane outpost (wave-2 proxy app, slug `upsnap`, provider
"Upsnap Proxy" pk 56, client_id `KC6UBMH0w1HfysJzxgBtID4xfekjXwPIBLhrO8iL`).
NPM rule 9 → `192.168.0.15:9302`; raw `:8090` remains break-glass (and is
what the MCP tools scrape). Details in [security-auth.md](security-auth.md)
§SSO matrix. Two operational gotchas found the hard way:

* **Zombie-PID leak (fixed in PR #106):** upsnap wraps every ping command in
  `timeout` and its Go supervisor never reaps children, so
  `[timeout] <defunct>` zombies accumulate (~4k/h). The container's pids
  cgroup limit (was 4096) fills in ~30 min and `docker exec` starts failing
  with `fork/exec /bin/sh: resource temporarily unavailable` lab-side. The
  compose now sets `ulimits.nproc` + `deploy.resources.limits.pids` to
  **65536**; verify headroom with
  `docker exec upsnap sh -c 'ls /proc/1/task/1/children | wc -w'` (should
  stay well under the cap; `docker restart upsnap` clears the leak as a
  stopgap).
* **API-created providers need the outpost m2m row:** POSTing
  `/api/v3/providers/proxy/` with `outpost_set` set in 2026.8.2 silently
  does NOT create the `authentik_outposts_outpost_providers` m2m row —
  the outpost then never loads the app (`400 no app for hostname`). PATCH
  of `outpost_set` is also silently ignored. Check with
  `GET /api/v3/providers/proxy/<pk>/` (`outpost_set` must be non-empty);
  if empty, insert the row directly
  (`INSERT INTO authentik_outposts_outpost_providers (outpost_id, provider_id)`
  via `docker exec authentik_postgres psql`) and `docker restart
  core_sso_outpost` to force a config reload. The outpost's own refresh
  interval is 300 s, so a restart is the fast path.

### Upsnap native OIDC (wave 3, done 2026-12-27)

Upsnap's own PocketBase OAuth2 now talks to authentik directly (the wave-2
outpost forward-auth gate remains in front, so users authenticate twice by
design — gate at the edge, then the PB "Log in with authentik (SSO)" button).

- **authentik objects:** application `upsnap-oidc` (slug `upsnap`, pk
  `645346b8-a7c9-48d4-98a9-42a381528c08`) with OAuth2 provider pk **57**
  "Upsnap OIDC". Strict redirect URIs:
  `https://upsnap.robotics-lab.org/api/oauth2-redirect` (+ http variant).
  The wave-2 proxy provider pk 56 "Upsnap Proxy" stays active for the gate.
- **PocketBase side:** the `users` collection oauth2 config (providers[0]:
  name `oidc`, `mappedFields.username=username`, PKCE **on** (`pkce: true`,
  S256 — re-verified live 2027-01-01 against
  `GET /api/collections/users` with a superuser token),
  `https://authentik.robotics-lab.org/application/o/{authorize,token,userinfo}/`)
  was set via the superuser API
  (`PATCH /api/collections/users` with an `oauth2` field). `GET` never
  returns the client secret — if the token exchange ever 400s with
  `invalid_client`, re-read the secret from provider pk 57 and re-PATCH.
- **DNS gotcha (2026-12-27 incident):** PB's server-side token/userinfo
  calls hung and surfaced as "Missing or invalid authentication." because
  `authentik.robotics-lab.org` resolves to the PUBLIC IP (24.130.63.161)
  which does not hairpin into the Colima VM — same split-horizon problem
  `sso_outpost` documents. Fix: `extra_hosts:
  ["authentik.robotics-lab.org:192.168.0.15"]` on the upsnap service
  (PR #110). Verify reachability from inside the container:
  `docker exec upsnap curl -sk -m 8 -o /dev/null -w "%{http_code}\n"
  -X POST https://authentik.robotics-lab.org/application/o/token/ -d
  "grant_type=client_credentials"` — a fast `400` means reachable;
  `000`/hang means the pin is missing or wrong.
- **"No devices added" after login (2026-12-27 gotcha):** Upsnap's
  `devices` collection is rule-gated (`listRule`/`viewRule`:
  `@request.auth.id ?= @collection.permissions.user.id && id ?=
  @collection.permissions.read.id`), so a user with no matching
  `permissions` row sees an empty dashboard even when the store has data.
  The direct-SQL seed (seed_sqlite.py) writes device rows but no
  permissions row and no user password, so an OIDC login can land on the
  seeded user row yet fail password auth. Repairs (all via the PB superuser
  API, credentials in `~/gateway-stack/.env`):
  1. `PATCH /api/collections/users/records/<uid>` with
  `{"password":..., "passwordConfirm":...}` using the
  `UPSNAP_SUPERUSER_PASSWORD` (superuser token from
  `POST /api/collections/_superusers/auth-with-password`) so the seeded
  row (`labadmin@robotics-lab.org`) can authenticate.
  2. `PATCH /api/collections/permissions/records/<pid>` with
  `{"power": [<all device ids>]}` (read was already seeded with all 8) so
  Wake/Shut down buttons work for that user.
  Verify with a normal-user token
  (`POST /api/collections/users/auth-with-password` →
  `GET /api/collections/devices/records` should return 8 items).

## Vault OIDC — reproduction runbook (operator)

Vault authenticates users through its **`jwt` auth method** pointed at an
authentik OAuth2 provider (native OIDC, no outpost proxy for the login
exchange). Design rationale + the full live config are in
[security-auth.md](security-auth.md) §"Vault OIDC"; the client_id/issuer/
redirect contract is also persisted to Vault KV at
`secret/authentik/oidc-vault` for re-seed. Reproduce on rebuild:

1. **authentik app + provider** (UI or API as akadmin):
   - Application slug `vault-oidc`, policy mode `any`.
   - OAuth2 provider: **public client** (no secret), `client_id`
     `sX3EfgNRS1cwvtiCk0SyIx81LL4Q235JQSXC4sXs`, `sub_mode=user_username`,
     `response_mode=form_post`, **signing key = `authentik Internal JWT
     Certificate`** (without it the JWKS endpoint returns `{}` and Vault's
     `jwt` method can't verify the id_token). Redirect URIs (all three):
     `https://vault.robotics-lab.org/v1/auth/oidc/oidc/callback`,
     `https://vault.robotics-lab.org/ui/vault/auth/oidc/oidc/callback`,
     `http://127.0.0.1:8200/v1/auth/oidc/oidc/callback`.
2. **Vault `jwt` method config** (`docker exec` into `core_vault`, root token
   from `/Users/labadmin/gateway-data/vault-unseal-keys.json`):
   `vault write auth/oidc/config issuer=http://192.168.0.15:9002/application/o/vault-oidc/ oidc_client_id=sX3EfgNRS1cwvtiCk0SyIx81LL4Q235JQSXC4sXs oidc_response_mode=form_post oidc_groups_claim=""`
   — the issuer is the **LAN IP** (Vault on the gateway must reach authentik
   without hairpin DNS).
3. **Role `lab-readonly`:**
   `vault write auth/oidc/roles/lab-readonly user_claim=sub groups_claim="" token_policies=default,lab-admins`
   — `groups_claim` MUST be explicitly `""` (an earlier "entitlements claim
   not found" failure came from a stale group claim). **The Vault `jwt` plugin
   retains omitted fields on rewrite** — to clear a field you must send it
   explicitly as empty, not omit it.
4. **Verify at the API level** (the browser postMessage landing can't be
   driven headless, but the exchange is identical):
   `vault login -method=oidc` (interactive) or check a minted token carries
   policies `[default, lab-admins]`. The Vault UI "Login with OIDC" button at
   `https://vault.robotics-lab.org` uses the same path.
5. **Persist the client config to KV** so a re-seed reproduces it:
   `vault kv put secret/authentik/oidc-vault client_id=... client_type=public issuer=... redirect_uris=... response_mode=form_post sub_mode=user_username`
   (done 2026-12-25; read back with `vault kv get secret/authentik/oidc-vault`).

## OpenHands SSO gate (auth, 2026-12-17)

`https://openhands.robotics-lab.org` is fronted by an authentik OIDC proxy outpost (`core_openhands_outpost`, `:9301`, image `ghcr.io/goauthentik/proxy:2026.8.2`). Login: browser → 302 to `https://authentik.robotics-lab.org/application/o/authorize/` (domain form since the 2026-12-17 cutover; formerly the raw IP) → authentik session → callback → outpost session cookie. Full auth-object details (provider pk 7, `issuer_mode: global`, instance UUID, tokens) are in [mcp-auth-model.md](mcp-auth-model.md#2026-12-17-p02--openhands-sso-gate-authentik-oidc-outpost).

**If users hit `ERR_TOO_MANY_REDIRECTS` on the OpenHands host:**

1. `docker logs core_openhands_outpost --since 10m | grep -i issuer` — the known failure mode is `InvalidIssuer` at `token.rs:22`.
2. The 2026.8.2 outpost validates the token's `iss` (which authentik derives from the **Host header of the token-exchange POST**) against its expected issuer. That expected issuer comes from the delivered `oidc_configuration` **and** the server-side instance config `authentik_host` (defaults to `http://localhost:9002/` — the original cause of the redirect loop, fixed 2026-12-17 by PATCHing the instance config to `http://192.168.0.15:9002/`).
3. Sanity-check the three authorities in lockstep: the outpost's `AUTHENTIK_HOST` env, the instance config `authentik_host` (`GET /api/v3/outposts/instances/<uuid>/` on `:9002` with `AUTHENTIK_API_TOKEN`), and the delivered `oidc_configuration.issuer` (request-dependent — `curl -H "Host: 192.168.0.15:9002" http://192.168.0.15:9002/api/v3/outposts/proxy/`).
4. After any fix: `docker restart core_openhands_outpost`, clear browser cookies for the OpenHands host + `192.168.0.15:9002`, retest from a clean tab.
5. If the login page itself never loads, the browser can't reach `AUTHENTIK_HOST` — it must be LAN/public-reachable, not a bridge-internal IP (`172.19.0.1` fails this).

## OpenHands migration shannon → oppy (cutover runbook, 2026-12-21)

**Why:** a shannon GitOps redeploy bounces the whole gateway stack, which took
the lab's remote dev agent down with it. The server moves to oppy
(`hosts/oppy/docker-compose.yml` → `openhands`, project `oppy-stack`, port
3001 on `192.168.0.17`); the SSO outpost (`core_openhands_outpost`) and NPM
routing stay on shannon unchanged. The compose changes are already in git;
the cutover below is operator-only (agents must not run these steps).

**Order matters** — bring oppy up first, cut SSO over, verify, then remove the
shannon server LAST (a promote, not a `docker rm`, so the pegs stay honest).

1. **Seed `oppy.env`** (OpenHands needs `LLM_API_KEY` = derived alias of
   `LITELLM_MASTER_KEY`; it must exist BOTH on oppy and in the portainer
   container on shannon):
   - On oppy: `sudo ./scripts/gitops-env-seed.sh ~/gateway-stack/services/openhands/.env`
     (or pass SRC/DEST explicitly; the file must end up at
     `/var/lab/gitops/oppy.env`, mode 600, readable by labadmin). If no source
     `.env` exists on oppy, create the file with just the
     `LLM_API_KEY=sk-litellm-...` line (value = the derived alias from
     `~/gateway-stack/.env` on shannon — never print it into chat/commits).
   - On shannon: copy the SAME file to the gateway mirror
     `~/gateway-stack/gitops/oppy.env` (byte-identical; it is
     bind-mounted into the portainer container as `/var/lab/gitops:ro`).
     A missing gateway copy fails the oppy deploy at `env file ... not found`.
2. **Retire the dormant `oppy_openhands` container** (project `oppy-web`,
   manual stack — it would collide on `container_name`):
   `cd ~/gateway-stack && docker compose -f web-stack-compose.yml rm -sf openhands`
   (or `docker rm -f oppy_openhands`). Its entry in
   `hosts/oppy/web-stack-compose.yml` stays until the next oppy-web cleanup —
   it no longer runs anywhere, so the file is documentation-only.
3. **Promote oppy** (bring the new service up): Promote workflow (or
   `scripts/ci-promote.sh oppy <sha-of-this-change>`). Verify from shannon:
   `curl -sf http://192.168.0.17:3001` — any HTTP reply (302/401 included)
   means the server is up`; conversations should be empty at this point.
4. **Copy the conversation state** shannon → oppy (do this BEFORE the shannon
   removal; brief agent downtime is fine). Run it FROM shannon, while
   `dev_openhands` is stopped so the SQLite/JWT files are quiescent:
   `docker stop dev_openhands && rsync -a ~/gateway-stack/services/openhands/{state,home,mcpconfig}/ oppy:~/gateway-stack/services/openhands/`
   (settings.json LLM pre-seed, conversations, JWT, microagents,
   config.toml). If oppy's target dirs are owned by a different uid,
   `chown -R` afterwards so the container (runs as root) can write, then
   `docker start dev_openhands` (it stays in service until step 7).
5. **Re-point SSO** — PATCH the authentik "OpenHands Proxy" provider
   (pk 7) internal_host from the colima bridge `172.19.0.1:3001` to
   `http://192.168.0.17:3001`:
   `PATCH /api/v3/providers/proxy/7/ {"name":"OpenHands Proxy","type":"Proxy","internal_host":"http://192.168.0.17:3001",...}`
   (send the full provider object as GET returns it; only internal_host
   changes). No NPM change — `openhands.robotics-lab.org` and
   `hands.robotics-lab.org` still target the outpost at `192.168.0.15:9301`.
6. **Verify end-to-end:** browser → `https://openhands.robotics-lab.org` →
   authentik login → OpenHands loads with the migrated conversation history.
   Restart conversations once; confirm the router is hit via
   `http://192.168.0.15:4000/v1` (oppy's compose points there, not at a local
   litellm).
7. **Remove the shannon server LAST** — merge this change to `main` and
   promote shannon (fleet-wide rule: shannon always promotes last). The
   forced redeploy drops `dev_openhands` and keeps `core_openhands_outpost`
   running (compose `up` semantics; the outpost has no depends_on the server).
   After the deploy, confirm: `docker ps` on shannon shows NO `dev_openhands`,
   `core_openhands_outpost` is up, and the OpenHands host still serves SSO
   end-to-end.
8. **Register the service in UPSNap** so its port is monitored like the rest
   of the fleet: `scripts/upsnap-register-stack.sh` (oppy host, `:3001` row).
9. **Rollback** if the migration goes wrong: revert the provider PATCH
   (internal_host back to `172.19.0.1:3001`) + `scripts/ci-rollback.sh shannon`
   to bring `dev_openhands` back; the oppy service can stay idle (nothing
   points at it) until the next attempt.

**Divergences between the two definitions (intentional):** `LLM_API_BASE` is
`http://192.168.0.15:4000/v1` on oppy (shannon's production router — oppy's
local `litellm` "router" profile is retired, so oppy must NOT `depends_on`
litellm); `LLM_API_KEY` comes from `/var/lab/gitops/oppy.env` (D3) instead of
`shannon.env`; binds use oppy's `/home/labadmin` paths.
