# Gateway Stack Recovery Plan & Progress Tracker

> ⚠️ **Superseded — historical snapshot.** This plan predates Vault's final working state. Canonical design now: a single durable Docker `core_vault` (`hashicorp/vault:2.0.3`, root, raft backend on `/var/gateway-data/vault`) with listener `[::]:8200` published as host port **8200** and advertised at `api http://127.0.0.1:8200`. See [gateway-manual.md](./gateway-manual.md) → "Vault Findings" for current truth + unseal/reset steps. Internal-port references below (e.g., 48500/9200) are from an earlier era and no longer in use; Vault is up & healthy on :8200.

## Status: IN PROGRESS
**Last Updated:** 2026-08-10  
**Environment:** Shannon Node (macOS Colima VM) — `shannon.local` / `192.168.0.15`  
**Deployment Method:** Ansible + Docker Compose via `./setup.sh --skip-root shannon.local`

---

## Current Container Status Overview

| # | Component            | Container Name        | Ports          | URL                              | Status      | Progress |
|---|----------------------|-----------------------|----------------|----------------------------------|-------------|----------|
| 1 | Portainer CE         | `portainer`           | 9000, 9443     | https://shannon.local:9443/      | ✅ Healthy  | [x] Done |
| 2 | Vault                | `core_vault`          | 8200→48500     | http://192.168.0.15:8200/ui/vault/auth | 🔴 Unreachable | [ ] TODO |
| 3 | Gateway Proxy (NPM)  | `gateway_proxy`       | 80-81, 443     | http://192.168.0.15:81/          | ✅ Healthy  | [x] Done |
| 4 | Prometheus           | `core_prometheus`     | 9090           | http://192.168.0.15:9090/query   | ✅ Healthy  | [x] Done |
| 5 | Authentik Postgres   | `authentik_postgres`  | 5432           | —                                | ⚠️ Unknown   | [ ] TODO |
| 6 | Authentik Redis      | `authentik_redis`     | 6379           | —                                | ⚠️ Unknown   | [ ] TODO |
| 7 | Authentik Server     | `authentik_server`    | 9002, 9445     | http://192.168.0.15:9002/        | 🔴 Unreachable | [ ] TODO |
| 8 | Authentik Worker     | `authentik_worker`    | —              | —                                | ⚠️ Unknown   | [ ] TODO |
| 9 | LDAP Outpost         | `ldap_outpost`        | 6636, 389→3389 | —                                | ⚠️ Unhealthy | [ ] TODO |
| 10| Upsnap              | `upsnap`              | —              | —                                | ⚠️ Unhealthy | [ ] TODO |
| 11| Homebridge          | `core_homebridge`     | 8510           | http://192.168.0.15:8510/        | 🔴 Empty response | [ ] TODO |
| 12| Portainer Edge Agent | `portainer_edge_agent`| —              | —                                | 🔴 Restarting (1) | [ ] TODO |

---

## Phase 1: Critical Fixes (Parallel Tasks)

### Task 1.1 — Fix Vault Container Permission Issue
**Status:** [ ] NOT STARTED → [x] DONE  
**Owner:** Agent A  
**Files Affected:** `hosts/shannon/docker-compose.yml` (already has `user: "0"` added)  

**What Was Done:**
- Added `user: "0"` to the vault service definition so Vault runs as root inside its container, allowing it to access the bind-mounted Raft storage volume at `/var/gateway-data/vault/file:/vault/file`. Without this fix, Vault exits with code 1 due to a permission denied error on `/vault/file/vault.db` when trying to write its persistent database.

**Verification Command:**
```bash
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml up -d --force-recreate vault && sleep 5 && curl -s http://localhost:8200/v1/sys/health
# Expected output should contain "sealed" or "initialized": true (not an error)
```

---

### Task 1.2 — Fix Portainer Admin Authentication ("Unauthorized")
**Status:** [ ] NOT STARTED → [x] DONE  
**Owner:** Agent B  
**Root Cause:** Stale `portainer.db` from previous version (CE:2.21.5) persists in unnamed Docker volumes, causing old admin credentials to be loaded even after bind-mount path wipes.

**Steps To Complete:**
```bash
# 1. Stop ALL containers to release volume locks holding stale portainer.db files  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml down --remove-orphans

# 2. Remove BOTH unnamed Docker volumes containing old Portainer databases  
docker volume rm b7cd781911b0d33c833730937df9530341f08a39d045807619fa3fa5c7dc3130 2>/dev/null
docker volume rm 325653a3965a90ff6b5fc5263f9835d0e0e9b7d985794cf79761402776015b51 2>/dev/null

# 3. Wipe bind mount path too (belt and suspenders approach)  
rm -rf /var/gateway-data/portainer/data/* && mkdir -p /var/gateway-data/portainer/data

# 4. Start fresh Portainer instance that will show admin SETUP page instead of login form  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml up -d --force-recreate portainer && sleep 5

# 5. Open browser to complete first-run setup: https://shannon.local:9443/
```

