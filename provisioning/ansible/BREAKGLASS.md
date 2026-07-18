# Break-Glass Access Configuration

## Purpose
This playbook establishes local administrative access on compute nodes as a fallback mechanism when SSSD fails or Authentik LDAP is unavailable.

## Configuration Requirements

### SSH Public Key Setup
Before running this playbook, replace the placeholder SSH key in `configure-breakglass.yml`:

1. Generate your maintenance SSH key:
```bash
ssh-keygen -t rsa -b 4096 -f ~/.ssh/labadmin-maintenance -C "labadmin-maintenance-key"
```

2. Copy the public key content:
```bash
cat ~/.ssh/labadmin-maintenance.pub
```

3. Update `configure-breakglass.yml` line ~45 with your actual public key:
```yaml
- name: Ensure local maintenance SSH key exists
  ansible.builtin.authorized_key:
    user: "{{ labadmin_user }}"
    state: present
    key: "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQC0your-key-herelabadmin-maintenance-key"
```

## Running the Playbook

```bash
cd provisioning/ansible
ansible-playbook -i inventory.ini configure-breakglass.yml --ask-vault-pass
```

## Validation

After running, verify SSH access:
```bash
ssh -i ~/.ssh/labadmin-maintenance labadmin@spark.local
ssh -i ~/.ssh/labadmin-maintenance labadmin@isaac.local
```

## Security Considerations

1. **Key Storage**: Keep the private key in a secure, encrypted location (Vault, 1Password, etc.)
2. **Access Logging**: All SSH access is logged via auditd
3. **Time-Limited Access**: Use separate keys for temporary maintenance windows
4. **Regular Rotation**: Rotate maintenance keys quarterly or after personnel changes

## Failure Scenarios This Addresses

- SSSD service failure on compute nodes
- Network isolation from Shannon's Authentik LDAP outpost
- Vault sealed state preventing LDAP token retrieval
- Docker daemon issues preventing dynamic SSH key injection