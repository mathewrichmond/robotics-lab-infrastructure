# Network Design

**Last verified against code on 2026-07-26**
<!-- Sources checked: hosts/*/docker-compose.yml, networks/lab-dns-mapping.json -->

To avoid initialization deadlocks and ensure absolute structural path safety, all physical infrastructure assets use fixed network assignments handled directly at the core network controller layer.

## Subnet Structure

Two subnets are in use — **Control plane** is `192.168.0.0/24` (all management, SSH, API traffic); a dedicated **Data path** subnet `192.168.10.0/24` exists for Spark's SFP+/10GbE data NIC and high-throughput NFS transfers.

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
| NVIDIA DGX Spark | spark-902f.local | 192.168.0.163 | ssh | 22 |  | Dual-NIC: 2.5GbE control plane |
|  |  |  | http | 3000 | [https://spark-admin.gateway.lab](https://spark-admin.gateway.lab) | Open WebUI Model Dashboard |
|  |  |  | ollama | 11434 |  | Inference |
|  |  | 192.168.0.165 |  |  |  | SFP/10GbE data (NFS dataset-library mount) |
| ThinkStation P620 | isaac.local | 192.168.0.186 |  |  |  |  |

> **Canonical source:** For the authoritative structured DNS/IP mapping, see [`networks/lab-dns-mapping.json`](../networks/lab-dns-mapping.json). This table provides a human-readable summary for architectural context.

## Dual-Network Topology: Control Plane + High-Speed Data Path

Spark (NVIDIA DGX Spark) operates a **dual-NIC** configuration to separate control traffic from bulk data transfers:

| Interface | IP Address | Speed | Purpose |
| :---- | :---- | :---- | :---- |
| 2.5GbE NIC | `192.168.0.163` | 2.5 GbE | Control plane — SSH, API access (ports 3000/3001), Portainer agent, Ollama inference |
| SFP+/10GbE NIC | `192.168.0.165` | 10 GbE | Dedicated high-speed NFS data path — mounts Fermi's `dataset-library` volume at `/mnt/datasets:/datasets:ro` with tuned kernel options (`rsize=1M`, `wsize=1M`, `noatime`) for bulk dataset transfers |

The `lab_network_10g` Docker bridge network (defined in [`hosts/spark-902f/docker-compose.yml`](../hosts/spark-902f/docker-compose.yml)) is bound to the `.165` data interface, ensuring all container-to-NFS traffic traverses the 10GbE link rather than competing with control-plane operations. DNS subdomains `datasets.spark.lab` and `spark-10g.robotics-lab.org` both resolve to `192.168.0.165`.

The WiFi NIC (`.221`) is **disabled** — it previously provided redundant management connectivity but has been decommissioned in favor of the dedicated wired SFP+ link.

The Asustor NAS (fermi.lab) functions strictly as a headless network-attached storage repository. Compute nodes use kernel-level mounts to consume shared capacity, decoupling app logic from physical storage life cycles.