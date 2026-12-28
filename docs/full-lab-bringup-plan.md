# Full Lab Bringup Plan & Progress Tracker

## Status: HISTORICAL — point-in-time bringup tracker (Phase 0 era)  
**Last Updated:** 2026-08-10 (content); 2026-12 cleanup of retired services  
**Goal:** Get all services running and integrated across ALL nodes so you can start ML research instead of infrastructure work.

> **HISTORICAL DOCUMENT (superseded).** This tracker was written during bringup (Phase 0, 2026-08). Every node has since been deployed and is managed through the GitOps/promote pipeline — the "Not yet deployed" statuses below are obsolete. For the **current** truth use: `docs/service-registry.md` (where everything runs now), `docs/proxy-mapping.md` (routing), `docs/remote-ops-runbook.md` (ops), `docs/ci-dag-deployment.md` (deploy contract). Key deltas since this doc was written: **Ollama is retired** (GGUF serving is gone; LLM serving = vLLM on spark + oppy behind the LiteLLM router `llm.robotics-lab.org` :4000; Triton is an opt-in profile on spark); **OpenHands moved spark → shannon → oppy** (now `dev_openhands` on oppy, :3001); `router.robotics-lab.org` became `llm.robotics-lab.org`. Keep this file for the original architecture rationale only.

---

## Architecture Overview

| Node | Hostname | IP | Role | OS | Services Currently Running |
|------|----------|-----|------|-----|---------------------------|
| **shannon.local** | 192.168.0.15 | Gateway / Identity / Secrets | macOS / Colima Runtime | ✅ Portainer, NPM Proxy, Prometheus (Vault recovering) | [Recovery Plan](./gateway-stack-recovery-plan.md) |
| **fermi.local** | 192.168.0.148 | Storage / Training NAS | Asustor ADM Linux | ✅ Deployed (GitOps `fermi-stack`) | PostgreSQL, pgAdmin, MariaDB, MinIO S3, MLflow, FiftyOne, Model Dispatcher |
| **spark-902f.local** | 192.168.0.163/.165 | Inference / Compute (DGX Spark) | Ubuntu Server Linux | ✅ Deployed (GitOps `spark-stack`) | Triton (opt-in), vLLM, Open WebUI, Vector Shipper, Netdata (Ollama retired; OpenHands moved to oppy) |
| **oppy.local** | 192.168.0.17 (2.5GbE) / .156 100GbE data (DOWN — switches overheating, fan pending) | Second vLLM Inference Workstation (RTX 5090 32GB + A2000 12GB) | Ubuntu 26.04 (x86_64) — re-imaged from Windows 2026-10-01 | 🔄 First bring-up in progress (2026-10-01): NVIDIA driver + Docker done; sudo prereqs (nvidia docker runtime, docker group, Fermi NFS mount) + `hosts/oppy/setup.sh` pending; LiteLLM router (`--profile router`) + 100GbE link deferred | vLLM :8000 / metrics :9005 (5090), Netdata :19999, LiteLLM router :4000 (opt-in), OpenSSH :22, Portainer Edge (`oppy-edge-node-01`) |

### Pipeline Flow
```mermaid
flowchart LR
    subgraph "Training Phase"
        A[Robot Edge Failures] --> B[Telemetry JSON Logs<br/>loss_score > 0.35]
        B --> C[Vector Shipper<br/>port 514 on Spark]
        C --> D[MinIO S3<br/>telemetry-mcap bucket]
    end
    subgraph "Fermi NAS"
        D --> E[Training Pool s3://datasets/]
        E --> F[MLflow Training Job port 5000]
        F --> G[Model Exported + Tagged<br/>webhook model_version_alias.created]
        G --> H[Model Dispatcher port 5050]
    end
    subgraph "Serving Phase"
        H -- TensorRT .engine --> I[Triton Inference Server ports 9000/9001/9002 (opt-in profile)]
        H -- HF safetensors --> V[vLLM standalone server port 8000 + metrics 9005]
    end
    subgraph "Execution Phase"
        I --> K[Robots Execute Spatial/Planner Inference]
        V --> L[Agents Execute LLM Tasks]
        K --> A
        L --> M[Telemetry Feedback]
        M --> B
    end
```

