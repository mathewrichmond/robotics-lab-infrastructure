#!/usr/bin/env bash
# =============================================================================
# Spark Compute Node (spark-902f) — First-Time Setup Helper
# -----------------------------------------------------------------------------
# Delegates secrets management and provisioning to Ansible. The compute role
# includes vars_files: [vars/vault.yml], so vault-encrypted secrets are required
# for provisioning. Image overrides live in the host-local .env file. This script
# copies the template (if missing), opens your editor for image/secret config,
# then runs the compute playbook + Docker Compose deploy — no per-variable bash
# validation; Ansible handles that via its idempotent task system. Safe to re-run:
# existing files are preserved unless overwritten and all provisioning converges.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ANSIBLE_DIR="$REPO_ROOT/provisioning/ansible"

if [[ -t 1 ]]; then
    RED='\033[0;31m'   GREEN='\033[0;32m'   YELLOW='\033[1;33m'
    BLUE='\033[0;34m'  BOLD='\033[1m'       NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

TEMP_FILES=()
cleanup() {
    local exit_code=$?
    [[ ${#TEMP_FILES[@]} -gt 0 ]] && rm -f "${TEMP_FILES[@]}" 2>/dev/null || true
    if [[ $exit_code -ne 0 ]]; then
        echo "" >&2 && log_error "Setup failed (exit ${exit_code}). Review output above."
    fi
    exit "$exit_code"
}
trap cleanup EXIT INT TERM

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

confirm() {
    local prompt="${1:-Continue?}" response
    read -rp "$(echo -e "${YELLOW}${prompt} [y/N]: ${NC}")" response
    case "$response" in [yY]|[yE][eE][sS]) return 0 ;; *) return 1 ;; esac
}

# --- Banner ------------------------------------------------------------------
echo -e "${BOLD}${BLUE}"
cat <<'BANNER'
╔═══════════════════════════════════════════════════════════╗
║   Spark Compute Node — Setup Helper                      ║
║  Ollama · Open WebUI · OpenHands · netdata · vector · NFS ║
╚═══════════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

# --- Step 1: Prerequisites ----------------------------------------------------
log_info "Step 1/5 — Checking prerequisites..."

RUN_ANSIBLE=true   # flipped to false if ansible is unavailable and auto-install is declined

command -v docker &>/dev/null || {
    log_error "'docker' CLI not found — install first:"
    echo "  sudo apt update && sudo apt install -y docker.io"
    exit 1
}

if ! command -v ansible-playbook &>/dev/null; then
    log_warn "'ansible' is not installed (required for the provisioning step)."
    INSTALLED=false
    if confirm "Install 'ansible' now via apt?"; then
        if sudo apt-get update && sudo apt-get install -y ansible; then
            INSTALLED=true
        else
            log_error "apt install of ansible failed."
        fi
    fi
    [[ "$INSTALLED" == true ]] || RUN_ANSIBLE=false
else
    log_ok "Ansible: $(ansible-playbook --version | head -n1)"
fi

log_ok "Docker: $(docker --version)"

if [[ ! -f "${REPO_ROOT}/provisioning/ansible/playbook.yml" ]]; then
    log_error "playbook.yml not found — wrong directory?"
    exit 1
fi
if [[ ! -f "${ANSIBLE_DIR}/inventory.ini" ]]; then
    log_error "inventory.ini not found."
    exit 1
fi

if grep -q 'spark-902f' "${ANSIBLE_DIR}/inventory.ini"; then
    log_ok "Inventory contains spark-902f entry."
else
    log_warn "spark-902f not in inventory.ini — ensure it's in the [compute] group."
fi

# --- Step 2: Host readiness preflight -----------------------------------------
log_info "Step 2/5 — Verifying host readiness (Docker access, GPU runtime, data dirs)..."

DOCKER="docker"   # promoted to 'sudo docker' below if socket permissions require it in this session
if ! id -nG | tr ' ' '\n' | grep -qx docker; then
    log_warn "$USER is not in the 'docker' group — compose commands will need elevated access."
    if confirm "Add $USER to the docker group now?"; then
        sudo usermod -aG docker "${SUDO_USER:-$USER}" || { log_error "usermod failed."; exit 1; }
        log_ok "Added. (Membership takes effect after re-login / newgrp docker.)"
    fi
    DOCKER="sudo docker"   # keep THIS session working regardless of membership state
fi

# The NVIDIA container runtime must be registered with dockerd for `runtime: nvidia` / --gpus services.
RUNTIMES=$($DOCKER info --format '{{json .Runtimes}}' 2>/dev/null | tr -d '\n') || RUNTIMES='{}'
if ! printf '%s' "$RUNTIMES" | grep -q '"nvidia"'; then
    if command -v nvidia-ctk &>/dev/null; then
        log_warn "Docker has no 'nvidia' runtime registered — GPU containers (ollama/triton) will fail."
        if confirm "Register the NVIDIA container runtime and restart Docker?"; then
            sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker \
                || { log_error "Runtime registration failed."; exit 1; }
            sleep 2
            if $DOCKER info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"nvidia"'; then
                log_ok "NVIDIA container runtime is now available to Docker."
            else
                log_warn "Still not visible in 'docker info' — check: journalctl -u docker"
            fi
        else
            log_warn "Skipping. GPU services will fail until you run:"
            echo "    sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
        fi
    else
        log_error "nvidia-container-toolkit is missing (no nvidia-ctk). Install before deploying GPU services:"
        echo "    sudo apt-get update && sudo apt-get install -y nvidia-container-toolkit"
    fi
fi

# Bind-mount source dirs must exist with sane ownership BEFORE first up, otherwise dockerd
# creates them root-owned and later chown fights the running containers.
for d in /var/infra-data/ollama /var/infra-data/open-webui /var/infra-data/openhands; do
    if [[ ! -d "$d" ]]; then
        if sudo mkdir -p "$d" 2>/dev/null; then
            sudo chown "$(id -u):$(id -g)" "$d" 2>/dev/null || true
            log_ok "Created data directory: $d"
        else
            log_warn "Could not create $d (needs sudo) — dockerd will create it root-owned."
        fi
    fi
done
if [[ ! -d /var/log/telemetry ]]; then
    if sudo mkdir -p /var/log/telemetry 2>/dev/null; then
        log_ok "Created /var/log/telemetry"
    else
        log_warn "/var/log/telemetry missing — vector-shipper will crash-loop until it exists."
    fi
fi

# Informational reachability of lab peers (non-fatal — degraded states are expected mid-bringup).
check_tcp() { # host port label
    if timeout 2 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null; then
        log_ok "$3 reachable ($1:$2)."
    else
        log_warn "$3 NOT reachable ($1:$2) — dependent services will retry until it comes up."
    fi
}
check_tcp 192.168.0.148 9000 "Fermi MinIO (vector shipper sink)"
check_tcp 192.168.0.15 389   "Shannon LDAP/Authentik outpost (SSSD identity)"

# --- Step 3: Create .env from template (idempotent) --------------------------
log_info "Step 3/5 — Preparing .env file..."

if [[ -f "${SCRIPT_DIR}/.env" ]]; then
    log_ok ".env already exists at ${SCRIPT_DIR}/.env."
    if confirm "Overwrite with fresh template?"; then
        cp "${SCRIPT_DIR}/.env.template" "${SCRIPT_DIR}/.env"
        log_ok "Fresh .env created from template (existing overrides overwritten)."
    else
        log_info "Keeping existing .env."
    fi
else
    cp "${SCRIPT_DIR}/.env.template" "${SCRIPT_DIR}/.env"
    log_ok ".env created from template at ${SCRIPT_DIR}/.env"
fi

# --- Step 4: Edit secrets ----------------------------------------------------
log_info "Step 4/5 — Secrets editor..."
echo ""
cat <<'INSTRUCTIONS'
Spark uses two sources of configuration:
1. Host-local .env file (image overrides, PGID, optional API keys)
2. vars/vault.yml encrypted with Ansible Vault (compute role includes it)

Ansible handles all per-variable validation; the Vector telemetry shipper is also
Ansible alongside your services — no manual per-variable validation needed
here; the playbook handles idempotency.
INSTRUCTIONS
echo ""

if confirm "Open .env in your editor now?"; then
    ${EDITOR:-nano} "${SCRIPT_DIR}/.env" || { log_error "Editor failed."; exit 1; }
fi

# --- Step 5: Provision via Ansible + deploy stack (idempotent) ---------------
log_info "Step 5/5 — Provisioning and deploying..."

cd "$ANSIBLE_DIR"
EXTRA_VARS=()
# The repo ships an inert placeholder at .vault_pass.txt (tracked in git; operators replace its sentinel line with a real
# passphrase locally + `git update-index --skip-worktree`). A file still containing that sentinel means "no usable vault yet".
VAULT_SENTINEL='REPLACE_WITH_STRONG_VAULT_PASSPHRASE_AT_LEAST_32_CHARACTERS_LONG'
if [[ ! -s ".vault_pass.txt" ]]; then
    log_warn ".vault_pass.txt missing/empty — recreating the committed placeholder so ansible startup validation passes."
    printf '%s\n' "# Inert Ansible Vault password placeholder — replace with a strong passphrase (>= 32 chars), chmod 600, then:" \
        "#   git update-index --skip-worktree .vault_pass.txt" "$VAULT_SENTINEL" > .vault_pass.txt
    chmod 600 .vault_pass.txt
fi
if grep -qF "$VAULT_SENTINEL" .vault_pass.txt; then
    log_warn "No real vault passphrase configured yet (.vault_pass.txt still holds the inert placeholder)."
    log_warn "Secret-dependent tasks will be SKIPPED this run and converge on a later re-run once you set your passphrase:"
    echo "   • Portainer Edge Agent deployment        (-e portainer_edge_enabled=false)"
    echo "   • SSSD/Authentik LDAP identity config    (-e ldap_identity_enabled=false)"
    echo "   • break-glass maintenance key injection  (auto-skipped — key resolves empty without secrets loaded)"
    EXTRA_VARS=(-e portainer_edge_enabled=false -e ldap_identity_enabled=false)
else
    log_ok "Vault passphrase configured — full provisioning enabled."
fi

if [[ "$RUN_ANSIBLE" == true ]]; then
    if confirm "Run Ansible compute provisioning now?"; then
        ansible-playbook -i inventory.ini playbook.yml --limit compute --tags compute "${EXTRA_VARS[@]}"
        log_ok "Compute node provisioned (Docker, NVIDIA runtime registration, data dirs)."
    fi
else
    log_warn "'ansible' unavailable and auto-install declined — skipping provisioning this run."
fi

echo ""
log_info "Note: on Spark the host-level Vector agent is disabled in inventory; telemetry ships via"
log_info "the containerized 'vector-shipper' service below using config/vector.toml."

echo ""
if confirm "Deploy Docker Compose stack now?"; then
    cd "$SCRIPT_DIR"

    # Bare-metal Ollama cutover guard: it owns :11434 until stopped. Verify GPU parity of the
    # candidate image FIRST so we never take down a working inference engine for nothing.
    if systemctl is-active --quiet ollama 2>/dev/null; then
        log_warn "Bare-metal 'ollama' service is ACTIVE — it holds port 11434 and will block the container."
        # GB10/aarch64 requirement (verified 2026-09-14): do NOT default to 0.6.x — it detects the GPU
        # but fails at model-load time; use >= 0.34.0. See SETUP.md "Ollama image pin".
        local_ollama_img="$(grep -E '^OLLAMA_IMAGE=' .env | head -n1 | cut -d= -f2- || true)"
        [[ -n "$local_ollama_img" ]] || local_ollama_img="ollama/ollama:0.34.0"
        echo ""
        log_info "GPU parity smoke test (pulls ${local_ollama_img} if needed):"
        $DOCKER pull "$local_ollama_img" >/dev/null 2>&1 || true
        if $DOCKER run --rm "$local_ollama_img" ls /usr/lib/ollama 2>/dev/null | grep -qi 'cuda'; then
            log_ok "Container image bundles CUDA libraries — GPU inference should work in-container."
        else
            log_warn "No CUDA libs found inside the container image — it may fall back to CPU on this GB10!"
            echo "    The bare-metal build has cuda_v12/cuda_v13. Consider a different OLLAMA_IMAGE tag before cutover."
        fi
        # End-to-end runtime check (only meaningful once the nvidia runtime is registered)
        if $DOCKER run --rm --gpus all "$local_ollama_img" ollama version >/dev/null 2>&1; then
            log_ok "'docker run --gpus all' works with ${local_ollama_img}."
        else
            log_warn "--gpus smoke test failed — GPU passthrough not verified for this image yet."
        fi
        echo ""
        if confirm "Stop + disable bare-metal 'ollama' service so the container can bind :11434?"; then
            sudo systemctl stop ollama && sudo systemctl disable ollama \
                || { log_error "Could not stop system ollama."; exit 1; }
            log_info "Bare-metal Ollama stopped & disabled. Models remain intact at /usr/share/ollama/.ollama/models"
            log_info "(optionally set OLLAMA_DATA_DIR=/usr/share/ollama/.ollama in .env for zero-copy serving)."
        else
            log_error "Port 11434 is still held by the bare-metal service — compose up will fail on that publish."
            echo "    Stop it later with:  sudo systemctl stop ollama && sudo systemctl disable ollama"
            exit 1
        fi
    fi

    $DOCKER compose up -d --remove-orphans
    echo ""
    log_ok "Stack deployed. Verifying:"
    $DOCKER ps | grep spark_ || true
    sleep 2
    if curl -fsS http://localhost:11434/api/version >/dev/null 2>&1; then
        log_ok "Ollama API responding on :11434 — $(curl -s http://localhost:11434/api/version)"
        log_info "Models served: $(curl -s http://localhost:11434/api/tags | tr ',' '\n' | grep -oE '"name":"[^"]+"' | head -5 | tr '\n' ' ')"
    else
        log_warn "Ollama API not answering yet — check logs: $DOCKER compose logs ollama"
    fi
fi

echo ""
log_ok "Spark setup complete!"