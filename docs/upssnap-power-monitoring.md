# UPSNap Power Control & Monitoring — Current State, Drift Findings, Per-Host Onboarding Checklist

**Last verified against live data on 2026-09-13.** Sources checked: `hosts/*/SETUP.md`, `provisioning/ansible/onboard-node.yml`, `scripts/upsnap-register-stack.sh`, `docs/service-registry.md`, plus direct read-only queries of the running UPSNap database (see "Data provenance" below).

## Scope

This document covers exactly what must be true **on each non-Shannon lab host** for it to participate in UPSNap's two jobs:
1. **Remote shutdown** — Shannon reaches out over SSH with a break-glass key and powers the machine off cleanly.
2. **Wake-on-LAN (WoL)** — Shannon broadcasts a magic packet on the LAN; the target NIC listens even when powered down, bringing the machine back up.

Plus the third thing UPSNap does today that is easy to overlook: **service-level monitoring** (`ping_cmd` + per-port status checks) so the dashboard flips offline→online as services come up. This section documents what is actually wired right now, where repo docs disagree with live state, and exactly which steps still need doing per host before any of this can be trusted in an outage scenario.

## Data provenance & caveat about "the" database

UPSnap runs inside Colima on Shannon (see `hosts/shannon/docker-compose.yml`, service block ~lines 200–280).

## Data provenance & caveat about "the" database — RESOLVED 2026-09-13

There were **two independent SQLite databases both holding device rows**, and they had genuinely diverged — verified via numeric-only fingerprints (`COUNT(*)`, `MAX(strftime('%s',updated))`) plus a full IP-list diff, not just row counts:

| Store | Location | Device rows before reconciliation | Notes |
| :--- | :--- | :--- | :--- |
| Named volume `gateway-stack_upsnap_data` | `/var/lib/docker/volumes/gateway-stack_upsnap_data/_data` inside the Colima VM | **27** (missing `Fermi-10gbe(.149)`) | This is what `docker inspect upsnap --format '{{json .Mounts}}'` shows as the live container's actual mount source. Any API/UI edit made through UPSNap since it was last synced only ever landed here — including a deliberate rename of Fermi `.148` to "Fermi-**5**gbe(.148)" that existed only in this store. |
| Bind-mount path `/var/gateway-data/upsnap` | Colima-VM-local filesystem path, previously declared by both this repo's `hosts/shannon/docker-compose.yml` and referenced as canonical in `scripts/upsnap-register-stack.sh`'s own header comment (both now corrected) | **28** (complete set including `.149`) | Was an orphaned copy — nothing running read or wrote it today; macOS-side `/var/gateway-data/upsnap` is a separate empty directory on the host filesystem entirely unrelated to the Colima-VM one of the same name. |

A third named volume (`gateway_stack_upsnap_data`, underscore variant) also exists but is empty/stale ("no such table: devices") — ignore it entirely; do not target it for any query or migration.

