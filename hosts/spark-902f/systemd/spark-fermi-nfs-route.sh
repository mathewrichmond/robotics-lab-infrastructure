#!/bin/sh
# =============================================================================
# spark-fermi-nfs-route.sh — pin Fermi NAS routes onto the 10G data uplinks.
# -----------------------------------------------------------------------------
# 2026-10-06: the 100G uplinks lost their DHCP leases after the Mellanox leaf
# switches died, and enp1s0f1np1 has since been re-cabled as the DIRECT 100G
# DAC to oppy (192.168.0.156) — it is NOT a Fermi path anymore. Pinning Fermi
# through it would hairpin traffic via oppy's IP forwarder and die whenever
# oppy sleeps (UPSnap). Fermi NFS now rides the 10G SFP+ uplinks:
#
#   .148 -> dev enP2p1s0f0np0 src 192.168.0.167  (primary 10G, default route)
#   .149 -> dev enp1s0f0np0 src 192.168.0.166     (secondary 10G)
#
# Boot-race contract (unchanged): the 10G uplinks take their source IPs from
# DHCP, so wait up to 60s for BOTH before pinning; each pin is independent and
# non-fatal; always exit 0 so the unit never hard-fails. spark-fermi-nfs-route
# .timer re-runs this every 5 min, so the pins self-heal once the uplinks
# hold leases. Re-run the 100G pinning (old .164/.165 targets) only after the
# Mellanox switches are replaced and leasing resumes.
# =============================================================================
MAX_WAIT=12   # 12 x 5s = 60s — bounds boot-time delay when uplinks have no leases

i=0
while [ "$i" -lt "$MAX_WAIT" ]; do
    A=$(ip -4 -o addr show enP2p1s0f0np0 2>/dev/null | grep -c 'inet 192\.168\.0\.167' || true)
    B=$(ip -4 -o addr show enp1s0f0np0 2>/dev/null | grep -c 'inet 192\.168\.0\.166' || true)
    if [ "${A:-0}" -ge 1 ] && [ "${B:-0}" -ge 1 ]; then
        break
    fi
    i=$((i + 1))
    sleep 5
done

# .148 = confirmed NFS endpoint -> primary 10G uplink (.167 / enP2p1s0f0np0)
ip route replace 192.168.0.148/32 dev enP2p1s0f0np0 src 192.168.0.167 \
    || echo "spark-fermi-nfs-route: .148->enP2p1s0f0np0 NOT pinned (src .167 absent? DHCP lease pending)" >&2
# .149 = second Fermi IP -> secondary 10G uplink (.166 / enp1s0f0np0). Safe
# no-op if unreachable — just routes any traffic for it onto this uplink.
ip route replace 192.168.0.149/32 dev enp1s0f0np0 src 192.168.0.166 \
    || echo "spark-fermi-nfs-route: .149->enp1s0f0np0 NOT pinned (src .166 absent? DHCP lease pending)" >&2

exit 0
