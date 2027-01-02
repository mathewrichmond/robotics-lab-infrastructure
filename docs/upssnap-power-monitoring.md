# UPSNap Power Control & Monitoring — Current State, Drift Findings, Per-Host Onboarding Checklist

**Last verified against live data on 2026-10-05.** Sources checked: `hosts/*/SETUP.md`, `provisioning/ansible/onboard-node.yml`, `scripts/upsnap-register-stack.sh`, `docs/service-registry.md`, plus direct read-only queries of the running UPSNap database (see "Data provenance" below). WoL was wired end-to-end on 2026-10-05 (see "WoL path" below); service mapping + device rows were converged to the live compose stacks the same day. Late the same day the Colima VM was switched to **bridged** mode (lab VLAN `192.168.0.210`) and the in-VM broadcast path was verified — see the update note at the end of "WoL path".

## Scope

This document covers exactly what must be true **on each non-Shannon lab host** for it to participate in UPSNap's two jobs:
1. **Remote shutdown** — Shannon reaches out over SSH with a break-glass key and powers the machine off cleanly.
2. **Wake-on-LAN (WoL)** — Shannon broadcasts a magic packet on the LAN; the target NIC listens even when powered down, bringing the machine back up.

Plus the third thing UPSNap does today that is easy to overlook: **service-level monitoring** (`ping_cmd` + per-port status checks) so the dashboard flips offline→online as services come up. This section documents what is actually wired right now, where repo docs disagree with live state, and exactly which steps still need doing per host before any of this can be trusted in an outage scenario.

## WoL path (wired 2026-10-05)

The UPSNap container runs inside **Colima's NAT (shared-mode) VM**, whose only LAN is `192.168.5.0/24` (default gw `192.168.5.2`). Its broadcasts **cannot reach the lab VLAN `192.168.0.0/24`**, so a `wake_cmd` that just fires a magic packet *from inside the container* would go nowhere. The documented "WoL broadcast via host net" assumption is therefore NOT satisfied by the current VM network mode (the 2026-10-04 rebuild came up in `shared`/NAT mode, not the bridged mode the older `setup.sh` describes).

So WoL is bridged onto the Mac (shannon `.15`, the always-up host that **is** on the lab VLAN):

- **Mac-side sender:** `/Users/labadmin/bin/lab-wol <MAC> [dest]` — broadcasts a 102-byte magic packet to `192.168.0.255:9` (directed subnet broadcast).
- **UPSnap `wake_cmd`** (per control-plane device row) shells out to that helper over the mounted break-glass key:
  `ssh -i /keys/maint … labadmin@192.168.0.15 /Users/labadmin/bin/lab-wol <MAC> 192.168.0.255`
- **Host-side NIC WOL:** oppy's control NIC (`enp1s0`, `atlantic`) supports `ethtool -s wol g` and is set + cron-persisted (`/etc/cron.d/wol-enp1s0`). **spark** (`r8127`) and **fermi** (`r8125`) expose no `wol` node to ethtool — they rely on the **BIOS/UEFI WoL** the operator enabled (no key-based root on either, so OS-level WOL can't be set from the maintenance key).
- **Verified 2026-10-05:** full chain container→ssh→Mac→`lab-wol` sent 102 bytes for spark's MAC; UPSNap healthy; new `.167`/`.52` rows flipped online in monitoring.

Wired `wake_cmd`s (control rows): spark `.163` → `4c:bb:47:2a:90:2f`, fermi `.148` → `78:72:64:44:5c:91`, oppy `.17` → `04:7b:cb:a9:3b:30`.

> **Update 2026-10-05 (post-incident, bridged mode):** the Colima VM was recreated with
> `--network-mode bridged --network-address --network-interface en0` and now sits on the lab
> VLAN at `192.168.0.210` (VM root disk was wiped in the recreate — see `docs/backup-restore.md`
> incident notes). In that mode the UPSNap container's broadcasts **do reach the lab VLAN**:
> verified by having the Mac (en0, on the VLAN) capture the VM's `UDP:9` magic packets
> (3-for-3 received from `192.168.0.210`). A direct in-container `wake_cmd`
> (busybox/python one-liner: `FF×6 + MAC×16` to `192.168.0.255:9` with `SO_BROADCAST`) is
> therefore now possible and would retire the ssh hop entirely. **Decision (accepted):**
> keep the ssh-hop `wake_cmd`s for now — during the test window all three lab nodes were
> hard power-off (not a wakeable sleep state), so no end-to-end wake was observed from
> either sender; wake-or-not depends on each target's BIOS/UEFI WoL + power state, which
> the relay-level test cannot distinguish. Re-test end-to-end (and optionally flip the
> three `wake_cmd`s to the direct broadcast form) when a node is next available to power
> on. The NAT-mode caveat above describes the pre-2026-10-05 state and is kept for context.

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