### Reconciliation performed 2026-09-13
The live named-volume store was kept as canonical (it's what `docker inspect upsnap --format '{{json .Mounts}}'` confirms docker actually mounts at runtime, so no force-recreate/restart was needed). The single missing row from that store — `Fermi-10gbe(.149)` / `192.168.0.149` / MAC `78:72:64:44:5c:92`, id `y26yvsitfrbe87j` — was copied in via a SQLite `ATTACH DATABASE` + `INSERT ... SELECT` merge; the deliberate "Fermi-5gbe(.148)" rename already present in this store was preserved (not regressed by the merge). Post-merge verification confirmed 28 device rows, no duplicate IPs (`GROUP BY ip HAVING c>1` empty), `_superusers`=1 and `ports`=31 untouched.

The orphaned bind-path copy's file has been renamed out of its active location inside the Colima VM to `/var/gateway-data/upsnap/data.db.pre-merge-backup.20260913-084733` (a separate pre-rename backup also exists at `/home/labadmin.guest/upsnap-backups/20260913-084733/bindpath_data.db.bak`). There is now exactly one live UPSNap database, and it is the one docker actually mounts — no further reconciliation step or force-recreate risk remains for this issue.

### Operational gotcha discovered during the merge
Mounting a bind-path with `:ro` breaks SQLite's `ATTACH DATABASE` on Colima/VirtioFS ("unable to open database file") even though plain single-database reads work fine in read-only mode; omitting `:ro` (rw mount) works correctly and returns correct data. Also, `.read /q.sql` cannot be mixed inline after an `ATTACH` statement on one `sh -c` line — put ALL statements including the `ATTACH ... AS OLD;` inside the `.sql` file itself and invoke it via `.read`. SQL files must live under `$HOME/tmp-ops/` (`/tmp` is not shared into the VM).

## Current state per lab host (what UPSNap actually holds today)

All four lab hosts are registered with two or three NIC records each (control-plane + data-plane), matching `provisioning/ansible/inventory.ini`'s group mapping: `[compute]`=spark-902f.local + oppy.local (oppy moved in from `[workstations]` on 2026-10-01 after its Windows → Ubuntu re-image), `[storage]`=fermi.local, plus Shannon itself (`[gateway]`) tracked in its own row since it's where UPSNap runs and needs to be able to shut down/wake itself too for full-lab power testing.

| Host | Control-plane IP / MAC | Data-plane IP(s) / MAC(s) | Shutdown cmd wired? | Ping monitoring wired? | Wake cmd wired? |
| :--- | :--- | :--- | :--- | :--- | :--- |
| fermi.local (Asustor ADM NAS) | `192.168.0.148` / `78:72:64:44:5c:91` — **yes**: `ssh -i /keys/maint ... labadmin@192.168.0.148 sudo systemctl poweroff` | `192.168.0.149` / `78:72:64:44:5c:92` — no shutdown cmd, but has ping check (`timeout 3 nc -z .149 22`) | Asymmetric across the two NIC records (control-plane twin has shutdown+no-ping; data-plane twin is inverted) | No wake_cmd on either record |
| spark-902f.local (DGX Spark GB10 Blackwell compute node) | `192.168.0.163` / `4c:bb:47:2a:90:2f` — **yes**: same SSH/`sudo systemctl poweroff` pattern as fermi | `.164`/`.165` (`...:90:31`, `...:90:35`) — no shutdown cmd, both have ping checks | Same asymmetric split as fermi | No wake_cmd on any of the three records |
| oppy.local (Ubuntu inference workstation, re-imaged 2026-10-01) | **STALE IN UPSNAP**: row still holds the Windows-era `.108` + `shutdown /s /t 60 /f`; the live control IP is now `192.168.0.17` (Ubuntu, x86_64) and the poweroff command must become the Linux `ssh -i /keys/maint ... labadmin@192.168.0.17 sudo systemctl poweroff` pattern (same as fermi/spark) — re-sync via `scripts/upsnap-register-stack.sh` (its oppy block is updated for this) | `.156` (`5c:06:22:08:14:32`) — no shutdown cmd, has ping check; **100GbE Mellanox link DOWN (switch overheating, fan pending)** — ping check will read down until then | Same asymmetric split as the other two hosts | No wake_cmd on either record |
| shannon.local (this Mac, gateway) | `192.168.0.15` / `f0:18:98:ec:32:03` | n/a (single NIC) | **No** shutdown command wired at all in UPSNap today | **No** wake_cmd |

Cross-check against `scripts/upsnap-register-stack.sh`: its declared `shutdown_cmd`/`ping_cmd` strings for fermi/oppy/spark/shannon match exactly what's stored in both database copies — no drift found between "what the sync script declares" and "what's actually persisted." The divergence is purely which physical file holds that data, not a content disagreement about the commands themselves.

## Drift / mismatch findings vs. repo docs & configs

1. **Spark hardware description is wrong in UPSNap.** All three spark NIC rows' `description` field says `"Supermicro server 'spark-902f ...'"`, but `docs/buildout.md` identifies spark as an NVIDIA DGX Spark GB10 Blackwell unit — Supermicro is not involved anywhere else in this lab's inventory. This is a stale/incorrect label carried into UPSNap; harmless functionally (nothing keys off the free-text description) but misleading to anyone reading the dashboard cold.
2. **Fermi `.149` MAC was inferred, never independently verified** — its own description field admits: "MAC inferred from sibling :5c:9x pattern." Fine for now since it's only used for monitoring/ping purposes and that NIC has no shutdown or wake command wired anyway, but worth confirming against `ip link` on fermi before trusting any WoL magic packet aimed at it.
3. **Oppy UPSNap records are stale after the 2026-10-01 Ubuntu re-image.** The stored rows still target the Windows-era control IP `.108` with a Windows `shutdown /s /t 60 /f` command; the live control IP is `.17` and the poweroff path is now the Linux `sudo systemctl poweroff` pattern. `docs/service-registry.md`'s oppy section (vLLM :8000, metrics :9005, router :4000, Netdata :19999, Edge agent) is the source of truth for what the stack exposes — re-sync with `scripts/upsnap-register-stack.sh` (oppy block already updated for the new IP/ports/command) once the device rows are pointed at `.17`.
4. **No `wake_cmd` exists for any of the 28 device rows.** This contradicts `README.md`, `docs/gateway-manual.md`, `hosts/shannon/SETUP.md`, and `docs/service-registry.md`'s own description of UPSNap ("WoL broadcast via host net") as if wake capability were already working. It is not wired anywhere yet — this is the single biggest gap before any live power test can happen (see checklist below).
5. **Kalman(.168) MAC looks like a placeholder**: `00:a0:c9:00:00:00` has an all-zero lower half, which is unusual for a real NIC address. Not one of the four lab hosts in scope here, but flagged since it would silently fail WoL/ping checks if ever relied on without anyone noticing why.
6. **Fermi's shutdown command syntax (`sudo systemctl poweroff`) is only partially validated.** Fermi self-describes as "Asustor ADM (Ubuntu/Debian-based Linux)" and its own `SETUP.md` troubleshooting section references `systemctl status nfs-server`, so systemd being present there is plausible — but this was never verified live against fermi itself before writing that exact string into UPSNap. Treat as "likely works" not "confirmed works."
7. **Oppy's shutdown path changed with the re-image (supersedes the old Windows finding).** The old Windows `shutdown /s /t 60 /f` path (which depended on a `SeShutdownPrivilege` grant) no longer applies: oppy is Ubuntu and `labadmin` is in the `sudo` group (verified 2026-10-01), so the standard `sudo systemctl poweroff` pattern used on fermi/spark applies — but like finding 6, it should get one supervised live test before being trusted in an outage window.

## Per-host onboarding checklist (what must be true ON EACH HOST)

### Common prerequisites (all hosts: fermi, spark-902f, oppy)
- [ ] A dedicated **control-plane NIC** with a stable LAN IP reachable from Shannon's bridged interface (this is what UPSNap's SSH-based shutdown command targets — never the data-plane uplink).
- [ ] An OpenSSH server running as user `labadmin`, accepting key auth only, using the same private-key material that lives at `/Users/labadmin/.ssh/labadmin-maintenance` locally and is mounted read-only into the upsnap container at `/keys/maint` (see `hosts/shannon/docker-compose.yml`). Verify with: `ssh -i /Users/labadmin/.ssh/labadmin-maintenance labadmin@<ip> 'echo ok'`.
- [ ] The host registered in `provisioning/ansible/inventory.ini` under its correct group (`[storage]` fermi / `[compute]` spark + oppy / `[gateway]` shannon) — this determines which Ansible roles apply to it.

