#!/usr/bin/env python3
"""mDNS publisher for HomeKit (_hap._tcp) bridges served by core_homebridge.

Why: the container's own ciao advertiser only joins Docker bridge multicast, so
LAN devices (iPhone/iPad/Mac on 192.168.0.x) never see _hap._tcp and Apple Home
fails with "Accessory Not Found". This process advertises both HAP servers from
the macOS host network interface instead.

Bridges advertised (must match /var/gateway-data/homebridge/config.json):
  - main bridge        : name "Homebridge",            ID CC:22:3D:E3:CE:30, port 8581
  - Shelly NG child    : name "Homebridge Shelly Ng",  ID 0E:CC:E8:C3:9B:DD, port 8582

Started by boot-bringup.sh (step 4) under the com.shannon.gateway-stack system
daemon — runs headless as labadmin at every boot, no GUI login required.
"""

import base64
import hashlib
import socket
import time

from zeroconf import ServiceInfo, Zeroconf

LAN_IP = "192.168.0.15"
HAP_TYPE = "_hap._tcp.local."


def setup_hash(username: str, setup_id: str) -> bytes:
    """HAP-NodeJS computeSetupHash: base64 of first 4 bytes of sha512(setupID + USERNAME_UPPER)."""
    digest = hashlib.sha512((setup_id + username.upper()).encode("utf-8")).digest()
    return base64.b64encode(digest[:4])


# Identity data from /homebridge/config.json (authoritative username/port/name) and
# /homebridge/persist/AccessoryInfo.*.json (setupID, configVersion, category).
BRIDGES = [
    {
        "name": "Homebridge-CE30",
        "username": "CC:22:3D:E3:CE:30",
        "setup_id": "VAQT",
        "config_version": 3,
        "category": 2,   # Switch (from AccessoryInfo)
        "port": 8581,
    },
    {
        "name": "Homebridge Shelly Ng-BBDD",
        "username": "0E:CC:E8:C3:9B:DD",
        "setup_id": "MQJH",
        "config_version": 2,
        "category": 2,   # Switch (from AccessoryInfo)
        "port": 8582,
    },
]


def hap_txt(bridge: dict) -> dict[bytes, bytes]:
    """Build the full HAP TXT record Apple Home expects on _hap._tcp."""
    return {
        b"c#": str(bridge["config_version"]).encode(),
        b"ff": b"0",
        b"id": bridge["username"].encode(),
        b"md": b"HomeBridge",
        b"pv": b"1.1",
        b"s#": str(bridge["config_version"]).encode(),
        b"sf": b"1",  # unpaired (no pairedClients in AccessoryInfo)
        b"ci": str(bridge["category"]).encode(),
        b"sh": setup_hash(bridge["username"], bridge["setup_id"]),
    }


def main() -> None:
    # Bind to the LAN interface (en0) so advertisements leave on that network.
    interfaces = socket.getaddrinfo(LAN_IP, None, socket.AF_INET, socket.SOCK_DGRAM)[0][4][0]

    zc = Zeroconf(interfaces=[interfaces])
    infos = []
    for b in BRIDGES:
        info = ServiceInfo(
            HAP_TYPE,
            f"{b['name']}.{HAP_TYPE}",
            addresses=[socket.inet_aton(LAN_IP)],
            port=b["port"],
            properties=hap_txt(b),
            server=f"shannon.local.",
        )
        zc.register_service(info)
        infos.append(info)
        print(f"[homebridge-mdns] registered {info.name} -> {LAN_IP}:{b['port']} (id={b['username']})", flush=True)

    try:
        while True:
            time.sleep(3600)  # keep process alive; zeroconf re-advertises automatically
    except KeyboardInterrupt:
        pass
    finally:
        for info in infos:
            zc.unregister_service(info)
        zc.close()


if __name__ == "__main__":
    main()
