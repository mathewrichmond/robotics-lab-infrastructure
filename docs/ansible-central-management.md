# Ansible Central Management (the "control mesh")

Administer every lab node **from the workstation** over SSH — no more
per-host `sudo` sessions. This layer sits alongside (and does not replace)
the legacy local-provisioning flow in `provisioning/ansible/`.

```
┌────────────────────────┐        SSH (lab account + maintenance key)
│  WORKSTATION (control) │ ─────────────────────────────────────────────┐
│  Ansible + manage.sh   │                                              │
│  (source of truth:     │  ┌──────────────┐  ┌──────────────┐         ▼
│   this git repo)       │  │   SHANNON    │  │    FERMI     │  ┌──────────────┐
└────────────────────────┘  │ macOS gateway│  │ Asustor NAS  │  │  SPARK-902F  │
                            │ :15 gateway  │  │ :148 storage │  │ :163 compute │
                            │ labadmin 504 │  │ LabAdmin 1000│  │ labadmin 1001│
                            └──────────────┘  └──────────────┘  └──────────────┘
```

## Design principles

1. **The repo is the source of truth.** `converge` makes each node match its
   **deploy mode** from `deployments/pegs.env` (stacks, configs, monitoring):
   `main` (the main tip at converge time) or a sha pin for rollback/recovery
   (peg model v2). The mode is what `scripts/ci-promote.sh` records when a
   change is promoted to a node (see [ci-dag-deployment.md](ci-dag-deployment.md)),
   so a merge to `main` can never change what a rebooting node runs while the
   node is unpinned — unless its mode is `main`, in which case converge
   follows the main tip by design. Local
   drift on a node is preserved as a timestamped patch before being discarded
   (`repo-drift-<host>-<ts>.patch` next to the clone).
2. **Key-based SSH + passwordless sudo.** The lab account
   (`labadmin` / `LabAdmin`) on each node authenticates with a dedicated
   maintenance key. A one-time `bootstrap` installs a `NOPASSWD` sudoers
   rule so every later run is fully non-interactive.
3. **Secrets never leave the workstation unprotected.** `vars/vault.yml`
   (Ansible Vault) is decrypted only when `.vault_pass.txt` holds a real
   passphrase (sentinel-checked). Without it, secret-bearing deploys
   (gateway `.env`, etc.) are **skipped**, never rendered with placeholders.
4. **Idempotent + self-healing.** `converge` is safe to run any time:
   sudoers and authorized_keys are re-asserted, the repo clone is re-synced,
   containers are reconciled.

## Components

| Path | Role |
|---|---|
| `scripts/manage.sh` | Operator entrypoint (`status`, `health`, `bootstrap`, `converge`, `update`, `vault-edit`) |
| `scripts/seed-host-python.sh` | Seeds a portable CPython onto Python-less nodes (Fermi/Asustor); idempotent, called by `bootstrap` |
| `provisioning/ansible/mgmt-inventory.ini` | SSH-mesh inventory — one `[host]` group per node + functional groups (`gateway`/`compute`/`storage`), `[lab]` = all nodes. Separate from the legacy `inventory.ini` (local flow) — do not mix. |
| `provisioning/ansible/mgmt-bootstrap.yml` | One-time per node: prompts **once** for the sudo password, installs the NOPASSWD sudoers rule + maintenance key + docker group |
| `provisioning/ansible/mgmt-converge.yml` | Non-interactive convergence: access baseline → gateway stack → node stacks → host monitoring |
| `provisioning/ansible/roles/mgmt-access/` | Access baseline: `/etc/sudoers.d/90-lab-management`, key re-injection, docker-socket group |
| `provisioning/ansible/roles/mgmt-monitoring/` | Shannon-only: pinned `node_exporter` under a LaunchDaemon on `:19999` (Linux nodes are covered by their netdata containers) |
| `provisioning/ansible/roles/mgmt-stack/` | Repo-driven stack convergence: clone → resolve the host's deploy mode from `origin/main:deployments/pegs.env` (`mgmt_deploy_node` in group_vars; main tip or sha pin) → `reset --hard <resolved ref>` → `docker compose up -d --remove-orphans` (only when the compose file changed or `--force-stack`) |
| `provisioning/ansible/roles/gateway/` | Shannon gateway stack (Colima, LaunchDaemons, compose, Portainer bootstrap) — now driven over SSH instead of locally |
| `provisioning/ansible/group_vars/` | `all.yml` (lab-wide: key, uid mapping, NFS paths), `fermi.yml` / `spark_902f.yml` (per-node: key override, stack dirs, python interpreter) |

