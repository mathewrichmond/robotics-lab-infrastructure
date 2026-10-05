# **Service Gateway**

## Operational Manual

**Author: [Mathew Richmond](mailto:mathewrichmond@gmail.com)**
**Node Name:** Shannon
**Hardware:** Mac Mini Intel i3
**Primary Role:** Core Infrastructure (Identity, Secrets, Monitoring)
**Status:** Deployed

# **System Architecture**

Shannon uses a **Service-Centric** model. No GUI login is required for the infrastructure to start.

* **Host OS:** macOS (Auto-login: **Disabled**)
* **Service User:** labadmin (Owns the Docker runtime and background processes)
* **Runtime:** **Colima** (Headless Docker engine)
* **Management User:** mathew\_richmond (Permissions granted via ACLs)

## **File System & Permissions**

The entire stack is hosted in a system-standard directory to ensure path stability and security isolation.

* **Root Directory:** /Users/labadmin/gateway-stack/
* **Data Directory:** /var/gateway-data/

## **Component Breakdown**

| Component | Path | Role |
| :---- | :---- | :---- |
| **Mount Script** | /Users/labadmin/gateway-stack/scripts/mount-gateway-nfs.sh | Idempotent script that checks and mounts the NAS. |
| **Log Files** | /Users/labadmin/gateway-stack/logs/ | Standard output and error logs for mount attempts. |
| **Vault Data** | /var/gateway-data/vault/ | Service persistence for Vault |
| **Authentik Media** | /var/gateway-data/authentik/media/ | Media assets for Authentik |
| **Prometheus Data** | /var/gateway-data/prometheus/ | Metrics storage for Prometheus |

## **Docker Stack**

### **Key Configurations**

* **Colima:** Configured for **4 CPUs / 20 GB RAM** (~two-thirds of the 32 GiB host) on Shannon's now-hardware-complete box (previously an interim 8 GB-era cap of low CPU/RAM that caused OOM kills; see `group_vars/gateway.yml`). Auto-starts at EVERY boot via the system LaunchDaemon `/Library/LaunchDaemons/com.shannon.gateway-colima.plist` (runs as labadmin, works headless — user LaunchAgents do NOT load without GUI login, which is why autostart failed after the 2026-08-29 power loss) with **bridged networking** (`--network-mode bridged --network-interface en0`) so all gateway services are directly reachable at `shannon.local` (192.168.0.15) without port forwarding, and to support Wake-on-LAN broadcast traffic.
* **Stack bring-up:** After Colima starts, daemon `/Library/LaunchDaemons/com.shannon.gateway-stack.plist` runs `~/gateway-stack/boot-bringup.sh`: waits for Docker → `docker-compose up -d --remove-orphans` in `~/gateway-stack` → auto-unseals Vault if sealed. Log: `~/gateway-stack/logs/boot.log`. Re-run manually any time with `bash ~/gateway-stack/boot-bringup.sh`.
* **Vault Config:** Uses vault.hcl; comes up SEALED after reboot but is now **auto-unsealed** at boot by `boot-bringup.sh` using 3 of the 5 shares stored at `/var/gateway-data/vault-unseal-keys.json`. Manual unsealing below remains as fallback.

### **Current Services**