---

## Phase 0: Shannon Gateway Recovery (IN PROGRESS)

> **Status:** See [Gateway Stack Recovery Plan](./gateway-stack-recovery-plan.md) for detailed task tracking.  
> **Goal:** Get all 12 Shannon services healthy including Vault (`core_vault`) on host port 8200, Portainer admin auth reset, and Edge Agent key regeneration.

| Task | Component | Progress | Notes |
|------|-----------|----------|-------|
| Fix Vault permissions (`user: "0"`) | core_vault | [x] Done (file edited) | Verify running after Phase 1 |
| Reset Portainer admin auth (volume wipe) | portainer | [ ] TODO | Stop all, rm unnamed volumes + bind mount data |
| Regenerate Edge Agent key in vars/vault.yml | portainer_edge_agent | [ ] TODO | After admin setup — needs fresh base64 key with 4 pipe-separated parts |
| Restart Homebridge | core_homebridge | [ ] TODO | Empty response after DB wipe |
| Verify Authentik stack (postgres → server/worker) | authentik_* | [ ] TODO | Depends on Vault/Edge fixes stabilizing |

---

## Phase 1: Fermi NAS Storage & Training Node Bringup

> **Run ON fermi.local** via VSCode Remote-SSH or physical/console access. Uses host-local `.env` (not Ansible Vault).  
> **Prerequisites:** Asustor ADM with Docker installed, SSH access available.

### Step 1 — Prerequisites Check
```bash
# On Fermi NAS directly:
ssh labadmin@fermi.local
sudo apt update && sudo apt install -y ansible docker.io curl
ansible-playbook --version | head -1    # Should show v2.x+
docker --version                        # Should show Docker version 24.x+
```

### Step 2 — Prepare Secrets (.env file)
```bash
# Navigate to Fermi setup directory  
cd /path/to/robotics-lab-infrastructure/hosts/fermi

# Create .env from template (Fermi uses host-local secrets, NOT Ansible Vault)  
cp .env.template .env && ${EDITOR:-nano} .env

# Fill in ALL 'changeme-*' and 'your-*-here' values:  
# - POSTGRES_USER / POSTGRES_PASSWORD / POSTGRES_DB  
# - MINIO_ROOT_USER / MINIO_ROOT_PASSWORD (used by MLflow, dispatcher)  
# - PGADMIN_DEFAULT_EMAIL / PGADMIN_DEFAULT_PASSWORD  
# - MYSQL_ROOT_PASSWORD / MYSQL_DATABASE / MYSQL_USER / MYSQL_PASSWORD (NPM DB)  
# These values must be SYNCED with Shannon's vars/vault.yml for cross-node auth consistency!
```

### Step 3 — Run Automated Setup Script
```bash
# The setup.sh script handles: prerequisites → .env creation → Ansible provisioning → Docker deploy  
./setup.sh --skip-root fermi.local

# Expected output: All Fermi containers running healthy, NFS exports configured with Btrfs CoW settings applied per group_vars/storage.yml
```

### Step 4 — Verify Services & Integration Points

| Service | Port | URL | Health Check Command | Progress |
|---------|------|-----|---------------------|----------|
| PostgreSQL (nas_postgres) | 5432 | postgres://fermi.local:5432 | `docker exec nas_postgres pg_isready -U $POSTGRES_USER` → "accepting connections" | [ ] TODO |
| pgAdmin (nas_pgadmin) | 8080 | http://pgadmin.robotics-lab.org/ | Open browser — should show login page | [ ] TODO |
| MinIO S3 API (nas_minio) | 9000 | https://minio.robotics-lab.org | `curl -I http://localhost:9000/minio/health/live` → HTTP 200 | [ ] TODO |
| MinIO Console | 9001 | Internal only | `docker logs nas_minio \| grep console` | [ ] TODO |
| MLflow Tracking (nas_mlflow) | 5000 | https://mlflow.robotics-lab.org/ | `curl http://localhost:5000/health` → HTTP 200 "OK" | [ ] TODO |
| FiftyOne Viewer (nas_fiftyone) | 5151 | https://fiftyone.robotics-lab.org/ | Open browser — should show dataset viewer UI | [ ] TODO |
| Model Dispatcher (nas_model_dispatcher) | 5050 | Internal only (webhook endpoint) | `curl http://localhost:5050/healthz` → HTTP 200 "healthy" | [ ] TODO |
| Netdata (nas_netdata) | 19999 | http://fermi.local:19999/ | Open browser — should show system metrics dashboard | [ ] TODO |