Per-node overrides live in `group_vars/<host>.yml` where `<host>` is a
**group named after the host** in `mgmt-inventory.ini` — a flat
`group_vars/<hostname>.yml` is not loaded by Ansible.

## Workflow

```bash
# 1. ONCE per node (after bringup or reimage) — prompts for the sudo password:
./scripts/manage.sh bootstrap

# 2. Anytime — fully non-interactive:
./scripts/manage.sh status                 # SSH reachability + containers per node
./scripts/manage.sh health                 # service endpoint checks (vault, prometheus, netdata, …)
./scripts/manage.sh converge               # everything
./scripts/manage.sh converge --limit gateway        # one node/group
./scripts/manage.sh converge --skip-stack           # access + gateway + monitoring only
./scripts/manage.sh converge --force-stack          # recreate containers even if compose unchanged
./scripts/manage.sh update                  # pull repo on workstation, then converge
./scripts/manage.sh vault-edit              # edit vars/vault.yml (Ansible Vault)
```

Raw Ansible equivalents (what `manage.sh` wraps):

```bash
cd provisioning/ansible
ansible-playbook -i mgmt-inventory.ini mgmt-bootstrap.yml --ask-become-pass
ansible-playbook -i mgmt-inventory.ini mgmt-converge.yml
```

## Web-only converge (no terminal access) — `mgmt-converge.yml` + MCP `mgmt_converge`

The converge does not require a laptop. The **shannon-ci self-hosted runner**
holds the SSH keys to the mesh, and the `mgmt-converge.yml` workflow (added
2026-12-29) checks out `main` there and runs `mgmt-converge.yml` against the
chosen node in a persistent venv (`~/.venvs/lab-ansible`, auto-bootstrapped —
the runner host has only system Python 3.9):

- **Humans:** Actions UI or `gh workflow run mgmt-converge.yml -f node=spark`.
- **Agents/web tools:** MCP tool `mgmt_converge(node, tags?, check?, confirm=true)`
  on `http://shannon.local:9100/mcp` — dispatches the same workflow with the
  same least-privilege Actions-only GitHub token as `deploy_promote`
  (mcp-developer tier, `MCP_ALLOW_WRITES=1`). `check=true` is a dry run
  (`--check`) that reports drift without touching hosts. `tags` narrows the
  run to the play tags `access`, `gateway`, `stack`, `monitoring`, `backup`,
  `shares`.

Runner-converge caveats (deliberate, not bugs to paper over):

- **Vault passphrase is a sentinel placeholder** on the runner clone, so the
  secret-bearing tasks (gateway `.env` rendering) **skip by design** — the
  fail-safe guard in the playbook. Runner converges manage access/stacks/
  monitoring; they never clobber live secrets. Provisioning a real passphrase
  on the runner is a future step.
- **Fermi must be dialed over IPv4.** `fermi.local`'s mDNS answers include
  link-local IPv6 addresses (`fe80::...`), and SSH connections that take that
  path are refused pre-banner by ADM's access control (banner: "Not allowed at
  this time" / connection-reset). The raw IPv4 IP works fine — the 2026-01
  "IP vs name" theory was wrong; it was always the address family. The mesh
  therefore pins fermi's `ansible_host` to `192.168.0.148` AND forces
  `AddressFamily inet` (belt and braces: `ansible_ssh_common_args` in the
  inventory line plus `group_vars/fermi.yml`). If a converge fails at fermi's
  banner, first check an ssh ControlMaster socket or a stray `fermi.local`
  alias isn't sending it down the IPv6 path.
- `bootstrap` (sudo-password prompt) stays workstation-only by design.

## Host-specific notes

