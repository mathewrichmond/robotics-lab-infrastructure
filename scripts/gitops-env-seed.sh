#!/usr/bin/env bash
# =============================================================================
# gitops-env-seed.sh — Seed the canonical GitOps env file ON A LAB NODE
# -----------------------------------------------------------------------------
# GitOps-managed stacks feed their true secrets via per-service `env_file:`
# entries pointing at /var/lab/gitops/<hostname>.env (docs/gitops-central-ops-plan.md
# D3 — the compose spec has no top-level env_file). Portainer deploys the compose
# straight from git, so this host file is the only place non-git secrets can come
# from. (All other ${VAR}s in the stacks carry git-safe defaults and need no file.)
#
# This one-time seeder copies the node's EXISTING hosts/<dir>/.env (the file the
# old manual flow used) to the canonical path. It NEVER overwrites an existing
# canonical file (Phase 4 makes it Vault-rendered — manual copies must not clobber
# it). Run on the node itself (ssh in), from anywhere:
#
#   ./scripts/gitops-env-seed.sh                 # auto-detect repo .env + dest
#   ./scripts/gitops-env-seed.sh SRC DEST        # explicit paths
#
# Output: key NAMES only (values never printed).
# =============================================================================

set -euo pipefail

log() { echo "[gitops-env-seed] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

SRC="${1:-}"
DEST="${2:-/var/lab/gitops/$(hostname -s).env}"

if [[ -z "$SRC" ]]; then
    # Auto-detect: find this script's repo (clone) and the single .env under hosts/.
    REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    CANDIDATES=$(find "$REPO_ROOT/hosts" -maxdepth 2 -name .env -type f 2>/dev/null || true)
    COUNT=$(wc -l <<<"$CANDIDATES" | tr -d ' ')
    if [[ "$COUNT" == "1" ]]; then
        SRC="$CANDIDATES"
    elif [[ "$COUNT" == "0" ]]; then
        die "no .env found under $REPO_ROOT/hosts — pass SRC explicitly"
    else
        die "multiple .env files found; pass SRC explicitly:\n$CANDIDATES"
    fi
fi

[[ -f "$SRC" ]] || die "source .env not found: $SRC"

if [[ -e "$DEST" ]]; then
    log "canonical env file already exists at $DEST — NOT overwriting (idempotent by design)."
    log "If you need to refresh it, move the file aside first, then re-run."
    exit 0
fi

mkdir -p "$(dirname "$DEST")"
cp "$SRC" "$DEST"
chmod 600 "$DEST"
# If we're root (sudo), hand ownership to the invoking user so the compose CLI
# (run as labadmin) can read it.
if [[ "$(id -u)" == "0" && -n "${SUDO_USER:-}" ]]; then
    chown "$SUDO_USER" "$DEST" || true
elif [[ "$(id -u)" != "0" ]]; then
    chown "$(id -u):$(id -g)" "$DEST" 2>/dev/null || true
fi

log "seeded $SRC -> $DEST (mode 600)"
echo "key names:"
grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$DEST" | cut -d= -f1 | sed 's/^/  /'
echo
log "NEXT: the GitOps workflow will pick this up on its next sync (<= 60 s)."
log "Reminder: the workload compose must be the gitops version (top-level env_file + name) — see the cutover runbook."