### Step 5 — Cross-Node Integration Verification
```bash
# Verify NFS exports from fermi are accessible on shannon and spark  
showmount -e fermi.local    # Should list /volume1/dataset-library, /volume2/docker-stacks etc.

# Verify MinIO buckets were auto-created by minio-init helper container  
mc alias set local http://fermi.local:9000 $MINIO_ROOT_USER $MINIO_ROOT_PASSWORD  
mc ls local/    # Should show: datasets/, models/, telemetry-mcap/ buckets

# Verify MLflow can connect to PostgreSQL backend and MinIO artifact store  
docker logs nas_mlflow | grep "Successfully"    # Should log successful DB connection + S3 setup
```

---

## Phase 2: Spark DGX Compute Node Bringup

> **Run ON spark-902f.local** via VSCode Remote-SSH or physical/console access. Uses Ansible Vault (`vars/vault.yml`) for secrets. Requires NVIDIA drivers + GPU support.  
> **Prerequisites:** Ubuntu Server with Docker, NVIDIA Container Toolkit installed, SSH access available.

### Step 1 — Prerequisites Check (GPU Required!)
```bash
# On Spark DGX directly:
ssh labadmin@spark-902f.local
nvidia-smi          # Should show GPU info — REQUIRED for Triton inference  
docker --version    # Docker 24.x+ with NVIDIA runtime support  
ansible-playbook --version | head -1

# Verify Ansible Vault access (compute role requires vars/vault.yml)  
cd /path/to/robotics-lab-infrastructure/provisioning/ansible  
ls .vault_pass.txt || echo "MISSING: Need vault password file for compute provisioning"
```

### Step 2 — Prepare Secrets (.env + vars/vault.yml)
```bash
# Create .env from template (image overrides, PGID, optional API keys)  
cd /path/to/robotics-lab-infrastructure/hosts/spark-902f
cp .env.template .env && ${EDITOR:-nano} .env

# Verify Ansible Vault has required secrets for compute node:  
ansible-vault view ../provisioning/ansible/vars/vault.yml | grep -E 'minio_root|triton'    # Should show non-empty values matching Fermi's MINIO credentials!

# CRITICAL: MinIO root user/password in Spark vars/vault.yml MUST match fermi/.env  
# This enables Vector Shipper to authenticate with Fermi's S3 telemetry-mcap bucket for feedback loop
```

### Step 3 — Run Automated Setup Script
```bash
# The setup.sh script handles: prerequisites → .env creation → Ansible provisioning (SSSD, Docker) → Docker deploy  
./setup.sh --skip-root spark-902f.local

# If .vault_pass.txt is missing, manually run Ansible provisioning first:  
cd /path/to/robotics-lab-infrastructure/provisioning/ansible
ansible-playbook -i inventory.ini playbook.yml --limit compute --tags compute
```

### Step 4 — Verify Services & Integration Points

