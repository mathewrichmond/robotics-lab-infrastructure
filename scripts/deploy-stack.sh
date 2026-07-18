#!/bin/bash
# Deploy script for local testing of docker-compose files
# Usage: ./deploy-stack.sh <shannon|fermi|spark-902f>

set -e

HOST=${1:-}

if [ -z "$HOST" ]; then
    echo "Error: Host not specified"
    echo "Usage: $0 <shannon|fermi|spark-902f>"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
HOSTS_DIR="$ROOT_DIR/hosts/$HOST"

if [ ! -d "$HOSTS_DIR" ]; then
    echo "Error: Host directory not found: $HOSTS_DIR"
    exit 1
fi

COMPOSE_FILE="$HOSTS_DIR/docker-compose.yml"
ENV_TEMPLATE="$HOSTS_DIR/.env.template"
ENV_FILE="$HOSTS_DIR/.env"

echo "Deploying stack for host: $HOST"
echo "Compose file: $COMPOSE_FILE"

if [ -f "$ENV_TEMPLATE" ] && [ ! -f "$ENV_FILE" ]; then
    echo ""
    echo "⚠️  .env file not found. Creating from template..."
    cp "$ENV_TEMPLATE" "$ENV_FILE"
    echo ""
    echo "Please edit $ENV_FILE with actual values before deploying."
    read -p "Continue anyway? (y/N) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        exit 0
    fi
fi

cd "$HOSTS_DIR"
docker-compose -f "$COMPOSE_FILE" up -d

echo ""
echo "✅ Stack deployed for $HOST"
echo ""
echo "To view running containers:"
echo "  docker-compose ps"