| Service | Service Name | Port | Mode | Address | Service Address |
| :---- | :---- | :---- | :---- | :---- | :---- |
| Nginx Proxy Manager | gateway\_proxy | 80, 443, 81 | Proxy | [https://nginx.robotics-lab.org](https://nginx.robotics-lab.org) | [http://shannon.local:81](http://shannon.local:81) |
| Vault | core\_vault | 8200 | Production | [https://vault.robotics-lab.org](https://vault.robotics-lab.org) | [http://shannon.local:8200/ui/vault/auth](http://shannon.local:8200/ui/vault/auth) |
| Redis | authentik\_redis | N/A | Cache | N/A | N/A |
| Authentik Server | authentik\_server | 9000 | Auth | [http://authentik.robotics-lab.org](http://authentik.robotics-lab.org) | [http://shannon.local:9000](http://shannon.local:9000) |
| Authentik Worker | authentik\_worker | N/A | Background | N/A | N/A |
| Authentik Outpost | ldap\_outpost | 389, 6636 | LDAP | N/A | N/A |
| Prometheus | core\_prometheus | 9090 | Active |  | [http://shannon.local:9090](http://shannon.local:9090) |
| code-server Web IDE | dev\_code\_server | 8443 | Dev Plane | [https://code.robotics-lab.org](https://code.robotics-lab.org) | [http://shannon.local:8443](http://shannon.local:8443) |
| Dockge (stack UI) | core\_dockge | 5001 | Dev Plane | [https://docker.robotics-lab.org](https://docker.robotics-lab.org) | [http://shannon.local:5001](http://shannon.local:5001) |

# **Code Files**

### **docker-compose.yml**

```
services:
  nginx:
    image: jc21/nginx-proxy-manager:2.15.1
    container_name: gateway_proxy
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
      - "81:81"
    environment:
      - PUID=504
      - PGID=20
      - TZ=America/Los_Angeles
    volumes:
      - ./config/nginx/config:/etc/nginx/proxy_manager
      - ./config/nginx/data:/data
      - ./config/nginx/letsencrypt:/etc/letsencrypt
    networks:
      - lab_network
    healthcheck:
      test: ["CMD", "/usr/bin/check-health"]
      interval: 30s
      timeout: 10s
      retries: 3
  vault:
    # Durable single-node Vault on Colima — proven-working recipe (see "Vault Findings" below).
    # Requirements discovered the hard way: image v2.0.3, run as root (-u 0) so it can write through
    # colima's sshfs bind mount, and VAULT_SKIP_CHOWN inline in entrypoint. Raft storage lives on a Mac
    # bind mount (/var/gateway-data/vault) = survives VM recreation; docker named volumes got wiped.
    image: hashicorp/vault:2.0.3
    container_name: core_vault
    user: "0"   # REQUIRED for FUSE/sshfs bind-mount writes (non-root uid gets EACCES creating files)
    restart: unless-stopped
    entrypoint: ["sh", "-c", "VAULT_SKIP_CHOWN=true vault server -config=/vault/config/vault.hcl"]
    ports:
      - "8200:8200"
    environment:
      - VAULT_API_ADDR=http://127.0.0.1:8200
      - VAULT_DISABLE_MLOCK=true
      - TZ=America/Los_Angeles
    volumes:
      - /var/gateway-data/vault:/vault/file          # durable raft storage (host disk, survives VM recreate)
      - ./vault-config:/vault/config                 # api http://127.0.0.1:8200 + cluster http://127.0.0.1:8201
      - /dev/null:/etc/vault.d/default.json:ro       # neutralize image default JSON config
    networks:
      - lab_network
  redis:
    image: docker.io/library/redis:7-alpine
    container_name: authentik_redis
    command: --save 60 1 --loglevel warning
    restart: always
    volumes:
      - authentik_redis_data:/data
    healthcheck:
      test: ["CMD-SHELL", "redis-cli ping | grep PONG"]
      start_period: 20s
      interval: 30s
      retries: 5
      timeout: 3s
    networks:
      - lab_network
  authentik_server:
    image: ghcr.io/goauthentik/server:2026.5.3
    container_name: authentik_server
    restart: unless-stopped
    command: server
    ports:
      - "9000:9000"
    environment:
      AUTHENTIK_REDIS__HOST: redis
      AUTHENTIK_BASE_URL: https://authentik.robotics-lab.org
      AUTHENTIK_HOST: https://authentik.robotics-lab.org
      AUTHENTIK_ALLOWED_HOSTS: "authentik.robotics-lab.org,authentik_server,localhost"
      AUTHENTIK_BIND: 0.0.0.0:9000
      AUTHENTIK_POSTGRESQL__HOST: ${AUTHENTIK_POSTGRESQL__HOST}
      AUTHENTIK_POSTGRESQL__USER: ${AUTHENTIK_POSTGRESQL__USER}
      AUTHENTIK_POSTGRESQL__NAME: ${AUTHENTIK_POSTGRESQL__NAME}
      AUTHENTIK_POSTGRESQL__PASSWORD: ${AUTHENTIK_POSTGRESQL__PASSWORD}
      AUTHENTIK_SECRET_KEY: ${AUTHENTIK_SECRET_KEY}
    volumes:
      - /var/gateway-data/authentik/media:/media
    networks:
      lab_network:
        aliases:
        - authentik.robotics-lab.org
    depends_on:
      redis:
        condition: service_healthy
  authentik_worker:
    image: ghcr.io/goauthentik/server:2026.5.3  # Ensure this version matches your server image tag exactly
    container_name: authentik_worker
    command: worker
    restart: always
    environment:
      AUTHENTIK_REDIS__HOST: redis
      AUTHENTIK_BASE_URL: https://authentik.robotics-lab.org
      AUTHENTIK_HOST: https://authentik.robotics-lab.org
      AUTHENTIK_POSTGRESQL__HOST: ${AUTHENTIK_POSTGRESQL__HOST}
      AUTHENTIK_POSTGRESQL__USER: ${AUTHENTIK_POSTGRESQL__USER}
      AUTHENTIK_POSTGRESQL__NAME: ${AUTHENTIK_POSTGRESQL__NAME}
      AUTHENTIK_POSTGRESQL__PASSWORD: ${AUTHENTIK_POSTGRESQL__PASSWORD}
      AUTHENTIK_SECRET_KEY: ${AUTHENTIK_SECRET_KEY}
    networks:
      - lab_network
    depends_on:
      redis:
        condition: service_healthy
  authentik_outpost_ldap:
    image: ghcr.io/goauthentik/ldap:2026.5.3
    container_name: ldap_outpost
    restart: unless-stopped
    environment:
      AUTHENTIK_HOST: http://authentik.robotics-lab.org:9000
      AUTHENTIK_TOKEN: ${AUTHENTIK_LDAP_TOKEN}
    networks:
      - lab_network
    ports:
      - "389:3389"
      - "6636:6636"
    depends_on:
      - authentik_server
  prometheus:
    image: prom/prometheus:v3.12.0
    container_name: core_prometheus
    restart: unless-stopped
    ports:
      - "9090:9090"
    environment:
      - PUID=504
      - PGID=20
      - TZ=America/Los_Angeles
    volumes:
      - ./services/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml
      - /var/gateway-data/prometheus:/prometheus
    networks:
      - lab_network
networks:
  lab_network:
    driver: bridge
volumes:
  authentik_redis_data:
```

### **.env**

```
DB_PASSWORD=$(openssl rand -base64 32)
VAULT_KEY=$(openssl rand -base64 32)

# ==============================================================================
# AUTHENTIK ENVIRONMENT CONFIGURATION
# ==============================================================================

# Core Cryptographic Key (Do not lose this or active user sessions invalidate)
AUTHENTIK_SECRET_KEY=****

# Backend PostgreSQL Storage Configuration
AUTHENTIK_POSTGRESQL__USER=authentik_admin
AUTHENTIK_POSTGRESQL__NAME=authentik_prod
AUTHENTIK_POSTGRESQL__PASSWORD=****

# Operational Modes (Optimized for 2026 local container routing)
AUTHENTIK_LOG_LEVEL=info
AUTHENTIK_DISABLE_UPDATE_CHECK=true
AUTHENTIK_ERROR_REPORTING__ENABLED=false

```

# **Operational Commands**

## **Docker Infrastructure**

### **Stack Lifecycle**

```shell
ssh labadmin@192.168.0.15
cd /Users/labadmin/gateway-stack/
colima start
docker-compose up -d   # Start
docker-compose down    # Stop
```

### **Vault Operations**

#### **Using vault**

```shell
# RESTART Vault
docker-compose restart vault

# Unseal Vault — after ANY restart it comes up SEALED; re-unseal with 3 of the 5 saved shares.
# Shares + root token are persisted at /var/gateway-data/vault-unseal-keys.json (chmod 600).
KEY=$(python3 -c "import json;print(json.load(open('/var/gateway-data/vault-unseal-keys.json'))['unseal_keys_b64'][0])")
docker exec core_vault sh -c "VAULT_ADDR=http://127.0.0.1:8200 vault operator unseal $KEY"   # repeat for two more distinct shares

# Login to Vault — root token is stored in the same JSON file under 'root_token'
export VAULT_TOKEN=$(python3 -c "import json;print(json.load(open('/var/gateway-data/vault-unseal-keys.json'))['root_token'])")
docker exec core_vault sh -c "VAULT_ADDR=http://127.0.0.1:8200 vault status"

# KV-v2 is already enabled at path 'secret/' — read/write e.g.:
docker exec core_vault sh -c "VAULT_ADDR=http://127.0.0.1:8200 vault kv get secret/lab-test"
```

#### **Reset vault**

```shell
# WARNING: this DESTROYS all stored secrets and requires re-unseal with NEW shares. Only on purpose!
# Durable data lives at /var/gateway-data/vault — back it up first if you might want the old keys.
docker compose stop vault
rm -rf /var/gateway-data/vault/*          # clears raft state (the durable store)
docker compose start vault

# Re-initialize (generates NEW unseal shares + root token; save them somewhere safe!)
docker exec core_vault sh -c "VAULT_ADDR=http://127.0.0.1:8200 vault operator init" | tee /tmp/new-vault-keys.json
```

#### **Vault Findings (why it's configured this way)**

- **Durable, not dev-mode:** real `raft` backend on the Mac bind mount `/var/gateway-data/vault`. Secrets survive container restarts *and* Colima VM recreation (verified by write → restart → read-back). Docker named volumes were wiped during an earlier reset — that is why we use a host-disk bind mount instead of a named volume.
- **"Bind errors" had two distinct root causes here:**
  - **Colima CNI/netns port poisoning** — repeated failed binds can leave ports stuck in dockerd/containerd bookkeeping (invisible to `ss`/`nc`). Resolved with a clean published-port mapping (`8200:8200`) on a fresh bridge netns. A native-in-VM-via-SSH workaround was explored and then removed; Docker is now the single canonical runtime.
  - **FUSE/sshfs write permission on Mac bind mounts** — unprivileged UIDs cannot create files through colima's sshfs layer, so Vault must run as **root (`user: "0"`)** with `VAULT_SKIP_CHOWN=true`. Non-obvious; required for durable writes.
- **Version matters:** working image is `hashicorp/vault:2.0.3`; other versions hit EADDRINUSE/config-bind failures in this environment.
- **Re-unseal after every restart (by design):** data persists; only the seal resets on boot. Use saved shares at `/var/gateway-data/vault-unseal-keys.json` (threshold 3 of 5).
✅ **Standardized & consistent (resolved):**
  - Docker `core_vault` is THE single canonical Vault runtime; the native-in-VM approach (`scripts/vaultctl.sh`) has been removed, so there's no competing :8200 path to conflict with.
  - Ansible now reproduces — not breaks — the working setup: both `hosts/shannon/docker-compose.yml` (vault service) and `provisioning/ansible/templates/vault.hcl.j2` render the durable raft config (`api http://127.0.0.1:8200`, `cluster http://127.0.0.1:8201`). An `ansible-playbook` run is idempotent-with-reality.

###

### **Maintenance & Health**

```shell
docker ps                 # List running containers
docker logs -f core_vault # Follow Vault logs
docker-compose down --remove-orphans
docker-compose up -d --force-recreate
```

## **Dev Plane (code-server Web IDE + Dockge)**

Self-hosted VS Code in the browser (iPad/iPhone via Safari PWA) plus a touch-first
compose-stack manager. Both run in the gateway stack and are routed through NPM;
the NPM rules **require "Websockets Support" enabled** (VS Code depends on persistent
WebSocket streams).

| Piece | Container | Subdomain | Notes |
| :--- | :--- | :--- | :--- |
| Web IDE + agent host | `dev_code_server` (image `lab-code-server:latest` = linuxserver/code-server + docker CLI, built from `hosts/shannon/code-server.Dockerfile`) | `code.robotics-lab.org` | Password = `CODE_SERVER_PASSWORD` in `~/gateway-stack/.env` (Ansible-vaulted). Workspace `/config/workspace`; Cline/Roo Code/Continue pre-installed via `services/code-server/config/.openvscode-server/extensions`. |
| Stack manager | `core_dockge` (`louislam/dockge:1`) | `docker.robotics-lab.org` | `DOCKGE_STACKS_DIR=/Users/labadmin/gateway-stack` — edits the live stack's compose file from Safari; Portainer (`portainer.robotics-lab.org`) remains the full controller. |

**What the IDE can reach** (by design):
- **Local Colima Docker** — `/var/run/docker.sock` mounted, so `docker ps`/`logs`/`build` work from the in-IDE terminal.
- **Every lab node over SSH** — `/Users/labadmin/.ssh` mounted read-only; `known_hosts` pre-seeded (see `SETUP.md`).
- **The live stack tree** — `~/gateway-stack` at `/config/workspace/gateway-stack`, so the agent edits the same compose the gateway runs.
- **Remote Docker daemons via contexts** (register once in the in-IDE terminal):
  ```shell
  docker context create spark --docker "host=ssh://labadmin@192.168.0.163"
  docker context create fermi --docker "host=ssh://labadmin@192.168.0.148"
  docker --context spark ps
  ```
- **Local LLM endpoints for the agents** — Spark vLLM at `http://192.168.0.163:8000/v1` (OpenAI-compatible), Triton at `http://192.168.0.163:9000`. Point Cline/Roo Code "API Provider" at these for fully local agent runs.

**Operate:**
```shell
# (from Shannon) image rebuild after Dockerfile changes:
cd ~/gateway-stack
DOCKER_HOST="unix://$HOME/.colima/default/docker.sock" /usr/local/bin/docker-compose build code-server
# restart/recreate a single dev service:
DOCKER_HOST="unix://$HOME/.colima/default/docker.sock" /usr/local/bin/docker-compose up -d --force-recreate code-server dockge
# rotate the IDE password: change vault_code_server_password in provisioning/ansible/vars/vault.yml,
# re-render .env (ansible) or append CODE_SERVER_PASSWORD to ~/gateway-stack/.env, then recreate dev_code_server.
```

**iPad PWA:** open `https://code.robotics-lab.org` in Safari → Share → Add to Home Screen. Launches standalone (no browser chrome); hardware keyboard shortcuts work cleanly.

## **Utilities**

### **Local AI Interaction**

```shell
aider --model openai/qwen3.8 --api-base http://192.168.0.163:8000/v1 --edit-format diff
```

### **Backup & Restore**

Targeted daily backup of the whole gateway stack (docker volumes, live DB dumps, Vault raft snapshot, `.env`, code-server workspaces, unseal keys, Colima spec) to the external drive `/Volumes/shannon-backup` — **not Time Machine**, deliberately.

```shell
# run a backup now (~75s, ~1.1GB)
~/robotics-lab-infrastructure/scripts/backup-gateway.sh
# or:
~/robotics-lab-infrastructure/scripts/labctl.sh backup
# check schedule health (daily 03:30 LaunchDaemon com.shannon.gateway-backup)
cat /Volumes/shannon-backup/shannon/manifest.json   # last_ok should be <24h old
```

Full rationale (why not TM), disk-hygiene rules (the 2026-10-04 incident was a **full Mac system volume**), and the complete restore runbook for every failure mode: **[`docs/backup-restore.md`](backup-restore.md)**.
