# Dev Host — First-Time Setup Guide

This document covers the complete workflow for using a **dev host** (your laptop/desktop) to provision and connect to robotics lab target nodes. All instructions are written from the perspective of your dev host machine.

## Overview

The dev host is a management workstation used to:
1. Bootstrap SSH key-based access on fresh target nodes (via password SSH)
2. Configure auto-mounts so you can browse targets in VSCode
3. Connect via **VSCode Remote-SSH** as `labadmin` and run each target's setup script

Dev hosts do **not** run Ansible service roles or the root-aider management agent — they connect *to* targets, not the other way around.

## Prerequisites

| Requirement | Status Check | Notes |
|---|---|---|
| SSH client installed | `ssh -V` | macOS: built-in; Linux: install openssh-client |
| VSCode with Remote-SSH extension | Cmd+Shift+P → "Remote-SSH: ..." | Install from the VSCode marketplace |
| Ansible (for target provisioning) | `ansible --version` | Required for ongoing key management via roles/ssh-keys/ |
| sshfs (optional, for mounts) | `sshfs -V` | macOS: `brew install gromgit/fuse-sshfs/sshfs`; Linux: `sudo apt install sshfs` |

## Step-by-Step Setup

### Option A: Use the Automated Helper Script (Recommended)

From this directory (`hosts/dev/`):

```bash
./setup.sh <target-hostname> [<target-hostname2> ...]
```

The script will:
1. **Generate SSH maintenance + git keypairs** — creates `~/.ssh/labadmin-maintenance` (ed25519) for host access and `~/.ssh/labadmin-git` (ed25519) for cloning the infra repo over SSH, if they don't already exist (idempotent). If `gh` CLI is installed and authenticated, the git public key is automatically registered as a **read-only deploy key** on `mathewrichmond/robotics-lab-infrastructure`.
2. **Configure SSH config + optional one-time bootstrap** — for each target hostname argument, checks whether key-based access to `labadmin@<target>` is already working; if not, offers an optional password-SSH bootstrap so Ansible has an entry point on a fresh host. Also installs the git private key (`~/.ssh/id_git_ed25519`) + a `github.com` ssh_config block onto each target so `git clone` works without prompting (idempotent). Updates `~/.ssh/config` with per-target entries (idempotent)
3. **Generate mount helpers + VSCode instructions** — creates per-target `mount-<hostname>.sh` scripts in this directory and prints copy-paste VSCode Remote-SSH connection commands

> **Note:** Target-side SSH key provisioning is owned by Ansible's `roles/ssh-keys/` role (see `provisioning/ansible/playbook.yml`). This script handles only dev-host configuration. For ongoing key management use:
> ```bash
> ansible-playbook -i provisioning/ansible/inventory.ini \
>   --limit <group> --tags ssh-keys provisioning/ansible/playbook.yml
> ```

### Option B: Generate Only (Quick Start)

If you just need SSH keys generated without any target configuration, run:

```bash
./setup.sh --generate-keys-only
```

