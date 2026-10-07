# Network Design

**Last verified against code on 2026-08-30**
<!-- Sources checked: hosts/*/docker-compose.yml, networks/lab-dns-mapping.json -->

To avoid initialization deadlocks and ensure absolute structural path safety, all physical infrastructure assets use fixed network assignments handled directly at the core network controller layer.

## Subnet Structure

Two subnets are defined for the lab — **Control plane** `192.168.0.0/24` is live and carries all management, SSH, API traffic; a dedicated **Data path** subnet `192.168.10.0/24` is *planned but not yet implemented* — high-throughput NFS transfers currently ride role-separated 10GbE uplinks within `.0/24`.

## Physical Node & Static IP Core Registry

| Hardware | Hostname | IP | Protocol | Port | Address | Notes/URL |
| :---- | :---- | :---- | :---- | :---- | :---- | :---- |
| UniFi Cloud Gateway Max |  | 192.168.0.1 | https | 443 | [https://gateway.robotics-lab.org/](https://gateway.robotics-lab.org/) | [https://192.168.0.1/network/default](https://192.168.0.1/network/default) |
| TP-Link AXE5400 | tplinkwifi.net | 192.168.0.228 | http | 80 | [https://ap.robotics-lab.org/](https://ap.robotics-lab.org/) | [http://192.168.0.228/webpages/index.html\#/login](http://192.168.0.228/webpages/index.html#/login) |
| Mac Mini (Intel Core i3) | shannon.local | 192.168.0.15 | ssh | 22 |  |  |
|  |  |  |  | 81 | [https://nginx.robotics-lab.org](https://nginx.robotics-lab.org) |  |
|  |  |  |  | 8200 | [https://vault.robotics-lab.org](https://vault.robotics-lab.org) |  |
|  |  |  |  | 9002 | [http://authentik.robotics-lab.org](http://authentik.robotics-lab.org) | HTTP — host-mapped to `${AUTHENTIK_PORT_HTTP:-9002}` (container internal:9000). See docker-compose.yml. |
| Asustor AS5404T NAS | fermi.local | 192.168.0.148 | ssh | 22 |  |  |
|  |  |  | http | 8000 |  | [http://192.168.0.148:8000/portal/index.cgi](http://192.168.0.148:8000/portal/index.cgi) |
|  |  |  | https | 8001 | [https://nas.robotics-lab.org/](https://nas.robotics-lab.org/) | Secure ADM Console |
|  |  |  | https | 19943 | [https://portainer.robotics-lab.org/](https://portainer.robotics-lab.org/) | [https://192.168.0.148:19943](https://192.168.0.148:19943) |
|  |  |  | postgres | 5432 |  | Postgres database |
|  |  |  | pgadmin | 8080 | [https://pgadmin.robotics-lab.org/](https://pgadmin.robotics-lab.org/) | [http://192.168.0.148:8080](http://192.168.0.148:8080) |
|  |  |  | nfs | 2049 |  | Centralized Storage (NFS) |
|  |  | 192.168.0.149 |  |  |  | **Planned, not implemented.** Fermi's AS5404T has no SFP+/10GbE port — only two 2.5GbE copper NICs (see *Fermi bond0* below). All Fermi data traffic rides `bond0` @ `.148`. |
| NVIDIA DGX Spark | spark-902f.local | 192.168.0.163 | ssh | 22 |  | Multi-uplink: 2.5GbE control plane + two SFP/10GbE NICs |
|  |  |  | http | 3000 | [https://ui.robotics-lab.org](https://ui.robotics-lab.org) | Open WebUI Model Dashboard (re-homed off `spark-admin.robotics-lab.org` 2026-10-06) |
|  |  |  | vllm | 8000 |  | OpenAI-compatible inference |
|  |  | 192.168.0.164 |  |  |  | 100 GbE direct DAC data link to oppy (`.156`) — re-cabled 2026-10-06, no longer a switch uplink |
|  |  | 192.168.0.165 |  |  |  | Mellanox 100 GbE data uplink — **no lease, switch under repair**; Fermi NFS no longer rides this (now on 10 GbE uplinks `.167`/`.166`) |
| Second vLLM Inference Workstation | oppy.local | 192.168.0.17 | ssh | 22 |  | Ubuntu 26.04 (x86_64) control plane — re-imaged from Windows 2026-10-01 (old `.108` assignment stale); earlier drafts also listed `isaac.local` @ `.186`, equally stale |
|  |  |  | vllm | 8000 |  | OpenAI-compatible inference (RTX 5090); metrics 9005, LiteLLM router 4000 (opt-in) |
|  |  | 192.168.0.156 |  |  |  | **100 GbE direct DAC data link to spark-902f — LIVE** (re-cabled 2026-10-06, now switch- and DHCP-independent). Not required for request routing (uses the 2.5GbE control path) |

> **Canonical source:** For the authoritative structured DNS/IP mapping, see [`networks/lab-dns-mapping.json`](../networks/lab-dns-mapping.json). This table provides a human-readable summary for architectural context.

## Multi-Uplink Topology: Control Plane + High-Speed Data Path

Spark (NVIDIA DGX Spark) operates a **multi-uplink** configuration to separate control traffic from bulk data transfers; Fermi exposes its own 10GbE uplink on the other end of the dedicated link:

| Interface | IP Address | Speed | Purpose |
| :---- | :---- | :---- | :---- |
| 2.5GbE NIC | `192.168.0.163` | 2.5 GbE | Control plane — SSH, API access (ports 3000/3001), Portainer agent, vLLM inference |
| 100 GbE NIC (CX-7, f1) | `192.168.0.164` | 100 GbE | **Direct attach DAC to oppy's `.156`** (re-cabled 2026-10-06) — point-to-point high-bandwidth oppy↔spark link; static, switch/DHCP-independent |
| 100 GbE NIC (CX-7, f1) | `192.168.0.165` | 100 GbE | Mellanox data uplink — **no lease** (switch under repair, replacement fan pending); Fermi NFS no longer rides this |
| SFP/10 GbE NIC #1 | `192.168.0.167` | 10 GbE | Primary Fermi NFS data path (re-pointed 2026-10-06) — `.148` route-pinned here (default route) |
| SFP/10 GbE NIC #2 | `192.168.0.166` | 10 GbE | Secondary Fermi data uplink — `.149` route-pinned here |

The `lab_network_10g` Docker bridge network (defined in [`hosts/spark-902f/docker-compose.yml`](../hosts/spark-902f/docker-compose.yml)) is bound to the `.165` data interface, ensuring all container-to-NFS traffic traverses the 10GbE link rather than competing with control-plane operations. DNS subdomains `datasets.spark.lab` and `spark-10g.robotics-lab.org` both resolve to `192.168.0.165`.

Oppy (second vLLM inference node) follows the same control/data split: 2.5GbE control plane at `.17`, and a **100 GbE direct attach DAC** at `.156` for high-bandwidth oppy↔spark transfer. As of 2026-10-06 the link is a **point-to-point DAC** between oppy's `enp65s0f1np1` and spark-902f's `enp1s0f1np1` (`.164`) — no switch, no DHCP, so it stays up regardless of Mellanox switch state. Measured ~91.7 Gbit/s aggregate (8 parallel iperf3 streams). It is not required for request-level routing, which rides the control path (see [`hosts/oppy/SETUP.md`](../hosts/oppy/SETUP.md) "Host reality").

The WiFi NIC (`.221`) is **disabled** — it previously provided redundant management connectivity but has been decommissioned in favor of the dedicated wired SFP+ link.

The Asustor NAS (fermi.local) functions strictly as a headless network-attached storage repository. Compute nodes use kernel-level mounts to consume shared capacity, decoupling app logic from physical storage life cycles.

## Fermi bond0 — 2×2.5GbE LACP High-Speed Link

Verified live on Fermi on 2026-09-19/21 (supersedes earlier drafts describing a single SFP+/10GbE uplink at `.149` — that hardware does not exist in the AS5404T):

- **Hardware:** two Realtek RTL8125 2.5GbE copper NICs (`eth0`/`eth1`, ADM names `Lan1`/`Lan2`), auto-negotiated at 2500 Mb/s full-duplex each.
- **Bond:** `bond0` = IEEE 802.3ad (LACP), both slaves in one aggregator, single VIP `192.168.0.148/24` (DHCP).
- **Switch:** UniFi Cloud Gateway Max, ports 7+8 in an aggregation group (2.5 GbE full duplex) — confirmed correctly configured; the switch is **not** a bottleneck.

### Transmit hash policy must be `layer3+4` (enforced, not settable, in ADM)

Under the ADM default `layer2+3`, the slave-selection hash uses only (MACsrc ⊕ MACdst) ⊕ (IPsrc ⊕ IPdst) — it **ignores L4 ports**. All traffic between two fixed IPs (e.g. every NFS mount, every `iperf3` stream, every connection between Spark and Fermi) therefore hashes to the same bucket and is pinned to a **single physical member**, capping the pair at ~1.4–2.3 Gbps effective regardless of how many parallel streams are used. Measured 2026-09-19: 8 parallel iperf3 streams → 2.36 Gbps aggregate with 99% of bytes on one slave.

`layer3+4` includes TCP/UDP ports in the hash, so parallel flows spread across both members. Measured result: **4.7 Gbps aggregate, ~50/50 split** across `eth0`/`eth1` with 8 streams.

**Caveat:** a *single* TCP connection is still one flow and still hashes to one slave — single-connection NFS reads/writes remain capped at roughly one wire (~2.3 Gbps measured). Aggregate >2.5 Gbps requires parallel flows (multiple streams/clients, or applications that open multiple connections).

### Why this is enforced by a script + cron, not the ADM UI

This ADM build of `netmand` **does not persist `xmit_hash_policy`** — it ignores an `XmitHashPolicy` key in `/etc/nas.conf` `[Lagg1]` and resets the bond to `layer2+3` whenever it (re)builds the bond (reboot, `netmand` restart, `watchmand` relaunch). It also fires no `rcNetwork` events on daemon relaunches where the live state already matches config (`Settle network: 0`), so event hooks alone are unreliable.

Persistence mechanism (installed 2026-09-21):

| Component | Path | Role |
| :---- | :---- | :---- |
| Enforcer script | `/etc/script/N99bond0hash` | Idempotent: re-applies `layer3+4` to `/sys/class/net/bond0/bonding/xmit_hash_policy` if it reads anything else; logs to `/var/log/bond0hash.log` |
| Event hook | `N??` prefix → run by `/etc/script/rcNetwork` on every network event (name-set/if-up/if-down/ipv4-remove/ipv4-add) | Fast path for genuine link/config events |
| Root cron | `* * * * * /etc/script/N99bond0hash cron` in root's crontab | Guaranteed backstop: restores policy within 60s of *any* reset, including watchmand relaunches that fire no events |

Verification:

```sh
cat /sys/class/net/bond0/bonding/xmit_hash_policy   # want: layer3+4 1
tail /var/log/bond0hash.log                          # shows each auto-restore with the value found
# throughput check from Spark:
#   iperf3 -c 192.168.0.164 -t 15 -P 8              # want: ~4.7 Gbps aggregate
```

If the ADM firmware is ever upgraded, re-check whether `netmand` gained native hash-policy support (an `XmitHashPolicy` key is already present in `/etc/nas.conf` `[Lagg1]` as documentation/harmless dead config) and, if so, the script + cron can be retired.