| Service | Port | URL | Health Check Command | Progress |
|---------|------|-----|---------------------|----------|
| vLLM standalone LLM server (spark_vllm) | 8000 / metrics 9005 | http://192.168.0.163:8000/v1/models | `curl -s http://localhost:8000/v1/models` → JSON with model list | [ ] TODO — weights must be pulled to Fermi NAS first; see SETUP.md "VLLM image pin" |
| Triton Inference Server (spark_triton, opt-in profile) | 9000/9001/9002 | https://triton.robotics-lab.org | `curl http://localhost:9000/v2/health/ready` → `{"status":"READY"}` | [ ] TODO |
| ~~Ollama (spark_ollama)~~ | ~~11434~~ | — | *Retired — GGUF serving removed; LLM serving is vLLM + Triton* | [x] cancelled |
| Open WebUI (spark_webui) | 3000/8080 | https://spark-admin.robotics-lab.org/ | Open browser — should show LLM dashboard login | [ ] TODO |
| ~~OpenHands Agent (spark_openhands)~~ | ~~3001~~ | — | *Moved spark → shannon → oppy (`dev_openhands` on oppy, :3001)* | [x] cancelled |
| Vector Shipper (spark_vector_shipper) | 514 | Internal only (syslog/telemetry) | Check logs for successful S3 sink connection to fermi MinIO | [ ] TODO |
| Netdata (spark_netdata) | 19999 | http://spark-902f.local:19999/ | Open browser — should show GPU metrics dashboard | [ ] TODO |

### Step 5 — Cross-Node Integration Verification
```bash
# Verify NFS dataset mount from fermi is accessible over SFP+/10GbE (.165)  
df -h /mnt/datasets    # Should show fermi:/volume1/dataset-library mounted read-only

# Verify Vector Shipper can authenticate with Fermi MinIO and write to telemetry-mcap bucket  
docker logs spark_vector_shipper | grep "telemetry-mcap"    # Should log successful S3 sink connection

# Verify Triton model repository is accessible via NFS mount from fermi:/volume1/model-mgr/weights  
ls /mnt/nas/model_weights/    # Should show .engine files written by Model Dispatcher on fermi

# Verify Open WebUI reaches the LLM router (no direct Ollama — retired)  
docker logs spark_webui | grep -i "OPENAI_BASE_URL\|litellm"    # Should point at the LiteLLM router (llm :4000), not http://ollama:11434
```

---

## Phase 3: Cross-Node Integration & Authentication Setup

> **Run from Shannon** after Fermi and Spark are both healthy. This phase establishes the trust relationships, certificate routing, and webhook connections that make all services work together as a unified system.

### Step 1 — Certificate Management (Nginx Proxy Manager)
```bash
# All external subdomains terminate TLS at shannon.local Nginx Proxy Manager  
# Verify wildcard cert is working for new fermi/spark services:  

# On Shannon, check Portainer → Proxy Hosts tab:  
# Should show proxy rules for ALL these domains pointing to correct upstreams:

# | Domain | Upstream Target (IP:Port) | TLS Status | Progress |
# |--------|--------------------------|------------|----------|
# | vault.robotics-lab.org | 192.168.0.15:8200 | ✅ | [ ] TODO |
# | portainer.robotics-lab.org | 192.168.0.15:9000 | ✅ | [x] Done |
# | authentik.robotics-lab.org | 192.168.0.15:9002 | ⚠️ Verify redirect from :9000 to :9443 | [ ] TODO |
# | minio.robotics-lab.org | 192.168.0.148:9000 | ✅ Create new proxy rule | [ ] TODO |
# | mlflow.robotics-lab.org | 192.168.0.148:5000 | ✅ Create new proxy rule | [ ] TODO |
# | fiftyone.robotics-lab.org | 192.168.0.148:5151 | ✅ Create new proxy rule | [ ] TODO |
# | spark-admin.robotics-lab.org | 192.168.0.163:3000 | ✅ Host-published port is :3000 (container internal :8080) — upstream must be .163:3000, not :8080 | [ ] TODO |
# | triton.robotics-lab.org | 192.168.0.163:9000 | ✅ Create new proxy rule + enable subfilter rewrite for HTTP refs (re-homed off :8000 — vLLM now owns that port) | [ ] TODO |
# | triton-metrics.robotics-lab.org | 192.168.0.163:9002 | ✅ Create new proxy rule for Prometheus scraping (re-homed from :8002) | [ ] TODO |

# Test certificate validity for all domains:  
for domain in vault portainer authentik minio mlflow fiftyone spark-admin triton; do
  echo -n "$domain.robotics-lab.org: " && curl -skI https://$domain.robotics-lab.org/ 2>&1 | head -1 || echo "FAIL"
done
```