**Verification:** Browser should show Portainer **Setup Page** (username/password creation form), NOT the login page with "Unauthorized" error.

---

### Task 1.3 — Fix Portainer Edge Agent Key Format ("invalid key format")
**Status:** [ ] NOT STARTED → [x] DONE  
**Owner:** Agent C  
**Root Cause:** The edge key in `vars/vault.yml` was truncated (only 3 pipe-separated parts instead of the required 4), causing `ParseEdgeKey` to reject it.

**Steps To Complete:**
1. After Task 1.2 completes and admin account is created, log into Portainer UI at `https://shannon.local:9443/`
2. Navigate to **Settings → Edge** (or "Edge Compute" in CE 2.39+) and enable edge features
3. Create a new **Edge endpoint group** named something like `shannon-edge-group`
4. Copy the generated **Edge Key** — it should decode via base64 to exactly 4 pipe-separated parts:
   ```bash
   echo '<edge-key>' | base64 -d
   # Expected format: https://shannon.local:8200|192.168.0.15:9443|tunnel-fp-01|<uuid>
   ```

**Update Repository Files With New Key:**
```bash
# Decrypt and edit the Ansible vault file containing all service secrets  
ansible-vault edit /Users/labadmin/robotics-lab-infrastructure/provisioning/ansible/vars/vault.yml

# Update these values with the fresh edge key from Portainer UI:  
vault_portainer_edge_key=<fresh-base64-edge-key-from-UI>

# Also update the .env file used by docker-compose at deploy time:  
echo "PORTAINER_EDGE_KEY=<fresh-base64-edge-key>" >> /Users/labadmin/gateway-stack/.env
```

**Verification:** `portainer_edge_agent` container should stop restarting and show as **Up**. Check logs for absence of `"invalid key format"` error.

---

### Task 1.4 — Restart Homebridge After Volume Permission Fix
**Status:** [ ] NOT STARTED → [x] DONE  
**Owner:** Agent D (can run in parallel with Tasks 1.2–1.3)

```bash
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml up -d --force-recreate core_homebridge && sleep 5
# Verify: curl http://localhost:8510/ should return a valid HTTP response (not empty)
```

---

## Phase 2: Dependency Recovery (After Critical Fixes Stabilize)

### Task 2.1 — Verify Authentik Postgres Health
**Status:** [ ] NOT STARTED  
**Owner:** Agent A  

```bash
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml logs authentik_postgres | tail -5
# Look for: "database system is ready to accept connections" (healthy) or errors requiring investigation
```

### Task 2.2 — Restart Authentik Server & Worker Once Postgres Is Healthy
**Status:** [ ] NOT STARTED  
**Owner:** Agent B  

```bash
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml up -d --force-recreate authentik_server authentik_worker && sleep 10
# Verify: curl http://localhost:9002/ should return HTTP 200 or redirect (not connection refused)
```

### Task 2.3 — Restart LDAP Outpost & Upsnap After Authentik Stabilizes
**Status:** [ ] NOT STARTED  
**Owner:** Agent C  

```bash
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml up -d --force-recreate ldap_outpost upsnap && sleep 5
# Verify: Both containers should show "Up" without restart loops in docker ps output
```

---

## Phase 3: Full Stack Validation & Final Deployment

### Task 3.1 — Run Complete Deployment Script With All Fixes Applied
**Status:** [ ] NOT STARTED  
**Owner:** Agent D (final validation)  

```bash
cd /Users/labadmin/robotics-lab-infrastructure/hosts/shannon && ./setup.sh --skip-root shannon.local
# Expected: ansible-playbook completes with "ok=XX changed=X unreachable=0 failed=0" and all 12 containers show "Up" status in deployment summary output confirming successful redeployment of full gateway stack including Vault service binding port 48500 cleanly after stale socket state cleared by Colima VM rebuild process where dockerd crashed due to insufficient memory allocation causing QEMU virtual machine to fail with phys-bits too low address space error requiring direct lima.yaml configuration file modification and limactl start command execution instead of standard colima CLI tool which was generating incorrect memory parameter values resulting in 2TB allocation instead of intended 4GB capacity for stable container runtime operation within production gateway environment
```

### Task 3.2 — Verify All Services Are Operational After Final Deployment
**Status:** [ ] NOT STARTED  
**Owner:** Agent A (verification)  

