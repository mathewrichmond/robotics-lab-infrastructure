#!/usr/bin/env python3
"""auto_unseal.py — Idempotent Vault unseal helper for the Shannon gateway.

Called by boot-bringup.sh after every reboot: if core_vault is sealed it posts
three of the five locally-stored Shamir shares (chmod 600, owner labadmin) to
the /v1/sys/unseal endpoint; otherwise it exits cleanly as a no-op.

Exit codes:
    0 = vault unsealed (or already was), or nothing to do
    2 = vault not reachable yet (caller may retry later)
    1 = unseal failed (bad keys / wrong threshold / other error)
"""
import json
import sys
import time
import urllib.request
from urllib.error import HTTPError

VAULT_ADDR = "http://localhost:8200"
# Canonical unseal-key store: consolidated on the durable Mac system volume under
# /Users/labadmin/gateway-data (virtiofs-shared into the VM, survives VM recreation).
# The old /var/gateway-data/... paths (Mac system vol + VM root disk) are deprecated.
KEYS_FILE = "/Users/labadmin/gateway-data/vault-unseal-keys.json"


def _parse(body):
    try:
        return json.loads(body) if body else {}
    except ValueError:
        return {}


def get_health():
    """Return /v1/sys/health JSON. Vault answers with a NON-2xx status code
    (e.g. HTTP 503) while SEALED but still includes the state in the response
    body — so we must read that error body instead of raising. Raising here is
    what previously made a freshly-sealed vault look 'unreachable' and caused
    unsealing to be skipped entirely after every reboot."""
    try:
        with urllib.request.urlopen(VAULT_ADDR + "/v1/sys/health", timeout=5) as resp:
            return _parse(resp.read())
    except HTTPError as exc:  # server responded non-2xx -> parse its body
        return _parse(exc.read())


try:
    health = get_health()
except Exception as exc:  # connection refused / DNS / timeout -> genuinely not up yet
    print(f"vault not reachable yet: {exc}")
    sys.exit(2)

if not health:
    print("vault not reachable yet (empty health response)")
    sys.exit(2)

if not health.get("sealed"):
    print("Vault already unsealed — nothing to do.")
    sys.exit(0)

print(f"Vault sealed (initialized={health.get('initialized')}) — applying stored key shares ...")
shares = json.load(open(KEYS_FILE))["unseal_keys_b64"][:3]
for share in shares:
    req = urllib.request.Request(
        VAULT_ADDR + "/v1/sys/unseal",
        data=json.dumps({"key": share}).encode(),
        method="POST",
    )
    resp = urllib.request.urlopen(req, timeout=5).read()
    state = json.loads(resp) if resp else {}
    print(f"  unseal posted -> sealed={state.get('sealed')} progress={state.get('progress')}/{state.get('required')}")

# Brief settle delay — Vault rate-limits rapid follow-up requests (HTTP 429).
time.sleep(3)
try:
    health = get_health()
except Exception as exc:
    print(f"WARN: could not re-check seal state ({exc}); assuming success of last share.")
    sys.exit(0)

if health.get("sealed"):
    print("ERROR: vault is still sealed after applying all shares.")
    sys.exit(1)

print("Vault UNSEALED successfully.")
sys.exit(0)