**Converged 2026-10-05** (migration `/Users/labadmin/tmp-ops/upsnap-wol-migrate-20261005.sql`, pre-migration backup `upsnap-data.db.pre-wol-20261005-204531`). All four lab hosts are registered with a control-plane row + data-plane uplink row(s), matching `provisioning/ansible/inventory.ini`'s group mapping: `[compute]`=spark-902f.local + oppy.local, `[storage]`=fermi.local, plus Shannon itself (`[gateway]`).

| Host | Control-plane IP / MAC | Data-plane IP(s) / MAC(s) | Shutdown cmd wired? | Ping monitoring wired? | Wake cmd wired? |
| :--- | :--- | :--- | :--- | :--- | :--- |
| fermi.local (Asustor ADM NAS) | `192.168.0.148` / `78:72:64:44:5c:91` (control bond0 = LACP eth0+eth1, r8125) — **yes**: `ssh -i /keys/maint … labadmin@192.168.0.148 sudo systemctl poweroff` | The old `.149` data row was **deleted 2026-10-05** (no such NIC on host; `.149:22` closed; no port associations). Control row now carries its own `timeout 3 nc -z .148 22` ping. | Yes (control row) | Yes (control row) | **Yes** — BIOS WoL → `wake_cmd` → `lab-wol 78:72:64:44:5c:91` |
| spark-902f.local (NVIDIA DGX Spark GB10) | `192.168.0.163` / `4c:bb:47:2a:90:2f` (control enP7s7, r8127) — **yes**: same SSH/`sudo systemctl poweroff` pattern | `.166`/`.167` (`…:90:30`, `…:90:34`) — IPs **corrected 2026-10-05** from the stale `.164`/`.165`; both have `nc -z` pings | Yes (control row) | Yes (control + both uplinks) | **Yes** — BIOS WoL → `wake_cmd` → `lab-wol 4c:bb:47:2a:90:2f` |
| oppy.local (Ubuntu inference node, re-imaged 2026-10-01) | `192.168.0.17` / `04:7b:cb:a9:3b:30` (control enp1s0, atlantic) — row **created 2026-10-05** replacing the deleted Windows-era `.108` row; poweroff = `… labadmin@192.168.0.17 sudo systemctl poweroff` | `.52` (`c4:62:37:03:02:26`, 10GbE uplink, row **added 2026-10-05**) + `.156` (`c4:62:37:03:02:27`, 100GbE, MAC **corrected** 2026-10-05) — both have `nc -z` pings | Yes (control row) | Yes (control + both uplinks) | **Yes** — OS WOL (`ethtool -s enp1s0 wol g` + cron) → `wake_cmd` → `lab-wol 04:7b:cb:a9:3b:30` |
| shannon.local (this Mac, gateway) | `192.168.0.15` / `f0:18:98:ec:32:03` | n/a (single NIC) | **No** shutdown command (it IS the always-up host) | **No** wake_cmd | **No** |

Service-port mapping was also converged 2026-10-05 to the live compose stacks (40 port rows): spark triton host ports corrected `8000/8001/8002` → `9000/9001/9002` and the stale `Ollama:11434` row dropped; oppy `.17` now lists `SSH:22 VLLM-http:8000 VLLM-metrics:9005 VLLM-A2000:8001 LiteLLM-router:4000 Netdata:19999`; shannon gained the dev-plane ports (`code-server:8443`, `Dockge:5001`, `lab-mcp:9100`). `scripts/upsnap-register-stack.sh` was updated the same day to (a) carry `wake_cmd` and (b) target the corrected row IDs/IPs, so re-running it now **converges** the DB instead of regressing it.

