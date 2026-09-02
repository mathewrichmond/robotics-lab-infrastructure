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

# --- Portainer Edge key auto-provisioning -------------------------------------
# If this host's compose stack registers a Portainer edge agent but .env still has
# the placeholder key, provision the endpoint on the gateway API now and write the
# real key into .env before deploying (agents self-trust on first poll).
if grep -q '^PORTAINER_EDGE_AGENT_ID=' "$ENV_FILE" 2>/dev/null; then
    EDGE_NODE=$(grep '^PORTAINER_EDGE_AGENT_ID=' "$ENV_FILE" | cut -d= -f2)
    CURRENT_KEY=$(grep '^PORTAINER_EDGE_KEY=' "$ENV_FILE" | head -1 | cut -d= -f2-)
    if [[ -z "${CURRENT_KEY:-}" || "$CURRENT_KEY" == "your-portainer-edge-registration-key-here" ]]; then
        echo ""
        echo "🔑 PORTAINER_EDGE_KEY is a placeholder — provisioning endpoint '$EDGE_NODE' on Portainer..."
        KEY_LINE=$("$SCRIPT_DIR/portainer-edge-setup.sh" \
            --admin-pass "${PORTAINER_ADMIN_PASSWORD:-***REDACTED_PORTAINER_PASSWORD***}" \
            "$EDGE_NODE" 2>/dev/null | awk -F'\t' -v n="$EDGE_NODE" '$1==n{print $2; exit}')
        NEW_KEY="$KEY_LINE"
        if [[ -n "$NEW_KEY" ]]; then
            TMP_ENV="$(mktemp)"
            awk -v k="$NEW_KEY" '/^PORTAINER_EDGE_KEY=/{print "PORTAINER_EDGE_KEY="k; next}{print}' "$ENV_FILE" > "$TMP_ENV" && mv "$TMP_ENV" "$ENV_FILE"
            echo "✅ Wrote fresh EDGE_KEY for '$EDGE_NODE' into $ENV_FILE"
        else
            echo "" >&2
            echo "⚠️  Could not provision the edge key (Portainer reachable at ${PORTAINER_URL:-http://localhost:9000}?)." >&2
            echo "   The agent will stay offline until PORTAINER_EDGE_KEY is set in $ENV_FILE." >&2
        fi
    fi
fi

cd "$HOSTS_DIR"

# --- Compose CLI shim ---------------------------------------------------------
# Prefer the modern `docker compose` v2 plugin; fall back to legacy docker-compose binary.
if docker compose version >/dev/null 2>&1; then
    COMPOSE="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE="docker-compose"
else
    echo "Error: neither 'docker compose' (v2 plugin) nor 'docker-compose' is available." >&2
    exit 1
fi

$COMPOSE -f "$COMPOSE_FILE" up -d --remove-orphans

echo ""
echo "✅ Stack deployed for $HOST"
echo ""
echo "To view running containers:"
echo "  $COMPOSE ps"