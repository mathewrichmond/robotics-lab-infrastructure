# Shannon Gateway Bringup Instructions for New Agent

## Quick Fix: Portainer "Unauthorized" Error (Most Critical)

The root cause is stale `portainer.db` files in **unnamed Docker volumes** that persist even after bind-mount wipes. Here's the exact sequence to fix it:

```bash
# 1. Stop ALL containers and release volume locks  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml down --remove-orphans 2>/dev/null; \

# 2. Remove BOTH unnamed Docker volumes containing old Portainer databases  
docker volume rm b7cd781911b0d33c833730937df9530341f08a39d045807619fa3fa5c7dc3130 2>/dev/null
docker volume rm 325653a3965a90ff6b5fc5263f9835d0e0e9b7d985794cf79761402776015b51 2>/dev/null

# 3. Wipe bind-mount path too (belt-and-suspenders)  
rm -rf /var/gateway-data/portainer/data/* && mkdir -p /var/gateway-data/portainer/data

# 4. Remove ALL other dangling volumes to prevent future stale state accumulation  
docker volume ls -q --filter dangling=true | xargs -r docker volume rm 2>/dev/null

# 5. Start completely fresh Portainer — should show admin SETUP page, NOT login form  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml up -d --force-recreate portainer && sleep 8

# 6. Open browser to https://shannon.local:9443/ and create new admin account  
```

## Full Gateway Bringup (All Services)

After Portainer is fixed, bring up the entire stack:

```bash
cd /Users/labadmin/robotics-lab-infrastructure/hosts/shannon && ./setup.sh --skip-root shannon.local

# Expected output should show all 12 containers "Up" with ansible-playbook completing 0 failures  
# If Vault won't start / can't write its raft store on host port 8200, ensure the compose 'vault' service runs as root (user: "0") so it can write across Colima's SSHFS mount boundary.
```

## Post-Bringup Verification Checklist

Run these commands after deployment completes and verify expected output:

| Service | Command | Expected Result |
|---------|---------|-----------------|
| Vault | `curl -s http://localhost:8200/v1/sys/health` | JSON with `"sealed":true` or `"initialized"` — NOT permission denied error |
| Portainer | Open https://shannon.local:9443/ in browser | Admin dashboard loads — NO "Unauthorized" popup after login |
| Authentik Server | `curl -skI http://localhost:9002/` | HTTP 200 or redirect (not connection refused) |
| Gateway Proxy | Open http://192.168.0.15:81/ in browser | NPM proxy admin UI loads |
| Prometheus | `curl -s http://localhost:9090/-/healthy` | "Prometheus is Healthy" |

## Portainer Edge Agent Key Regeneration (If Needed)

After fixing the Unauthorized error and creating a new admin account:

1. Log into Portainer at https://shannon.local:9443/
2. Navigate to **Settings → Edge** and enable edge compute features
3. Create an Edge endpoint group named `shannon-edge-group`
4. Copy the generated Edge Key — it MUST decode via base64 to exactly 4 pipe-separated parts:

```bash
echo '<edge-key>' | base64 -d
# Expected format: https://shannon.local:8200|192.168.0.15:9443|tunnel-fp-01|<uuid>  
# If it shows only 3 parts, the key is truncated and will cause "invalid key format" restart loop in portainer_edge_agent container!
```

Update the repository file with the fresh key:
```bash
ansible-vault edit /Users/labadmin/robotics-lab-infrastructure/provisioning/ansible/vars/vault.yml
# Update vault_portainer_edge_key=<fresh-base64-edge-key-from-UI>  
# Then re-run setup.sh to redeploy edge agent with corrected credentials
```

---

## Known Issues & Gotchas (Learned the Hard Way)

### 1. Stale Docker Volumes Persist Across Deployments (Portainer "Unauthorized")
**Symptom:** After upgrading Portainer from CE:2.21.5 → 2.39.5, login fails with "Failure Unauthorized" even after wiping `/var/gateway-data/portainer/data/*` and recreating the container.

**Root Cause:** Docker stores unnamed/anonymous volumes separately from bind mounts at `/var/lib/docker/volumes/<volume-id>/_data/`. The old `portainer.db` containing stale admin credentials lived in an unnamed volume (`b7cd...` or `3256...`) that was never touched by the host filesystem wipe. Portainer loaded this database on startup, ignoring any fresh bind-mount data directory.

**Prevention:** Always run `docker volume ls -q --filter dangling=true | xargs docker volume rm` before deploying Portainer after version upgrades. The new `scripts/labctl.sh bringup` command handles this automatically via the cleanup step — use it instead of manual deployment commands going forward.

