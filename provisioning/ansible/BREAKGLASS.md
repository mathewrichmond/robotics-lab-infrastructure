# Break-Glass Access Configuration

## Purpose
This document describes how local administrative access is established on lab nodes as a fallback mechanism when SSSD fails or Authentik LDAP is unavailable. SSH key provisioning has been **consolidated** into the `roles/ssh-keys/` role, which is included in `playbook.yml` for all host groups (gateway, compute, storage).

> **DEPRECATED:** The standalone `configure-breakglass.yml` playbook has been archived to `archive/configure-breakglass.yml.deprecated`. Use the consolidated Ansible workflow below instead.

## How It Works Now

The `roles/ssh-keys/` role is invoked via `playbook.yml` with `--tags ssh-keys`:

```bash
cd provisioning/ansible
ansible-playbook -i inventory.ini --tags ssh-keys playbook.yml
# Or scope to a specific group:
ansible-playbook -i inventory.ini --limit compute --tags ssh-keys playbook.yml
```

The role reads the `maintenance_pub_key` variable from `vars/vault.yml` (Ansible Vault encrypted) and injects it into `~{{ labadmin_user }}/.ssh/authorized_keys` on each target. Platform-specific home directories (`/home/labadmin` vs `/Users/labadmin`) are handled automatically, respecting NFS all_squash UID mapping per host group.

## Configuration Requirements

### SSH Public Key Setup
The maintenance key is defined as `maintenance_pub_key` in the Ansible Vault file `vars/vault.yml`. To rotate or update it:

1. Generate your maintenance SSH key (if you don't have one):
```bash
ssh-keygen -t ed25519 -f ~/.ssh/labadmin-maintenance -N '' \
    -C "labadmin-maintenance-key"
```

2. Edit the vault and update `maintenance_pub_key`:
```bash
ansible-vault edit vars/vault.yml
# Set maintenance_pub_key to: $(cat ~/.ssh/labadmin-maintenance.pub)
```

3. Deploy to all targets:
```bash
cd provisioning/ansible
ansible-playbook -i inventory.ini --tags ssh-keys playbook.yml
```

### Backward Compatibility
Legacy variable names (`vault_breakglass_public_key`, `breakglass_user`) are aliased in `group_vars/all.yml` for backward compatibility, but new workflows should use the consolidated `maintenance_pub_key` / `labadmin_user` model.

## Validation

After running, verify SSH access:
```bash
ssh -i ~/.ssh/labadmin-maintenance labadmin@spark.local
ssh -i ~/.ssh/labadmin-maintenance labadmin@shannon.local
ssh -i ~/.ssh/labadmin-maintenance labadmin@fermi.local
```

Or via the dev host helper script (`hosts/dev/setup.sh`), which can optionally bootstrap a fresh target so Ansible has an entry point:
```bash
cd hosts/dev/..
./dev/setup.sh <target-hostname>   # offers one-time password-SSH bootstrap
```

## Security Considerations

1. **Key Storage**: Keep the private key in a secure, encrypted location (Vault, 1Password, etc.)
2. **Access Logging**: All SSH access is logged via auditd on compute nodes; root-aider agent actions are logged to journalctl
3. **Time-Limited Access**: Use separate keys for temporary maintenance windows
4. **Regular Rotation**: Rotate maintenance keys quarterly or after personnel changes

## Failure Scenarios This Addresses

- SSSD service failure on compute nodes
- Network isolation from Shannon's Authentik LDAP outpost
- Vault sealed state preventing LDAP token retrieval
- Docker daemon issues preventing dynamic SSH key injection