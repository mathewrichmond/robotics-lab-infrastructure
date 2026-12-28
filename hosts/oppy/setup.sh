#!/usr/bin/env bash
# =============================================================================
# Oppy Inference Node (oppy.local) — Ubuntu first-time bring-up helper
# -----------------------------------------------------------------------------
# Replaces the old Windows setup.ps1 (host re-imaged to Ubuntu). Idempotent:
# safe to re-run. It:
#   1. Checks prerequisites (docker, GPU, nvidia docker runtime, docker group,
#      Fermi NFS weights mount) and, for anything still pending, prints the
#      EXACT sudo command to run (this script never assumes you can sudo
#      non-interactively — it tells you what to run).
#   2. Creates .env from the template (if missing).
#   3. Deploys the default-profile stack (vLLM 5090 + Netdata + Portainer Edge).
#   4. Waits for the vLLM OpenAI API on :8000 and reports the served models.
#
# Usage:  ./setup.sh          (run ON oppy, as labadmin)
# Optional after bring-up:  docker compose --profile router up -d   (LiteLLM)
#                            docker compose --profile a2000 up -d   (A2000 2nd engine)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -t 1 ]]; then
    RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' BLUE='\033[0;34m' BOLD='\033[1m' NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi
log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]  ${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERR] ${NC} $*" >&2; }
confirm() { local r; read -rp "$(echo -e "${YELLOW}${1:-Continue?} [y/N]: ${NC}")" r; case "$r" in [yY]|[yE][eE][sS]) return 0 ;; *) return 1 ;; esac; }

echo -e "${BOLD}${BLUE}"
cat <<'BANNER'
╔═══════════════════════════════════════════════════════════════╗
║   Oppy Inference Node — Ubuntu Bring-up                      ║
║  vLLM (RTX 5090 32GB) · Netdata · Portainer Edge · LiteLLM   ║
╚═══════════════════════════════════════════════════════════════╝
BANNER
echo -e "${NC}"

SUDO_NEEDED=()

# --- Step 1: docker CLI -------------------------------------------------------
log_info "Step 1/5 — Checking prerequisites..."
command -v docker >/dev/null || { log_error "'docker' CLI not found — install: sudo apt install -y docker.io"; exit 1; }
log_ok "docker: $(docker --version)"

# docker access: labadmin may not be in the docker group yet (sudo needed).
DOCKER="docker"
if id -nG | tr ' ' '\n' | grep -qx docker; then
    log_ok "labadmin is in the 'docker' group."
else
    log_warn "labadmin is NOT in the 'docker' group — this session will use 'sudo docker'."
    log_warn "To make it permanent (one-time, sudo):  sudo usermod -aG docker labadmin   (then re-login)"
    SUDO_NEEDED+=("usermod -aG docker labadmin")
    DOCKER="sudo docker"
fi

# --- Step 2: GPU + nvidia docker runtime --------------------------------------
if command -v nvidia-smi >/dev/null; then
    log_ok "GPUs:"
    nvidia-smi --query-gpu=index,name,memory.total,driver_version --format=csv,noheader 2>/dev/null | sed 's/^/        /'
else
    log_warn "nvidia-smi not found — install the driver first (sudo). See SETUP.md."
    SUDO_NEEDED+=("NVIDIA driver install — see SETUP.md 'Prerequisites'")
fi

RUNTIMES=$($DOCKER info --format '{{json .Runtimes}}' 2>/dev/null | tr -d '\n' || echo '{}')
if printf '%s' "$RUNTIMES" | grep -q '"nvidia"'; then
    log_ok "Docker 'nvidia' runtime is registered."
else
    log_warn "Docker has NO 'nvidia' runtime registered — vLLM will fail until you run:"
    echo -e "        ${BOLD}sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker${NC}"
    SUDO_NEEDED+=("nvidia-ctk runtime configure --runtime=docker && systemctl restart docker")
fi

# --- Step 3: Fermi NFS weights mount ------------------------------------------
if mountpoint -q /mnt/nas/model_weights 2>/dev/null; then
    log_ok "/mnt/nas/model_weights is mounted."
    ls -1 /mnt/nas/model_weights/weights/ 2>/dev/null | head -5 | sed 's/^/        model dirs: /'
else
    log_warn "/mnt/nas/model_weights is NOT mounted — vLLM has no weights. One-time (sudo):"
    echo -e "        ${BOLD}sudo mkdir -p /mnt/nas/model_weights${NC}"
    echo -e "        echo '192.168.0.148:/volume1/model-mgr /mnt/nas/model_weights nfs rw,vers=4,rsize=1048576,wsize=1048576,noatime,_netdev 0 0' | sudo tee -a /etc/fstab"
    echo -e "        ${BOLD}sudo mount -a${NC}"
    echo "        (Fermi's control-path NFS export is open to 192.168.0.0/24, so no Fermi ACL change is needed for the 2.5 GbE path.)"
    SUDO_NEEDED+=("NFS mount /mnt/nas/model_weights (see above)")
fi

if [ ${#SUDO_NEEDED[@]} -gt 0 ]; then
    echo -e "\n${YELLOW}Pending sudo prerequisites (run these, then re-run ./setup.sh):${NC}"
    for s in "${SUDO_NEEDED[@]}"; do echo -e "  • $s"; done
    echo ""
    if ! confirm "Continue and try to deploy anyway (GPU/vLLM may fail until the above are done)?"; then
        log_info "Stopping before deploy."
        exit 0
    fi
fi

# --- Step 4: .env -------------------------------------------------------------
log_info "Step 4/5 — Preparing .env ..."
if [[ -f "$SCRIPT_DIR/.env" ]]; then
    log_ok ".env already exists."
    if confirm "Overwrite .env with a fresh template?"; then cp "$SCRIPT_DIR/.env.template" "$SCRIPT_DIR/.env"; log_ok "Fresh .env created."; else log_info "Keeping existing .env."; fi
else
    cp "$SCRIPT_DIR/.env.template" "$SCRIPT_DIR/.env"
    log_ok ".env created from template — review VLLM_MAX_MODEL_LEN + LITELLM_MASTER_KEY."
fi
if confirm "Open .env in your editor now?"; then ${EDITOR:-nano} "$SCRIPT_DIR/.env"; fi

# --- Step 5: deploy default-profile stack + verify vLLM -----------------------
log_info "Step 5/5 — Deploying the stack (vLLM 5090 + Netdata + Portainer Edge) ..."
cd "$SCRIPT_DIR"
$DOCKER compose up -d --remove-orphans

echo ""
log_ok "Stack deployed. Verifying:"
$DOCKER ps --format 'table {{.Names}}\t{{.Status}}' | sed 's/^/        /'

log_info "Waiting for the vLLM OpenAI API on :8000 (cold start can take a few minutes)..."
for i in $(seq 1 40); do
    if curl -fsS http://localhost:8000/v1/models >/dev/null 2>&1; then
        log_ok "vLLM is up — models: $(curl -s http://localhost:8000/v1/models | grep -oE '"id":"[^"]+"' | tr '\n' ' ')"
        break
    fi
    [[ $i -eq 40 ]] && log_warn "vLLM not answering yet — check: $DOCKER compose logs vllm"
    sleep 15
done

echo ""
log_info "Optional next steps:"
echo "  • LiteLLM router (final design):  $DOCKER compose --profile router up -d   → :4000"
echo "  • A2000 secondary engine:          $DOCKER compose --profile a2000 up -d    → :8001"
echo "  • Boot unit (persist across reboot): see SETUP.md 'Boot unit' (sudo install oppy-stack.service)"
echo ""
log_ok "Oppy bring-up complete!"
