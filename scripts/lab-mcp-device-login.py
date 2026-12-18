#!/usr/bin/env python3
"""lab-mcp human device-flow login (RFC 8628, stdlib-only).

Mints a *per-user* OAuth2 access token for the robotics-lab gateway MCP
server (lab_mcp) using the authentik device authorization grant. This is the
canonical human path (docs/mcp-auth-model.md, P1.1/P1.2): tiers come from
the user's live authentik group membership, exactly like machine tokens.

Usage:
    export LAB_MCP_OAUTH_CLIENT_ID=... LAB_MCP_OAUTH_CLIENT_SECRET=...
    python3 lab-mcp-device-login.py                 # prints token on stdout
    python3 lab-mcp-device-login.py --out tok.txt   # save 0600, verify whoami

Client credentials: the confidential `lab-mcp` OAuth2 app (id/secret in
Vault secret/lab-mcp-oauth). The *user's* identity comes from the device
approval, not from these credentials.

NOTE: authentik device codes expire in 60 seconds. Open the verification URL
in a browser immediately — the script prints it as soon as the code is
issued. If you miss the window, just re-run the script.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

DEFAULT_DEVICE_URL = "http://192.168.0.15:9002/application/o/device/"
DEFAULT_TOKEN_URL = "http://192.168.0.15:9002/application/o/token/"
DEFAULT_MCP_URL = "http://192.168.0.15:9100/mcp"


def _post_form(url: str, fields: dict) -> dict:
    data = urllib.parse.urlencode(fields).encode()
    req = urllib.request.Request(url, data=data)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        try:
            return json.load(e)
        except Exception:
            sys.exit(f"HTTP {e.code} from {url}: {e.reason}")


def mint(device_url: str, token_url: str, client_id: str, client_secret: str,
         scope: str, timeout: int) -> str:
    # timeout caps the wait even if the server advertises a longer expires_in
    resp = _post_form(device_url, {"client_id": client_id, "scope": scope})
    if "device_code" not in resp:
        sys.exit(f"device endpoint error: {resp}")
    expires = int(resp.get("expires_in", 60))
    interval = int(resp.get("interval", 5)) or 5
    print("Open this URL in a browser and approve (you have ~%ds):" % expires,
          file=sys.stderr)
    print("  " + resp.get("verification_uri_complete", resp.get("verification_uri", "")),
          file=sys.stderr)
    if resp.get("user_code"):
        print("  (user code: %s)" % resp["user_code"], file=sys.stderr)
    deadline = time.time() + min(expires, timeout)
    wait = min(interval, 5)
    while time.time() < deadline:
        time.sleep(wait)
        tok = _post_form(token_url, {
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            "device_code": resp["device_code"],
            "client_id": client_id,
            "client_secret": client_secret,
        })
        if "access_token" in tok:
            return tok["access_token"]
        err = tok.get("error", "")
        if err == "authorization_pending":
            continue
        if err == "slow_down":
            wait += 5
            continue
        sys.exit("device flow failed: %s (%s)" % (err, tok.get("error_description", "")))
    sys.exit("device code expired before approval — re-run the script")


def verify(access_token: str, mcp_url: str) -> None:
    """Call the whoami MCP tool so the operator immediately sees who they are
    and which tiers the token carries."""
    def post(method: str, params: dict, session: str) -> tuple[dict, str]:
        body = json.dumps({"jsonrpc": "2.0", "id": str(uuid.uuid4()),
                           "method": method, "params": params}).encode()
        req = urllib.request.Request(mcp_url, data=body, headers={
            "Authorization": "Bearer " + access_token,
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        })
        if session:
            req.headers["Mcp-Session-Id"] = session
        with urllib.request.urlopen(req, timeout=30) as r:
            sid = r.headers.get("Mcp-Session-Id") or session
            raw = r.read().decode()
        if "text/event-stream" in r.headers.get("Content-Type", ""):
            out = {}
            for line in raw.splitlines():
                if line.startswith("data:"):
                    out.update(json.loads(line[5:].strip()))
            return out, sid
        return (json.loads(raw) if raw.strip() else {}), sid

    _, sid = post("initialize", {
        "protocolVersion": "2025-03-26", "capabilities": {},
        "clientInfo": {"name": "lab-mcp-device-login", "version": "1.0"},
    }, "")
    post("notifications/initialized", {}, sid)
    out, _ = post("tools/call", {"name": "whoami", "arguments": {}}, sid)
    print("verified against %s:" % mcp_url, file=sys.stderr)
    print(json.dumps(out.get("result", out), indent=2, default=str), file=sys.stderr)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--client-id", default=os.environ.get("LAB_MCP_OAUTH_CLIENT_ID"))
    ap.add_argument("--client-secret", default=os.environ.get("LAB_MCP_OAUTH_CLIENT_SECRET"))
    ap.add_argument("--scope", default="openid profile",
                    help="include 'profile' so lab_mcp resolves group tiers")
    ap.add_argument("--device-url", default=DEFAULT_DEVICE_URL)
    ap.add_argument("--token-url", default=DEFAULT_TOKEN_URL)
    ap.add_argument("--mcp-url", default=DEFAULT_MCP_URL)
    ap.add_argument("--timeout", type=int, default=120)
    ap.add_argument("--out", help="write the token to this file (chmod 600) instead of stdout")
    ap.add_argument("--no-verify", action="store_true",
                    help="skip the post-mint whoami verification call")
    args = ap.parse_args()
    if not (args.client_id and args.client_secret):
        sys.exit("need --client-id/--client-secret or LAB_MCP_OAUTH_CLIENT_ID/"
                 "LAB_MCP_OAUTH_CLIENT_SECRET env")
    token = mint(args.device_url, args.token_url, args.client_id,
                 args.client_secret, args.scope, args.timeout)
    if not args.no_verify:
        try:
            verify(token, args.mcp_url)
        except Exception as e:
            print("verification failed (token still valid): %s" % e, file=sys.stderr)
    if args.out:
        with open(args.out, "w") as f:
            f.write(token)
        os.chmod(args.out, 0o600)
        print("token written to %s" % args.out, file=sys.stderr)
    else:
        print(token)


if __name__ == "__main__":
    main()