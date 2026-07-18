# Robotics Lab Infrastructure

A Portainer-managed container orchestration repository for the robotics lab. This repo contains Docker Compose configurations for three distributed nodes, designed to be deployed via GitOps workflows using Portainer's Git-based stack deployment feature.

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