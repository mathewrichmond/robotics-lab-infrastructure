#!/usr/bin/env bash
# =============================================================================
# setup-nfs-mount.sh — Configure the 10GbE NFS mount on Spark (.165 data NIC)
# -----------------------------------------------------------------------------
# Mounts Fermi's dataset-library volume over the dedicated SFP/10GbE link with
# kernel-level tuned options (rsize=1M, wsize=1M, noatime). Docker Compose bind-
# mounts /mnt/datasets into containers as a read-only volume.
#
# Run on: spark-902f.local (NVIDIA DGX Spark) — requires sudo/root
# =============================================================================

set -euo pipefail

NFS_SERVER="192.168.0.148"       # Fermi NAS data IP
DATA_IP="192.168.0.165"          # Spark SFP/10GbE NIC
MOUNT_POINT="/mnt/datasets"      # Bind-mounted into Docker containers as /datasets:ro
EXPORT_PATH="/volume1/dataset-library"

# --- Ensure the 10GbE interface is up and has the correct IP -----------------
if ! ip addr show | grep -q "$DATA_IP"; then
    echo "ERROR: Data NIC $DATA_IP not found. Bring up the SFP+ interface first." >&2
    exit 1
fi

# --- Create mount point ------------------------------------------------------
mkdir -p "$MOUNT_POINT"

# --- Add /etc/fstab entry (idempotent) ---------------------------------------
FSTAB_ENTRY="$NFS_SERVER:$EXPORT_PATH $MOUNT_POINT nfs rw,vers=4,rsize=1048576,wsize=1048576,noatime,timeo=6,retrans=2,_netdev 0 0"

if ! grep -qF "$NFS_SERVER:$EXPORT_PATH" /etc/fstab; then
    echo "$FSTAB_ENTRY" >> /etc/fstab
    echo "Added fstab entry for $MOUNT_POINT"
else
    echo "fstab entry already exists, skipping."
fi

# --- Mount now ----------------------------------------------------------------
mount -a 2>/dev/null || mount -t nfs -o vers=4,rsize=1048576,wsize=1048576,noatime "$NFS_SERVER:$EXPORT_PATH" "$MOUNT_POINT"

echo "Mounted $NFS_SERVER:$EXPORT_PATH at $MOUNT_POINT over 10GbE ($DATA_IP)"
echo "Docker Compose services will bind-mount /mnt/datasets as /datasets:ro"