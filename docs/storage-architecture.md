# Storage Architecture

**Last verified against code on 2026-07-26**
<!-- Sources checked: provisioning/ansible/group_vars/storage.yml, hosts/fermi/docker-compose.yml -->

## Storage Array Volume Mapping

The default system folders (Admin, Public, Web) remain untouched to ensure firmware path stability. Your specialized home lab directory trees are explicitly provisioned alongside them within the Asustor ADM panel.

| Volume | Path (Fermi NAS) | Medium | CoW Status | User/Client | Permission |
| :---- | :---- | :---- | :---- | :---- | :---- |
| Docker | /volume2/docker-stacks/ml-storage | SSD (/volume2/) | Disabled (`+C`) |  | 0750 |
| postgres-data | /volume2/postgres-data | SSD (/volume2/) | Disabled (`+C`) | LabAdmin | 0700 |
| mariadb-data | /volume1/mariadb-data | HD (/volume1/) | Enabled | LabAdmin | Read \+ Write |
| dataset-library | /volume1/dataset-library | HD (/volume1/) | Enabled | LabAdmin | 0775 |
| model-registry | /volume1/model-registry | HD (/volume1/) | Enabled |  | 0755 |
| model-mgr/weights | /volume1/model-mgr/weights | HD (/volume1/) | Enabled |  | 0755 |
| dataset-mgr/s3_data | /volume1/dataset-mgr/s3_data | HD (/volume1/) | Enabled |  | 0755 |
| dataset-mgr/master | /volume1/dataset-mgr/master | HD (/volume1/) | Enabled | LabAdmin | 0775 |
| lab-backups | /volume1/lab-backups | HD (/volume1/) | Enabled | LabAdmin | 0770 |

> **Canonical source:** The authoritative directory ledger with Btrfs CoW settings (`cow_enabled: true/false`), modes, and paths matching docker-compose volume mounts is defined in [`provisioning/ansible/group_vars/storage.yml`](../provisioning/ansible/group_vars/storage.yml). This table provides a human-readable summary.

### SSD vs HDD Volume Paths

- **SSD volumes** (`/volume2/`): `docker-stacks/ml-storage`, `postgres-data` — CoW disabled (`+C`) for database performance. `postgres-data` also hosts the `litellm` database (inference telemetry, day-partitioned, 50 GiB LRU budget — [inference-telemetry.md](inference-telemetry.md)), added 2026-12-22.
- **HDD volumes** (`/volume1/`): `dataset-library`, `model-registry`, `model-mgr/weights`, `dataset-mgr/s3_data`, `dataset-mgr/master` — CoW enabled for data integrity. Reserved for phase-2 inference-telemetry raw artifacts (prompt/response bodies) so bulk dataset I/O stays off the SSD tier.

### Btrfs Safety Settings

Fermi runs a Btrfs-backed ADM/Linux filesystem where Copy-on-Write (CoW) must be selectively disabled for database paths (`+C` attribute via `chattr`) and explicitly enabled for integrity-sensitive directories. See the Ansible variable `btrfs_disable_cow: true` in `group_vars/storage.yml`.

## Shared Network Mount & Access Control Specifications

* **Network File Protocol (NFSv4):** All compute nodes mount shared directories via native operating system tables during the boot sequence.
* **NFS IP Restrictions:** Shared volumes are rigidly whitelisted inside the Asustor ADM dashboard to respond only to the static control plane IPs.
* **NFS Squash Policy:** Every shared lab folder is locked to **No Mapping**. This forces all container processes to validate file modifications using a single standardized user identifier.

### Dual-NFS-Export Strategy (dataset-library only)

1. **Control path** — exported to `192.168.0.0/24` via Spark's 2.5GbE NIC (.163). Uses sync, standard rsize/wsize for control-plane traffic and small reads.
2. **Data path** — exported to `192.168.0.165` via Spark's SFP/10GbE data NIC (.165). Uses async + noatime + rsize/wsize=1M (1048576) for high-throughput bulk transfers.

Both exports use all_squash→labadmin(1000:1000), so dataset-library mode "0775" grants Spark full read-write access as the owning UID/GID without additional ACLs.

## NAS Local Users

| guest | 998 | No | Disabled |
| :---- | :---- | :---- | :---- |
| admin | 999 | Yes | Disabled |
| LabAdmin | 1000 | Yes | Active |
| matr | 1001 | Yes | Active |

## Backup Sink

The `lab-backups` export (`/volume1/lab-backups`, 0770, all_squash to
labadmin) is the **lab-wide backup sink**: each host (shannon, fermi, spark,
oppy) tar/rsyncs its critical user data there nightly with checksums,
manifests, and 5-run retention. Contract, scripts, and restore runbooks:
[backup-restore.md](backup-restore.md).