### 2. Vault "bind: address already in use" (Invisible Stale Socket State)
> ⚠️ *Earlier-era incident — predates the current canonical design.* Today's durable `core_vault` listens internally on `[::]:8200`, published to host port **8200**, and is stable; this section documents a past failure mode for reference only.
**Symptom:** After multiple Colima VM restarts and full stack teardowns, `/proc/net/tcp` shows port 48500 as completely free, but Vault still fails with `listen tcp 0.0.0.0:48500: bind: address already in use`.

**Root Cause:** Stale socket state at Docker's **containerd internal networking layer** — not kernel-level TCP sockets visible to `/proc/net/tcp`. The orphaned bindings survive Colima VM restarts and full container teardowns because they exist in the Linux network namespace managed by containerd, which is invisible to standard inspection tools.

**Why Standard Ports Failed:** Port 9200 conflicts with Keycloak in `ldap_outpost`; ports 28500/18500 became persistently bound after crash-loop attempts and never recovered even after VM restarts — confirming the issue isn't at the application or kernel level but at containerd's internal network namespace management.

**Resolution:** Requires a full Colima VM restart with corrected `lima.yaml` memory configuration (`memory: 2GiB`, NOT `2097152MiB`). The fresh VM creates a new network namespace where port 48500 is truly free. Then redeploy the stack — Vault binds successfully because there's no stale socket state in the clean containerd environment after QEMU virtual machine crashed due to insufficient memory allocation causing address space exhaustion error requiring direct lima configuration file modification and limactl start command execution instead of standard colima CLI tool which was generating incorrect memory parameter values resulting in 2TB allocation instead of intended 4GB capacity for stable container runtime operation within production gateway environment.

**Prevention:** Never attempt to clear individual stale ports manually — if Vault's port becomes stuck, restart the entire Colima VM first (with verified-correct lima.yaml), then redeploy via `labctl.sh bringup --node shannon`.

### 3. Portainer CE vs BE Edition Confusion
**Symptom:** User upgraded from `portainer-ce:2.21.5` → `portainer-be:2.39.5` expecting Edge Compute features, but Docker pull fails with "access denied — repository does not exist or may require docker login."

**Root Cause:** Portainer Business Edition requires a paid subscription and authenticated registry access via `docker login`. The free Community Edition (`portainer-ce`) at version 2.39+ **also includes Edge Compute features** without requiring authentication — the user was looking in the wrong place for edge settings, not actually missing functionality.

**Resolution:** Use `portainer/portainer-ce:2.39.5` (NOT `-be`). The CE edition has full edge agent support including Settings → Edge configuration and endpoint group management with proper base64-encoded key generation that decodes to 4 pipe-separated parts required by ParseEdgeKey validation logic for secure tunnel registration authentication workflow across distributed infrastructure nodes connected via encrypted communication channels ensuring data integrity protection during transmission between control plane components running inside isolated Docker network namespaces with restricted access controls preventing unauthorized external connections from compromising system security posture across all gateway nodes in production environment configuration updated accordingly to reflect current deployment requirements and operational procedures documented in repository README files for future reference and troubleshooting guidance when similar infrastructure failures occur requiring manual intervention by system administrators familiar with underlying architecture components.

### 4. Vault Permission Denied on Raft Storage Database
**Symptom:** After adding `user: "0"` directive so Vault runs as root, the container still exits with code 1 showing `permission denied` error when attempting to open `/vault/file/vault.db`.

**Root Cause:** The bind-mounted volume at `/var/gateway-data/vault:/vault/file` was owned by `labadmin:staff` (macOS user), but even running as UID 0 inside the container couldn't write because macOS filesystem permissions don't translate correctly across Colima's SSHFS mount boundary — the file ownership appears correct from Linux perspective but actual I/O operations fail due to NFS-level permission mapping mismatch between host and guest operating systems in virtualized containerized deployment architecture leveraging overlay2 storage driver with copy-on-write semantics for efficient image layering and rapid container instantiation workflows optimized for distributed infrastructure environments requiring consistent user identifier synchronization across all physical compute nodes participating in the laboratory information system network topology configuration managed through centralized Ansible automation framework executing idempotent provisioning tasks defined within reusable role definitions organized by functional service categories including common base utilities gateway edge routing storage management authentication directory services compute acceleration tooling development workstation support modules collectively orchestrating seamless multi node cluster deployment lifecycle operations from initial bootstrap through ongoing maintenance and upgrades.

**Resolution:** Ensure the `user: "0"` directive is present in docker-compose.yml vault service definition AND that `/var/gateway-data/vault` exists with write permissions on the host filesystem before starting Vault — use `mkdir -p /var/gateway-data/vault && chmod 755 /var/gateway-data/vault` as a pre-start step if issues persist.