## Drift / mismatch findings vs. repo docs & configs

1. **RESOLVED 2026-10-05 — Spark hardware description.** The "Supermicro server 'spark-902f …'" labels were rewritten to "NVIDIA DGX Spark GB10 Blackwell" on all three spark rows during the WoL migration. (Supermicro was never involved; `docs/buildout.md` is the source of truth.)
2. **RESOLVED 2026-10-05 — Fermi `.149` inferred MAC.** Confirmed against fermi's live `ip link`/`ip addr`: the `.149` interface does not exist (control plane is bond0 = LACP eth0+eth1 at `.148`, both slave MACs `…:5c:91`), so the `.149` device row was **deleted** (no port associations; `.149:22` closed). No WoL is aimed at a `.149` address.
3. **RESOLVED 2026-10-05 — Oppy UPSNap records stale.** The Windows-era `.108` row (Windows `shutdown /s /t 60 /f`) was **deleted** and replaced by control row `r9f8025a19c7237` (`Oppy-2.5gbe(.17)`, MAC `04:7b:cb:a9:3b:30`, Linux `sudo systemctl poweroff`), with a new `.52` 10GbE uplink row and the `.156` MAC corrected to `c4:62:37:03:02:27`. Port mapping synced to the live compose stack (VLLM 8000/9005, A2000 8001, LiteLLM 4000, Netdata 19999 + SSH).
4. **RESOLVED 2026-10-05 — `wake_cmd` now wired on all three control rows** (spark `.163`, fermi `.148`, oppy `.17`), bridged to the Mac via `/Users/labadmin/bin/lab-wol` because the UPSNap container's Colima NAT VM can't broadcast onto the lab VLAN (see "WoL path" above). The "WoL broadcast via host net" wording in `README.md`/`gateway-manual.md`/`SETUP.md`/`service-registry.md` should be read as "the always-up gateway originates the packet on the lab VLAN," not "the container broadcasts directly."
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
- [x] **RESOLVED 2026-10-05** — Confirmed against fermi's live `ip link`/`ip addr`: the `.149` NIC does not exist (control plane is `bond0` = LACP `eth0`+`eth1` at `.148`, both slaves MAC `…:5c:91`); the `.149` row was deleted (no port associations, `.149:22` closed). No WoL is aimed at `.149`.
- [x] **WoL enabled 2026-10-05** — BIOS/UEFI WoL toggle is ON (operator-confirmed). The r8125 driver exposes no `wol` node to ethtool, so OS-level WOL isn't available; the `wake_cmd` targets the BIOS path via `lab-wol 78:72:64:44:5c:91`. **A supervised live wake test is still outstanding** (power fermi off via UPSSnap, then trigger the row's wake_cmd and confirm it comes back).

### spark-902f.local (DGX Spark GB10 Blackwell compute node)
Shutdown path is already wired identically to fermi (`sudo systemctl poweroff`). **WoL enablement on the host itself is ALREADY HANDLED by existing tooling** — do not reinvent it:
- [x] `provisioning/ansible/onboard-node.yml` (targets `[compute]`, which now includes oppy too since its 2026-10-01 re-image) runs `ethtool -s <iface> wol g` plus a reboot-persistence cron job as part of standard node onboarding. **NOTE (2026-10-05):** spark's control NIC `enP7s7` is `r8127`, which exposes **no** `wol` node to ethtool (verified: `ls /sys/class/net/enP7s7/device/wol` → no such file; `ethtool` shows no "Wake-on" line). So the OS-level `ethtool wol g` task is a no-op on spark — it relies on **BIOS/UEFI WoL** (operator-confirmed enabled), same as fermi. The `wake_cmd` targets the BIOS path via `lab-wol 4c:bb:47:2a:90:2f`. A supervised live wake test is still outstanding.
- [x] **RESOLVED 2026-10-05** — UPSNap NIC-row descriptions rewritten to "NVIDIA DGX Spark GB10 Blackwell" (was "Supermicro server"). Data-uplink IPs also corrected `.164`/`.165` → `.166`/`.167` and MACs `…:90:30`/`…:90:34`.
- [ ] SOL/IPMI: description fields note "candidate for IPMI shutdown config" but `sol_enabled=0` everywhere — no actual SOL wiring exists yet. This is a future enhancement (remote console + power control via BMC), not part of current scope; leave as-is until there's an explicit decision to invest in it.

