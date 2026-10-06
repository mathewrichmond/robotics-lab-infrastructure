#!/bin/sh
# =============================================================================
# spark-fermi-nfs-route.sh — pin Fermi NAS routes onto the 100G data uplinks.
# -----------------------------------------------------------------------------
# 2026-10-06 boot-race fix: the original version ran at boot BEFORE the
# uplinks' DHCP leases were up, so `ip route replace ... src .164/.165`
# failed with "Invalid prefsrc address" and NFS silently ran over the slower
# fallback uplink for the whole boot. Now:
#   - wait up to 60s for BOTH source IPs to appear on their uplinks;
#   - pin whatever is possible (each pin is independent + non-fatal);
#   - always exit 0 so the unit never hard-fails; spark-fermi-nfs-route.timer
#     re-runs this every 5 min, so the pins self-heal as soon as the uplinks
#     get (or re-get) their DHCP leases.
# =============================================================================
MAX_WAIT=12   # 12 x 5s = 60s — bounds boot-time delay when uplinks have no leases

i=0
while [ "$i" -lt "$MAX_WAIT" ]; do
    A=$(ip -4 -o addr show enp1s0f1np1 2>/dev/null | grep -c 'inet 192\.168\.0\.164' || true)
    B=$(ip -4 -o addr show enP2p1s0f1np1 2>/dev/null | grep -c 'inet 192\.168\.0\.165' || true)
    if [ "${A:-0}" -ge 1 ] && [ "${B:-0}" -ge 1 ]; then
        break
    fi
    i=$((i + 1))
    sleep 5
done

# .148 = confirmed NFS endpoint -> uplink A (.164 / enp1s0f1np1, 100 GbE)
ip route replace 192.168.0.148/32 dev enp1s0f1np1 src 192.168.0.164 \
    || echo "spark-fermi-nfs-route: .148->enp1s0f1np1 NOT pinned (src .164 absent? DHCP lease pending)" >&2
# .149 = second Fermi IP -> uplink B (.165 / enP2p1s0f1np1). Safe no-op if
# unreachable — just routes any traffic for it onto this uplink.
ip route replace 192.168.0.149/32 dev enP2p1s0f1np1 src 192.168.0.165 \
    || echo "spark-fermi-nfs-route: .149->enP2p1s0f1np1 NOT pinned (src .165 absent? DHCP lease pending)" >&2

exit 0