### fermi.local (Asustor ADM NAS, Ubuntu/Debian-based Linux)
Shutdown path is already wired and cross-checked against the sync script; remaining work:
- [x] SSH key auth from Shannon → verified working pattern per `hosts/fermi/setup.sh` + repo memory notes.
- [x] Shutdown command stored in UPSNap (`sudo systemctl poweroff`) — matches what's declared in `scripts/upsnap-register-stack.sh`.
- [ ] **Verify live** that `systemctl poweroff` actually works on Asustor ADM specifically (not just generic Debian), since this exact string was never executed for real before being written into UPSNap. Do a supervised test with fermi under your control, not during an actual outage window.
- [ ] Confirm the `.149` data-plane NIC MAC against `ip link show` output directly on fermi (currently inferred from sibling pattern only).
- [ ] WoL: no existing mechanism found specific to Asustor ADM in-repo — check whether its firmware exposes a BIOS/UEFI "Wake on LAN" toggle and confirm it's enabled at the hardware level before assuming Shannon can wake it; nothing in the repo currently enables or verifies this.

### spark-902f.local (DGX Spark GB10 Blackwell compute node)
Shutdown path is already wired identically to fermi (`sudo systemctl poweroff`). **WoL enablement on the host itself is ALREADY HANDLED by existing tooling** — do not reinvent it:
- [x] `provisioning/ansible/onboard-node.yml` (targets `[compute]`, which now includes oppy too since its 2026-10-01 re-image) already runs `ethtool -s <iface> wol g` plus a reboot-persistence cron job as part of standard node onboarding. Just confirm this playbook has actually been run against spark at least once and that `ethtool <iface>` shows `Wake-on-g` in its output today; if not, re-run the WoL task from that playbook rather than writing new steps here.
- [ ] Fix UPSNap's three NIC-row descriptions to say "NVIDIA DGX Spark GB10 Blackwell" instead of "Supermicro server."
- [ ] SOL/IPMI: description fields note "candidate for IPMI shutdown config" but `sol_enabled=0` everywhere — no actual SOL wiring exists yet. This is a future enhancement (remote console + power control via BMC), not part of current scope; leave as-is until there's an explicit decision to invest in it.