### oppy.local (Ubuntu 26.04 inference workstation — re-imaged from Windows 2026-10-01)
Now a standard Linux node in `[compute]`, so the usual Linux tooling applies:
- [x] SSH key auth from Shannon → `labadmin` (UID 1001) exists with the maintenance key path from the Windows era; confirm key-only sshd (`PasswordAuthentication no`) after the re-image.
- [x] **RESOLVED 2026-10-05 — UPSNap rows updated**: Windows-era `.108` row deleted; control row `r9f8025a19c7237` = `Oppy-2.5gbe(.17)` (MAC `04:7b:cb:a9:3b:30`, `sudo systemctl poweroff`), new `.52` 10GbE uplink row `rceefb6c1b42c0e`, `.156` MAC corrected to `c4:62:37:03:02:27`. Ports synced to live compose (VLLM 8000/9005, A2000 8001, LiteLLM 4000, Netdata 19999 + SSH). `scripts/upsnap-register-stack.sh` oppy block re-pointed to the new row IDs.
- [ ] **Verify live** that `sudo systemctl poweroff` over the break-glass SSH path works as `labadmin` (sudo group confirmed present 2026-10-01; oppy has **NOPASSWD** sudo, so this is the cleanest supervised poweroff test target).
- [x] **WoL enabled 2026-10-05** — `sudo ethtool -s enp1s0 wol g` succeeded on oppy (`atlantic` driver: `Supports Wake-on: pg` → `Wake-on: g`), and persisted via `/etc/cron.d/wol-enp1s0` (`@reboot root /usr/sbin/ethtool -s enp1s0 wol g`). `wake_cmd` → `lab-wol 04:7b:cb:a9:3b:30`.

### shannon.local (this Mac — gateway host where UPSNap itself runs)
- [ ] No shutdown command wired into UPSNap today despite it being listed as a device row; if full-lab power testing ever includes shutting down the gateway itself, this needs to be added deliberately and tested separately from the other three hosts (it's not covered by `[compute]`/`[storage]`/`[workstations]` roles at all).
- [x] **WoL sender is the Mac (not the container) — 2026-10-05.** Note the *current* Colima VM is in `shared`/NAT mode (`192.168.5.0/24`), **not** the bridged mode the older `setup.sh` describes, so the container's broadcast domain does NOT reach the lab VLAN. WoL therefore originates on the Mac (shannon `.15`, always up, on `192.168.0.0/24`) via `/Users/labadmin/bin/lab-wol`, invoked from the container over the mounted break-glass key. Verified end-to-end 2026-10-05 (container→ssh→Mac→102-byte packet sent for spark's MAC). If Colima is later rebuilt in bridged mode, the container could originate packets directly and the `wake_cmd` ssh-hop could be simplified.

## Before any live power test

