#!/usr/bin/env bash
# =============================================================================
# Logging helpers for dev-host provisioning scripts.
# Source this file: source "$(dirname "$0")/lib/logging.sh"
# =============================================================================

# Color definitions — only enabled when outputting to a TTY
if [[ -t 1 ]]; then
    RED='\033[0;31m'   GREEN='\033[0;32m'   YELLOW='\033[1;33m'
    BLUE='\033[0;34m'  BOLD='\033[1m'       NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# Prompt the user for yes/no confirmation. Returns 0 on yes, 1 otherwise.
confirm() {
    local prompt="${1:-Continue?}" response
    read -rp "$(echo -e "${YELLOW}${prompt} [y/N]: ${NC}")" response
    case "$response" in [yY]|[yE][eE][sS]) return 0 ;; *) return 1 ;; esac
}

# Print a banner. Usage: print_banner "Title" ["subtitle"]
print_banner() {
    local title="$1" subtitle="${2:-}"
    echo -e "${BOLD}${BLUE}"
    if [[ -n "$subtitle" ]]; then
        printf '╔═══════════════════════════════════════════════════════════╗\n'
        printf '║  %-57s║\n' "$title"
        printf '║  %-57s║\n' "$subtitle"
        printf '╚═══════════════════════════════════════════════════════════╝\n'
    else
        local len=${#title}
        local border_len=$((len + 6))
        local top="╔$(printf '=%.0s' $(seq 1 $border_len))╗"
        printf '%s\n║  %s%*s ║\n%s\n' "$top" "$title" $((45 - len)) "" "╚$(printf '=%.0s' $(seq 1 $border_len))╝"
    fi
    echo -e "${NC}"
}

# Guard against accidental direct execution — libraries must be sourced.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "ERROR: This is a library file — source it instead of executing directly." >&2
    exit 1
fi