### oppy.local (Ubuntu 26.04 inference workstation — re-imaged from Windows 2026-10-01)
Now a standard Linux node in `[compute]`, so the usual Linux tooling applies:
- [x] SSH key auth from Shannon → `labadmin` (UID 1001) exists with the maintenance key path from the Windows era; confirm key-only sshd (`PasswordAuthentication no`) after the re-image.
- [ ] **Update UPSNap rows** — control IP `.108` → `.17`, poweroff command → `sudo systemctl poweroff`, add stack ports (vLLM 8000 / metrics 9005 / router 4000 / Netdata 19999) per `docs/service-registry.md`; `scripts/upsnap-register-stack.sh`'s oppy block is already updated for this (run it once the device rows are re-pointed).
- [ ] **Verify live** that `sudo systemctl poweroff` over the break-glass SSH path works as `labadmin` (sudo group confirmed present 2026-10-01, but the exact UPSNap path hasn't been exercised).
- [ ] WoL: `onboard-node.yml`'s `ethtool -s <iface> wol g` path now applies (oppy is in `[compute]`) — run it against oppy and confirm `ethtool enp1s0` shows `Wake-on-g`; BIOS/UEFI WoL toggle still needs a one-time check since the re-image reset platform state.

### shannon.local (this Mac — gateway host where UPSNap itself runs)
- [ ] No shutdown command wired into UPSNap today despite it being listed as a device row; if full-lab power testing ever includes shutting down the gateway itself, this needs to be added deliberately and tested separately from the other three hosts (it's not covered by `[compute]`/`[storage]`/`[workstations]` roles at all).
- [ ] WoL: Shannon is macOS on Colima with `--network-mode bridged --network-interface en0` launched specifically so its broadcast domain can reach the LAN for WoL purposes (`hosts/shannon/setup.sh`, launchd plist under `launchd/com.shannon.gateway-colima.plist`) — but since no target host has a working wake path yet either side of that bridge is currently untested end-to-end.

## Before any live power test

1. ~~Resolve the two-database divergence first~~ — **DONE 2026-09-13** (see "Data provenance" section): there is now exactly one canonical store (named volume `gateway-stack_upsnap_data`, 28 device rows) and it's confirmed to be what docker actually mounts at runtime; the orphaned bind-path copy has been renamed aside as a backup file under `/var/gateway-data/upsnap/data.db.pre-merge-backup.<ts>` inside the Colima VM, so force-recreating the container can no longer silently switch stores mid-test.
2. Confirm each host's WoL enablement at its own NIC/firmware level (per-host checklist above), since none of that has been verified working yet on any machine in scope.
3. Only then wire `wake_cmd` values into the canonical store (`gateway-stack_upsnap_data`, via `scripts/upsnap-register-stack.sh` or direct API calls — see "How to update UPSNap records" section), starting with a single supervised test per host before trusting them during a real outage window.