1. ~~Resolve the two-database divergence first~~ — **DONE 2026-09-13** (see "Data provenance" section): there is now exactly one canonical store (named volume `gateway-stack_upsnap_data`) and it's confirmed to be what docker actually mounts at runtime; the orphaned bind-path copy was renamed aside as a backup, so force-recreating the container can no longer silently switch stores mid-test.
2. ~~Confirm each host's WoL enablement at its own NIC/firmware level~~ — **DONE 2026-10-05** (oppy OS-level `wol g` + cron; spark + fermi BIOS WoL operator-enabled).
3. ~~Wire `wake_cmd` values into the canonical store~~ — **DONE 2026-10-05** (three control rows, bridged to `/Users/labadmin/bin/lab-wol` on the Mac; verified the container→Mac→packet chain). `scripts/upsnap-register-stack.sh` now carries `wake_cmd` and converges.
4. **Remaining: one supervised live power test per host** — power the host off (via the row's `shutdown_cmd` or UPSSnap), then trigger its `wake_cmd` and confirm it returns (check reachability via `prometheus_targets` / a follow-up `upsnap_ports` after ~30 s). Oppy is the cleanest first target (NOPASSWD sudo poweroff + OS-level WoL). Do these when a host is under your control, not during a real outage window.

## 2026-12-26 — Store corruption, wipe-and-reseed, and hardening

The canonical store (`~/gateway-data/upsnap/data.db`, host bind since 2026-12-21) was found **corrupted**: PocketBase returned `disk I/O error (522)` on the devices query and the ping cron crash-looped. The old store plus backups were moved aside to `~/gateway-data/upsnap/corrupt-20261226/` (kept for forensics, not restored) and the store was rebuilt:

1. **Fresh DB** — removed `data.db`, started the container, let PocketBase re-init the schema (the `pbinstall` prompt in the log is the installer landing page, not an error).
2. **Superuser re-creation** — `docker exec upsnap /app/upsnap superuser upsert "$UPSNAP_SUPERUSER_EMAIL" "$UPSNAP_SUPERUSER_PASSWORD"` with the canonical creds from `~/gateway-stack/.env`. **Now automated**: the upsnap compose service (repo `hosts/shannon/docker-compose.yml`) wraps the entrypoint to run `superuser upsert` when `UPSNAP_SUPERUSER_*` are set (from `env_file: /var/lab/gitops/shannon.env`) before `exec /app/upsnap serve` — a wiped/recreated pb_data can no longer silently fall back to the installer account.
3. **Device + port re-seed** — direct-SQLite script at `~/gateway-data/upsnap-seed/seed_sqlite.py` (+ `devices.tsv`, `ports.tsv`): 8 devices, 41 ports. **PocketBase JSON-column gotchas**: `devices.ports` and `devices.groups` must be JSON arrays (`["id1","id2"]`) — a comma-joined string makes the ping cron fail with `Failed to find all relation records`; NOT NULL text fields need `""`, not NULL; the `ports` table has no device FK (association lives only in `devices.ports`). Live ids after the re-seed are recorded in the comment block of `scripts/upsnap-register-stack.sh` (which was updated in the same change to target the host bind instead of the dead `gateway-stack_upsnap_data` named volume and to carry the new row ids).
4. **Secret in Vault** — `secret/upsnap` now holds `UPSNAP_SUPERUSER_EMAIL`/`UPSNAP_SUPERUSER_PASSWORD` (canonical, matches `~/gateway-stack/.env`).
5. **MCP power tool** — the real API is `GET /api/upsnap/{wake|shutdown|reboot|sleep}/{device-id}` with a superuser Bearer token (verified against the v5 binary). The MCP `upsnap_power_action` tool previously posted to a nonexistent `api/collections/devices/actions/execute-command` path and has been fixed.
6. **MCP token caching** — `lab_mcp` caches the PocketBase auth token per container lifetime; after **any** store rebuild run `docker restart lab_mcp` or `upsnap_devices`/`upsnap_ports` return 401.

## 2027-01-01 — Empty dashboard + SSO login failure after the re-bootstrap

Two user-visible symptoms followed the 2026-12-26 store rebuild; both are
resolved, and the second one is a permanent gotcha of the PocketBase fork:

1. **"No devices here" / "Missing or invalid authentication" toast** — the
   browser was holding a PocketBase auth token minted by the *pre-rebuild*
   database. After the re-bootstrap every old token is invalid ("unknown
   authorization token" 401s), and the UpSnap frontend keeps the stale token
   in localStorage across reloads, so the dashboard renders empty until the
   user logs out/in. **Fix: sign in again** (password or SSO). There is no
   server-side remediation — the token is client state. If the login page
   itself 401-loops, hard-reload `/login/` to clear the client store.
2. **OAuth2/SSO popup failing with 400 "no client associated with connection
   ID `<state>`"** — the PB fork's `/api/oauth2-redirect` handler looks the
   `state` query param up as a **live realtime clientId**
   (`SubscriptionsBroker().ClientById(state)`), not as an opaque CSRF token.
   The PocketBase JS SDK (≥0.28) satisfies this by *replacing* the
   auth-methods `state` with its realtime SSE clientId before navigating the
   popup. A client that passes the server-issued `state` through unchanged
   (older SDK, custom integration, or a popup whose SSE connection died)
   gets a deterministic 400 and authentik sends the user back with the error.
   Verified server-side 2027-01-01: `GET /api/oauth2-redirect?state=<clientId>&code=X`
   returns 200 and publishes on `@oauth2`; the same call with the
   auth-methods `state` always 400s. Password login is unaffected and remains
   the reliable fallback. **Not a redirect-URI problem:** the plain registered
   URI `https://upsnap.robotics-lab.org/api/oauth2-redirect` passes
   authentik's strict-mode check whenever the URL is built the way the SDK
   builds it (the authURL's trailing `redirect_uri=` empty param *filled* with
   the absolute callback URL, state echoed as the SSE clientId —
   re-verified 2027-01-01, authorize returns 200). An apparent "plain URI 400"
   from a scripted test is almost always a URL-construction bug in the test,
   not a provider misconfiguration.
3. **SSO login succeeds but the dashboard says "Please ask the admin to grant
   you permissions to existing devices or to create new ones."** — UpSnap
   scopes device visibility per-user through the `permissions` collection
   (one record per `user`, unique-indexed; `read`/`power`/`update`/`delete`
   each hold the list of device ids that user may act on). The OAuth2 login
   auto-creates a PocketBase `users` record for the authentik identity (e.g.
   `akadmin`) but grants it **no** `permissions` record, so a first-time SSO
   user sees zero devices. The local superuser (`000000000000001`) owns the
   seeded devices and has its own `permissions` row; the SSO user does not.
   **Fix (runtime, durable):** as a superuser, create a `permissions` record
   for the SSO user mirroring the superuser's — `read` + `power` on every
   device id (leave `update`/`delete`/`create` empty unless the user should
   administer devices):
   `POST /api/collections/permissions/records` with
   `{"user":"<ssoUserId>","read":[...deviceIds],"power":[...deviceIds]}`.
   The record lives in `pb_data`, so it survives restarts/redeploys; it is
   only lost on a full `pb_data` wipe — which also wipes the devices and the
   superuser's own permissions row, so the whole store is re-seeded by hand
   anyway. Enumerate devices with
   `GET /api/collections/devices/records` and the SSO user id with
   `GET /api/collections/users/records` (superuser token required; the
   `permissions` `createRule` is `null`, so only a superuser can seed it).
   The SSO popup path itself is healthy: the frontend opens a popup to
   authentik's `/application/o/authorize/` with the correct `client_id`, PKCE
   challenge, and `redirect_uri=https://upsnap.robotics-lab.org/api/oauth2-redirect`
   (verified end-to-end 2027-01-01 — popup completes, redirects back, and the
   dashboard renders all devices once the permissions row exists). Full
   re-verification 2027-01-01, after all upstream fixes: server-side chain
   (authentik login → authorize → code → token with `sub=akadmin` +
   `groups=['authentik Admins','lab-admins']` → PB users + permissions rows →
   8 devices) **and** a real-browser dashboard load both pass; the SSO user's
   `permissions` row (`read`+`power` on all 8 device ids) is what makes the
   dashboard render.

## 2027-01-02 — Blank page again after a gateway restart (stale token, same class)

The same stale-token symptom recurred after the shannon gateway stack
restarted (~05:32 UTC). The compose entrypoint's `superuser upsert` ran on
every start and **re-created the superuser record with a new PocketBase id**
(`uc98k7tu1llzit…`, replacing `000000000000001`); every token minted under the
old id (browser sessions for *any* user, the `lab_mcp` cache) became invalid,
so browsers holding a pre-restart token show "Missing or invalid
authentication" / an empty dashboard even though devices, ports, and all
`permissions` rows survived intact.

**Fix: re-login** — the UpSnap login page (or a hard reload of `/login/` if
the app 401-loops) then sign in with the superuser password or the
"Log in with authentik (SSO)" button. Verified end-to-end 2027-01-02: SSO
popup → authentik akadmin login → redirect back → dashboard renders all 8
devices from the user's own browser. After any such restart also run
`docker restart lab_mcp` so the MCP token cache re-authenticates (same
gotcha as §2026-12-26 item 6).

Blast-radius rule of thumb: a gateway restart should NOT log users out of
UpSnap. If it does, suspect the superuser record was recreated (check
`GET /api/collections/_superusers/records` for a changed `id` / fresh
`updated` timestamp) rather than assuming a pb_data wipe.