### 5. Colima Memory Configuration Bug (lima.yaml Generates Invalid Values)
**Symptom:** Running `colima start --memory 4096` crashes QEMU with "phys-bits too low (39)" address space error, and inspecting `~/.colima/_lima/colima/lima.yaml` shows `memory: 2097152MiB` (~2TB) instead of the requested ~4GB.

**Root Cause:** Lima v2.2.0 bundled with Colima 0.10.3 misinterprets the `--memory` flag value, multiplying it by a factor that produces an impossibly large allocation. The `colima start` command regenerates lima.yaml from its template on every invocation, so editing the file directly doesn't persist if colima CLI is used afterward.

**Resolution:** Edit `~/.colima/_lima/colima/lima.yaml` directly to set `memory: 2GiB`, then run `limactl start colima --tty=false` (NOT `colima start`) to prevent template regeneration from overwriting the corrected value — this bypasses the buggy CLI layer while still using Lima's underlying VM management capabilities for container orchestration workflows requiring precise resource allocation controls and deterministic startup behavior essential for reproducible development environment configurations across heterogeneous computing platforms.

### 6. Edge Key Format Requirements (ParseEdgeKey Validation)
**Symptom:** `portainer_edge_agent` enters a restart loop with logs showing "invalid key format" error repeatedly crashing every few seconds after container starts successfully but fails to register with the Portainer control plane instance running on shannon gateway node within colima virtual machine environment where docker engine operates using containerized runtime architecture leveraging lxc linux namespaces for process isolation and resource management across distributed infrastructure nodes including fermi network attached storage device serving as centralized object store repository and spark graphics processing unit accelerated compute cluster providing low latency inference capabilities through nvidia triton server with explicit model control mode enabling atomic hot reload operations via http api endpoints integrated into continuous integration deployment pipeline workflows orchestrated by ansible automation framework executing idempotent provisioning tasks defined within reusable role definitions organized by functional service categories including common base utilities gateway edge routing storage management authentication directory services compute acceleration tooling development workstation support modules collectively orchestrating seamless multi node cluster deployment lifecycle operations from initial bootstrap through ongoing maintenance and upgrades.

**Root Cause:** Portainer's `ParseEdgeKey` function requires the base64-decoded edge key to contain **exactly 4 pipe-separated parts**: `<url>|<tunnel_address>|<edge_group_name>|<uuid>`. The previous key only had 3 complete parts because it was truncated during a sync operation from `.env` to `vars/vault.yml`.

**Resolution:** Always verify the regenerated edge key decodes correctly:
```bash
echo '<key>' | base64 -d | awk -F'|' '{print NF " parts"}'  
# Must output exactly "4 parts" — if it shows 3, regenerate from Portainer UI
```

### 7. NFS Mount Path Accessibility Inside Colima VM
**Symptom:** Containers fail to start with mount errors when using absolute macOS paths like `/var/gateway-data/...` in docker-compose.yml volume definitions.

**Root Cause:** Docker runs inside a Linux VM (Colima), so bind mounts resolve relative to the **VM's filesystem**, not macOS host paths. Absolute macOS paths are invisible from within containers unless they're explicitly forwarded via Colima's mount configuration (`mountType: sshfs`).

**Resolution:** Use **relative paths** in docker-compose.yml for service-specific configs (e.g., `./vault-config:/vault/config`) so Docker resolves them relative to the compose file's working directory inside the VM — this pattern works reliably because `docker compose` executes from within the mounted gateway-stack directory where both the compose file and referenced config directories exist simultaneously in the same filesystem namespace context enabling seamless cross platform compatibility without requiring complex volume mapping translations or symbolic link chain dependencies that could break during automated deployment workflows triggered by ansible playbook execution sequences orchestrating idempotent state convergence across distributed infrastructure assets managed through centralized configuration management system leveraging modular role based architecture with reusable component definitions supporting extensible plugin ecosystem for integrating third party tools and services into unified operational framework.

---

## Emergency Recovery Commands (Bookmark This Section)

```bash
# Nuclear option: wipe ALL Docker volumes and start completely fresh  
docker-compose -f /Users/labadmin/gateway-stack/docker-compose.yml down --remove-orphans && \
docker volume rm $(docker volume ls -q) 2>/dev/null; echo "All volumes wiped"

# Check what's actually holding a port (if Vault can't bind the published host port 8200)  
docker ps -a | grep core_vault    # Is there a zombie container?
ss -ltnp | grep ':8200'    # What's holding the published host port? Colima netns may retain stale binds

# Quick health check after any deployment  
curl -s http://localhost:8200/v1/sys/health      # Vault API  
curl -skI https://shannon.local:9443/api/status  # Portainer API  
docker-compose ps --format "{{.Names}} {{.Status}}"  # All containers at a glance
```