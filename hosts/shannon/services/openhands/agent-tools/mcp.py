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

Token: read from /home/user/agent-tools/mcp-token (mounted), or override with
MCP_TOKEN / env. Server URL: 192.168.0.15:9100 (override with MCP_URL env).
"""
from __future__ import annotations

import json
import os
import sys
import urllib.request
import uuid

MCP_URL = os.environ.get("MCP_URL", "http://192.168.0.15:9100/mcp")
TOKEN_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "mcp-token")


def _token() -> str:
    t = os.environ.get("MCP_TOKEN", "").strip()
    if t:
        return t
    if os.path.exists(TOKEN_FILE):
        return open(TOKEN_FILE).read().strip()
    sys.exit("no MCP token: pass MCP_TOKEN env or fill %s" % TOKEN_FILE)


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
