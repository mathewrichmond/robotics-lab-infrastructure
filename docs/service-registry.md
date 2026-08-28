# Service Registry & Port Mapping

**Last verified against code on 2026-07-26**
<!-- Sources checked: hosts/fermi/docker-compose.yml, hosts/spark-902f/docker-compose.yml -->

The table below consolidates all service ports with exposure classification for Nginx Proxy Manager routing decisions. All external services terminate TLS at the Nginx layer on shannon.local (192.168.0.15). Use subfilter to rewrite internal `http://` references in MinIO Console and Open WebUI responses.

| Host | Service | Internal Port | External/Subdomain | Exposure | Purpose | Pipeline Stage |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| fermi.local | MinIO API | 9000 | `minio.robotics-lab.org` | Public (Nginx TLS) | S3-compatible object store (datasets, models, telemetry) | Storage / Feedback sink |
| fermi.local | MinIO Console | 9001 | — | Internal only | Web UI for bucket management; proxied via API subdomain | Storage / Admin |
| fermi.local | MLflow Tracking | 5000 | `mlflow.robotics-lab.org` | Public (Nginx TLS) | Experiment tracking; emits webhook on model version changes | Training → Dispatch trigger |
| fermi.local | FiftyOne Viewer | 5151 | `fiftyone.robotics-lab.org` | Public (Nginx TLS) | Dataset inspection & visualization over NFS | Training / Data curation |
| fermi.local | Model Dispatcher | 5050 | — | Internal only | Webhook listener; hot-reloads Triton + Ollama models. No proxy rule needed — MLflow webhooks reach it via direct LAN IP or Docker network alias (`fermi:5050`). | Dispatch / Hot-reload |
| spark-902f.local | Open WebUI | 3000 | `spark-admin.gateway.lab` | Public (Nginx TLS) | LLM management dashboard via Ollama | Inference UI |
| spark-902f.local | OpenHands Agent | 3001 | — | Internal only | Autonomous coding agent runtime; routes LLM calls through local Ollama engine | Dev / Tooling |
| spark-902f.local | Triton HTTP API | 8000 | `triton.robotics-lab.org` | Public (Nginx TLS) | Spatial/planner model inference + `/v2/repository/models/{name}/load` hot-reload endpoint | Inference (hot-reload) |
| spark-902f.local | Triton gRPC API | 8001 | — | Internal only (TCP stream) | Binary protocol for low-latency inference; **not** proxied through Nginx. Route directly from robot clients via `triton.robotics-lab.org:8001` using a TCP stream proxy or direct IP with port mapping. | Inference / Runtime |
| spark-902f.local | Triton Metrics | 8002 | `triton-metrics.robotics-lab.org` | Public (Nginx TLS) | Prometheus scraping endpoint | Observability |
| spark-902f.local | Vector Shipper | 514 | — | Internal only | Reads telemetry logs and ships to MinIO `telemetry-mcap` bucket. No proxy rule needed; reads local log files over control plane. | Feedback / Telemetry sink |
| shannon.local | Homebridge | 8510 | — | Internal only | HomeKit Accessory Protocol (HAP) bridge for local IoT devices; iOS pairing requires direct LAN access, not proxied through Nginx TLS layer. Port configurable via `HOMEBRIDGE_PORT` env var. | Local IoT / HAP Bridge |
| shannon.local | AirConnect | host networking (UDP 5353 mDNS + dynamic RTSP/RTP) | — | Internal only | AirPlay → UPnP/Sonos & Chromecast audio bridge for lab speakers; discovery is mDNS broadcast and streaming uses ephemeral LAN ports so it cannot traverse the Nginx TLS layer. Runs with host networking like Upsnap — no fixed published port to route. | Local Audio / AirPlay Bridge |