### Step 2 — LDAP Authentication Integration (Authentik SSO)
```bash
# Verify all nodes can authenticate via shannon's Authentik LDAP outpost:  

# Test LDAP connectivity from fermi and spark to shannon's LDAP outpost ports:  
ldapsearch -x -H ldap://shannon.local:389 -b "dc=robotics-lab,dc=org" -s base "(objectclass=*)" namingContexts 2>&1 | head -5

# Verify SSSD is configured on Spark (Linux client) and AD/LDAP linked on Fermi NAS:  
ssh labadmin@spark-902f.local "systemctl status sssd"    # Should be active/running  
ssh admin@fermi.local "cat /etc/sssd/sssd.conf | grep ldap_uri"    # Should point to shannon.local

# Test that labadmin user (UID 1000/1001) can log into all nodes using centralized credentials:  
ssh labadmin@spark-902f.local "id"    # Should show UID matching inventory.ini compute group value
```

### Step 3 — Webhook-Driven Model Hot-Reload Pipeline
```bash
# Verify the complete closed-loop pipeline from training → dispatch → inference works:  

# 1. Check MLflow webhook configuration points to Model Dispatcher on fermi port 5050  
docker exec nas_mlflow env | grep -i webhook    # Should show WEBHOOK_URL=http://model-dispatcher:5050 or http://fermi.local:5050

# 2. Verify Model Dispatcher can reach Triton (re-homed to :9000) and vLLM on spark for hot-reload operations:  
docker exec nas_model_dispatcher python3 -c "import requests; print(requests.get('http://192.168.0.163:9000/v2/health/ready').status_code)"    # Should return 200 when triton profile is up

# 3. Test end-to-end: Manually trigger a model reload via dispatcher API:  
curl -X POST http://fermi.local:5050/hot-reload \
  -H "Content-Type: application/json" \
  -d '{"model_name": "test_model", "source_bucket": "models"}'    # Should return {"status": "reloading"}

# 4. Verify Vector Shipper on Spark is shipping telemetry to Fermi MinIO bucket:  
mc find local/telemetry-mcap/ --limit 5    # Should show recent .json.gz files from robot inference runs
```

### Step 4 — Portainer Edge Agent Registration (All Nodes)
```bash
# After completing Shannon Phase 0 fixes, register fermi and spark edge agents with shannon's Portainer:  

# On fermi: Restart portainer_edge_agent with fresh EDGE_KEY from vars/vault.yml  
cd /path/to/robotics-lab-infrastructure/hosts/fermi && docker compose up -d --force-recreate portainer_edge_agent

# On spark: Same — restart edge agent to pick up regenerated key  
cd /path/to/robotics-lab-infrastructure/hosts/spark-902f && docker compose up -d --force-recreate portainer_edge_agent

# Verify in shannon Portainer UI → Edge → Endpoints: All three nodes (shannon, fermi, spark) should show as "Online" with green status
```

---

## Phase 4: ML Research Environment Validation & Final Readiness Check

> **Goal:** Confirm the entire system is operational and ready for you to begin ML research work without further infrastructure tasks. Run these final verification steps from shannon.local after all phases are complete.

### Step 1 — End-to-End Pipeline Test
```bash
# Simulate a complete training → serving → execution cycle:  

# A. Upload test dataset to MinIO via Fermi (training phase):  
mc cp sample_dataset.tar.gz local/datasets/test_run_$(date +%s)/    # Should upload successfully

# B. Trigger MLflow experiment tracking job referencing the uploaded data:  
curl -X POST https://mlflow.robotics-lab.org/api/2.0/mlflow/runs/create \
  -H "Content-Type: application/json" \
  -d '{"experiment_id": "1", "start_time": '"$(date +%s)"'000, "tags": {"mlflow.runName": "pipeline_test"}}'    # Should return run UUID

# C. Verify Model Dispatcher receives webhook and hot-reloads Triton on Spark:  
docker logs nas_model_dispatcher | grep -i "hot.reload" | tail -3    # Should show successful model load event

# D. Execute inference through Triton HTTP API (serving phase):  
curl -X POST http://triton.robotics-lab.org/v2/models/spatial_planner/infer \
  -H "Content-Type: application/json" \
  -d @sample_inference_request.json    # Should return valid inference results

# E. Verify Vector Shipper captures feedback telemetry (execution phase):  
mc find local/telemetry-mcap/ --limit 1 | xargs cat | gunzip | python3 -c "import json,sys; d=json.load(sys.stdin); print('loss_score:', d.get('loss_score'), 'anomaly:', d.get('anomaly'))"    # Should show loss/anomaly values
```

