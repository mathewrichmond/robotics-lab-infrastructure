#!/usr/bin/env bash
set -euo pipefail

TARGET=${1:-all}
ANSIBLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../provisioning/ansible"

case "$TARGET" in
  all)
    cd "$ANSIBLE_DIR"
    ansible-playbook playbook.yml
    ;;
  gateway)
    cd "$ANSIBLE_DIR"
    ansible-playbook playbook.yml --limit gateway
    ;;
  compute)
    cd "$ANSIBLE_DIR"
    ansible-playbook playbook.yml --limit compute
    ;;
  storage)
    cd "$ANSIBLE_DIR"
    ansible-playbook playbook.yml --limit storage
    ;;
  help|-h|--help)
    cat <<EOF
Usage: $0 [all|gateway|compute|storage]

Commands:
  all       Provision all hosts using playbook.yml
  gateway   Provision only the gateway host(s)
  compute   Provision only compute host(s)
  storage   Provision only the storage host(s)
EOF
    ;;
  *)
    echo "Error: Unknown target '$TARGET'"
    echo "Usage: $0 [all|gateway|compute|storage]"
    exit 1
    ;;
esac
