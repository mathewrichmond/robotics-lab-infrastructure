# Proxy Mapping & Nginx Routing Guide

This document details how all lab services are routed through the Shannon gateway's
Nginx Proxy Manager instance, including which ports require proxy rules and which
run internal-only.

## Architecture Overview

```mermaid
flowchart TB
    subgraph "Internet"
        A[Browser / Robot Client] --> B[Nginx Proxy Manager<br/>shannon.local:80/443]
    end
    subgraph "TLS Termination Layer (Shannon)"
        B -- TLS/Wildcard cert *.lab.yourdomain.com --> C{Routing Decision}
    end
    subgraph "Internal Services"
        C -- HTTP proxy --> D[Fermi NAS Services<br/>192.168.0.148]
        C -- TCP stream proxy --> E[Spark Triton gRPC<br/>192.168.0.163:9001]
    end
    subgraph "Internal-Only (No Proxy)"
        F[Model Dispatcher :5050]
        G[Vector Shipper :514]
        H[Triton gRPC :9001<br/>direct TCP stream]
    end

    style B fill:#3b82f6,color:#fff
    style D fill:#10b981,color:#fff
    style F fill:#ef4444,color:#fff
```

## Proxy Routing Table

| Service | Host IP | Port | Subdomain | Proxy Type | Notes |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Nginx Proxy Manager | 192.168.0.15 | 80/443 | `*.lab.yourdomain.com` | — (edge) | TLS termination, wildcard cert via DNS-01 challenge |
| MinIO API | 192.168.0.148 | 9000 | `minio.robotics-lab.org` | HTTP proxy | Use subfilter to rewrite internal URLs in Console UI |
| MLflow Tracking | 192.168.0.148 | 5000 | `mlflow.robotics-lab.org` | HTTP proxy | Webhooks must reach dispatcher directly (not proxied) |
| FiftyOne Viewer | 192.168.0.148 | 5151 | `fiftyone.robotics-lab.org` | HTTP proxy | Read-only NFS mount of dataset library |
| Open Web UI | 192.168.0.163 | 3000 | `spark-admin.robotics-lab.org` | HTTP proxy | Routes LLM API calls to vLLM via the internal Docker network |
| Triton HTTP/Metrics | 192.168.0.163 | 9000/9002 | `triton.robotics-lab.org`<br>`triton-metrics.robotics-lab.org` | HTTP proxy | Port 9000 = inference API + model control; port 9002 = Prometheus metrics — **re-homed off :8000/:8002** so the standalone vLLM server owns that range |
| vLLM (OpenAI API) | 192.168.0.163 | 8000 | `vllm.robotics-lab.org` *(new)* | HTTP proxy | OpenAI-compatible `/v1/chat/completions`, `/v1/models`; concurrent streaming for Cline/OpenHands/VS Code — **owns :8000 after Triton re-home**; metrics on 9005 (internal, Prometheus scrape only) |
| vLLM (OpenAI API) — oppy (2nd node) | 192.168.0.17 | 8000 | — (internal) | HTTP proxy | Second inference node (RTX 5090 32 GB). Normally reached by the LiteLLM router over LAN, not via Nginx — add a rule only if clients off-LAN need direct access; metrics on 9005 (Prometheus only) |
| LiteLLM router (final design) | 192.168.0.17 | 4000 | `router.robotics-lab.org` *(planned)* | HTTP proxy | OpenAI-compatible entry point fanning out to spark `.163:8000` + oppy `.17:8000` (load-balance + failover; `qwen3.8-long` → GB10 only). Currently opt-in compose profile `router` on oppy; planned move to shannon.local for production resiliency — see [`docs/scaling-inference-nodes.md`](scaling-inference-nodes.md) |
| Authentik | 192.168.0.15 | 9000 | `authentik.robotics-lab.org` | HTTP proxy | SSO login portal, backed by local PostgreSQL |
| Vault | 192.168.0.15 | 8200 | `vault.robotics-lab.org` | HTTP proxy | KV secret store, requires token auth after initial setup |
| code-server (Web IDE) | 192.168.0.15 | 8443 | `code.robotics-lab.org` | HTTP proxy | Self-hosted VS Code + agent extensions — **must enable Websockets Support in NPM** (VS Code relies on persistent WebSocket streams; `allow_websocket_upgrade=true`) |
| Dockge (stack UI) | 192.168.0.15 | 5001 | `docker.robotics-lab.org` | HTTP proxy | Mobile-friendly compose stack manager (iPad PWA); Portainer stays at `portainer.robotics-lab.org` (9443) |

## Internal-Only Services (No Proxy Rule Needed)

These services are **not** exposed through Nginx and must be accessed directly via
LAN IP or Docker network aliases. This is a deliberate security decision — they
handle sensitive operations that should never traverse the public TLS boundary.

| Service | Host IP | Port | Why Internal-Only |
| :--- | :--- | :--- | :--- |
| **Model Dispatcher** | 192.168.0.148 | 5050 | Receives MLflow webhooks; hot-reloads Triton/Ollama models. Exposed only on Fermi's Docker network (`fermi:5050`) so MLflow can POST webhook events without going through the proxy layer. |
| **Vector Telemetry Shipper** | 192.168.0.163 | 514 | Reads local log files from `/var/log/telemetry/` and pushes to MinIO S3 over the control plane. No inbound traffic needed — it's a unidirectional shipper, not a server. |
| **Triton gRPC API** | 192.168.0.163 | 9001 | Binary protocol for low-latency robot inference calls — **re-homed off :8001**. Use Nginx TCP stream proxy (not HTTP layer 7) if remote access is needed: `stream { upstream triton_grpc { server 192.168.0.163:9001; } }` with a separate listener on port 9001 or an alternate external port. |
| **Homebridge (HAP)** | 192.168.0.15 | 8510 | HomeKit Accessory Protocol bridge for local IoT devices. iOS pairing requires direct LAN access — the HAP discovery and pairing protocol doesn't work through Nginx HTTP proxying. Port is configurable via `HOMEBRIDGE_PORT` env var (default: 8510). |

## Nginx Configuration Notes

### Wildcard TLS Certificate
- All subdomains use `*.lab.yourdomain.com` — provisioned via ACME DNS-01 challenge
  against the public domain registrar's API (no HTTP-01 port exposure needed)
- Certificates are managed automatically by Nginx Proxy Manager; no manual renewal required

### Subfilter for Internal URL Rewriting
Services like MinIO Console and Open WebUI generate internal `http://` references
in their HTML/JS responses. Add these subfilter rules to the proxy configuration:

```nginx
proxy_set_header Host $host;
sub_filter 'http://' 'https://';
sub_filter_types application/javascript text/html text/css;
sub_filter_once off;
```

### WebSocket Support (OpenHands, Open WebUI)
Services that use WebSockets for real-time updates need these headers:

```nginx
proxy_http_version 1.1;
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection "upgrade";
```

## Dual-NIC Routing (Spark)

Spark's DGX Spark uses two network interfaces — ensure Nginx routes traffic to the
correct one based on service type:

| Interface | IP | Services Routed Here | Reason |
| :--- | :--- | :--- | :--- |
| 2.5GbE Control NIC | `192.168.0.163` | Open WebUI (3000), OpenHands (3001) | API/management traffic, lower bandwidth needs |
| SFP/10GbE Data NIC | `192.168.0.165` | NFS dataset mounts only | Bulk data transfers via kernel-level mounts, not proxied through Nginx |

The 10GbE interface does **not** need Nginx proxy rules — Docker containers using
the `lab_network_10g` bridge network mount NFS volumes directly at the OS level.
Nginx traffic to Spark services should always target `.163`.