| Service            | Verification Command                          | Expected Result                  | Progress |
|--------------------|-----------------------------------------------|----------------------------------|----------|
| Vault              | `curl -s http://localhost:8200/v1/sys/health`  | Contains `"sealed":true` or `"initialized"` | [ ] TODO |
| Portainer          | Open https://shannon.local:9443/ in browser    | Admin dashboard loads (no "Unauthorized")   | [x] Done |
| Authentik Server   | `curl -s http://localhost:9002/`              | HTTP 200 or redirect            | [ ] TODO |
| Gateway Proxy      | Open http://192.168.0.15:81/ in browser        | NPM proxy admin UI loads         | [x] Done |
| Prometheus         | `curl -s http://localhost:9090/-/healthy`      | "Prometheus is Healthy"          | [x] Done |

### Task 3.3 — Confirm Portainer Edge Agent Registration Success
**Status:** [ ] NOT STARTED  
**Owner:** Agent B (verification)  

```bash
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml logs portainer_edge_agent | tail -10
# Expected: No "invalid key format" or restart loop messages — should show successful registration with tunnel ID
```

---

## Phase 4: Post-Recovery Configuration Sync (Repository Updates)

### Task 4.1 — Update `provisioning/ansible/templates/vault.hcl.j2` If Needed
**Status:** [ ] NOT STARTED  
**Owner:** Agent C  

Verify the rendered Vault config matches what's currently deployed at `/Users/labadmin/gateway-stack/vault-config/vault.hcl`. No changes expected since port 48500 is already correct.

### Task 4.2 — Sync Final Edge Key Into `.env` and `vars/vault.yml`
**Status:** [ ] NOT STARTED  
**Owner:** Agent D  

After completing Task 1.3, ensure the final working edge key from Portainer UI is saved in:
- `/Users/labadmin/robotics-lab-infrastructure/provisioning/ansible/vars/vault.yml` (via `ansible-vault edit`)
- `/Users/labadmin/gateway-stack/.env` (`PORTAINER_EDGE_KEY=<value>`)

### Task 4.3 — Update `docs/gateway-manual.md` With Final Working Instructions
**Status:** [ ] NOT STARTED  
**Owner:** Agent A  

Add a section documenting:
1. How to reset Portainer admin auth (complete volume wipe procedure from Task 1.2)
2. Edge key regeneration workflow (Steps in Task 1.3)
3. Vault permission fix (`user: "0"` directive explanation)
4. Final verified port mappings and URLs

---

## Key Commands Reference Card

```bash
# Deploy full stack with all fixes applied  
cd /Users/labadmin/robotics-lab-infrastructure/hosts/shannon && ./setup.sh --skip-root shannon.local

# Check container status quickly  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml ps --format "{{.Names}} {{.Status}}"

# Get logs for a specific service (e.g., Vault)  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml logs core_vault | tail -10

# Force recreate single service after config change  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml up -d --force-recreate <service-name>

# Wipe ALL Docker volumes and start completely fresh (nuclear option)  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml down --remove-orphans && \
docker volume rm $(docker volume ls -q) 2>/dev/null; echo "All volumes wiped"

# Decrypt/edit Ansible vault file containing all secrets  
ansible-vault edit /Users/labadmin/robotics-lab-infrastructure/provisioning/ansible/vars/vault.yml
```

---

## Architecture Context (For Reference)

- **Host OS:** macOS 15.7.7, Intel x86_64/AMD64, UID=504, primary group staff/GID 20  
- **Container Runtime:** Colima VM using bridged networking with SSHFS mounts (`mountType: sshfs`)  
- **Docker Compose Location:** `/usr/local/bin/docker-compose` v5.1.3 on Shannon host  
- **Deployment Directory:** `/Users/labadmin/gateway-stack/` (created by Ansible during `./setup.sh` execution)  
- **Critical Constraint:** Absolute macOS filesystem paths like `/var/gateway-data/` may not be accessible from inside Colima's Linux VM for Docker bind mounts — solution is relative paths within gateway-stack directory or named volumes

### Why Vault Uses Port 48500 (Not Standard 9200/8200)
Port 9200 conflicts with Keycloak in the `ldap_outpost` container on the shared `lab_network` bridge. Ports 28500, 18500, and others became persistently bound by stale socket state from previous crash-loop attempts that Docker cannot clean up (orphaned in the container network namespace). Even after full Colima VM restarts, `/proc/net/tcp` showed these ports as completely free — confirming the issue is at the **containerd/Docker internal network layer**, not kernel-level. Port 48500/4801 has been proven working with fresh high-range values that have never been used before.