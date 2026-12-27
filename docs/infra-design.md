# **Infrastructure Design**

<!-- Last verified against code on 2026-07-26 -->
<!-- Sources checked: hosts/*/docker-compose.yml, provisioning/ansible/group_vars/*.yml -->

This document provides a high-level architectural overview of the robotics-lab-infrastructure. Detailed operational and configuration specifics have been split into modular documents for focused maintenance — each section below links to its canonical source.

---

## Architecture Summary

The lab operates as a **four-node infrastructure** with dedicated roles per physical node:

| Node | Hardware | Role | Key Services |
| :--- | :--- | :--- | :--- |
| **shannon.local** (192.168.0.15) | Mac Mini Intel i3 | Gateway / Identity / Secrets / **Agent Ops** | Nginx Proxy Manager, HashiCorp Vault, Authentik SSO/LDAP, Prometheus, Portainer CE + GitOps, **LiteLLM router `:4000`, OpenHands SSO outpost `:9301`**, Dockge, lab_mcp |
| **fermi.local** (192.168.0.148) | Asustor AS5404T NAS | Storage / Training | MinIO S3, MLflow Tracking, FiftyOne Viewer, Model Dispatcher, PostgreSQL |
| **spark-902f.local** (192.168.0.163/.165) | NVIDIA DGX Spark | Inference / Compute | vLLM (+ LMCache), Triton (opt-in), Open WebUI, Vector Shipper, Netdata *(OpenHands retired here 2026-10-06)* |
| **oppy.local** (192.168.0.17/.156) | Ubuntu workstation, RTX 5090 | Inference / Agent Ops | vLLM (+ LMCache), **OpenHands agent `:3001`** (re-homed shannon → oppy 2026-12-21; SSO outpost stays on shannon `:9301`) |

The lab operates a continuous training → serving → execution → feedback loop across Fermi (training/storage), Spark + oppy (inference/compute), and shannon (gateway/agent ops). See [Pipeline Diagram](pipeline-diagram.md) for the full flow.

---

## Modular Documentation Index

### Network & Topology
- **[Network Design](network-design.md)** — Physical node registry, subnet structure (control `192.168.0.0/24` vs data `192.168.10.0/24`), dual-NIC topology for Spark's SFP+/10GbE data path
- **[Storage Architecture](storage-architecture.md)** — Volume mapping table with CoW status, NFS mount specifications, Btrfs safety settings

### Services & Security
- **[Service Registry & Port Mapping](service-registry.md)** — Consolidated service port table with Exposure column (public/internal-only) for Nginx Proxy Manager routing decisions
- **[Security & Authentication](security-auth.md)** — Reverse proxy architecture, automated certificate management (DNS-01), Authentik/LDAP integration across all nodes

### Pipeline & Development
- **[Closed-Loop AI Pipeline](pipeline-diagram.md)** — Mermaid diagram of the training → serving → execution → feedback loop with webhook-driven model hot-reload
- **[Gateway Operational Manual](gateway-manual.md)** — Step-by-step operational procedures for shannon.local (Colima, Vault unsealing, Docker stack lifecycle)

### Agent Knowledge & Automation
- **[Skills index](../.claude/skills/README.md)** — `.claude/skills/` is the single source of truth for agent knowledge (all three interfaces — VS Code/Copilot, OpenHands, Open WebUI — read it from the repo). Start with `lab-dev-workflow` (the full dev loop incl. promote + verify), then `lab-services-mcp` for MCP access.
- **[OpenHands microagent](../hosts/oppy/services/openhands/mcpconfig/microagents/lab-ops.md)** — Always-active context for the OpenHands lab-ops agent (runs on oppy since 2026-12-21). Not live from the repo; sync to `~/gateway-stack/services/openhands/mcpconfig/microagents/` on oppy after edits.
- **[MCP server & README](../mcp/README.md)** — The lab-mcp endpoint (`http://shannon.local:9100/mcp`), tool inventory, and role/tier model behind all skills.
- **[CI/CD & deployment contract](ci-dag-deployment.md)** — Peg model v2: merges deploy nothing; promotes ship changes; probes verify.

### Infrastructure as Code Reference
- **Ansible Playbooks** (`provisioning/ansible/playbook.yml`) — Orchestrates gateway + compute + storage groups via roles
- **Group Variables** (`provisioning/ansible/group_vars/*.yml`) — Canonical source for fermi_directories (7 entries with CoW flags), colima resource limits, gateway directory ledger
- **Jinja2 Templates** (`provisioning/ansible/templates/`) — nfs-exports.j2, vector.toml.j2, sssd.conf.j2, vault.hcl.j2, env.j2

---

## Quick Reference: Key Design Decisions

1. **Dual-NIC separation on Spark**: 2.5GbE control plane (192.168.0.163) handles SSH/API/Orchestration; SFP+/10GbE data path (192.168.0.165) carries all container-to-NFS traffic via the `lab_network_10g` Docker bridge with tuned kernel options (`rsize=1M`, `wsize=1M`, `noatime`).

2. **Colima bridged networking**: shannon.local runs Colima with `--network-mode bridged --network-interface en0` so all gateway services are directly reachable at 192.168.0.15 without port forwarding, and to support Wake-on-LAN broadcast traffic. See [gateway-manual.md](gateway-manual.md) for details.

3. **Btrfs CoW policy on fermi**: SSD volumes (`/volume2/` — docker-stacks/ml-storage, postgres-data) have CoW disabled (`+C`) for database performance; HDD volumes (`/volume1/`) have CoW enabled for data integrity. See [storage-architecture.md](storage-architecture.md).

4. **Webhook-driven model hot-reload**: MLflow emits `model_version_alias.created` webhooks to the Model Dispatcher (port 5050), which writes Triton layouts to `/volume1/model-mgr/weights:/models` and calls the Triton HTTP API `/v2/repository/models/{name}/load`. See [pipeline-diagram.md](pipeline-diagram.md).

5. **NFS all_squash policy**: All fermi NFS exports use `all_squash→labadmin(1000:1000)`, so client-side UIDs don't need to match — the export maps all requests to a single standardized user identifier for file permission consistency across nodes.