### Step 2 — Authentication & Authorization Smoke Test
```bash
# Verify single sign-on works across all lab services:  

# A. Access Authentik admin panel (identity provider):  
open https://authentik.robotics-lab.org/    # Login with your Google OIDC or local admin account → should reach dashboard

# B. Access Portainer UI (container management):  
open https://portainer.robotics-lab.org/    # Should auto-redirect to Authentik SSO login if configured, otherwise show setup/login page

# C. Access MLflow tracking server:  
open https://mlflow.robotics-lab.org/    # Should be accessible without auth OR redirect to Authentik if OIDC proxy is enabled

# D. Test LDAP authentication from Spark compute node:  
ssh labadmin@spark-902f.local "whoami"    # Should authenticate successfully using centralized credentials
```

### Step 3 — GPU & Performance Validation (Spark)
```bash
# Verify Triton can utilize all available GPUs for ML inference workloads:  
docker exec spark_triton python3 -c "import tensorrt; print('TensorRT version:', tensorrt.__version__)"    # Should show v8.x+

# Check GPU utilization during active inference:  
nvidia-smi dmon -s u -d 1 | head -5    # Should show non-zero GPU utilization % when model is loaded and processing requests

# Verify vLLM serves LLM models locally (no external API dependency):  
curl http://localhost:8000/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"model": "loaded-model", "messages": [{"role": "user", "content": "Hello world"}]}'    # Should return generated text response using local GPU
```

### Step 4 — Final Readiness Checklist

| Category | Verification Item | Status | Notes |
|----------|-------------------|--------|-------|
| **Network** | All subdomains resolve via DNS and terminate TLS at shannon Nginx | [ ] TODO | Use `curl -skI https://<domain>` to verify each |
| **Identity** | Authentik SSO + LDAP outpost working for all nodes (shannon/fermi/spark) | [ ] TODO | Test login from Portainer, pgAdmin, MLflow UIs |
| **Storage** | NFS mounts accessible on spark (.165 10GbE path), MinIO buckets auto-created on fermi | [ ] TODO | `showmount -e fermi.local`, `mc ls local/` |
| **Training** | MLflow + PostgreSQL backend running, can track experiments and store artifacts in S3 | [ ] TODO | Submit test experiment run via API or UI |
| **Dispatch** | Model Dispatcher webhook listener active on fermi:5050, hot-reloads Triton models | [ ] TODO | Trigger manual reload, check Triton model status endpoint |
| **Inference** | Triton serving models with GPU acceleration, vLLM serving LLMs behind the router | [ ] TODO | Run inference request through HTTP API, verify GPU utilization |
| **Feedback** | Vector Shipper shipping telemetry from spark to fermi MinIO `telemetry-mcap` bucket | [ ] TBD | Check for recent .json.gz files in bucket after pipeline test |
| **Observability** | Prometheus scraping all services (including Triton metrics), Netdata dashboards on each node | [ ] TODO | Verify targets in prometheus.yml, check Netdata panels show live data |

