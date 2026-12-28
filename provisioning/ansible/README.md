# Ansible Provisioning

This directory contains the Ansible configuration and roles used to provision the home lab gateway, compute, and storage nodes.

## Layout

- `ansible.cfg` - Default Ansible configuration with inventory and role path.
- `inventory.ini` - Host inventory and group assignments.
- `playbook.yml` - Main orchestration playbook.
- `group_vars/` - Shared variables for node groups.
- `roles/` - Role definitions for each node type.
- `vars/vault.yml` - Optional secret values included by `compute`.

## Host Groups

- `[gateway]` - Shannon gateway node (`shannon.local`).
- `[compute]` - Compute nodes like `spark-902f.local`.
- `[storage]` - NAS/storage node `fermi.local`.

## Running Provisioning

Use the main playbook to provision all nodes or target a group directly.

Run all nodes:

```bash
./scripts/provision.sh all
```

Run only the gateway:

```bash
./scripts/provision.sh gateway
```

Run only compute nodes:

```bash
./scripts/provision.sh compute
```

Run only the storage node:

```bash
./scripts/provision.sh storage
```

Or run directly from the Ansible directory:

```bash
cd provisioning/ansible
ansible-playbook playbook.yml --limit compute
```

## Gateway Node First-Time Setup (Shannon)

See [`hosts/shannon/SETUP.md`](https://github.com/mathewrichmond/robotics-lab-infrastructure/blob/main/hosts/shannon/SETUP.md) for a complete step-by-step guide to provisioning Shannon, including secrets setup, vault encryption, and post-deployment verification.

## Tags

The main playbook defines these tags:

- `gateway` - gateway-specific provisioning
- `compute` - compute-node provisioning
- `storage` - NAS/storage provisioning

You can use `--tags` to run a smaller subset when needed.

## Special Notes

- `group_vars/compute.yml` includes `install_nvidia_toolkit: false` by default.
- `inventory.ini` currently enables `install_nvidia_toolkit=true` for `spark-902f.local`.
- `roles/common` contains shared compute node setup and is included by the `compute` role.
