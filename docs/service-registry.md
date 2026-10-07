# Service Registry & Port Mapping

**Last verified against code on 2026-10-01** (oppy re-imaged Windows → Ubuntu and registered as the second vLLM inference node)
<!-- Sources checked: hosts/*/docker-compose.yml, networks/lab-dns-mapping.json -->

The table below consolidates all service ports with exposure classification for Nginx Proxy Manager routing decisions. All external services terminate TLS at the Nginx layer on shannon.local (192.168.0.15). Use subfilter to rewrite internal `http://` references in MinIO Console and Open WebUI responses. Every row here is also registered as a monitored port in Upsnap so it flips offline→online automatically when the host/service comes up — keep both in sync.

| Host | Service | Internal Port | External/Subdomain | Exposure | Purpose | Pipeline Stage |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| fermi.local | MinIO API | 9000 | `minio.robotics-lab.org` | Public (Nginx TLS) | S3-compatible object store (datasets, models, telemetry) | Storage / Feedback sink |
| fermi.local | MinIO Console | 9001 | — | Internal only | Web UI for bucket management; proxied via API subdomain | Storage / Admin |
| fermi.local | MLflow Tracking | 5000 | `mlflow.robotics-lab.org` | Public (Nginx TLS) | Experiment tracking; emits webhook on model version changes | Training → Dispatch trigger |
| fermi.local | FiftyOne Viewer | 5151 | `fiftyone.robotics-lab.org` | Public (Nginx TLS) | Dataset inspection & visualization over NFS | Training / Data curation |
| fermi.local | Model Dispatcher | 5050 | — | Internal only | Webhook listener; hot-reloads Triton + Ollama models and file-drops HF weights for vLLM (operator force-recreate). No proxy rule needed — MLflow webhooks reach it via direct LAN IP or Docker network alias (`fermi:5050`). | Dispatch / Hot-reload |
| spark-902f.local | Open WebUI | 3000 | `spark-admin.robotics-lab.org` | Public (Nginx TLS) | LLM management dashboard via vLLM | Inference UI |
| spark-902f.local | OpenHands Agent | 3001 | — | Internal only (RETIRED) | **RETIRED 2026-10-06** — re-homed to shannon.local as the travel root-admin agent (`dev_openhands` :3001, `openhands.robotics-lab.org`), LLM via the LiteLLM router instead of local vLLM. Spark compose keeps only a retired comment block (commit `b8fcaa5`). | Dev / Tooling |
| spark-902f.local | Model Dispatcher target: vLLM | 8000 | — | Internal only | Standalone NVIDIA vLLM server, OpenAI-compatible API (`/v1/chat/completions`, `/v1/models`) for concurrent streaming LLM inference; multi-model capable via `vllm-entrypoint.sh` (shared KV pool + continuous batching); dispatcher file-drops HF weights into NFS then operator force-recreates (no hot-reload API). See [`scaling-inference-nodes.md`](scaling-inference-nodes.md) for adding a second GPU node. | Inference (LLM) |
| spark-902f.local | vLLM Prometheus metrics | 9005 | — | Internal only | Per-request/token throughput, queue depth, prefix-cache hit rate, KV usage — scraped by Shannon's Prometheus (`:8005` inside the container, published to host `:9005`). Used later for load-aware routing between inference nodes (see [`scaling-inference-nodes.md`](scaling-inference-nodes.md)). | Observability / Routing input |
| spark-902f.local | Triton HTTP API | 9000 | `triton.robotics-lab.org` | Public (Nginx TLS) | Spatial/planner model inference + `/v2/repository/models/{name}/load` hot-reload endpoint — **re-homed off :8000** so vLLM owns that range | Inference (hot-reload) |
| spark-902f.local | Triton gRPC API | 9001 | — | Internal only (TCP stream) | Binary protocol for low-latency inference; **not** proxied through Nginx. Route directly from robot clients via `triton.robotics-lab.org:9001` using a TCP stream proxy or direct IP with port mapping. | Inference / Runtime |
| spark-902f.local | Triton Metrics | 9002 | `triton-metrics.robotics-lab.org` | Public (Nginx TLS) | Prometheus scraping endpoint | Observability |
| spark-902f.local | Vector Shipper | 514 | — | Internal only | Reads telemetry logs and ships to MinIO `telemetry-mcap` bucket. No proxy rule needed; reads local log files over control plane. | Feedback / Telemetry sink |
| shannon.local | Homebridge | 8510 | — | Internal only | HomeKit Accessory Protocol (HAP) bridge for local IoT devices; iOS pairing requires direct LAN access, not proxied through Nginx TLS layer. Port configurable via `HOMEBRIDGE_PORT` env var. | Local IoT / HAP Bridge |
| shannon.local | code-server (Web IDE) | 8443 | `code.robotics-lab.org` | Public (Nginx TLS, **websocket upgrade required**) | Self-hosted VS Code in a container (`dev_code_server`, image `lab-code-server:latest` = linuxserver/code-server + docker CLI). Single agent host for Cline/Roo Code/Continue; mounts `/Users/labadmin/.ssh` (ro) + Colima docker socket + live `gateway-stack` tree. Login password in `~/gateway-stack/.env` (`CODE_SERVER_PASSWORD`). See [`gateway-manual.md`](gateway-manual.md) → Dev Plane. | Dev / Web IDE + Agent |
| shannon.local | Dockge | 5001 | `docker.robotics-lab.org` | Public (Nginx TLS) | Mobile-friendly docker-compose stack manager (`core_dockge`, `louislam/dockge:1`) pointed at `~/gateway-stack` via `DOCKGE_STACKS_DIR`; touch-first Safari UI for starting/stopping stacks on iPad. Complements Portainer at `portainer.robotics-lab.org`. | Dev / Stack management |
| shannon.local | LiteLLM router | 4000 | `llm.robotics-lab.org` | Public (Nginx TLS) | OpenAI-compatible LLM router (`core_litellm`, `ghcr.io/berriai/litellm` @ `sha256:67831417…` = 1.105.0). Single front door fanning out to spark `.163:8000` + oppy `.17:8000` (simple-shuffle + failover); `qwen3.8` balanced, `qwen3.8-long` → spark. Auth via `LITELLM_MASTER_KEY` (in `~/gateway-stack/.env`). **Home of the routing plane** — clients: OpenHands, Open WebUI, code-server vllm-copilot. Config `hosts/shannon/services/litellm/config.yaml`. See [`scaling-inference-nodes.md`](scaling-inference-nodes.md). | Inference routing / LLM front door |
| shannon.local | OpenHands agent | 3001 | `openhands.robotics-lab.org` | Public (Nginx TLS, **websocket upgrade required**) | Autonomous **root-admin** coding agent (`dev_openhands`, `ghcr.io/all-hands-ai/openhands:0.59.0`) — the single web-based ops interface for travel: edits the infra repo, drives the lab MCP toolchain (mounted `agent-tools/mcp.py` + `mcpconfig/config.toml` → `lab_mcp` :9100), and SSHes into spark/fermi/oppy via the mounted maintenance key. LLM via the LiteLLM router (`LLM_API_BASE=http://litellm:4000/v1`, `LLM_NATIVE_TOOL_CALLING=true`). Retired from spark-902f. | Dev / Root-admin agent |
<!-- AirConnect row removed 2026-08-31: legacy-only AirPlay presentation incompatible with iOS 18+/Sequoia clients (upstream #532); see provisioning/ansible roles/gateway removal block. -->

## Platform & Core Services (no proxy rule required today)

Internal-only or already-covered platform services, registered in Upsnap as monitored ports so they appear on the dashboard when each node comes online:

| Host | Service | Port | Exposure | Purpose |
| :--- | :--- | :--- | :--- | :---- |
| shannon.local | Vault | 8200 | Public via `vault.robotics-lab.org` | Durable single-node secrets engine (raft backend on `~/gateway-data/vault` — durable Mac virtiofs, survives VM recreate). **Token TTLs are capped at 30d (720h) server-side and the ceiling cannot be raised via API** — any long-lived token must be renewed via `renew-self`; `lab_mcp` does this in-process (see its row) |
| shannon.local | Portainer CE | 9000 / 9443 | Public via `portainer.robotics-lab.org` | Container cluster controller + Edge endpoint management |
| shannon.local | Authentik Server | 9002 | Public via `authentik.robotics-lab.org` | Identity provider; LDAP Outpost publishes the directory on :389/:6636 for SSSD/ADM clients |
| shannon.local | Nginx Proxy Manager UI | 81 | Direct LAN only (admin) | Proxy rule administration — intentionally not DNS-proxied to itself. **API-token caveat:** NPM signs API tokens with a keypair in its `data` dir (`/data/keys.json` = `~/gateway-data/nginx/data/keys.json` — durable Mac virtiofs); if that store is recreated, every issued token is invalidated — re-issue into `~/gateway-stack/.env` (`NPM_API_TOKEN`) |
| shannon.local | Prometheus | 9090 | Internal only | Scrapes Netdata exporters: fermi `.148:19999`, spark `.163:19999`, oppy `.17:19999`, plus both vLLM engines' `/metrics` on `.163:9005`/`.17:9005` (see `templates/prometheus.yml.j2`) |
| shannon.local | Upsnap | host networking | Local dashboard | Power + service status monitor; WoL broadcast via host net, remote shutdown via mounted maintenance key |
| shannon.local | Lab MCP server (`lab_mcp`) | 9100 | Internal LAN (bearer-token auth) | Canonical Model Context Protocol endpoint exposing Vault/Portainer/authentik/UPSnap/Prometheus as tools — lets agents on any host operate gateway services without SSH. Read-only by default (`MCP_ALLOW_WRITES=0`); see `.claude/skills/lab-services-mcp/SKILL.md`. **Since 2026-10-05:** runs a background thread that `renew-self`s the `VAULT_TOKEN` every 3d (30d lease) so the Vault 30-day TTL cap never expires it; knobs `LAB_MCP_VAULT_TOKEN_RENEW_EVERY` / `LAB_MCP_VAULT_TOKEN_RENEW_LEASE` / `LAB_MCP_VAULT_TOKEN_RENEW=0`. Source: `mcp/mcp_server.py`, deploy: `hosts/shannon/deploy-mcp.sh` |
| fermi.local | PostgreSQL | 5432 | Internal only | MLflow tracking backend (`/volume2/postgres-data`) |
| fermi.local | pgAdmin | 8080→80 | Public via `pgadmin.robotics-lab.org` | DB administration UI |
| fermi.local | MariaDB (NPM DB) | 3306 | Internal only | Nginx Proxy Manager database — cross-node dependency: shannon's proxy container connects here directly |
| fermi.local | Netdata | 19999 | Internal only | NAS telemetry exporter for Prometheus |
| spark-902f.local | vLLM OpenAI API | 8000 | Internal LAN | Local LLM inference engine consumed by Open WebUI / OpenHands / VS Code (`/v1/models`, `/v1/chat/completions`) |
| spark-902f.local | Netdata | 19999 | Internal only | Compute node telemetry exporter for Prometheus |

## Oppy (oppy.local — Ubuntu inference workstation, second vLLM node)

Re-imaged from Windows 11 Pro / Docker Desktop (2026-10-01) to Ubuntu 26.04 (x86_64) and brought up as the lab's **second vLLM inference node** on a single RTX 5090 32 GB. Control plane is now `192.168.0.17` (the old `.108` assignment is stale); the 100 GbE Mellanox data link (`.156`) is verified **up** on the host. Full bring-up: [`hosts/oppy/SETUP.md`](../hosts/oppy/SETUP.md) · multi-node routing design: [`scaling-inference-nodes.md`](scaling-inference-nodes.md).

| Host | Service | Port | Exposure | Purpose |
| :--- | :--- | :--- | :--- | :---- |
| oppy.local | vLLM OpenAI API | 8000 | Internal LAN | Standalone vLLM server on the RTX 5090 (32 GB **discrete** VRAM) — second inference node alongside spark-902f; multi-model via `vllm-entrypoint.sh` (shared KV pool). Context window sized to fit 32 GB (SETUP.md "vLLM sizing") — long-context traffic routes to spark instead |
| oppy.local | vLLM Prometheus metrics | 9005 | Internal only | Per-request/queue/prefix-cache/KV metrics — scraped by Shannon's Prometheus (`vllm` job) for future load-aware routing via the LiteLLM router |
| oppy.local | LiteLLM router (opt-in, profile `router`) | 4000 | Internal LAN | Final-design entry point: OpenAI-compatible router fanning out to spark-902f:8000 + oppy:8000 (failover; `qwen3.8` balanced, `qwen3.8-long` → GB10 only). **Retired 2026-10-06 — the router's production home is now shannon.local** (`core_litellm` :4000, `llm.robotics-lab.org`); keep this profile only as a bring-up fallback |
| oppy.local | vLLM A2000 engine (opt-in, profile `a2000`) | 8001 | Internal LAN | Optional second engine on the RTX A2000 12 GB (smaller models / embeddings) |
| oppy.local | OpenSSH Server | 22 | Break-glass key auth only | `labadmin` admin parity with Linux nodes (Ubuntu; `hosts/oppy/setup.sh`) |
| oppy.local | Netdata | 19999 | Internal only | Compute node telemetry exporter for Prometheus (`oppy` job at `.17:19999`) |
| oppy.local | Portainer Edge agent | outbound-only | Registers to shannon's Portainer CE as `oppy-edge-node-01` | Remote container management of the compose stack |