#!/usr/bin/env bash
# =============================================================================
# setup-nfs-mount.sh — Configure Fermi NAS NFS mounts on Spark (DGX, aarch64)
# -----------------------------------------------------------------------------
# Mounts BOTH of Fermi's confirmed exports (/volume1/model-mgr and
# /volume1/dataset-mgr, verified live via `showmount -e`) onto dedicated mount
# points with kernel-tuned options (rsize=1M, wsize=1M, noatime), then pins the
# route to Fermi (.148) onto one of Spark's two 10GbE data uplinks so traffic
# egresses at full link speed instead of falling back to the slower mgmt NIC.
#
#   model-mgr    -> /mnt/nas/model_weights   (bind-mounted read-only into vLLM as /models)
#   dataset-mgr  -> /mnt/datasets            (bind-mounted read-write into training containers)
#
# Persistence: installs a small oneshot systemd unit that re-applies the pinned
# route after every boot/network-online event, independent of netplan renderer
# quirks and safe against DHCP-assigned addresses on the data uplinks.
#
# Run on: spark-902f.local — requires sudo/root
# =============================================================================

set -euo pipefail

NFS_SERVER="192.168.0.148"       # Fermi NAS IP (confirmed live via showmount)
DATA_NIC="enp1s0f1np1"           # 10GbE data uplink A (.164), negotiated 10 Gbps full duplex
DATA_IP_A="192.168.0.164"        # Whitelisted by Fermi's NFS ACL for this mount path

declare -a MOUNTS=(
    "$NFS_SERVER:/volume1/model-mgr|/mnt/nas/model_weights"
    "$NFS_SERVER:/volume1/dataset-mgr|/mnt/datasets"
)

# --- Ensure the pinned data NIC is up and has its DHCP-assigned IP ------------
if ! ip addr show "$DATA_NIC" | grep -q "inet $DATA_IP_A"; then
    echo "WARNING: Data NIC $DATA_NIC does not currently hold $DATA_IP_A." >&2
    echo "         Continuing anyway — route pinning will still take effect once it's assigned, but mounts may fail until then." >&2
fi

# --- Create mount points ------------------------------------------------------
for entry in "${MOUNTS[@]}"; do
    mp="${entry##*|}"
    mkdir -p "$mp"
done

# --- Add /etc/fstab entries (idempotent) -------------------------------------
FSTAB_OPTS="rw,vers=4,rsize=1048576,wsize=1048576,noatime,timeo=6,retrans=2,_netdev,nosuid,nodev,noexec"

for entry in "${MOUNTS[@]}"; do
    export_path="${entry%%|*}"
    mp="${entry##*|}"
    line="$NFS_SERVER:$export_path $mp nfs $FSTAB_OPTS 0 0"
    if ! grep -qF "$NFS_SERVER:$export_path " /etc/fstab; then
        echo "$line" >> /etc/fstab
        echo "Added fstab entry: $mp"
    else
        echo "fstab entry already exists for $mp, skipping."
    fi
done

# --- Pin Fermi's IPs to the data uplinks (immediate + persistent) --------------
ROUTE_SCRIPT="/usr/local/sbin/spark-fermi-nfs-route.sh"
cat > "$ROUTE_SCRIPT" <<'EOF'
#!/bin/sh
# .148 = confirmed NFS endpoint -> data uplink A (.164 / enp1s0f1np1, 10 Gbps)
ip route replace 192.168.0.148/32 dev enp1s0f1np1 src 192.168.0.164 || true
# .149 = second Fermi IP (showmount timed out earlier; pin to the other uplink so
#       any traffic that does reach it also avoids the slow mgmt NIC). Safe no-op
#       if unreachable — just means those packets take this link instead of enP7s7.
ip route replace 192.168.0.149/32 dev enP2p1s0f1np1 src 192.168.0.165 || true
EOF
chmod 0755 "$ROUTE_SCRIPT"
"$ROUTE_SCRIPT"

UNIT_FILE="/etc/systemd/system/spark-fermi-nfs-route.service"
cat > "$UNIT_FILE" <<'EOF'
[Unit]
Description=Pin Fermi NAS routes onto Spark data uplinks (avoid slow mgmt NIC)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/spark-fermi-nfs-route.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now spark-fermi-nfs-route.service

# --- Mount now ----------------------------------------------------------------
mount -a 2>/dev/null || true

echo "Route check (should show dev $DATA_NIC src $DATA_IP_A, NOT enP7s7/src .163):"
ip route get "$NFS_SERVER" | sed 's/^/    /'
echo
for entry in "${MOUNTS[@]}"; do
    mp="${entry##*|}"
    if mountpoint -q "$mp"; then
        echo "OK: $mp is mounted."
    else
        echo "WARN: $mp not yet a live mount — check logs above; may need Fermi-side service or interface to be fully up first." >&2
    fi
done