This generates both `labadmin-maintenance` and `labadmin-git` keypairs in `~/.ssh/` (if they don't already exist), registers the git public key as a GitHub deploy key, then exits. No targets needed — useful for quickly getting keys set up before connecting to specific hosts.

### Option C: Manual Steps

If you prefer to do things manually instead of using the helper script:

**1. Generate SSH keypairs:**
```bash
# Maintenance key (for SSH access to target hosts as labadmin):
ssh-keygen -t ed25519 -f ~/.ssh/labadmin-maintenance -N '' \
    -C "$(whoami)@$(hostname)"
chmod 600 ~/.ssh/labadmin-maintenance
chmod 644 ~/.ssh/labadmin-maintenance.pub

# Git key (for cloning the infra repo over SSH as labadmin):
ssh-keygen -t ed25519 -f ~/.ssh/labadmin-git -N '' \
    -C "$(whoami)@$(hostname)-git"
chmod 600 ~/.ssh/labadmin-git
chmod 644 ~/.ssh/labadmin-git.pub
```

**1b. Register the git public key as a GitHub deploy key (read-only):**

If `gh` CLI is available:
```bash
gh auth login   # if not already authenticated
gh repo deploy-key add ~/.ssh/labadmin-git.pub \
    -R mathewrichmond/robotics-lab-infrastructure --title "labadmin-git"
```

> **Note:** `gh repo deploy-key add` takes a file path as its first argument (not stdin redirect). The `--title` flag is optional but recommended for clarity. The automated script (`lib/git-key.sh`) uses the lower-level REST API directly, so it's unaffected by this syntax difference.
```bash
cat ~/.ssh/labadmin-git.pub   # paste into the GitHub form
```

**2. Install maintenance + git keys on target (one-time bootstrap):**
On a fresh target, you need to get your public key into `~labadmin/.ssh/authorized_keys` and install the git private key so `git clone` works. After the one-time password-SSH install, ongoing provisioning is handled by Ansible — see below for details:
```bash
# From your dev host, run this single command — it will prompt for the labadmin password:
ssh labadmin@<target-ip> "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys" <<< "$(cat ~/.ssh/labadmin-maintenance.pub)"

# Copy the git private key to the target (so git clone over SSH works):
scp ~/.ssh/labadmin-git labadmin@<target-ip>:~/.ssh/id_git_ed25519
ssh labadmin@<target-ip> "chmod 600 ~/.ssh/id_git_ed25519"

# Add a github.com ssh_config entry on the target:
ssh labadmin@<target-ip> 'cat >> ~/.ssh/config' <<'EOF'
Host github.com
    IdentityFile ~/.ssh/id_git_ed25519
    IdentitiesOnly yes
EOF

chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys   # fix perms if needed (rare)
```

**3. Add SSH config entry:**
```bash
# Append to ~/.ssh/config:
Host <short-name>
    HostName <target-ip-or-hostname>
    User labadmin
    IdentityFile ~/.ssh/labadmin-maintenance
    IdentitiesOnly yes
```

## Connecting via VSCode Remote-SSH

After running `setup.sh` (or the manual steps above), connect to each target:

1. Open VSCode on your dev host
2. Press **Cmd+Shift+P** → type "Remote-SSH: Connect to Host"
3. Select the target hostname from the list (e.g., `shannon`, `fermi`, `spark`)
4. A new VSCode window opens connected to that remote host as labadmin

Once connected remotely, clone this repo and run setup:
```bash
git clone git@github.com:mathewrichmond/robotics-lab-infrastructure.git ~/robotics-lab-infrastructure
cd ~/robotics-lab-infrastructure/hosts/<hostname>
./setup.sh
```

## Auto-Mounting Targets (Optional)

If you want to browse target filesystems directly in VSCode without Remote-SSH, use the generated mount helpers:

```bash
# Mount a target via SSHFS:
hosts/dev/mount-shannon.sh     # creates ~/mnt/shannon/
hosts/dev/mount-fermi.sh        # creates ~/mnt/fermi/
hosts/dev/mount-spark.sh        # creates ~/mnt/spark/
```

To unmount: `fusermount -u ~/mnt/<hostname>` (Linux) or `diskutil unmount ~/mnt/<hostname>` (macOS).

## SSH Key Rotation

If you need to regenerate your maintenance key:

```bash
# Remove old keys from all targets first, then:
rm ~/.ssh/labadmin-maintenance*
./setup.sh <target-hostname>   # regenerates + reinstalls everywhere
```

To remove the key from a specific target's authorized_keys:
```bash
ssh labadmin@<hostname> "sed -i '/labadmin-maintenance/d' ~/.ssh/authorized_keys"
```

## Adding Additional Dev Hosts

Each dev host maintains its own `~/.ssh/labadmin-maintenance` keypair and `~/.ssh/config`. To set up a new laptop/desktop as a dev host:

1. Clone this repo on the new machine
2. Run `hosts/dev/setup.sh <target-hostname>` — it will generate a fresh key pair for that machine
3. The script handles installing *this* dev host's public key onto targets (you'll need password access to each target from the new dev host)

## Troubleshooting

| Problem | Solution |
|---|---|
| "Permission denied (publickey)" when SSHing as labadmin | Run `setup.sh` again to reinstall your key, or check `~/.ssh/config` for correct IdentityFile path |
| "Permission denied (publickey)" when running `git clone git@github.com:...` on a target | Ensure the git private key is installed at `~/.ssh/id_git_ed25519` and that `~/.ssh/config` has a `Host github.com` block pointing to it. Run `./setup.sh <target>` again — it installs both idempotently during bootstrap. Also verify the public key is registered as a deploy key on GitHub (`gh repo deploy-key list -R mathewrichmond/robotics-lab-infrastructure`) |
| "unknown command create" for gh repo deploy-key | Use `add` instead of `create`, and pass the key file as a path argument (not stdin redirect): `gh repo deploy-key add ~/.ssh/labadmin-git.pub -R mathewrichmond/robotics-lab-infrastructure --title "labadmin-git"`. Different gh CLI versions use different subcommand names. The automated script uses the lower-level REST API (`gh api /repos/.../keys`) so it is unaffected |
| sshfs mount fails on macOS | Ensure you have the macFUSE framework installed (`brew install --cask macfuse`) and restarted after installation |
| VSCode Remote-SSH doesn't list target hostname | Check that `~/.ssh/config` has a `Host <name>` entry matching what you expect; reload VSCode window (Cmd+Shift+P → "Developer: Reload Window") |
| Target not in inventory.ini | Add it to the appropriate group (`[gateway]`, `[compute]`, or `[storage]`) in `provisioning/ansible/inventory.ini`, then re-run setup