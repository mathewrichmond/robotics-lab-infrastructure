# **Infrastructure Design**

## **Network Architecture**

To avoid initialization deadlocks and ensure absolute structural path safety, all physical infrastructure assets use fixed network assignments handled directly at the core network controller layer.

### **Physical Node & Static IP Core Registry**

**Subnet Isolation:** 192.168.10.0/24 (Dedicated Lab Management VLAN)

| Hardware | Hostname | IP | Protocol | Port | Address | Notes/URL |
| :---- | :---- | :---- | :---- | :---- | :---- | :---- |
| UniFi Cloud Gateway Max |  | 192.168.0.1 | https | 443 | [https://gateway.robotics-lab.org/](https://gateway.robotics-lab.org/) | [https://192.168.0.1/network/default](https://192.168.0.1/network/default) |
| TP-Link AXE5400 | tplinkwifi.net | 192.168.0.228 | http | 80 | [https://ap.robotics-lab.org/](https://ap.robotics-lab.org/) | [http://192.168.0.228/webpages/index.html\#/login](http://192.168.0.228/webpages/index.html#/login) |
| Mac Mini (Intel Core i3) | shannon.local | 192.168.0.15 | ssh | 22 |  |  |
|  |  |  |  | 81 | [https://nginx.robotics-lab.org](https://nginx.robotics-lab.org) |  |
|  |  |  |  | 8200 | [https://vault.robotics-lab.org](https://vault.robotics-lab.org) |  |
|  |  |  |  | 9000 | [http://authentik.robotics-lab.org](http://authentik.robotics-lab.org) | [https://authentik.robotics-lab.org/if/admin/](https://authentik.robotics-lab.org/if/admin/) |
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

### Dual-Network Topology: Control Plane + High-Speed Data Path

Spark (NVIDIA DGX Spark) operates a **dual-NIC** configuration to separate control traffic from bulk data transfers:

| Interface | IP Address | Speed | Purpose |
| :---- | :---- | :---- | :---- |
| 2.5GbE NIC | `192.168.0.163` | 2.5 GbE | Control plane — SSH, API access (ports 3000/3001), Portainer agent, Ollama inference |
| SFP+/10GbE NIC | `192.168.0.165` | 10 GbE | Dedicated high-speed NFS data path — mounts Fermi's `dataset-library` volume at `/mnt/datasets:/datasets:ro` with tuned kernel options (`rsize=1M`, `wsize=1M`, `noatime`) for bulk dataset transfers |

The `lab_network_10g` Docker bridge network (defined in `hosts/spark-902f/docker-compose.yml`) is bound to the `.165` data interface, ensuring all container-to-NFS traffic traverses the 10GbE link rather than competing with control-plane operations. DNS subdomains `datasets.spark.lab` and `spark-10g.robotics-lab.org` both resolve to `192.168.0.165`.

The WiFi NIC (`.221`) is **disabled** — it previously provided redundant management connectivity but has been decommissioned in favor of the dedicated wired SFP+ link.

The Asustor NAS (fermi.lab) functions strictly as a headless network-attached storage repository. Compute nodes use kernel-level mounts to consume shared capacity, decoupling app logic from physical storage life cycles.

### **Storage Array Volume Mapping**

The default system folders (Admin, Public, Web) remain untouched to ensure firmware path stability. Your specialized home lab directory trees are explicitly provisioned alongside them within the Asustor ADM panel.

| Volume | Notes | Volume | User/Client | Permission |
| :---- | :---- | :---- | :---- | :---- |
| Docker | Docker data | SSD |  |  |
| postgres-data | Postgres database storage | SSD | LabAdmin | Read \+ Write |
| marinadb-data | MarinaDB database storage | SSD | LabAdmin | Read \+ Write |
| dataset-library | Managed dataset storage | HD | LabAdmin | Read \+ Write |

### **Shared Network Mount & Access Control Specifications**

* **Network File Protocol (NFSv4):** All compute nodes mount shared directories via native operating system tables during the boot sequence.
* **NFS IP Restrictions:** Shared volumes are rigidly whitelisted inside the Asustor ADM dashboard to respond only to the static control plane IPs.
* **NFS Squash Policy:** Every shared lab folder is locked to **No Mapping**. This forces all container processes to validate file modifications using a single standardized user identifier.

### **NAS Local Users**

| guest | 998 | No | Disabled |
| :---- | :---- | :---- | :---- |
| admin | 999 | Yes | Disabled |
| LabAdmin | 1000 | Yes | Active |
| matr | 1001 | Yes | Active |

## **Core System Software**

This matrix establishes exactly what software components are installed, their host virtualization layer, and where they run across the physical environment.

### **router.local (UniFi Cloud Gateway Max)**

* **Install Type:** Bare-metal native firmware (UniFi OS).
* **Software Components:**
  * **UniFi Network Controller Application Suite:** Configures internal lab subnets, handles DHCP leases, tracks multi-node MAC mappings, and implements firewall policies.
  * **Intrusion Prevention System (IPS):** Deep packet security analysis engine locked to max threshold protections across the lab management VLAN interface.

### **shannon.local (Mac Mini)**

* **Install Type:** Headless **Colima Engine** container virtualization wrapper running over macOS.
* **Software Components (Gateway Container Stack):**
  * **Nginx Proxy Manager:** The main reverse proxy handling all traffic interception, port mapping, and frontend routing.
  * **HashiCorp Vault:** Secure encrypted key storage engine. Handles API tokens, machine certificate structures, deployment variables, and raw administrative master access codes.
  * **Authentik Core & Identity Database Engine (PostgreSQL & Redis):** Master application registry dashboard panel, SSO authentication processing loops, and database persistence layers.
  * **Authentik LDAP Outpost Engine:** Exposes user property indices on network port 389 to provide uniform access records across devices.
  * **GitHub Integration & Portainer Control Plane:** Centralized repository synchronization with GitHub for orchestration blueprints and Portainer for unified container lifecycle management across the cluster.

### **fermi.local (Asustor AS5404T NAS)**

* **Install Type:** Native firmware deployment layer (**Asustor Data Master / ADM**).
* **Software Components:**
  * **Btrfs Storage Allocation Framework:** Low-level file engine operating over the Exos RAID 5 partition to handle background parity verification and data scrubbing tasks.
  * **NFSv4 Server Daemon Engine:** Coordinates continuous storage volume exports to compute node kernels.
  * **Private Docker Registry Container:** Dedicated local application storage node listening on internal port 5000 to buffer custom image drops compiled during software update cycles.
  * **Portainer-managed Docker stacks:** Centralized deployment of storage-adjacent services, including the PostgreSQL database, using declarative Compose stacks managed through the Portainer web interface.
  * **MinIO S3 Object Store (ports 9000/API + 9001/console):** High-performance S3-compatible object storage for ML datasets (`datasets` bucket), model artifacts (`models` bucket — used as MLflow artifact root via `s3://models/`), and compressed telemetry feedback (`telemetry-mcap` bucket with gzip compression). Initialized by a dedicated `minio-init` container that creates all three buckets on startup.
  * **MLflow Tracking Server (port 5000):** Model experiment tracking with artifacts stored in MinIO's `s3://models/` bucket. Emits webhook events (`model_version_alias.created`) consumed by the model-dispatcher for hot-reload of inference engines.
  * **FiftyOne Dataset Viewer (port 5151):** Interactive dataset inspection and visualization tool mounted to `/volume1/dataset_mgr/master` — provides web-based exploration of ML training datasets over NFS.
  * **Model Dispatcher Service (port 5050):** Python webhook listener that receives MLflow `model_version_alias.created` events, downloads artifacts from MinIO (`s3://models/`), and hot-reloads inference engines: writes TensorRT `.engine` files to Triton's model repository layout (`/triton_models/<name>/<version>/model.plan` + `config.pbtxt`) then calls the Triton HTTP API `/v2/repository/models/{name}/load`; or POSTs dynamic Modelfiles to Spark's Ollama `/api/create`.

### **spark-902f.local (NVIDIA DGX Spark)**

* **Install Type:** Bare-metal Linux distribution layer.
* **Software Components:**
  * **Docker Engine Virtualization Runtime:** Standard application coordination plane.
  * **Portainer Agent:** Lightweight agent allowing shannon.lab to orchestrate local container runtimes, update inference stacks, and monitor resource health without manual shell access.
  * **Ollama Inference Daemon Engine:** Local AI engine execution layer that hosts model architectures inside memory arrays to respond to regional API network queries.
  * **Open WebUI Orchestration Hub:** A containerized management interface bound to port 3000\. It abstracts the Ollama CLI completely, providing point-and-click operations for model pulling/deletion, structural disk space allocation tracking, and live VRAM layer cache monitoring via the Ollama /api/ps endpoint.*   **OpenHands AI Agent Runtime:** A containerized autonomous coding agent bound to port 3001\. Routes LLM inference through the local Ollama engine (`OLLAMA_BASE_URL=http://ollama:11434`) for cost-free operation, with optional cloud model fallback via API key injection from `.env`.
### **isaac.local (ThinkStation P620)**

* **Install Type:** Dual-boot deployment structure (**Ubuntu Desktop & Windows 11 Pro**).
* **Software Components (Ubuntu Training Boot Profile):**
  * **NVIDIA CUDA Toolkit & Driver Stack Suite (v550+):** Core hardware communication and translation layers required to process operations on Blackwell/Ada Lovelace architectures.
  * **Docker Engine with NVIDIA Container Toolkit Extension:** Custom runtime hook that passes deep compute card calls cleanly from container spaces straight to hardware components.

## **Reverse Proxy & Automated Certificate Management**

Local lab subdomains run behind trusted TLS encryption entirely within the private network perimeter. This keeps dashboards secure and prevents data exposure to the public wide area internet connection.

### **Nginx Reverse Proxy Architecture**

* **The Entrance Engine:** Nginx Proxy Manager runs inside the Colima runtime on shannon.lab, listening on ports 80 and 443\. All internal system domains map to this single junction point.
* **Dashboard Abstraction:** Rather than accessing applications via awkward socket definitions (e.g., 192.168.10.10:8200 for Vault or 192.168.10.10:3000 for Git), Nginx absorbs the traffic at the TLS boundary and passes it securely to internal container bridges.

### **Automated Certificate Provisioning Pipeline**

* **DNS Wildcard Loopback:** A wildcard host record is set inside the UCG-Max network configuration application. This maps any lookup matching \*.lab.yourdomain.com straight back to shannon.lab's static loop IP address (192.168.10.10).
* **ACME DNS-01 Challenge Configuration:** Nginx Proxy Manager functions as a secure automated Let's Encrypt client. Rather than using an HTTP-01 challenge (which requires opening inbound router port 80 to the public web), it uses the **DNS-01 challenge**.
* **The Challenge Execution:** Nginx interacts with your public domain registrar's API (e.g., Cloudflare, Route53) to write a temporary text verification string. Let's Encrypt verifies this string globally and generates a matching wildcard certificate (\*.lab.yourdomain.com). This provides trusted HTTPS lane enforcement for all lab assets natively, without exposing internal addresses to public networks.

## **Centralized User Authentication & Identity Management**

To prevent file permission errors or account synchronization bugs across matching network file systems, a single user directory layer synchronizes all machine credentials.

### **Authentik & LDAP Outpost Integration**

* **Identity Master Plane (Authentik):** Deployed inside the core container stack on shannon.lab, Authentik serves as the central directory database for passwords, groups, and permissions. It supports linking your primary upstream account profiles (such as Google OIDC or GitHub Developer IDs) to handle your root authorization panel.
* **Directory Server Engine (LDAP Outpost):** Authentik projects its directory database to an internal LDAP provider. This provider listens locally across the control network on standard ports (389 for standard directory checks, 636 for secure encrypted handshakes).
* **The Master User Profile (labadmin):** A uniform user profile is created with numeric attributes synchronized across all layers:
  * **Unified Identifiers:** User ID (**UID 2000** and Group ID (**GID 2000**).
  * **Attributes Passing:** Custom metadata arrays inside Authentik pass home execution shells, default login tracking target directories, and system public SSH keys directly down to connected machines.

### **Multi-Node Authentication Mapping**

* **Asustor NAS Client Integration:** Linked to the active directory via ADM **Access Control \> Domain/LDAP** on fermi.lab. Shared folder access control lists inherit this user tree directly, assigning explicit storage read/write boundaries to user identities.
* **Linux Client Interception (spark-902f.lab & oppy.lab Linux):** Bound to the central LDAP endpoint using the System Security Services Daemon (SSSD) and Pluggable Authentication Modules (PAM). The local kernel passes initial shell authentication requests to shannon.lab to match users and handle permissions.
* **Windows Client Configuration (oppy.lab Windows Tier):** Configured via native group directory bindings or specialized provider mappings to authorize local workstation environments using the centralized credentials.

## **Decoupled Multi-Repository Workspace Topology**

All orchestration blueprints, server files, custom configuration variables, and container properties are managed inside a unified declarative Git monorepo to eliminate manual server setup steps.

### **Localized VS Code Multi-Root Workspace Layout**

To support target-isolated build environments (such as ROS 2 colcon workspaces) without cross-contaminating targets, repositories are decoupled. System-wide visibility is achieved via a local .code-workspace manifest on the developer laptop that aggregates individual targets:

*

```json
{
  "folders": [
    { "name": "01-infra-gateway", "path": "./gateway-stack" },
    { "name": "02-robot-models", "path": "./spatial-temporal-planner" },
    { "name": "03-simulation-env", "path": "./isaac-sim-graphs" }
  ],
  "settings": {
    "git.autoRepositoryDetection": true
  }
}
```

## **Operational Observability & Telemetry Framework**

A centralized monitoring stack on shannon.lab collects cluster system performance data, tracking network variations and alerting on system anomalies.

* **Metric Scraping Engine (Prometheus Integration):** Runs inside shannon.lab's memory path. It scrapes real-time usage data from individual instances of Node-Exporter running as background services across all compute hosts.

## **Local AI-Assisted Development Framework**

### **Centralized Workspace Editing Layer**

* Define VS Code paired with the Continue.dev extension as the primary IDE.
* **Detail the "Planner-Coder Split":** Long-context models (such as North Mini Code or deepseek-r1:70b on the Spark) are routed through the sidebar chat for full-workspace @codebase architecture maps, while zero-latency completion models (like qwen2.5-coder:1.5b) handle inline ghostwriting.
* Explain that repository indexing occurs via local background embedding threads (nomic-embed-text hosted on the ThinkStation) caching vector definitions locally on the laptop in LanceDB.

### **Native Target Execution Layer**

* Establish a hard architectural boundary: code compilation and build artifacts must occur within isolated environment-specific containers or virtual machines, strictly prohibiting host-level library contamination.