# GPU Driver Management — Pinning, Guarding, and Deliberate Upgrades

Runbook for keeping the NVIDIA driver on GPU compute nodes (oppy, spark) in a
consistent state, and for performing driver upgrades deliberately instead of
having them happen silently.

## Why this exists

`oppy_vllm` went down twice because of the same failure mode:

| Date | Userspace libs | Loaded kernel module | Effect |
|---|---|---|---|
| 2026-12-18 | moved 595.99.02 → 595.112.07 by unattended-upgrades | stayed 595.99.02 (machine up 14 days) | NVML broken → vLLM GPU prestart hook failed → crash loop for 2 days |
| 2026-12-28 | moved 595.112.07 → 595.112.13 by apt upgrade | stayed 595.112.07 | same: `oppy_vllm` never started; fixed by reboot |

NVIDIA drivers are **two-part**: userspace libraries (installed by apt as a
package) and the kernel module (compiled by DKMS and loaded by the kernel at
boot). Userspace can be upgraded under a running system, but the kernel keeps
running the OLD module until reboot. Version mismatch → NVML failure → every
container with a GPU prestart hook (vLLM) fails to start.

Neither the Docker compose stacks nor the app-deploy (promote) path owns host
driver state. This is host-management territory, covered by the
`gpu-driver-pin` Ansible role.

## What the `gpu-driver-pin` role does

Part of `provisioning/ansible/mgmt-converge.yml` (play targeting `[compute]`,
tag `gpu`). On each run it:

1. **Probes installed driver packages** via dpkg (`nvidia-driver-*`,
   `nvidia-dkms-*`, `libnvidia-*`, `nvidia-container-*`). Hosts with no
   driver packages no-op — the role is safe fleet-wide.
2. **`apt-mark hold`s** the driver packages so `apt upgrade` / `apt install`
   can never move them.
3. **Deploys an unattended-upgrades blacklist**
   (`/etc/apt/apt.conf.d/99-lab-nvidia-freeze`). This is the critical piece:
   the *hold* stops manual apt operations, but the **silent unattended timer**
   is what actually caused both incidents. The drop-in keeps everything else
   receiving unattended security patches — only the driver is frozen.
4. **Deploys the guard exporter** (`scripts/nvidia-driver-exporter.py` →
   `/usr/local/bin/`, systemd unit `nvidia-driver-exporter.service`) serving
   Prometheus metrics on **:9102**.

### Exporter metrics

| Metric | Meaning |
|---|---|
| `nvidia_driver_userspace_version{node,version}` | version reported by `nvidia-smi` |
| `nvidia_driver_kernel_version{node,version}` | version of the loaded kernel module (`/proc/driver/nvidia/version`) |
| `nvidia_driver_mismatch` | 1 when userspace and kernel disagree (or smi unreadable) |
| `nvidia_smi_failure` | 1 when `nvidia-smi` cannot run (NVML broken — GPU containers cannot start) |

Alerts live in `hosts/shannon/services/prometheus/gpu-driver-rules.yml`
(`NvidiaDriverMismatch`, `NvidiaNvmlFailure`, both critical, 2m `for:`),
scraped by the `gpu-driver` job in `prometheus.yml.j2`.

## Run it

```bash
# from the workstation
./scripts/manage.sh converge --limit oppy     # one node
./scripts/manage.sh converge                  # all nodes
```

Or via the mgmt-converge GitHub workflow / MCP `mgmt_converge` tool (operator
tier), tag `gpu`. First apply should be checked with `check=true` first.

## Deliberate driver upgrade (the maintenance window)

Do this whenever a driver update is actually wanted — never let apt decide:

1. **Open the window** — on the workstation (or with vault access), converge
   with the hold disabled:

   ```bash
   ./scripts/manage.sh converge --limit oppy -e gpu_driver_hold=false
   ```

   The role unholds the driver packages. The unattended-upgrades blacklist
   stays on by default, so the silent timer still cannot fire mid-window.
   (If the blacklist is also wanted off temporarily:
   `-e gpu_unattended_blacklist_enabled=false` — then re-converge without that
   flag afterwards.)

2. **Upgrade** (SSH to the node):

   ```bash
   sudo apt update
   sudo apt install nvidia-driver-<new-version>   # or apt upgrade for a patch bump
   ```

3. **Reboot immediately** — the reboot is not optional; it is what syncs the
   loaded kernel module with the new userspace:

   ```bash
   sudo reboot
   ```

4. **Verify after reboot** (SSH back in):

   ```bash
   nvidia-smi                                    # works? correct new version?
   cat /proc/driver/nvidia/version               # matches nvidia-smi?
   curl -s localhost:9102/metrics | grep nvidia_driver   # mismatch=0, smi_failure=0
   ```

   Then confirm GPU containers came back (restart policy `unless-stopped`
   handles `oppy_vllm` automatically; give the model ~3 min to load).

5. **Close the window** — re-converge WITHOUT the extra-vars so the hold and
   blacklist are re-applied:

   ```bash
   ./scripts/manage.sh converge --limit oppy
   ```

6. Check the Prometheus UI (`/alerts`) shows no `NvidiaDriverMismatch` /
   `NvidiaNvmlFailure` for the node, and the `gpu-driver` target is `up`.

## Known loose ends / notes

- **openhands-runtime containers** have restart policy `no` — a node reboot
  strands them. Recover with
  `docker start <name>` and set `docker update --restart unless-stopped <name>`
  (deliberate per-container decision; not covered by this role).
- **spark's GB10 driver** is vendor-shipped (SBSA platform image) but
  dpkg-registered, so the same hold applies. If an NVIDIA platform update ever
  needs to move spark's driver, follow the same window procedure.
- The exporter is deliberately stdlib-only Python (no pip dependencies on
  hosts) so it survives any host Python situation short of no python3 at all.
- No Alertmanager yet — alerts are visible at `/alerts` in the Prometheus UI
  on shannon until routing lands.