| Node | Account / uid | SSH key | Notes |
|---|---|---|---|
| Shannon `:15` | `labadmin` / 504 | `~/.ssh/labadmin-maintenance` | Containers live inside the Colima VM (`DOCKER_HOST=unix:///Users/labadmin/.colima/...`). Host metrics via `node_exporter` LaunchDaemon on `:19999`. |
| Fermi `:148` | `LabAdmin` / 1000 | `~/.ssh/ssh-key-LabAdmin-2026092001/...` (ADM keypair, **not** the lab maintenance key; the older `~/.ssh/fermi-labadmin` path is stale) | **Dial over IPv4** (`192.168.0.148` + `AddressFamily inet`) — the mDNS name resolves link-local IPv6 that ADM refuses pre-banner. Asustor ADM ships **without Python** — `seed-host-python.sh` installs a pinned portable CPython to `/home/LabAdmin/.lab-python` (wired via `ansible_python_interpreter` in `group_vars/fermi.yml`) and the sshd lacks the sftp subsystem (`ansible_transfer_method: in_line` in `group_vars/fermi.yml`; the sftp/scp probe warnings on fermi are expected). Re-run the seeder after a NAS reimage. |
| Spark-902f `:163` | `labadmin` / 1001 | `~/.ssh/labadmin-maintenance` | DGX Spark (aarch64). 10GbE data path `.165` is used by NFS mounts and the `lab_network_10g` bridge — converge never touches NIC config. |
| Oppy `:17` | `labadmin` / 1001 | `~/.ssh/labadmin-maintenance` | Ubuntu x86_64 inference workstation (RTX 5090 + A2000) — re-imaged from Windows 2026-10-01, now a full member of the SSH mesh (`mgmt-inventory.ini` + `group_vars/oppy.yml`). Its stack also converges via the `oppy-stack` Portainer workflow (tracking oppy's promote-written `deploy/oppy` bookkeeping branch). 100GbE data path `.156` is down (Mellanox switch overheating) — converge never touches NIC config. |

## Safety model

- **Vault-gated deploys.** The gateway `.env` template renders live secrets
  from `vars/vault.yml`; the deploy task is guarded by
  `when: vault_authentik_secret_key is defined`, so a passphrase-less
  workstation can never clobber a running gateway's `.env` with blanks.
- **`.env` template guard (mgmt-stack).** A missing node `.env` is created
  from `.env.template` but the compose-up is **withheld** until real secrets
  are filled in, then deploy with `--force-stack`.
- **Drift patches.** Uncommitted local changes in a node's repo clone are
  saved to `repo-drift-<host>-<ts>.patch` before `reset --hard` — recover
  with `git apply`.
- **Bounded restarts.** Stacks are only `up -d --remove-orphans`'d when the
  compose file actually changed (checksum compare) or explicitly forced.
- **Prometheus restart handler.** Changing the scrape config restarts *only*
  the `prometheus` container, not the rest of the gateway stack.

## Failure modes & recovery

| Symptom | Fix |
|---|---|
| `Missing sudo password` on converge | Node lost its NOPASSWD rule (reimage?) → `./scripts/manage.sh bootstrap --limit <host>` |
| `Permission denied (publickey)` | Key rotated or `authorized_keys` wiped → bootstrap re-injects; for Fermi also check the ADM keypair in `group_vars/fermi.yml` |
| Fermi: `kex_exchange_identification` / banner `Not allowed at this time` | The connection took fermi's link-local IPv6 path (mDNS `fermi.local`) — ADM refuses that pre-banner. The inventory pins the IPv4 IP + `AddressFamily inet`; if you overrode `ansible_host` or dialed `fermi.local` by hand, switch back to `192.168.0.148` (see the runner caveat above). |
| Fermi: `The module interpreter '/usr/bin/python3' was not found` | Reimage wiped the seeded Python → `./scripts/seed-host-python.sh` |
| `UNREACHABLE` for one host | Node powered off (UPS events?) → `./scripts/manage.sh status` to confirm the rest; converge with `--limit` excluding it |
| A node's stack diverged and you want it back | `./scripts/manage.sh converge --force-stack --limit <host>` |

## Out of scope (for now)

- Managing Windows nodes over WinRM (no Windows hosts remain after oppy's 2026-10-01 re-image)
- Running the mesh from a second control node (single-writer model; the repo
  clone on the workstation is the only place `.vault_pass.txt` is set)
- Per-user RBAC on the mesh — the maintenance key is the access gate
