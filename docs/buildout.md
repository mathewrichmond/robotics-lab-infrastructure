# **Home Infrastructure Buildout Plan**

This document outlines the architectural transition from "one-off" development systems to a stable, centralized core infrastructure. The plan reflects the newly acquired high-speed networking components and the 2.5GbE ecosystem.

# **System Architecture & Hardware Roles**

Roles are defined to maximize compute availability while minimizing constant power draw in a small residential footprint.

| Hardware Node | Primary Role | Availability Status |
| :---- | :---- | :---- |
| **NVIDIA DGX Spark** | Core Inference (Local LLMs), AI Agent Hosting, Robotics Build/CI Server. | Always On |
| **Asustor AS5404T (NAS)** | Centralized Storage (NFS/SMB), Model Weights Library, Training Data. | Always On |
| **ThinkStation P620** | Model Fine-Tuning, Training, Heavy Physics/Digital Twin Simulations. | On-Demand (Sleep) |
| **Mac Mini** | Service Gateway Dashboard, Identity Management (SSO), Secret Management (Vault). | Always On |

## **Networking & Connectivity** 

### **2.5GbE Ecosystem**

The network is optimized for the **2.5Gbps standard**, facilitating significantly faster model weight transfers and reduced latency for robotics telemetry.

* **Internet Entry:** **Hitron CODA56 Cable Modem**. Utilizes DOCSIS 3.1 and a 2.5Gbps port to maximize ISP throughput.  
* **Core Gateway:** **UniFi Cloud Gateway Max (UCG-Max)**. Serves as the primary router, security gateway, and UniFi controller.  
* **Wireless:** The **TP-Link AXE5400** is reconfigured into **"Access Point Mode"** to handle 6GHz WiFi clients through the UCG-Max.

## **Core Storage**

### **Asustor AS5404T**

The storage warehouse is built on the **Asustor AS5404T** chassis.

* **HDDs:** 4x 28TB Seagate Exos CMR drives in RAID 5 (\~84TB usable).  
* **Memory:** Upgraded to 32GB (2x16GB) DDR4 SODIMM to handle high-IOPS caching and service containers.  
* **NVMe Tier:** 4x 4TB Samsung 990 Pro for high-speed active project caching.

## **Service Gateway**

### **Mac mini**

* **Name**: Shannon  
* **Processor**: 3.6 GHz Quad-Core Intel Core i3  
* **Graphics**: Intel UHD Graphics 630 1536 MB  
* **Memory**: 8 GB 2667 MHz DDR4  
* **Serial Number**: C07XH94LJYVW  
* **External Drive**: SanDisk 500GB SSD named Core\_Inference\_Backups

## **Deployment Plan**

## **Implementation Roadmap**

1. **Phase 1 (Network Migration):** Provision the **Hitron CODA56** and **UCG-Max**. Set the **TP-Link** to AP mode to resolve IP management.  
2. **Phase 2 (Centralized Services):** Deploy the **Mac Mini** with Docker to host **Authentik** and **HashiCorp Vault**.  
   1. **Backup Note:** Utilize the **SanDisk 500GB SSD** for initial service backups. This is a temporary solution for core identity data until a secondary automated sync to the Asustor warehouse is configured.  
3. **Phase 3 (Spark & Storage Integration):** Initialize the **28TB RAID 5** array once the Asustor and RAM arrive. Deploy the **DGX Spark** as the core inference hub.  
4. **Phase 4 (Efficiency):** Finalize **Wake-on-LAN** configuration for the **P620**.

## **Comprehensive Hardware Deployment**

This table tracks the "Full Lab" status, including the specific internal components and networking gear required to synchronize the 2.5GbE and 10GbE layers.

| Category | Item | Specific Model / Spec | Qty | Target Machine | HW Status |
| :---- | :---- | :---- | :---- | :---- | :---- |
| **Networking** | **UniFi Gateway** | Cloud Gateway Max (UCG-Max) | 1 |  | **Deployed** |
| **Networking** | **WiFi Mesh** | TP-Link AXE5400 (WiFi 6E) | 1 |  | **Deployed** |
| **Networking** | **Switch** | UBIQUITI USW-Flex-2.5G-5 | 1 |  | **Ordered** |
| **Compute** | **Mac Mini** | Intel (Last-Gen), 1GbE | 1 | Service Gateway | **Deployed** |
| **Compute** | **ThinkStation P620** | Threadripper Pro, RTX 5090 | 1 |  | **Deployed** |
| **Networking** | **NIC** | 25GbE NIC Card | 1 | ThinkStation | **Arrived** |
| **Networking** | **Hitron Modem** | CODA56 (DOCSIS 3.1, 2.5GbE) | 1 | ISP Entry | **Deployed** |
| **NAS** | **Asustor Chassis** | AS5404T (4-Bay \+ 4-M.2) | 1 | NAS | **Deployed** |
| **Memory** | **SODIMM RAM** | 16GB DDR4 SODIMM Kit | 2 | NAS | **Deployed** |
| **Storage (HDD)** | **Seagate Exos** | 28TB Enterprise HDD | 4 | NAS | **Deployed** |
| **Storage (SSD)** | **Patriot Memory P320** | 512GB Internal SSD | 1 | NAS | **Ordered** |
| **Compute** | **NVIDIA DGX Spark** | GB10 Blackwell, 128GB Unified Memory | 1 | Production Brain | **Deployed** |
| **Networking** | **QSA Adapter** | H\!Fiber QSFP to SFP+ | 1 | Production Brain | **Arrived** |
| **Compute** | **MacBook Pro 16"** | Intel (Maxed Graphics), 10GbE via SFP+ | 1 | Dev Terminal | **Deployed** |
| **Networking** | **GPUDirect RDMA** | NVIDIA ConnectX-7 Adapter Card | 1 | ThinkStation | **Proposed** |
| **Memory** | **RAM** | 128GB of DDR5 RDMA | 1 | ThinkStation | **Proposed** |
| **Storage (HDD)** | **Seagate Exos** | 28TB Enterprise HDD | 4 | ThinkStation | **Proposed** |
