#!/usr/bin/env python3
"""lab-mcp — stdlib-only client for the robotics-lab gateway MCP server.

The OpenHands agent's guaranteed baseline for stack administration. The
server (lab_mcp on shannon, http://192.168.0.15:9100/mcp, streamable-HTTP,
bearer token in ./mcp-token) exposes Vault / Portainer / authentik / UPSNap /
Prometheus / NPM tools — read-only by default. If the OpenHands built-in MCP
client is misconfigured or the sandbox can't reach the gateway, this script
always works: it is plain JSON-RPC over HTTP with no dependencies.

Usage (from the sandbox, where the repo/agent-tools dir is mounted at
/home/user/agent-tools):

    python3 /home/user/agent-tools/mcp.py list
    python3 /home/user/agent-tools/mcp.py portainer_containers '{"endpointId":4,"state":"running"}'
    python3 /home/user/agent-tools/mcp.py promql_query '{"query":"up"}'

Token precedence:
    1. MCP_TOKEN env override (static).
    2. OAuth2 client_credentials mint (canonical path): client id/secret from
       MCP_OAUTH_CLIENT_ID / MCP_OAUTH_CLIENT_SECRET env or an adjacent
       mcp-oauth.env file (KEY=VALUE lines), minted with scope=profile against
       MCP_TOKEN_URL (default http://192.168.0.15:9002/application/o/token/).
    3. Static fallback: ./mcp-token file (break-glass while authentik is down).

Server URL: 192.168.0.15:9100 (override with MCP_URL env).
"""
from __future__ import annotations

import json
import os
import sys
import urllib.parse
import urllib.request
import uuid

MCP_URL = os.environ.get("MCP_URL", "http://192.168.0.15:9100/mcp")
HERE = os.path.dirname(os.path.abspath(__file__))
TOKEN_FILE = os.path.join(HERE, "mcp-token")
OAUTH_ENV_FILE = os.path.join(HERE, "mcp-oauth.env")
TOKEN_URL = os.environ.get(
    "MCP_TOKEN_URL", "http://192.168.0.15:9002/application/o/token/"
)


def _oauth_creds() -> tuple[str, str] | None:
    """Client id/secret from env, else from the adjacent mcp-oauth.env file."""
    cid = os.environ.get("MCP_OAUTH_CLIENT_ID", "").strip()
    csec = os.environ.get("MCP_OAUTH_CLIENT_SECRET", "").strip()
    if cid and csec:
        return cid, csec
    if os.path.exists(OAUTH_ENV_FILE):
        vals = {}
        for line in open(OAUTH_ENV_FILE):
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            vals[k.strip()] = v.strip().strip('"')
        cid = vals.get("MCP_OAUTH_CLIENT_ID", "")
        csec = vals.get("MCP_OAUTH_CLIENT_SECRET", "")
        if cid and csec:
            return cid, csec
    return None


def _mint_oauth_token() -> str | None:
    """Mint a fresh client_credentials token (scope=profile for the groups
    claim). Access tokens are short-lived (1h), so mint per run; failures fall
    through to the static fallback."""
    creds = _oauth_creds()
    if not creds:
        return None
    cid, csec = creds
    body = urllib.parse.urlencode(
        {"grant_type": "client_credentials", "client_id": cid,
         "client_secret": csec, "scope": "profile"}
    ).encode()
    req = urllib.request.Request(
        TOKEN_URL, data=body, headers={"Content-Type": "application/x-www-form-urlencoded"}
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            tok = json.loads(r.read().decode()).get("access_token", "")
    except Exception as e:  # noqa: BLE001 — fall back, never hard-fail here
        print("oauth2 mint failed (%s); falling back to static token" % e, file=sys.stderr)
        return None
    return tok or None


def _token() -> str:
    t = os.environ.get("MCP_TOKEN", "").strip()
    if t:
        return t
    t = _mint_oauth_token()
    if t:
        return t
    if os.path.exists(TOKEN_FILE):
        return open(TOKEN_FILE).read().strip()
    sys.exit("no MCP token: MCP_TOKEN env, mcp-oauth.env client creds, or %s" % TOKEN_FILE)


def _post(method: str, params: dict | None, session: str) -> tuple[dict, str]:
    """Return (jsonrpc_result, mcp_session_id). The streamable-HTTP server
    carries Mcp-Session-Id in the HTTP response header (spec), so every
    response can refresh it."""
    body = json.dumps({
        "jsonrpc": "2.0",
        "id": str(uuid.uuid4()),
        "method": method,
        "params": params or {},
    }).encode()
    req = urllib.request.Request(MCP_URL, data=body, headers={
        "Authorization": "Bearer " + _token(),
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
    })
    if session:
        req.headers["Mcp-Session-Id"] = session
    with urllib.request.urlopen(req, timeout=60) as r:
        sid = r.headers.get("Mcp-Session-Id") or session
        raw = r.read().decode()
    ctype = r.headers.get("Content-Type", "")
    if "text/event-stream" in ctype:
        # streamable-HTTP wraps JSON-RPC responses in SSE data lines
        out = {}
        for line in raw.splitlines():
            if line.startswith("data:"):
                out.update(json.loads(line[5:].strip()))
        return out, sid
    return (json.loads(raw) if raw.strip() else {}), sid


def main() -> None:
    args = sys.argv[1:]
    if not args:
        sys.exit(__doc__)
    def init_session() -> str:
        _, sid = _post("initialize", {
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": {"name": "lab-mcp-helper", "version": "1.0"},
        }, "")
        _post("notifications/initialized", {}, sid)
        return sid

    if args[0] == "list":
        session = init_session()
        tools, _ = _post("tools/list", {}, session)
        for t in tools.get("result", {}).get("tools", []):
            print("%-32s %s" % (t["name"], (t.get("description") or "").splitlines()[0][:80]))
        return
    tool, raw = args[0], (args[1] if len(args) > 1 else "{}")
    params = json.loads(raw) if raw.strip() else {}
    session = init_session()
    out, _ = _post("tools/call", {"name": tool, "arguments": params}, session)
    result = out.get("result") or out.get("error") or out
    print(json.dumps(result, indent=2, default=str))


if __name__ == "__main__":
    main()
