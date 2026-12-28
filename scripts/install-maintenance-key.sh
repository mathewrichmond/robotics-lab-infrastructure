#!/usr/bin/env bash
# install-maintenance-key.sh — install THIS host's maintenance pubkey into
# labadmin's authorized_keys on compute hosts, using the labadmin password.
#
# Run from any host that holds the maintenance keypair (dev laptop or shannon
# gateway). For each target host, ssh authenticates with the labadmin password
# (interactive prompt), then appends the public key idempotently:
#
#   ./scripts/install-maintenance-key.sh            # defaults: spark + oppy
#   ./scripts/install-maintenance-key.sh spark-labadmin oppy-labadmin
#
# Hosts are taken from the lab aliases in ~/.ssh/config, so key/user/hostname
# resolution stays in one place. The remote-side script is stdin-driven:
# the pubkey is piped in and captured into $KEY once (a single stdin stream
# can only be consumed once — do NOT grep "$(cat)" then cat again).
#
# Note: fermi (Asustor) does NOT use the maintenance key — its ADM sshd only
# accepts the ADM-exported keypair (see group_vars/fermi.yml), so it is not a
# target for this script.
set -euo pipefail

PUBKEY="${HOME}/.ssh/labadmin-maintenance.pub"
[ -r "$PUBKEY" ] || { echo "error: cannot read $PUBKEY" >&2; exit 1; }

hosts=("$@")
[ ${#hosts[@]} -eq 0 ] && hosts=(spark-labadmin oppy-labadmin)

for h in "${hosts[@]}"; do
    echo "==> $h — entering labadmin password when prompted..."
    cat "$PUBKEY" | ssh -o StrictHostKeyChecking=accept-new "$h" '
        KEY="$(cat)"
        mkdir -p ~/.ssh && chmod 700 ~/.ssh
        touch ~/.ssh/authorized_keys
        if grep -qxF "$KEY" ~/.ssh/authorized_keys; then
            echo "maintenance key already present — no change"
        else
            echo "$KEY" >> ~/.ssh/authorized_keys
            echo "maintenance key installed"
        fi
        chmod 600 ~/.ssh/authorized_keys
    '
done

echo
echo "Verify key-only access (should print hostnames, no password prompt):"
echo "  for h in ${hosts[*]}; do ssh -o BatchMode=yes \"\$h\" hostname; done"
