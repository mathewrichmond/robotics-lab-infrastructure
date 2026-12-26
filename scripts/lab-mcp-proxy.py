#!/usr/bin/env python3
"""lab-gateway MCP stdio proxy with automatic OAuth2 token management (stdlib-only).

Bridges a stdio MCP client (e.g. VS Code / Copilot `mcp-config.json`) to the lab's
streamable-HTTP MCP server (http://shannon.local:9100/mcp), authenticating with a
per-user authentik OAuth2 token obtained via the device authorization grant
(RFC 8628). The token is cached locally and refreshed transparently with the
refresh_token grant; a fresh device approval is only needed once the refresh
token expires (~30 days) or is revoked.

Auth model: docs/mcp-auth-model.md (P1.1/P1.2). No static/break-glass tokens are
used here — all proxy traffic counts as `oauth2` in lab_mcp's /metrics.

Configuration (env):
    LAB_MCP_URL            remote MCP endpoint      (default http://shannon.local:9100/mcp)
    LAB_MCP_OAUTH_ENV      creds file with LAB_MCP_OAUTH_CLIENT_ID/SECRET
                           (default ~/.copilot/lab-mcp-oauth.env, chmod 600)
    LAB_MCP_TOKEN_FILE     token cache              (default ~/.copilot/lab-mcp-tokens.json)
    LAB_MCP_PROXY_STATUS   human-readable auth status file for tooling/logs
                           (default ~/.copilot/lab-mcp-auth-status.txt)
    LAB_MCP_DEVICE_URL     device authorization endpoint
                           (default https://authentik.robotics-lab.org/...  — the
                           device-approval URL is rewritten to this origin so the
                           browser challenge uses the hostname, not the IP)
    LAB_MCP_TOKEN_URL      token endpoint (same domain default)
    LAB_MCP_SCOPE          default "openid profile" (profile => groups claim => tiers)
    LAB_MCP_MACHINE        "1" to mark the cached token as a machine credential
                           (expired machine tokens re-mint via client_credentials
                           instead of triggering a device approval)
    LAB_MCP_NO_BROWSER     "1" to suppress auto-opening the device-approval URL
                           in the default browser (approval URL then only goes to
                           stderr and the status file)

Usage:
    python3 lab-mcp-proxy.py            # run as stdio MCP server (normal operation)
    python3 lab-mcp-proxy.py --self-test   # mint/refresh token, initialize + tools/list + whoami

Security: token files are chmod 600; token values are never written to stdout/stderr.
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

HOME = os.path.expanduser("~")
DEFAULT_MCP_URL = "http://shannon.local:9100/mcp"
DEFAULT_OAUTH_ENV = os.path.join(HOME, ".copilot", "lab-mcp-oauth.env")
DEFAULT_TOKEN_FILE = os.path.join(HOME, ".copilot", "lab-mcp-tokens.json")
DEFAULT_STATUS_FILE = os.path.join(HOME, ".copilot", "lab-mcp-auth-status.txt")
DEFAULT_DEVICE_URL = "https://authentik.robotics-lab.org/application/o/device/"
DEFAULT_TOKEN_URL = "https://authentik.robotics-lab.org/application/o/token/"
DEFAULT_SCOPE = "openid profile"

MCP_PROTOCOL_VERSION = "2025-03-26"


def log(msg: str) -> None:
    """Diagnostics go to stderr only (stdout is the MCP stdio channel)."""
    print(f"[lab-mcp-proxy] {msg}", file=sys.stderr, flush=True)


def write_status(path: str, state: str, detail: str = "") -> None:
    try:
        with open(path, "w") as fh:
            fh.write(f"state: {state}\nupdated: {time.strftime('%Y-%m-%dT%H:%M:%S%z')}\n{detail}\n".strip() + "\n")
        os.chmod(path, 0o600)
    except OSError:
        pass


def _open_browser(url: str) -> None:
    """Best-effort: pop the device-approval URL open in the default browser so the
    single authentik sign-in challenge lands directly in front of the user. Set
    LAB_MCP_NO_BROWSER=1 to disable (URL then only appears on stderr/status file)."""
    if os.environ.get("LAB_MCP_NO_BROWSER") == "1":
        return
    try:
        subprocess.Popen(
            ["open", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        log("opened approval URL in default browser (LAB_MCP_NO_BROWSER=1 to disable)")
    except OSError:
        pass


def browser_authority(cfg_url: str) -> str:
    """Origin (scheme://host[:port]) the human-facing browser approval URL should
    use, derived from the configured device URL.

    authentik builds `verification_uri_complete` from its own request metadata,
    so even when we call it by hostname it may still hand back an IP-based URL.
    Password managers match saved credentials by origin, so we rewrite the
    approval URL's origin back to the configured one (the canonical form is
    https://authentik.robotics-lab.org). Operator overrides that point straight
    at an IP (break-glass paths) keep the IP form untouched."""
    host = (urllib.parse.urlparse(cfg_url).hostname or "").lower()
    if not host or host[0].isdigit() or ":" in host:
        return ""  # IP literal (or unparseable): deliberately not rewritten
    try:
        p = urllib.parse.urlparse(cfg_url)
        port = p.port
        return "{}://{}:{}".format(p.scheme, host, port if port and port != 443 else 443)
    except ValueError:
        return ""


def rewrite_verify_url(url: str, authority: str) -> str:
    """Rewrite an authentik device-verification URL's scheme+host to the browser
    authority. Fail-open: unparseable input is returned unchanged so a broken
    rewrite can never wedge the device flow."""
    if not url or not authority:
        return url
    try:
        p = urllib.parse.urlsplit(url)
        if not p.scheme or not p.netloc:
            return url
        a = urllib.parse.urlsplit(authority)
        return url.replace(p.scheme + "://" + p.netloc, a.scheme + "://" + a.netloc, 1)
    except ValueError:
        return url


def load_client_creds(env_path: str) -> tuple[str, str]:
    cid = os.environ.get("LAB_MCP_OAUTH_CLIENT_ID", "")
    csec = os.environ.get("LAB_MCP_OAUTH_CLIENT_SECRET", "")
    if (not cid or not csec) and os.path.exists(env_path):
        with open(env_path) as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, _, val = line.partition("=")
                key, val = key.strip(), val.strip().strip("'\"")
                if key == "LAB_MCP_OAUTH_CLIENT_ID":
                    cid = cid or val
                elif key == "LAB_MCP_OAUTH_CLIENT_SECRET":
                    csec = csec or val
    if not cid or not csec:
        sys.exit(
            f"missing OAuth2 client credentials: set LAB_MCP_OAUTH_CLIENT_ID/_SECRET "
            f"env or put them in {env_path} (KEY=VALUE lines; Vault secret/lab-mcp-oauth)"
        )
    return cid, csec


def _post_form(url: str, fields: dict, basic: tuple[str, str] | None = None) -> dict:
    data = urllib.parse.urlencode(fields).encode()
    headers = {"Content-Type": "application/x-www-form-urlencoded"}
    if basic:
        tok = base64.b64encode(f"{basic[0]}:{basic[1]}".encode()).decode()
        headers["Authorization"] = "Basic " + tok
    req = urllib.request.Request(url, data=data, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        try:
            return json.load(e)
        except Exception:
            raise RuntimeError(f"HTTP {e.code} from {url}") from None


class TokenManager:
    """Caches access+refresh tokens; refreshes silently; device flow as last resort."""

    def __init__(self, token_file: str, status_file: str, creds: tuple[str, str],
                 device_url: str, token_url: str, scope: str,
                 device_timeout: int = 180):
        self.token_file = token_file
        self.status_file = status_file
        self.cid, self.csec = creds
        self.device_url = device_url
        self.token_url = token_url
        # Origin the human approval URL should present to the browser ("" = keep as-is)
        self.browser_auth = browser_authority(device_url)
        self.scope = scope
        self.device_timeout = device_timeout
        self.lock = threading.Lock()
        self.store: dict = {}
        self._load()

    def _load(self) -> None:
        self.store = {}
        if os.path.exists(self.token_file):
            try:
                with open(self.token_file) as fh:
                    data = json.load(fh)
                if isinstance(data, dict):
                    self.store = data
            except (OSError, json.JSONDecodeError):
                self.store = {}
        # A cache entry with no access_token, no refresh_token, and no machine flag
        # is useless (e.g. husks left by old invalidate() runs). Drop it so the next
        # access starts a clean device flow instead of a confusing partial state.
        if not self._usable():
            if self.store:
                self.store = {}
                self._save()

    def _usable(self) -> bool:
        return bool(
            self.store.get("access_token")
            or self.store.get("refresh_token")
            or self.store.get("machine")
        )

    def _save(self) -> None:
        tmp = self.token_file + ".tmp"
        with open(tmp, "w") as fh:
            json.dump(self.store, fh, indent=1)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.token_file)

    def access_token(self) -> str:
        with self.lock:
            return self._access_token_locked()

    def _access_token_locked(self) -> str:
        now = time.time()
        exp = float(self.store.get("expires_at", 0))
        if self.store.get("access_token") and exp - 60 > now:
            return self.store["access_token"]
        if self.store.get("refresh_token"):
            try:
                self._refresh()
                return self.store["access_token"]
            except Exception as exc:  # noqa: BLE001 - fall through to machine/device paths
                log(f"token refresh failed ({exc}); falling back")
        if self.store.get("access_token") and not self.store.get("machine"):
            # Stale human token, no refresh token: keep serving it (the server
            # may still accept it until expiry) rather than blocking the MCP
            # handshake on a device approval the client can't complete.
            log("token expired and has no refresh_token; serving stale token "
                "(will get a 401 from the server until re-approved)")
            return self.store["access_token"]
        if self.store.get("machine"):
            # Machine path: no human refresh token, but we hold a dedicated OAuth2
            # client credential — re-mint silently instead of asking for approval.
            try:
                self._client_credentials()
                return self.store["access_token"]
            except Exception as exc:  # noqa: BLE001 - fall through to device flow
                log(f"client_credentials re-mint failed ({exc}); falling back to device flow")
        return self._device_flow()

    def invalidate(self) -> None:
        """Drop the cached access token (e.g. after a 401) so next call refreshes.
        If nothing usable remains (no refresh_token, no machine flag), clear the
        whole entry rather than leaving a useless husk behind."""
        with self.lock:
            self.store.pop("access_token", None)
            self.store.pop("expires_at", None)
            if not self._usable():
                self.store = {}
            self._save()

    def _client_credentials(self) -> None:
        write_status(self.status_file, "minting-machine-token")
        resp = _post_form(self.token_url, {
            "grant_type": "client_credentials",
            "client_id": self.cid,
            "client_secret": self.csec,
            "scope": self.scope,
        })
        if "access_token" not in resp:
            raise RuntimeError(f"{resp.get('error')}: {resp.get('error_description', '')}")
        self._absorb(resp)
        log("machine token re-minted via client_credentials")

    def _refresh(self) -> None:
        write_status(self.status_file, "refreshing")
        resp = _post_form(self.token_url, {
            "grant_type": "refresh_token",
            "refresh_token": self.store["refresh_token"],
            "client_id": self.cid,
            "client_secret": self.csec,
        })
        if "access_token" not in resp:
            raise RuntimeError(f"{resp.get('error')}: {resp.get('error_description', '')}")
        self._absorb(resp)
        log("access token refreshed via refresh_token grant")

    def _device_flow(self) -> str:
        write_status(self.status_file, "awaiting-approval",
                     "Approve in the browser window that just opened (code expires in ~60s)")
        resp = _post_form(self.device_url, {"client_id": self.cid, "scope": self.scope})
        if "device_code" not in resp:
            raise RuntimeError(f"device endpoint error: {resp.get('error_description', resp)}")
        verify_url = rewrite_verify_url(
            resp.get("verification_uri_complete") or resp.get("verification_uri", ""),
            self.browser_auth)
        expires = int(resp.get("expires_in", 60))
        interval = max(int(resp.get("interval", 5) or 5), 5)
        log("device approval required — open within ~%ds:" % expires)
        log("  " + verify_url)
        if resp.get("user_code"):
            log("  (user code: %s)" % resp["user_code"])
        write_status(self.status_file, "awaiting-approval", "URL: " + verify_url)
        _open_browser(verify_url)
        deadline = time.time() + min(expires, self.device_timeout)
        wait = min(interval, 5)
        while time.time() < deadline:
            time.sleep(wait)
            tok = _post_form(self.token_url, {
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                "device_code": resp["device_code"],
                "client_id": self.cid,
                "client_secret": self.csec,
            })
            if "access_token" in tok:
                self._absorb(tok)
                write_status(self.status_file, "authorized",
                             "device flow approved; token cached until expiry")
                log("device flow approved; token cached")
                return tok["access_token"]
            err = tok.get("error", "")
            if err == "authorization_pending":
                continue
            if err == "slow_down":
                wait += 5
                continue
            raise RuntimeError(f"device flow failed: {err} ({tok.get('error_description', '')})")
        write_status(self.status_file, "expired", "device code expired before approval")
        raise RuntimeError("device code expired before approval — re-run")

    def _absorb(self, resp: dict) -> None:
        self.store["access_token"] = resp["access_token"]
        self.store["expires_at"] = time.time() + int(resp.get("expires_in", 3600))
        if resp.get("refresh_token"):
            self.store["refresh_token"] = resp["refresh_token"]
        else:
            # A human device-grant token without a refresh_token means silent
            # refresh is impossible — the next expiry forces another 60s device
            # approval the MCP client can't complete. Surface it loudly instead
            # of degrading into the stale-token loop.
            log("WARNING: token endpoint returned no refresh_token; when this "
                "token expires a fresh device approval will be required "
                "(check the OAuth2 provider's refresh/grant configuration)")
        self.store.setdefault("scope", self.scope)
        if not resp.get("refresh_token") and os.environ.get("LAB_MCP_MACHINE") == "1":
            self.store["machine"] = True  # remember the machine path for re-mints
        self._save()


class RemoteMcp:
    """Minimal streamable-HTTP MCP client: JSON or SSE responses, session id tracking."""

    def __init__(self, url: str, token_mgr: TokenManager):
        self.url = url
        self.token_mgr = token_mgr
        self.session_id: str | None = None
        self.lock = threading.Lock()

    def _headers(self, token: str) -> dict:
        h = {
            "Authorization": "Bearer " + token,
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        }
        if self.session_id:
            h["Mcp-Session-Id"] = self.session_id
        return h

    def send(self, payload: dict, timeout: int = 120) -> dict | None:
        """POST one JSON-RPC message. Returns the parsed response (None for
        notifications/accepted-without-body). Raises on 401 after refresh retry."""
        with self.lock:
            return self._send_locked(payload, timeout)

    def _send_locked(self, payload: dict, timeout: int) -> dict | None:
        token = self.token_mgr.access_token()
        try:
            return self._post(payload, token, timeout)
        except urllib.error.HTTPError as e:
            if e.code == 401:
                log("remote returned 401; refreshing token and retrying")
                self.token_mgr.invalidate()
                token = self.token_mgr.access_token()
                return self._post(payload, token, timeout)
            if e.code == 404 and self.session_id:
                # Upstream (re)started and dropped our MCP session: clear the stale
                # id, establish a fresh session, and retry the original request once.
                log("remote returned 404 with a session id; re-initializing and retrying")
                self.session_id = None
                self._reinitialize(token, timeout)
                return self._post(payload, token, timeout)
            raise

    def _reinitialize(self, token: str, timeout: int) -> None:
        """Open a fresh MCP session after an upstream restart (no session header)."""
        self._post({"jsonrpc": "2.0", "id": -1, "method": "initialize",
                    "params": {"protocolVersion": MCP_PROTOCOL_VERSION, "capabilities": {},
                               "clientInfo": {"name": "lab-mcp-proxy", "version": "1.0"}}},
                   token, timeout)
        self._post({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}},
                   token, timeout)

    def _post(self, payload: dict, token: str, timeout: int) -> dict | None:
        body = json.dumps(payload).encode()
        req = urllib.request.Request(self.url, data=body, headers=self._headers(token))
        with urllib.request.urlopen(req, timeout=timeout) as r:
            sid = r.headers.get("Mcp-Session-Id")
            if sid:
                self.session_id = sid
            ctype = (r.headers.get("Content-Type") or "").lower()
            if "text/event-stream" in ctype:
                return self._read_sse(r, payload.get("id"))
            raw = r.read().decode()
        if not raw.strip():
            return None
        if payload.get("id") is None:
            return None
        return json.loads(raw)

    @staticmethod
    def _read_sse(r, want_id) -> dict | None:
        """Read SSE events until the response for want_id arrives (or EOF).
        Server-initiated messages after the response are dropped (connection closes)."""
        result = None
        for raw_line in r:
            line = raw_line.decode(errors="replace").rstrip("\n")
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if not data:
                continue
            try:
                msg = json.loads(data)
            except json.JSONDecodeError:
                continue
            if want_id is not None and msg.get("id") == want_id:
                result = msg
                break
            if want_id is None:
                result = msg
                break
        return result


def _jsonrpc_result(req_id, result: dict) -> dict:
    return {"jsonrpc": "2.0", "id": req_id, "result": result}


def _jsonrpc_error(req_id, code: int, message: str) -> dict:
    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


def run_stdio(remote: RemoteMcp) -> None:
    """Read newline-delimited JSON-RPC from stdin, forward to remote, write to stdout."""
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        req_id = msg.get("id")
        try:
            resp = remote.send(msg)
        except Exception as exc:  # noqa: BLE001 - never kill the stdio loop
            if req_id is not None:
                log(f"request {req_id} failed: {exc}")
                resp = _jsonrpc_error(req_id, -32603, f"lab-mcp-proxy upstream error: {exc}")
            else:
                continue
        if resp is not None:
            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()


def self_test(remote: RemoteMcp) -> int:
    init = remote.send({
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": MCP_PROTOCOL_VERSION, "capabilities": {},
                   "clientInfo": {"name": "lab-mcp-proxy", "version": "1.0"}},
    })
    if not init:
        log("initialize returned no response")
        return 1
    info = init.get("result", {})
    log("initialized: server %s %s (protocol %s)" % (
        info.get("serverInfo", {}).get("name", "?"),
        info.get("serverInfo", {}).get("version", "?"),
        info.get("protocolVersion", "?"),
    ))
    remote.send({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
    tools = remote.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
    names = [t["name"] for t in (tools or {}).get("result", {}).get("tools", [])]
    print("tools visible (%d): %s" % (len(names), ", ".join(names)))
    who = remote.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                       "params": {"name": "whoami", "arguments": {}}})
    content = ((who or {}).get("result", {}) or {}).get("content", [])
    for c in content:
        if c.get("type") == "text":
            print("whoami:", c["text"])
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="lab-gateway MCP stdio proxy (OAuth2 auto-refresh)")
    ap.add_argument("--self-test", action="store_true",
                    help="authenticate then run initialize + tools/list + whoami and exit")
    ap.add_argument("--mcp-url", default=os.environ.get("LAB_MCP_URL", DEFAULT_MCP_URL))
    ap.add_argument("--oauth-env", default=os.environ.get("LAB_MCP_OAUTH_ENV", DEFAULT_OAUTH_ENV))
    ap.add_argument("--token-file", default=os.environ.get("LAB_MCP_TOKEN_FILE", DEFAULT_TOKEN_FILE))
    ap.add_argument("--status-file", default=os.environ.get("LAB_MCP_PROXY_STATUS", DEFAULT_STATUS_FILE))
    ap.add_argument("--device-url", default=os.environ.get("LAB_MCP_DEVICE_URL", DEFAULT_DEVICE_URL))
    ap.add_argument("--token-url", default=os.environ.get("LAB_MCP_TOKEN_URL", DEFAULT_TOKEN_URL))
    ap.add_argument("--scope", default=os.environ.get("LAB_MCP_SCOPE", DEFAULT_SCOPE))
    args = ap.parse_args()

    creds = load_client_creds(args.oauth_env)
    mgr = TokenManager(args.token_file, args.status_file, creds,
                       args.device_url, args.token_url, args.scope)
    remote = RemoteMcp(args.mcp_url, mgr)

    if args.self_test:
        return self_test(remote)
    write_status(args.status_file, "running", f"proxying {args.mcp_url}")
    run_stdio(remote)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)