# Oppy — Simulation & Physics Workstation Setup

**Host:** `oppy.local` · **OS:** Windows 11 Pro + Docker Desktop · **Role:** simulation/physics workloads (Isaac Sim / MuJoCo-class) with first-class lab citizenship like fermi/spark.

## Network Identity

| Interface | IP Address | Purpose |
| :---- | :---- | :---- |
| Intel iNIC (2.5GbE, VLAN .0/24) | `192.168.0.108` | Control plane — SSH (:22), Portainer Edge agent traffic, API access |
| SFP+/10GbE data uplink | `192.168.0.156` | High-throughput data path for dataset/model transfers to/from Fermi NAS |

> **Note:** earlier drafts of the bringup plan listed this machine as `.186`; that assignment is stale after the NIC reconfiguration and no longer appears in live ARP or Upsnap. The two records above are authoritative (match UniFi client table + Upsnap inventory).

## What This Node Provides (parity with Linux nodes)

| Capability | fermi/spark equivalent | Oppy implementation |
| :---- | :---- | :---- |
| Break-glass SSH access | `labadmin` user + maintenance key (Linux nodes) | `setup.ps1` step 2–3: local admin user `labadmin`, public-key-only sshd, strict ACLs on `authorized_keys` |
| Portainer Edge endpoint | `portainer_edge_agent` container self-registering to Shannon's Portainer CE | same image/tag (`portainer/agent:2.21.5`) via Docker Desktop — see `docker-compose.yml`; edge ID `oppy-edge-node-01` is provisioned by the gateway role alongside fermi/spark keys (written into this directory's `.env`) |
| Monitoring visibility | Upsnap device record + registered service ports; Netdata per host | Upsnap records exist for both NICs (.108/.156); add a monitoring sidecar here once the sim stack lands, then register its port in `docs/service-registry.md` and the Upsnap `ports` table |

## First Boot (on Oppy)

```powershell
# 1. Copy the PUBLIC maintenance key from your Mac first:
#    scp ~/.ssh/labadmin-maintenance.pub labadmin@oppy.local:C:/Users/<you>/.ssh/maint.pub

# 2. Run setup as Administrator:
powershell -ExecutionPolicy Bypass -File hosts\oppy\setup.ps1 -MaintenancePubKeyPath C:\Users\<you>\.ssh\maint.pub
```

The script is idempotent — safe to re-run after Windows updates or image resets. Use `-SkipDocker` if Docker Desktop isn't installed yet, then re-run without it.

## Verification (from any operator machine)

```bash
ssh -i ~/.ssh/labadmin-maintenance labadmin@oppy.local 'whoami'        # → labadmin
curl -s http://shannon.local:9000/api/endpoints | python3 -m json.tool       # contains "oppy-edge-node-01" once registered
./scripts/labctl.sh status --node oppy                                       # compose ps via docker CLI on the node
```

## Troubleshooting

| Symptom | Cause / Fix |
| :---- | :---- |
| SSH key rejected, no error hint | Windows OpenSSH silently ignores `authorized_keys` with loose ACLs — re-run step 3 of `setup.ps1`; confirm with `icacls C:\Users\labadmin\.ssh` (only that user + SYSTEM should have grants) |
| `Add-WindowsCapability` fails offline | Install manually: Settings → Optional Features → Open Server; or `winget install Microsoft.OpenSSH.Server`, then continue from script step "start sshd" |
| Edge agent never registers in Portainer | `.env` still has placeholder key — gateway bringup (`roles/gateway/tasks/portainer.yml`) writes the real one into this directory's `.env`; restart container after copying it over. Also confirm Shannon's Portainer has `EnforceEdgeID=false` (the portainer role enforces this automatically). |
| Port 22 bound but auth loops to password prompt | Client offered no key — use `-i ~/.ssh/labadmin-maintenance`. Password login is disabled by design on this node. |

## Adding The Simulation Stack Later

1. Define services in `docker-compose.yml` (placeholder section already present) + variables in `.env.template`.
2. Register every published port in [`docs/service-registry.md`](../../docs/service-registry.md) with exposure classification.
3. Insert the same ports into Upsnap's `ports` table for both device records (.108/.156) so they appear as offline→online automatically when containers start — see the monitoring baseline notes in `docs/full-lab-bringup-plan.md`.