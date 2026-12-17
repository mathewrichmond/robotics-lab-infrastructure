# Remote-ops / Travel Runbook (shannon gateway)

**Audience:** operating the lab from anywhere (phone/laptop over the internet) while the Mac gateway (`shannon.local`, `192.168.0.15`) is unattended.
**Last updated:** 2026-10-07. Companion to [`service-registry.md`](service-registry.md), [`gateway-manual.md`](gateway-manual.md), [`gateway-stack-recovery-plan.md`](gateway-stack-recovery-plan.md).

## TL;DR — the single interface

Everything routes through Nginx Proxy Manager (`*.robotics-lab.org` → shannon). The one place you go to do real work is:

| What | Host | Notes |
| :--- | :--- | :--- |
| **OpenHands root-admin agent** | `https://openhands.robotics-lab.org` | The single ops interface: an LLM agent that edits the infra repo, drives the lab MCP toolchain, and SSHes into spark/fermi/oppy. Also available as `hands.robotics-lab.org` (re-pointed to the same target). |
| LiteLLM router | `https://llm.robotics-lab.org` → `:4000` | OpenAI-compatible front door to qwen3.8 on spark+oppy. |
| Web IDE (code-server) | `https://code.robotics-lab.org` → `:8443` | VS Code; vllm-copilot offers `qwen3.8-router` (via the router). Login pw = `CODE_SERVER_PASSWORD` in `~/gateway-stack/.env`. |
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
| lab_mcp **break-glass** admin token | `~/gateway-stack/.env` (`MCP_AUTH_TOKEN`, first entry) |
| `AUTHENTIK_API_TOKEN` (90-day API-intent token, valid to 2027-03-17) | `~/gateway-stack/.env` |
| `VAULT_TOKEN` (30-day lab_mcp token; self-renews, but re-mint on 403) | `~/gateway-stack/.env` |
| Vault root token (re-minting source; unseal-key file, chmod 600) | `/Users/labadmin/gateway-data/vault-unseal-keys.json` |
| `akadmin` password (reset 2026-12-17, stored out-of-band) | Vault `secret/authentik-admin` (via `vault_read_secret`) |
| GitHub PAT (NOT embedded in the clone's remote URL — pass it explicitly) | `/Users/labadmin/tmp-ops/pt-github-token.txt` |
| OpenHands pre-seed (LLM fields) | `~/gateway-stack/services/openhands/state/.openhands/settings.json` |

**Shannon repo clone gotcha (2026-12-17):** `git pull` on `/Users/labadmin/robotics-lab-infrastructure` fails — the remote URL is plain HTTPS with no embedded credential. Update with: `git fetch "https://oauth2:$(cat /Users/labadmin/tmp-ops/pt-github-token.txt)@github.com/mathewrichmond/robotics-lab-infrastructure.git" main && git merge --ff-only FETCH_HEAD`.

## Driving the lab without SSH (lab_mcp)

`lab_mcp` (`192.168.0.15:9100/mcp`) exposes Vault/Portainer/authentik/UPSnap/Prometheus/NPM as read-only MCP tools. From OpenHands (or any host) use the mounted helper:

```bash
python3 mcp.py list                                      # 27 tools
python3 mcp.py gitops_workflow '{"id":10}'               # spark workflow status
python3 mcp.py promql_query '{"promql":"count(up)"}'     # scrape target health
python3 mcp.py portainer_containers '{"endpoint_id":4}'  # containers on spark
```
Auth: the `lab-mcp` OpenHands service bearer token (admin tier; read-only — writes are off by default, `MCP_ALLOW_WRITES=0`). GitOps deploys flow through Portainer → the workflows, not through this token.

> **2026-12-17 incident (access unification P0):** the previous admin MCP token was **leaked publicly** — OpenHands' unauthenticated `GET /api/settings` echoed the MCP `api_key` (the token was mounted into every agent session and registered as an SHTTP server). The token was rotated on 2026-12-17 (old value now 401s), OpenHands re-pointed at a **dedicated service token** (separate from the break-glass admin token in `.env`), and all consumer files updated (`agent-tools/mcp-token`, `mcpconfig/config.toml`, `home/config.toml`, `state/settings.json`). Closing the leak vector (authentik OIDC login gate in front of OpenHands) is P0.2.

## Pushing code to the nodes

GitOps: merge to `main` in `robotics-lab-infrastructure` → Portainer source id=2 (60s poll) → per-host workflows (spark=10, oppy=11, fermi=12, selftest=8). **Secrets must travel via `env_file:`** — GitOps edge-deploy compose interpolation does *not* see `${LITELLM_MASTER_KEY}` from Portainer's env (verified). Per-host env files live at `/var/lab/gitops/<host>.env` on the node **and** byte-identical `~/gateway-stack/gitops/<host>.env` on the Mac.

## GitOps deploys via OpenHands (agent loop)

The OpenHands agent *is* a GitOps deploy vehicle: it edits the repo, pushes to `main`, and the Portainer pipeline does the rest. Verified end-to-end 2026-10-07 (agent commit+push marker `fac7fbb`; spark orphan cleanup the same day).

**The loop:**
1. **Edit** — the infra repo is mounted read-write in the sandbox at `/home/user/lab-repo` (live virtiofs bind of the Mac clone). Target files: `hosts/spark-902f/docker-compose.yml`, `hosts/oppy/docker-compose.yml`, `hosts/fermi/docker-compose.yml` (+ `agent-compose.yml`, per-service `env_file:` targets).
2. **Commit + push** — `git -C /home/user/lab-repo commit -am "…" && git push origin main`. Credentials: repo-local helper (`/home/user/lab-repo/.git/gw-credentials`, PAT) + identity from OpenHands settings (`git_user_name` / `git_user_email`).
3. **Deploy** — nothing to trigger: Portainer source id=2 (`lab-infra`, 60 s poll of `main`) → per-host workflow (spark=10, oppy=11, fermi=12) applies the compose on the edge agent.
4. **Verify** — `mcp.py gitops_workflows` (the touched workflow shows `source/artifact/target: healthy` and an advanced `lastSyncDate`) + `mcp.py portainer_containers '{"endpoint_id":4}'` (4=spark, 5=fermi, 6=oppy) to confirm the container set on the host.

**Gotchas:**
- Removing a service from a host compose → the workflow's `up` stops+removes its container. Dynamically-spawned containers (OpenHands runtime sandboxes, ad-hoc `docker run`s) are NOT compose services — remove those over the mounted ssh key instead (`ssh -o BatchMode=yes spark-labadmin 'docker rm …'`).
- `fermi-stack` (workflow 12) was reporting `target: error` as of 2026-10-07 — check `mcp.py gitops_workflow '{"id":12}'` before relying on a fermi deploy.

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
| Escape hatch | `lab_http_get` | any JSON endpoint on the lab LAN |

**Writes are gated by design:** `portainer_container_action` (start/stop/restart/remove), `vault_write_secret`, and `upsnap_power_action` need an `mcp-operator`/`mcp-admin` role **and** server-side `MCP_ALLOW_WRITES=1` **and** `confirm:true`. The mounted admin token is the read-only default: monitoring + debugging + GitOps deploys work out of the box, while destructive host actions are deliberately blocked. Enabling writes = flip `MCP_ALLOW_WRITES` in `~/gateway-stack/.env` and recreate `lab_mcp` — a deliberate decision, not an accident.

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

- **Two model names are by design:** `qwen3.8` (shuffled across spark+oppy) and `qwen3.8-long` (pinned to spark for long context). Same base model; day-to-day clients only need `qwen3.8`.
- **Cap `max_tokens` client-side (≈8192).** `/v1/models` advertises `max_output_tokens: 262144` (= the whole context budget). Extensions that auto-fill "max tokens" from the model list send it as `max_tokens`, and vLLM then rejects **every** chat call with 400 `ContextWindowExceeded` (prompt + 262144 > 262144). Symptom: model list works, all chats error (observed 2026-10-06 on the laptop VS Code).
- `GET /key/info` / `/user/daily/activity` return 500 without a LiteLLM database — only matters for clients that validate keys over those admin endpoints; chat/completions is unaffected.
- Short probes: `max_tokens:200` + `"reasoning_effort":"low"` (qwen3.8 emits `reasoning_content` before `content`).

## After any gateway recovery

1. `df -h /System/Volumes/Data` — confirm headroom.
2. `docker ps` — 18 containers up (18 = full stack).
3. Router: `curl :4000/v1/chat/completions` with `LITELLM_MASTER_KEY`, `model:qwen3.8`, `max_tokens:200`, `reasoning_effort:low` → expect `content:"…ROUTER-OK"`.
4. OpenHands: `curl :3001/api/settings` → `llm_model=openai/qwen3.8`; if empty, re-POST the 3 LLM fields (env vars are the durable fallback).
5. lab_mcp: if `gitops_*` tools 401, `docker compose up -d --force-recreate lab_mcp`.
