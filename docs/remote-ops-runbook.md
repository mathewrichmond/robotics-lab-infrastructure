# Remote-ops / Travel Runbook (shannon gateway)

**Audience:** operating the lab from anywhere (phone/laptop over the internet) while the Mac gateway (`shannon.local`, `192.168.0.15`) is unattended.
**Last updated:** 2026-10-06. Companion to [`service-registry.md`](service-registry.md), [`gateway-manual.md`](gateway-manual.md), [`gateway-stack-recovery-plan.md`](gateway-stack-recovery-plan.md).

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
| lab_mcp admin bearer token | `~/gateway-stack/services/openhands/agent-tools/mcp-token` |
| GitHub PAT (embedded in remote URL) | `/Users/labadmin/tmp-ops/pt-github-token.txt` |
| OpenHands pre-seed (LLM fields) | `~/gateway-stack/services/openhands/state/.openhands/settings.json` |

## Driving the lab without SSH (lab_mcp)

`lab_mcp` (`192.168.0.15:9100/mcp`) exposes Vault/Portainer/authentik/UPSnap/Prometheus/NPM as read-only MCP tools. From OpenHands (or any host) use the mounted helper:

```bash
python3 mcp.py list                                   # 25 tools
python3 mcp.py gitops_workflow '{"id":10}'            # spark workflow status
python3 mcp.py promql_query '{"promql":"count(up)"}'  # scrape target health
python3 mcp.py portainer_containers '{"endpointId":4}'# containers on spark
```
Auth: the `lab-mcp` admin bearer token (read-only; writes are off by default, `MCP_ALLOW_WRITES=0`). GitOps deploys flow through Portainer → the workflows, not through this token.

## Pushing code to the nodes

GitOps: merge to `main` in `robotics-lab-infrastructure` → Portainer source id=2 (60s poll) → per-host workflows (spark=10, oppy=11, fermi=12, selftest=8). **Secrets must travel via `env_file:`** — GitOps edge-deploy compose interpolation does *not* see `${LITELLM_MASTER_KEY}` from Portainer's env (verified). Per-host env files live at `/var/lab/gitops/<host>.env` on the node **and** byte-identical `~/gateway-stack/gitops/<host>.env` on the Mac.

## APFS-disk watch (the recurring incident)

The Colima **datadisk is a sparse file on the Mac's APFS volume. When APFS runs out of space, the ext4 journal aborts and the whole gateway stack (in the VM) dies.** This has happened **3× in ~24h** (see `memories/repo/apfs-full-datadisk-incident-2026-10-06.md`).

**Durable fix already applied:** Docker-Desktop remnants freed (~6.6G) → APFS has ~11Gi headroom. **Do not let it drop back below ~5Gi.**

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
 'umount /var/lib/{docker,containerd,rancher,cni,ramalama}; umount /mnt/lima-colima' \
 'e2fsck -f -y /dev/vdb1; echo RC=$?' \
 'mount /dev/vdb1 /mnt/lima-colima; for d in docker containerd rancher cni ramalama; do mount --bind /mnt/lima-colima/$d /var/lib/$d; done' \
 'systemctl start containerd; systemctl start docker' | colima ssh sudo tee /tmp/f.sh
colima ssh sudo sh /tmp/f.sh
# then: docker builder prune -f && fstrim, docker compose up -d, verify :4000 ROUTER-OK
```
Gotchas: `colima ssh` swallows multi-line/flags (use the `printf|tee` pattern); `rm -rf` of a bind-mount point fails busy (use `find -mindepth 1 -delete`); recreating the portainer container rotates the lab_mcp cached JWT (401s) → force-recreate `lab_mcp`.

## Recommended: an automated APFS-space guard (turnkey)

Install on the Mac so the next full-disk event can't take the stack down silently. A launchd job that prunes build cache + fstrims on a schedule and logs a warning when free space dips:

`/Users/labadmin/Library/LaunchAgents/com.lab.diskguard.plist` → runs `/Users/labadmin/gateway-stack/scripts/diskguard.sh` every 30 min. The script (create it):
```bash
#!/bin/sh
# Prune docker build cache + fstrim the colima datadisk; warn if APFS is tight.
export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"
docker builder prune -f >/dev/null 2>&1
colima ssh sudo sh -c 'fstrim /mnt/lima-colima' >/dev/null 2>&1
free_kb=$(df -k /System/Volumes/Data | awk 'NR==2{print $4}')
if [ "$free_kb" -lt $((5*1024*1024)) ]; then
  echo "$(date) DISK GUARD: APFS free ${free_kb}KB (<5Gi) — prune+trim ran; consider freeing more." >> ~/gateway-stack/logs/diskguard.log
fi
```
> Note: `colima ssh sudo …` in a launchd context needs the colima VM already up; keep this job tolerant of a down VM (it just skips). For a hard guarantee, add a Prometheus `node_filesystem_avail_bytes` alert on the Mac (needs a node_exporter) or an UPSNap dashboard tile.

## After any gateway recovery

1. `df -h /System/Volumes/Data` — confirm headroom.
2. `docker ps` — 18 containers up (18 = full stack).
3. Router: `curl :4000/v1/chat/completions` with `LITELLM_MASTER_KEY`, `model:qwen3.8`, `max_tokens:200`, `reasoning_effort:low` → expect `content:"…ROUTER-OK"`.
4. OpenHands: `curl :3001/api/settings` → `llm_model=openai/qwen3.8`; if empty, re-POST the 3 LLM fields (env vars are the durable fallback).
5. lab_mcp: if `gitops_*` tools 401, `docker compose up -d --force-recreate lab_mcp`.