### Step 5 — Documentation & Maintenance Handoff
```bash
# Update repository docs with final verified configuration values:  

# A. Sync cross-node secrets between fermi/.env and vars/vault.yml (ensure consistency)  
diff <(grep MINIO_ROOT fermi/.env) <(ansible-vault view provisioning/ansible/vars/vault.yml | grep minio_root)    # Should show matching values!

# B. Update gateway-manual.md with final port mappings, edge key regeneration procedure, and Portainer auth reset steps  
echo "TODO: Document the complete Portainer admin auth reset workflow (stop all → rm unnamed volumes → fresh start)" >> docs/gateway-manual.md

# C. Verify ansible-playbook syntax check passes for full deployment validation  
cd provisioning/ansible && ansible-playbook -i inventory.ini playbook.yml --syntax-check    # Should exit 0 with no errors

# D. Confirm docker-compose config validates on all nodes (catch any mount path or port conflicts early)  
for node in fermi spark-902f; do echo "=== $node ===" && cd hosts/$node && docker compose config --quiet && echo "config OK"; done    # All should pass

# E. Run final full deployment validation to confirm everything converges idempotently:  
cd /path/to/robotics-lab-infrastructure/hosts/shannon && ./setup.sh --skip-root shannon.local    # Should complete with 0 failures, all containers healthy
```

---

## Quick Start Command Summary

### Shannon (Gateway — already in progress)
```bash
# Resume gateway recovery from wherever you left off:  
cd /path/to/robotics-lab-infrastructure/hosts/shannon && ./setup.sh --skip-root shannon.local
# See docs/gateway-stack-recovery-plan.md for detailed task breakdown and progress tracking
```

### Fermi (Storage & Training NAS)
```bash
ssh labadmin@fermi.local "cd /path/to/robotics-lab-infrastructure/hosts/fermi && cp .env.template .env && nano .env && ./setup.sh --skip-root fermi.local"
# Edit .env with real secrets BEFORE running setup — fermi uses host-local secrets, not Ansible Vault!
```

### Spark (DGX Compute Node)
```bash
ssh labadmin@spark-902f.local "cd /path/to/robotics-lab-infrastructure/hosts/spark-902f && cp .env.template .env && nano .env"  
# Ensure vars/vault.yml on shannon has matching minio_root credentials for cross-node auth!  
ansible-vault view provisioning/ansible/vars/vault.yml | grep -E 'minio_root_user|minio_root_password'    # Verify these match fermi/.env values!

ssh labadmin@spark-902f.local "cd /path/to/robotics-lab-infrastructure/hosts/spark-902f && ./setup.sh --skip-root spark-902f.local"
# If .vault_pass.txt missing, manually provision first: ansible-playbook -i inventory.ini playbook.yml --limit compute --tags compute
```

---

## Key Files Reference (For Troubleshooting)

| File | Purpose | Secrets Source? | Notes |
|------|---------|-----------------|-------|
| `hosts/shannon/docker-compose.yml` | Gateway service definitions | Uses vars/vault.yml via Ansible deploy | Durable core_vault on host port **8200** ([::]:8200 listener); runs as root (`user: "0"`) for SSHFS writes; raft storage bind-mounted at /var/gateway-data/vault |
| `hosts/fermi/docker-compose.yml` | Storage/training services | Host-local `.env` file (NOT vault) | PostgreSQL/pgAdmin/MariaDB on SSD volume2; MinIO/MLflow/FiftyOne/dispatcher on HDD volume1 |
| `hosts/spark-902f/docker-compose.yml` | Inference/compute services | vars/vault.yml + host `.env` overrides | Triton uses NVIDIA runtime, Vector Shipper reads from fermi NFS over 10GbE (.165) |
| `provisioning/ansible/vars/vault.yml` | Encrypted secrets for gateway+compute roles | ✅ Yes — Ansible Vault encrypted | Contains: Authentik postgres password, secret key, LDAP token, NPM DB password, Portainer edge key (must decode to 4 pipe-separated parts!), homebridge PIN |
| `hosts/*/env.j2` → `.env` template | Per-node environment variable templates | N/A (template file) | Fermi uses its own .env.template; Spark/shannon use Ansible env.j2 rendered from vault.yml |
| `docs/gateway-stack-recovery-plan.md` | Detailed Shannon recovery tracking | N/A | Phase 0 progress tracker with container-by-container status and fix instructions |