#!/usr/bin/env bash
# =============================================================================
# seed-host-python.sh — Portable CPython seeder for Python-less lab hosts
# -----------------------------------------------------------------------------
# Ansible modules require a Python interpreter ON the target. Some lab nodes
# (Fermi / Asustor ADM) ship without one, so this script seeds a pinned
# portable CPython (astral-sh/python-build-standalone, gnu/glibc build) into
# the lab account's home directory:
#
#   /home/LabAdmin/.lab-python/python/bin/python3
#
# The path is wired into Ansible via `ansible_python_interpreter` in
# provisioning/ansible/group_vars/fermi.yml, so after seeding the mesh is
# fully Python-managed on that host too.
#
# Idempotent: already-seeded hosts are skipped. The release tarball is cached
# under provisioning/ansible/static/python/ (gitignored) and downloaded once
# from the pinned URL below — no binary blobs in git.
#
# Usage:  ./scripts/seed-host-python.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATIC_DIR="$(cd "$SCRIPT_DIR/../provisioning/ansible" && pwd)/static/python"

# Pinned portable CPython — bump together with group_vars/fermi.yml notes.
PY_RELEASE="20260901"
PY_ASSET="cpython-3.12.14+20260901-x86_64-unknown-linux-gnu-install_only.tar.gz"
PY_URL="https://github.com/astral-sh/python-build-standalone/releases/download/${PY_RELEASE}/${PY_ASSET}"

# Hosts that need the seed:  name|ssh_target|ssh_key|remote_python_root
# fermi is dialed over IPv4 (192.168.0.148): its mDNS name resolves
# link-local IPv6 (fe80::...) that the ADM sshd refuses pre-banner. The key
# is the ADM-exported LabAdmin identity (NOT ~/.ssh/fermi-labadmin, which is
# stale — see group_vars/fermi.yml).
SEED_HOSTS=(
    "fermi|LabAdmin@192.168.0.148|$HOME/.ssh/ssh-key-LabAdmin-2026092001/id_ssh-key-LabAdmin-2026092001|/home/LabAdmin/.lab-python"
)

log_info()  { echo -e "[INFO] $*"; }
log_ok()    { echo -e "[OK]   $*"; }
log_warn()  { echo -e "[WARN] $*"; }
log_error() { echo -e "[ERROR] $*" >&2; }

ensure_cache() {
    mkdir -p "$STATIC_DIR"
    if [[ ! -f "$STATIC_DIR/$PY_ASSET" ]]; then
        log_info "Downloading $PY_ASSET (one-time, cached in static/python/)"
        curl -fL --retry 3 --connect-timeout 10 -o "$STATIC_DIR/$PY_ASSET.part" "$PY_URL"
        mv "$STATIC_DIR/$PY_ASSET.part" "$STATIC_DIR/$PY_ASSET"
    fi
}

seed_host() {
    local name="$1" target="$2" key="$3" root="$4"
    # Asustor's 7z mangles symlinks (writes them as text files), so the
    # reliable interpreter is the real binary, python3.12. The bin/python3
    # symlink is repaired explicitly below for anything that expects it.
    local remote_py="$root/python/bin/python3.12"
    local ssh_opts=(-o BatchMode=yes -o ConnectTimeout=8 -i "$key")

    if ! ssh "${ssh_opts[@]}" "$target" "true" 2>/dev/null; then
        log_warn "$name: unreachable over SSH — skipping (seed it after the node is up)"
        return 0
    fi

    if ssh "${ssh_opts[@]}" "$target" "test -x '$remote_py' && '$remote_py' -c 'import sys'" 2>/dev/null; then
        log_ok "$name: portable Python already present at $remote_py"
        return 0
    fi

    log_info "$name: seeding portable CPython to $root ..."
    ensure_cache
    ssh "${ssh_opts[@]}" "$target" "mkdir -p '$root'"
    # Asustor's sshd rejects the scp binary protocol; stream the tarball over
    # the plain ssh channel instead (works whenever ssh itself does).
    cat "$STATIC_DIR/$PY_ASSET" | ssh "${ssh_opts[@]}" "$target" "cat > /tmp/$PY_ASSET"
    # Fermi has no tar, and its 7z only strips ONE layer per run — so de-gzip,
    # then extract the inner tar (which holds the top-level python/ dir).
    ssh "${ssh_opts[@]}" "$target" "set -e; cd /tmp; 7z x -y '$PY_ASSET' >/dev/null; 7z x -y -o'$root' '${PY_ASSET%.gz}' >/dev/null; rm -f '$PY_ASSET' '${PY_ASSET%.gz}'"
    # Repair the bin symlinks that 7z wrote as text files.
    ssh "${ssh_opts[@]}" "$target" "ln -sf python3.12 '$root/python/bin/python3'; ln -sf python3.12 '$root/python/bin/python'"
    local version
    version="$(ssh "${ssh_opts[@]}" "$target" "'$remote_py' -c 'import sys; print(sys.version.split()[0])'")"
    log_ok "$name: seeded portable CPython $version at $remote_py"
}

main() {
    for entry in "${SEED_HOSTS[@]}"; do
        IFS='|' read -r name target key root <<<"$entry"
        seed_host "$name" "$target" "$key" "$root"
    done
}

main "$@"
