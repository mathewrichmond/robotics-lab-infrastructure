# Robotics Lab Infrastructure (V2 GitOps)

This repository contains the declarative configuration, orchestration stacks, and provisioning playbooks for the robotics lab core infrastructure. 

Shannon (`shannon.local`) acts as our central control gateway, managing identity, secrets, status monitoring, and power routing, while resource-intensive tasks are run-on-demand on edge compute nodes.

---

## Core Architecture Overview

### 1. The Gateway Stack (Shannon)
Shannon runs headless Docker via Colima, hosting:
* **Nginx Proxy Manager:** Reverse proxy and automatic Let's Encrypt DNS-01 wildcard certificates.
* **HashiCorp Vault:** Secure credential and API token engine.
* **Authentik:** Master identity provider exposing an LDAP outpost on ports `389` and `6636`.
* **UpSnap:** Green power control plane broadcasting Wake-on-LAN packets and orchestrating target suspensions.
* **Uptime Kuma:** Centralized health and uptime alerting.

### 2. Identity Mastery (SSSD & LDAP)
Instead of hardcoding local users or authorized SSH keys, all target compute nodes run SSSD. 
* **User Authentication:** Handled against Authentik's LDAP outpost.
* **SSH Keys:** Pulled dynamically from the `sshPublicKey` user attribute in Authentik.
* **Sudo Rights:** Managed by membership in the Authentik `infra_admins` group.

### 3. Observability
* **Netdata:** Runs as a lightweight local container on port `19999` on compute hosts (Spark, Isaac) for real-time hardware, thermal, and VRAM monitoring without Grafana configuration overhead.
* **Uptime Kuma:** Actively queries internal endpoints from Shannon and pushes alerts to notification channels.

---

## Bare-Metal Onboarding Procedure

When adding a physical node (e.g., a GPU server, simulation workstation, or compute unit) to the cluster, follow these steps:

### Step 1: Network & BIOS Prep
1. Configure a static IP reservation in the **UniFi Network Controller** mapping the target's MAC address.
2. Boot the target machine, enter the **BIOS**, and enable:
   * **Wake-on-LAN (WOL)** (often called *Power On by PCI-E*).
   * **Restore on AC Power Loss** (to allow smart PoE switch overrides).

### Step 2: Authentik Registration
1. Access `https://authentik.robotics-lab.org`.
2. Ensure your administrator user account has your current public SSH key saved in the `sshPublicKey` attribute.
3. Verify your user belongs to the `infra_admins` group.

### Step 3: Run the Onboarding Playbook
From your local developer workstation, execute the Ansible playbook inside this repo to automate system upgrades, Docker configurations, SSSD domain bindings, and WoL hooks:

```bash
cd provisioning/ansible
ansible-playbook -i inventory.ini onboard-node.yml --ask-vault-pass
```

### Step 4: Add to the UpSnap Green Control Plane
Go to https://upsnap.robotics-lab.org (or Shannon's local UpSnap instance).Scan the subnet or manually add the new node's MAC and IP.Map the shutdown command to:
```bash
ssh -i /app/pb_data/ssh_key labadmin@<NODE_IP> "sudo systemctl suspend"
```

## Architecture Overview

This infrastructure is organized into three host-specific directories:

```
robotics-lab-infrastructure/
├── hosts/
│   ├── shannon/          # Main lab node (Portainer server)
│   │   ├── docker-compose.yml
│   │   └── config/
│   │       ├── vault.hcl
│   │       └── prometheus.yml
│   ├── fermi/            # NAS node (PostgreSQL, pgAdmin)
│   │   ├── docker-compose.yml
│   │   └── .env.template
│   └── spark-902f/       # AI/ML node (Ollama, OpenWebUI)
│       ├── docker-compose.yml
│       └── .env.template
├── networks/
│   └── lab-dns-mapping.json
└── scripts/              # Deployment utilities
```

## Nodes and Services

### Shannon (Primary Lab Node)
- **Portainer**: Container management UI (port 9000/9443)
- **Nginx Proxy Manager**: Reverse proxy for services (ports 80, 81, 443)
- **Vault**: Secret management (port 8200/8201)
- **Prometheus**: Monitoring and metrics (port 9090)
- **Authentik**: Identity provider with PostgreSQL backend

### Fermi (NAS Node)
- **PostgreSQL**: Main database for lab services
- **pgAdmin**: Database administration UI

### Spark-902f (AI/ML Node)
- **Ollama**: Local LLM runtime
- **OpenWebUI**: Web interface for Ollama models

## Deployment via Portainer GitOps

1. Ensure Portainer Agents are deployed on all remote hosts:
   ```bash
   docker run -d \
     -p 9001:9001 \
     --name portainer_agent \
     -v /var/run/docker.sock:/var/run/docker.sock \
     -v /opt/portainer/agent:/data \
     portainer/agent
   ```

2. In Portainer UI, create a new stack using "Git repository" deployment:
   - Repository URL: This repo's Git URL
   - Build path: `hosts/<hostname>/` (e.g., `hosts/shannon/`)
   - Enable automatic update checks

3. Copy `.env.template` to `.env` on each host and fill in actual values

4. Deploy the stack

## Environment Variables

Each node has a `.env.template` file with required environment variables:

| Variable | Description | Used In |
|----------|-------------|---------|
| `AUTHENTIK_POSTGRESQL__PASSWORD` | Authentik database password | Shannon |
| `AUTHENTIK_SECRET_KEY` | Authentik encryption key (min 32 chars) | Shannon |
| `AUTHENTIK_LDAP_TOKEN` | LDAP outpost authentication token | Shannon |
| `POSTGRES_PASSWORD` | NAS database password | Fermi |
| `PGADMIN_DEFAULT_PASSWORD` | pgAdmin login password | Fermi |

## Network Configuration

All services share the `lab_network` Docker bridge network. The DNS mapping for internal service discovery is defined in `networks/lab-dns-mapping.json`.

## Security Considerations

- Never commit `.env` files with real secrets
- Use strong, unique passwords for each environment variable
- Keep Portainer and Vault behind authentication
- Regular backup of `/var/gateway-data/` volumes on Shannon node