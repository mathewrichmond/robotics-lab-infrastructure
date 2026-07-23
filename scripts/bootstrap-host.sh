#!/usr/bin/env bash
set -euo pipefail

TARGET_NODE="${1:-}"

if [ -z "$TARGET_NODE" ]; then
    echo "Usage: ./bootstrap-host.sh [shannon|remote]"
    exit 1
fi

if [ "$TARGET_NODE" == "shannon" ]; then
    echo "Initializing Control Plane Workspace on Shannon..."

    # 1. Enforce directory architecture foundations (idempotent)
    sudo mkdir -p /var/gateway-data/portainer/data \
                  /var/gateway-data/portainer/edge-agent \
                  /var/gateway-data/prometheus \
                  /Users/labadmin/gateway-stack/config

    # Ensure correct ownership for labadmin user (UID 1000)
    sudo chown -R 1000:1000 /var/gateway-data/
    sudo chown -R 1000:1000 /Users/labadmin/gateway-stack/
    
    # 2. Break the Chicken-and-Egg Loop (Phase 0 Start)
    echo "Spawning Portainer Management Seed Engine..."
    docker compose -f ../hosts/shannon/portainer-bootstrap.yml up -d
    
    echo "========================================================"
    echo "SUCCESS: Phase 0 Bring-up Complete."
    echo "Portainer Server is initializing at https://192.168.0.15:9443"
    echo "Proceed to Phase 1: Connect this repository via GitOps."
    echo "========================================================"
fi