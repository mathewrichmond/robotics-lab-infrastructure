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
# Per-mount option sets (mirror the live fstab on spark-902f as of 2026-10-06):
#   - x-systemd.automount + noauto + idle-timeout: the mount is armed by autofs
#     and unmounts after 5 min idle; spark-stack.service force-mounts at boot.
#   - /mnt/datasets carries `soft`: it is the LIVE-WRITE path (vector telemetry,
#     OpenHands I/O). 2026-10-06 12:25 incident: a brief Fermi-path glitch + the
#     default HARD mount option blocked every writer in D state until a power
#     cycle. soft + timeo=6 + retrans=2 makes those I/O calls FAIL after ~1.2s
#     (telemetry loses a few seconds of data in an outage — far better than a
#     dead box). /mnt/nas/model_weights stays hard: spark only reads it during
#     boot-time weight load, so a hard stall there cannot wedge the box.
MODEL_MGR_OPTS="rw,vers=4,rsize=1048576,wsize=1048576,noatime,timeo=6,retrans=2,_netdev,noauto,x-systemd.automount,x-systemd.idle-timeout=300,x-systemd.device-timeout=15s,nosuid,nodev,noexec"
DATASET_MGR_OPTS="rw,soft,vers=4,rsize=1048576,wsize=1048576,noatime,timeo=6,retrans=2,_netdev,noauto,x-systemd.automount,x-systemd.idle-timeout=300,x-systemd.device-timeout=15s,nosuid,nodev,noexec"

for entry in "${MOUNTS[@]}"; do
    export_path="${entry%%|*}"
    mp="${entry##*|}"
    case "$export_path" in
        */model-mgr)  opts="$MODEL_MGR_OPTS" ;;
        */dataset-mgr) opts="$DATASET_MGR_OPTS" ;;
        *) opts="$MODEL_MGR_OPTS" ;;
    esac
    line="$NFS_SERVER:$export_path $mp nfs $opts 0 0"
    if ! grep -qF "$NFS_SERVER:$export_path " /etc/fstab; then
        echo "$line" >> /etc/fstab
        echo "Added fstab entry: $mp"
    else
        echo "fstab entry already exists for $mp, skipping (note: pre-existing lines are not option-upgraded — run hosts/spark-902f/apply-mem-fixes.sh to converge)."
    fi
done

# --- Pin Fermi's IPs to the data uplinks (immediate + persistent) --------------
# 2026-10-06: the script WAITS up to 60s for the uplinks' DHCP source IPs before
# pinning (at boot the lease is often not up yet — the old version failed with
# "Invalid prefsrc address" and NFS silently ran over the slow fallback uplink
# for the whole boot). Every pin is non-fatal and the script always exits 0;
# spark-fermi-nfs-route.timer re-runs it every 5 min so the pins self-heal as
# soon as the uplinks hold (or re-acquire) leases. Source of truth: the repo
# copy at hosts/spark-902f/systemd/spark-fermi-nfs-route.sh.
ROUTE_SCRIPT="/usr/local/sbin/spark-fermi-nfs-route.sh"
if [ -f "$SCRIPT_DIR/../hosts/spark-902f/systemd/spark-fermi-nfs-route.sh" ]; then
    install -m 0755 "$SCRIPT_DIR/../hosts/spark-902f/systemd/spark-fermi-nfs-route.sh" "$ROUTE_SCRIPT"
else
    cat > "$ROUTE_SCRIPT" <<'EOF'
#!/bin/sh
# .148 = confirmed NFS endpoint -> uplink A (.164 / enp1s0f1np1)
ip route replace 192.168.0.148/32 dev enp1s0f1np1 src 192.168.0.164 || true
# .149 = second Fermi IP -> uplink B (.165 / enP2p1s0f1np1)
ip route replace 192.168.0.149/32 dev enP2p1s0f1np1 src 192.168.0.165 || true
exit 0
EOF
    chmod 0755 "$ROUTE_SCRIPT"
fi
"$ROUTE_SCRIPT" &   # the wait-loop can block up to 60s; run it async, verify after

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

# 5-minute re-pin timer: re-runs the route script periodically so pins are (re)
# applied the moment the 100G uplinks hold DHCP leases (2026-10-06: both were
# leaseless and NFS ran over the 10G fallback uplink).
TIMER_FILE="/etc/systemd/system/spark-fermi-nfs-route.timer"
if [ -f "$SCRIPT_DIR/../hosts/spark-902f/systemd/spark-fermi-nfs-route.timer" ]; then
    install -m 0644 "$SCRIPT_DIR/../hosts/spark-902f/systemd/spark-fermi-nfs-route.timer" "$TIMER_FILE"
fi
systemctl daemon-reload
systemctl enable --now spark-fermi-nfs-route.service
[ -f "$TIMER_FILE" ] && systemctl enable --now spark-fermi-nfs-route.timer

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
