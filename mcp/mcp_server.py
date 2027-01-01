"""lab-mcp-server — single canonical MCP endpoint exposing Shannon's gateway services.

Runs as a container in the Shannon Colima stack (network_mode: host) and reaches every
service by LAN IP / localhost, exactly like any other lab client. Clients on the network
(VS Code Copilot, Claude Desktop, OpenHands, robots...) connect to
    http://shannon.local:9100/mcp
— no SSH login into shannon required.

Backends exposed (all env-configurable):
  * Vault        VAULT_BASE_URL   + VAULT_TOKEN            (KV read; writes guarded)
  * Portainer CE PORTAINER_BASE_URL + API key OR user/pass (containers/stacks/logs)
  * authentik    AUTHENTIK_BASE_URL + AUTHENTIK_API_TOKEN  (users/apps/tokens directory)
  * UPSnap       UPSNAP_BASE_URL  + UPSNAP_SUPERUSER_EMAIL/PASSWORD (devices, ports, power ops)
  * Prometheus   PROMETHEUS_BASE_URL                      (PromQL queries, targets, rules)
  * NPM          NPM_BASE_URL     + NPM_API_TOKEN          (proxy hosts / redirections / certs)

Auth model (two layers):
  Layer 1 — WHO you are. A custom FastMCP AuthProvider accepts:
      a) static bearer tokens from MCP_AUTH_TOKEN (comma-separated), each mapped to an
         explicit role via the optional MCP_ROLE_<TOKEN> env var;
      b) user/password logins against the goauthentik LDAP outpost (localhost:389).
         Users call POST /login with {"username","password"} exactly like logging into
         the authentik app, receive an opaque session token plus their roles, and use it
         as `Authorization: Bearer <token>` on /mcp for the rest of the session; and
      c) authentik OAuth2 access tokens (P1.1), verified per request via RFC 7662
         /introspect against the authentik "lab-mcp" OAuth2 provider (LAB_MCP_OAUTH_*
         env vars). Tier comes from the token's `groups` claim (same MCP_GROUP_* specs
         as LDAP logins); the branch is disabled unless client id/secret are configured.
  Layer 2 — WHAT you may do. Roles are carried in AccessToken.claims["roles"] and enforced
     per tool with FastMCP's require_roles(): mcp-user (read-only status + own info),
     mcp-developer (+ deploy_promote: trigger promote.yml deploys), mcp-operator (+ NPM
     reads, container restarts, UPSNap power ops), mcp-admin (+ secret values & config
     writes). Destructive tools additionally require confirm=true AND
     MCP_ALLOW_WRITES=1; otherwise they refuse with an explanatory error.

Role groups come from authentik/LDAP group membership: a user whose LDAP entry is member
of "mcp-users" gets the base role; "mcp-developers"/"mcp-operators"/"mcp-admins" grant
higher tiers. Group names are configurable via MCP_GROUP_* env vars so the lab can rename
them without a code change.
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import re
import secrets
import threading
import time
from typing import Any

import httpx
from fastmcp import FastMCP, Context
from fastmcp.server.auth import TokenVerifier
from pydantic import Field


def _env(name: str, default: str = "") -> str:
    return os.environ.get(name, default).strip()


VAULT_BASE_URL = _env("VAULT_BASE_URL", "http://shannon.local:8200").rstrip("/")
PORTAINER_BASE_URL = _env("PORTAINER_BASE_URL", "http://shannon.local:9000").rstrip("/")
AUTHENTIK_BASE_URL = _env("AUTHENTIK_BASE_URL", "http://shannon.local:9002").rstrip("/")
UPSNAP_BASE_URL = _env("UPSNAP_BASE_URL", "http://192.168.0.15:8090").rstrip("/")
PROMETHEUS_BASE_URL = _env("PROMETHEUS_BASE_URL", "http://shannon.local:9090").rstrip("/")
# NOTE: lab_mcp runs with network_mode:host INSIDE the Colima VM, so "localhost" there is the
# VM itself — use shannon.local (the Mac's LAN address) like every other service base URL.
NPM_BASE_URL = _env("NPM_BASE_URL", "http://shannon.local:81").rstrip("/")

VAULT_TOKEN = _env("VAULT_TOKEN")
PORTAINER_API_KEY = _env("PORTAINER_API_KEY")
PORTAINER_USERNAME = _env("PORTAINER_USERNAME")
PORTAINER_PASSWORD = _env("PORTAINER_PASSWORD")
AUTHENTIK_API_TOKEN = _env("AUTHENTIK_API_TOKEN")
UPSNAP_SUPERUSER_EMAIL = _env("UPSNAP_SUPERUSER_EMAIL")
UPSNAP_SUPERUSER_PASSWORD = _env("UPSNAP_SUPERUSER_PASSWORD")
NPM_API_TOKEN = _env("NPM_API_TOKEN")

# --- Vault token self-renewal --------------------------------------------------------
# This lab's Vault 2.x server caps token TTLs at 30d (720h) and exposes no sys/config
# endpoint to raise the ceiling, so the lab_mcp token must be renewed in-process to
# stay valid long-term. renew-self resets the lease on the SAME token string; the
# daemon thread below runs every LAB_MCP_VAULT_TOKEN_RENEW_EVERY (default 3d) and
# requests a LAB_MCP_VAULT_TOKEN_RENEW_LEASE (default 30d, clamped to the token's
# max TTL by the server). Disable with LAB_MCP_VAULT_TOKEN_RENEW=0.
VAULT_TOKEN_RENEW_EVERY = int(_env("LAB_MCP_VAULT_TOKEN_RENEW_EVERY", str(3 * 24 * 3600)))
VAULT_TOKEN_RENEW_LEASE = int(_env("LAB_MCP_VAULT_TOKEN_RENEW_LEASE", str(30 * 24 * 3600)))

MCP_AUTH_TOKEN = _env("MCP_AUTH_TOKEN", "dev-insecure-token-change-me")
ALLOW_WRITES = os.environ.get("MCP_ALLOW_WRITES", "").strip() == "1"
HTTP_TIMEOUT = float(_env("LAB_MCP_HTTP_TIMEOUT", "20"))

# Single source of truth for the release version: mcp/pyproject.toml. The Dockerfile and CI
# release flow both derive the image tag from this file, and the running version is exposed
# via GET /health and the MCP serverInfo. Override (e.g. in tests) with LAB_MCP_VERSION.
_FALLBACK_VERSION = "0.0.0.dev"


def _resolve_version() -> str:
    override = _env("LAB_MCP_VERSION")
    if override:
        return override
    try:
        from importlib.metadata import PackageNotFoundError, version as _pkg_version

        return _pkg_version("lab-mcp-server")
    except Exception:  # noqa: BLE001 - running from source without an install
        return _FALLBACK_VERSION


VERSION = _resolve_version()

# Backend TLS verification. Every gateway backend on the LAN is currently plain HTTP, so
# verification only matters if a backend moves to HTTPS; keep the knob explicit instead of
# hardcoding verify=False forever. Defaults to false for LAN compatibility today.
TLS_VERIFY = _env("LAB_MCP_TLS_VERIFY", "false").strip().lower() in ("1", "true", "yes", "on")

# --- role / LDAP configuration -------------------------------------------------------
ROLE_USER = _env("MCP_ROLE_USER", "mcp-user")          # base read-only tier (always granted)
ROLE_DEVELOPER = _env("MCP_ROLE_DEVELOPER", "mcp-developer")  # + deploy_promote (trigger promote.yml)
ROLE_OPERATOR = _env("MCP_ROLE_OPERATOR", "mcp-operator")  # + NPM reads, container ops, UPSNap power
ROLE_ADMIN = _env("MCP_ROLE_ADMIN", "mcp-admin")        # + secret values & config writes

LDAP_BASE_URL = _env("LDAP_BASE_URL", "http://localhost:389").rstrip("/")
LDAP_BIND_DN_TEMPLATE = _env(
    "LDAP_BIND_DN_TEMPLATE", "{username}"  # goauthentik outpost accepts the bare username as bind DN by default; override if customized
)
# LDAP search base used to resolve a user's group memberships after a successful bind.
LDAP_SEARCH_BASE = _env("LDAP_SEARCH_BASE", "")  # empty => try common bases (dc=robotics-lab / dc=lab / dc=local)


def _ldap_subtree_scope() -> int:
    """Resolve the LDAP subtree-scope constant defensively: some ldap3 builds expose it as
    SUBTREE_SCOPE, others only as SUBTREE. Falls back to the literal integer (2)."""
    import ldap3  # type: ignore[import-untyped]

    for name in ("SUBTREE_SCOPE", "SUBTREE"):
        v = getattr(ldap3, name, None)
        if isinstance(v, int):
            return v
    return 2
LDAP_GROUP_USER = _env("MCP_GROUP_USER", "mcp-users")
LDAP_GROUP_DEVELOPER = _env("MCP_GROUP_DEVELOPER", "mcp-developers")
LDAP_GROUP_OPERATOR = _env("MCP_GROUP_OPERATOR", "mcp-operators")
LDAP_GROUP_ADMIN = _env("MCP_GROUP_ADMIN", "mcp-admins")

# --- GitHub deploy dispatch (deploy_promote) ------------------------------------------
# Fine-grained PAT scoped to the infra repo with Actions: read/write ONLY (no contents
# write — the PAT can START a promote run, nothing else). Held server-side only; never
# exposed to callers. promote.yml's own pushes use the runner's creds, so the developer
# permission boundary holds even though the dispatch identity is this token.
MCP_GITHUB_DEPLOY_TOKEN = _env("MCP_GITHUB_DEPLOY_TOKEN")
GITHUB_DISPATCH_REPO = _env("LAB_MCP_GITHUB_REPO", "mathewrichmond/robotics-lab-infrastructure")
GITHUB_DISPATCH_WORKFLOW = _env("LAB_MCP_GITHUB_WORKFLOW", "promote.yml")
GITHUB_RELEASE_DEPLOY_WORKFLOW = _env("LAB_MCP_GITHUB_RELEASE_WORKFLOW", "release-deploy.yml")
# mgmt-converge.yml dispatches the Ansible management converge on the shannon-ci
# runner (web-only host management; no terminal access needed by the caller).
GITHUB_MGMT_CONVERGE_WORKFLOW = _env("LAB_MCP_GITHUB_MGMT_WORKFLOW", "mgmt-converge.yml")
GITHUB_API_BASE = _env("LAB_MCP_GITHUB_API", "https://api.github.com").rstrip("/")
# In-repo deploy-group allowlist (policy: docs/deploy-group.md). The dispatch
# workflows refuse any github.actor not listed here, so the account that owns
# MCP_GITHUB_DEPLOY_TOKEN must appear in this file on main. Used only for the
# read-only deploy_group_status() tool; the enforcement itself is the
# workflow preflight (scripts/ci-check-deploy-group.sh).
DEPLOY_GROUP_ALLOWLIST_PATH = _env("LAB_MCP_DEPLOY_GROUP_PATH", "deployments/deploy-group.txt")
# Nodes promotable via deploy_promote — must match promote.yml's `node` choice input.
# release-deploy.yml's `scope` enum (spark, fermi, oppy, shannon) must match this tuple.
DEPLOY_NODES = ("spark", "fermi", "oppy", "shannon")
# Tag shape for release deploys — must match release-deploy.yml's tag input pattern.
RELEASE_TAG_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$")
# Nodes + tags selectable via mgmt_converge — must match mgmt-converge.yml's
# `node` choice input; tags must be a subset of mgmt-converge.yml's play tags
# (access, gateway, stack, monitoring, backup).
MGMT_NODES = ("all",) + DEPLOY_NODES
MGMT_TAGS = ("access", "gateway", "stack", "monitoring", "backup", "shares")
# Tag string shape: space-separated known tags only (shell-safe by construction).
MGMT_TAG_RE = re.compile(r"^[a-z]+( [a-z]+)*$")

SESSION_TTL_SECONDS = int(_env("LAB_MCP_SESSION_TTL", str(8 * 3600)))

# --- OAuth2 introspection (authentik "lab-mcp" provider) --------------------------------
# Access tokens minted by authentik (authorization_code / device_code for humans,
# client_credentials for machines) are verified per-request via RFC 7662 /introspect.
# The branch is DISABLED unless both client env vars are set. Introspection requires
# client authentication (verified live: unauthenticated introspect returns active=false),
# so lab_mcp presents its own OAuth2 client credentials here.
OAUTH_CLIENT_ID = _env("LAB_MCP_OAUTH_CLIENT_ID")
OAUTH_CLIENT_SECRET = _env("LAB_MCP_OAUTH_CLIENT_SECRET")
OAUTH_INTROSPECT_URL = _env(
    "LAB_MCP_OAUTH_INTROSPECT_URL", AUTHENTIK_BASE_URL + "/application/o/introspect/"
)
# Short-lived positive/negative cache keyed by token hash (never stores the token itself).
OAUTH_CACHE_TTL = int(_env("LAB_MCP_OAUTH_CACHE_TTL", "60"))


def require_writes(action: str) -> None | str:
    """Gate for destructive operations. Returns an error string when blocked, else None."""
    if not ALLOW_WRITES:
        return (
            f"REFUSED: '{action}' is a write/destructive operation and this server runs in "
            f"read-only mode (set MCP_ALLOW_WRITES=1 on the mcp container to enable). "
            f"Read-only alternatives are always available."
        )
    return None

# --------------------------------------------------------------------- http helpers --

_client_cache: dict[str, httpx.AsyncClient] = {}


def client(base_url: str) -> httpx.AsyncClient:
    c = _client_cache.get(base_url)
    if c is None or c.is_closed:
        c = httpx.AsyncClient(
            base_url=base_url, timeout=HTTP_TIMEOUT, follow_redirects=True, verify=TLS_VERIFY
        )
        _client_cache[base_url] = c
    return c


async def request(method: str, base_url: str, path: str, *, headers=None, json_body=None, params=None):
    """Return (status_code, payload). Payload is parsed JSON when possible, else text."""
    c = client(base_url)
    resp = await c.request(
        method, "/" + path.lstrip("/"), headers=headers, json=json_body, params=params
    )
    # Drop any cookies the response set: Portainer CE stores the /api/auth JWT as a
    # `portainer_api_key` cookie, and httpx would replay it on the next login. Portainer's
    # CSRF middleware then rejects that cookie-authenticated POST (403 "unsafe
    # cookie-authenticated request without Origin or Sec-Fetch-Site headers") until the
    # process restarts. Clearing the jar keeps the shared client cookie-free.
    if c.cookies:
        c.cookies.clear()
    try:
        payload: Any = resp.json()
    except Exception:  # noqa: BLE001 - non-JSON bodies are expected from some services
        payload = resp.text[:20_000]
    return resp.status_code, payload


def err(status: int, payload: Any) -> str:
    if isinstance(payload, dict):
        detail = payload.get("errors") or payload.get("message") or payload.get("detail") or ""
        body = f"{status} {json.dumps(detail)[:800]}"
    else:
        body = f"{status} {str(payload)[:800]}"
    return f"ERROR: backend returned {body}"

# ------------------------------------------------------------------------ vault tools --


# --------------------------------------------------------------------------- roles --

def _role_set(role: str) -> list[str]:
    """Cumulative role set for a tier (higher tiers include all lower ones)."""
    if role == ROLE_ADMIN:
        return [ROLE_USER, ROLE_DEVELOPER, ROLE_OPERATOR, ROLE_ADMIN]
    if role == ROLE_OPERATOR:
        return [ROLE_USER, ROLE_DEVELOPER, ROLE_OPERATOR]
    if role == ROLE_DEVELOPER:
        return [ROLE_USER, ROLE_DEVELOPER]
    return [ROLE_USER]


def parse_static_tokens() -> dict[str, tuple[str, list[str]]]:
    """Parse MCP_AUTH_TOKEN into {token: (subject_name, roles)}.

    Format per entry (comma-separated):  TOKEN            → subject "static:<TOKEN[:8]>",
                                         TOKEN=role       → same token but explicit role.
    Role names are the configured tier names (mcp-user / mcp-operator / mcp-admin).
    Entries without a role default to MCP_STATIC_ROLE (default: admin) so existing
    clients keep working unchanged.
    """
    if not MCP_AUTH_TOKEN or MCP_AUTH_TOKEN == "dev-insecure-token-change-me":
        return {}
    default_role = _env("MCP_STATIC_ROLE", ROLE_ADMIN)
    out: dict[str, tuple[str, list[str]]] = {}
    for entry in MCP_AUTH_TOKEN.split(","):
        entry = entry.strip()
        if not entry:
            continue
        token, _, role = entry.partition("=")
        token = token.strip()
        role = (role.strip() or default_role).lower()
        if not token:
            continue
        known_tiers = {t.lower(): t for t in (ROLE_USER, ROLE_DEVELOPER, ROLE_OPERATOR, ROLE_ADMIN)}
        tier_name = next((v for k, v in known_tiers.items() if k == role), None)
        if tier_name is None:  # fail-closed on a typo'd role name rather than guessing admin
            print(f"[lab-mcp-server] WARNING: static token entry has unknown role {role!r} — granting base tier only.")
            tier_name = ROLE_USER
        roles = [r.lower() for r in _role_set(tier_name)]
        subject = f"static:{token[:8]}"
        out[token] = (subject, sorted(set(roles)))
    return out


# ----------------------------------------------------------------------------- ldap --

def _ldap_search_bases() -> list[str]:
    """Candidate base DNs to search a user entry under. goauthentik's LDAP outpost uses
    the configured domain as its base DN; we try common lab candidates plus any explicit
    LDAP_SEARCH_BASE override."""
    bases = []
    if LDAP_SEARCH_BASE:
        bases.append(LDAP_SEARCH_BASE.rstrip(","))
    for candidate in ("dc=lab,dc=local", "dc=robotics-lab,dc=org", "ou=users,dc=lab,dc=local", "dc=local"):
        if candidate not in bases:
            bases.append(candidate)
    return bases


def ldap_verify(username: str, password: str) -> list[str] | None:
    """Verify a user/password pair against the goauthentik LDAP outpost (simple bind),
    then resolve their group memberships into lab roles.

    Returns the role list on success, or None when credentials are bad / LDAP unreachable.
    If groups cannot be read after a successful bind, only the base tier is granted —
    fail-closed for anything privileged. Runs synchronously; callers wrap in to_thread.
    """
    try:
        import ldap3  # type: ignore[import-untyped]
    except ImportError as exc:  # pragma: no cover - dependency pinned in pyproject
        raise RuntimeError(f"ldap3 not installed ({exc})") from exc

    if not username or not password:
        return None

    server = ldap3.Server(LDAP_BASE_URL.replace("http://", "").replace("https://", ""), use_ssl=False)
    local_part = (username.split("@", 1)[0].lower() if "@" in username else username.lower())
    bind_candidates = [LDAP_BIND_DN_TEMPLATE.format(username=username)]
    for extra in (
        f"cn={local_part},ou=users,dc=lab,dc=local",
        f"uid={local_part},ou=users,dc=lab,dc=local",
        f"cn={username},ou=users,dc=lab,dc=local",
    ):
        if extra not in bind_candidates:
            bind_candidates.append(extra)

    conn = None
    last_exc: Exception | None = None
    for bind_dn in bind_candidates:
        try:
            conn = ldap3.Connection(server, user=bind_dn, password=password, auto_bind=True)
            break
        except Exception as exc:  # noqa: BLE001 - any bind failure means bad credentials / unreachable
            last_exc = exc
            print(f"[lab-mcp-server] LDAP bind failed for {username!r} (dn={bind_dn}): {exc}")
    if conn is None:
        return None

    roles = [ROLE_USER]  # base tier granted on successful authentication (fail-closed default)
    found_membership = False
    local_part = username.split("@", 1)[0].lower() if "@" in username else username.lower()
    try:
        scope = _ldap_subtree_scope()
        for base in _ldap_search_bases():
            filter_ = f"(|(uid={local_part})(cn={local_part}))"
            if not conn.search(base, filter_, search_scope=scope, attributes=["memberOf"]):
                continue

            def _dec(b):  # bytes -> str helper for this ldap3 build's raw responses
                return b.decode("utf-8", "replace") if isinstance(b, bytes) else str(b)

            resp = conn.response or []
            items = resp if isinstance(resp, list) else [resp]
            entries_found = [r for r in items if isinstance(r, dict)]
            if not entries_found:
                continue
            member_of = []
            for entry in entries_found:
                attrs = entry.get("attributes") or {}
                # attribute keys may be lowercased by this ldap3 build — match case-insensitively
                mo_key = next((k for k in attrs.keys() if str(k).lower() == "memberof"), None)
                mo = attrs[mo_key] if mo_key is not None else None
                if mo is None:
                    continue
                vals = mo if isinstance(mo, (list, tuple)) else [mo]
                member_of.extend(_dec(v).lower() for v in vals)
            found_membership = True
            lowered = {m.lower() for m in member_of}

            def _dn_has_group(dn_values: set[str], group_spec: str) -> bool:
                # Comma-separated list of acceptable group names; each is matched by
                # substring against the memberOf DNs (so 'lab-admins' matches
                # 'cn=lab-admins,ou=groups,...').
                for g in (x.strip().lower() for x in group_spec.split(",")):
                    if not g:
                        continue
                    if any(g == d or f"cn={g}," in d.replace(" ", "") or g in d for d in dn_values):
                        return True
                return False

            if _dn_has_group(lowered, LDAP_GROUP_ADMIN):
                roles = _role_set(ROLE_ADMIN)
            elif _dn_has_group(lowered, LDAP_GROUP_OPERATOR):
                roles = _role_set(ROLE_OPERATOR)
            elif _dn_has_group(lowered, LDAP_GROUP_DEVELOPER):
                roles = _role_set(ROLE_DEVELOPER)
            break  # first base that resolved the user wins
    except Exception as exc:  # noqa: BLE001 - membership lookup is best-effort; bind already proved identity
        print(f"[lab-mcp-server] LDAP group search failed (granting base tier only): {exc}")
    finally:
        try:
            conn.unbind()
        except Exception:  # noqa: BLE001
            pass

    if not found_membership:
        print("[lab-mcp-server] WARNING: LDAP login OK but no groups readable — user got base tier only.")
    return sorted(set(roles))


# ---------------------------------------------------------------------- oauth2 --

# The Docker engine API (proxied by Portainer) returns container logs as a multiplexed
# stream: an 8-byte frame header followed by payload, repeated. Frame header layout is
# (stream_type, [0 pad, 1 stdout, 2 stderr], 4-byte big-endian length). httpx hands the
# body back as a str (latin-1-decoded), so control characters survive — detect and strip
# the framing so agents see clean log text instead of binary garbage.
DOCKER_LOG_FRAME_SIZES = {1: 8, 2: 8}  # stdout/stderr frames are 8 bytes; stdin (0) never appears


def _decode_docker_stream(raw: str) -> str:
    """Strip Docker multiplexed-stream framing from a raw log body.

    Returns the concatenated log text. If the payload does not look properly framed
    (bad stream type, or declared length overshooting the body — e.g. the stream was
    truncated mid-write), falls back to cleaning control characters from the raw text.
    """
    if not raw:
        return raw
    b = raw.encode("latin-1", errors="replace")
    out: list[str] = []
    i = 0
    n = len(b)
    framed_ok = True
    while i + 8 <= n:
        stream_type = b[i]
        size = DOCKER_LOG_FRAME_SIZES.get(stream_type)
        if size is None or i + size > n:
            framed_ok = False
            break
        length = int.from_bytes(b[i + 4 : i + 8], "big")
        if i + size + length > n:
            framed_ok = False  # truncated frame (log tail cut mid-record)
            break
        chunk = b[i + size : i + size + length]
        out.append(chunk.decode("utf-8", "replace"))
        i += size + length
    if framed_ok and i >= n and out:
        return "".join(out)
    # Not framed (or truncated) — clean the raw text so control bytes at least don't
    # show up as mojibake in tool output.
    cleaned = re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", "", raw)
    return cleaned if framed_ok or cleaned else raw


def _oauth_roles_from_groups(groups: Any) -> list[str] | None:
    """Map an introspection `groups` claim onto cumulative lab roles.

    Group specs are the same comma-separated MCP_GROUP_* envs used for LDAP logins.
    Returns None when the subject belongs to none of the configured groups — fail closed,
    because an active OAuth token for this provider implies app access was already
    granted via the tier-group policies, and no tier group means membership was revoked.
    """
    if not isinstance(groups, (list, tuple)):
        return None
    names = {str(g).strip().lower() for g in groups if isinstance(g, str)}
    def _hit(spec: str) -> bool:
        return any(s.strip().lower() in names for s in spec.split(",") if s.strip())
    if _hit(LDAP_GROUP_ADMIN):
        return _role_set(ROLE_ADMIN)
    if _hit(LDAP_GROUP_OPERATOR):
        return _role_set(ROLE_OPERATOR)
    if _hit(LDAP_GROUP_DEVELOPER):
        return _role_set(ROLE_DEVELOPER)
    if _hit(LDAP_GROUP_USER):
        return _role_set(ROLE_USER)
    return None


# token sha256 -> (monotonic_expiry, (subject, roles, exp_epoch) | None)
_oauth_cache: dict[str, tuple[float, Any]] = {}
_oauth_cache_lock = threading.Lock()


async def _authentik_groups_for(username: str) -> list[str] | None:
    """Resolve a user's group NAMES via the authentik internal API.

    The JWT `groups` claim is frozen at mint time, so revoking someone from a tier
    group would not fail closed for up to a full token TTL if we trusted it alone.
    A live lookup makes group removal effective within the introspect cache TTL.
    Returns None when the user cannot be found or the API is unavailable.
    """
    if not AUTHENTIK_API_TOKEN or not username:
        return None
    headers = {"Authorization": f"Bearer {AUTHENTIK_API_TOKEN}"}
    base = AUTHENTIK_BASE_URL
    try:
        resp = await client(base).get(
            "/api/v3/core/users/", params={"username": username}, headers=headers
        )
        resp.raise_for_status()
        results = resp.json().get("results") or []
        if not results or not results[0].get("is_active", False):
            return None
        group_uuids = {str(g) for g in (results[0].get("groups") or [])}
        resp = await client(base).get(
            "/api/v3/core/groups/", params={"page_size": 200}, headers=headers
        )
        resp.raise_for_status()
        names = [
            g["name"] for g in (resp.json().get("results") or []) if str(g.get("pk")) in group_uuids
        ]
        return names
    except Exception as exc:  # noqa: BLE001 - API failure must not grant access
        print(f"[lab-mcp-server] authentik group lookup failed for {username!r}: {exc}")
        return None


async def oauth_introspect(token: str):
    """Verify an OAuth2 access token against authentik's introspection endpoint.

    Returns (subject, roles, expires_at) on success, None when the token is invalid,
    inactive, or the subject has no MCP tier group. Disabled (always None) unless
    LAB_MCP_OAUTH_CLIENT_ID/SECRET are configured. Results are cached for
    LAB_MCP_OAUTH_CACHE_TTL seconds keyed by token hash (failures cached too).
    """
    if not OAUTH_CLIENT_ID or not OAUTH_CLIENT_SECRET:
        return None

    import hashlib
    key = hashlib.sha256(token.encode()).hexdigest()
    now = time.monotonic()
    with _oauth_cache_lock:
        hit = _oauth_cache.get(key)
        if hit is not None and hit[0] > now:
            return hit[1]

    result = None
    try:
        from urllib.parse import urlsplit
        parts = urlsplit(OAUTH_INTROSPECT_URL)
        base = f"{parts.scheme}://{parts.netloc}"
        resp = await client(base).post(
            parts.path,
            data={
                "token": token,
                "client_id": OAUTH_CLIENT_ID,
                "client_secret": OAUTH_CLIENT_SECRET,
                "token_type_hint": "access_token",
            },
        )
        if resp.status_code == 200:
            data = resp.json()
            if data.get("active") is True:
                subject = str(
                    data.get("preferred_username") or data.get("username") or data.get("sub") or "oauth2"
                )
                # Prefer a live group lookup (group removal then fails closed within
                # the cache TTL); fall back to the JWT claim only when the authentik
                # API is not reachable/configured.
                live_groups = await _authentik_groups_for(subject)
                groups = live_groups if live_groups is not None else data.get("groups")
                roles = _oauth_roles_from_groups(groups)
                if roles is not None:
                    exp = data.get("exp")
                    result = (subject, roles, int(exp) if isinstance(exp, (int, float)) else None)
                else:
                    print(
                        f"[lab-mcp-server] OAuth2 token active but subject has no MCP tier group "
                        f"(sub={data.get('sub')!r}, groups={groups!r}) — denying."
                    )
        else:
            print(f"[lab-mcp-server] OAuth2 introspect returned HTTP {resp.status_code}")
    except Exception as exc:  # noqa: BLE001 - introspection failure must fail closed
        print(f"[lab-mcp-server] OAuth2 introspect failed: {exc}")

    with _oauth_cache_lock:
        # opportunistic eviction to keep the cache bounded
        if len(_oauth_cache) > 1024:
            for k in [k for k, (exp, _) in _oauth_cache.items() if exp <= now]:
                del _oauth_cache[k]
        _oauth_cache[key] = (now + OAUTH_CACHE_TTL, result)
    return result


# ----------------------------------------------------------------------- auth provider --

# --- Auth telemetry (P2, break-glass alerting) ---
# Plain-Python counters rendered as Prometheus text at GET /metrics — no exporter
# dependency. `static` counts break-glass token uses; Prometheus alert
# LabMCPBreakGlassAuth (rules/lab-mcp.yml) fires on any increase.
AUTH_METRICS_LOCK = threading.Lock()
AUTH_METRICS: dict[str, int] = {"static": 0, "session": 0, "oauth2": 0}
_STARTED_AT = time.time()


def _bump_auth_metric(auth_type: str) -> None:
    with AUTH_METRICS_LOCK:
        AUTH_METRICS[auth_type] = AUTH_METRICS.get(auth_type, 0) + 1


class LabAuthProvider(TokenVerifier):
    """Custom FastMCP AuthProvider.

    verify_token(): static tokens (explicit roles) + opaque session tokens minted by /login.
    get_routes():   POST /login {"username","password"} → {token, subject, roles, expires_at}
                    (LDAP simple-bind against the goauthentik outpost; same UX as logging
                     into the authentik app).
    """

    def __init__(self) -> None:
        super().__init__(base_url=None, required_scopes=None, resource_base_url=None)
        self.static_tokens = parse_static_tokens()
        # token -> [subject, roles(list), expiry_epoch]
        self.sessions: dict[str, list[Any]] = {}

    async def verify_token(self, token: str):
        from fastmcp.server.auth import AccessToken

        if not token:
            return None

        entry = self.static_tokens.get(token)
        if entry is not None:
            subject, roles = entry
            _bump_auth_metric("static")
            return AccessToken(
                token=token, client_id="lab-mcp", scopes=[], expires_at=None, resource=None,
                subject=subject, claims={"roles": list(roles)},
            )

        session = self.sessions.get(token)
        now = time.time()
        if session is not None:
            subject, roles, expiry = session
            if expiry and expiry < now:
                del self.sessions[token]
                return None
            _bump_auth_metric("session")
            return AccessToken(
                token=token, client_id="lab-mcp", scopes=[], expires_at=int(expiry), resource=None,
                subject=subject, claims={"roles": list(roles), "token_type": "session"},
            )

        # authentik OAuth2 access token (RFC 7662 introspection; disabled unless
        # LAB_MCP_OAUTH_CLIENT_ID/SECRET are set). Static tokens and /login sessions
        # keep precedence, so this only runs for otherwise-unknown bearer values.
        oauth = await oauth_introspect(token)
        if oauth is not None:
            subject, roles, expiry = oauth
            _bump_auth_metric("oauth2")
            return AccessToken(
                token=token, client_id="authentik-oauth", scopes=[],
                expires_at=int(expiry) if expiry else None, resource=None,
                subject=subject, claims={"roles": list(roles), "token_type": "oauth2"},
            )
        return None  # unknown → RequireAuthMiddleware answers 401 on /mcp

    def get_routes(self, mcp_path: str | None = None):
        from starlette.responses import JSONResponse
        from starlette.routing import Route

        async def login(request) -> Any:
            try:
                body = await request.json()
            except Exception:  # noqa: BLE001
                return JSONResponse({"error": "invalid_json"}, status_code=400)
            username = str(body.get("username") or "").strip()
            password = str(body.get("password") or "")
            if not username or not password:
                return JSONResponse({"error": "username and password are required"}, status_code=400)

            roles = None
            try:
                roles = await asyncio.to_thread(ldap_verify, username, password)
            except RuntimeError as exc:
                return JSONResponse({"error": f"server cannot verify LDAP logins ({exc})"}, status_code=503)
            if roles is None:
                # Same 401 shape for bad credentials and unreachable-LDAP to avoid user enumeration.
                return JSONResponse({"error": "invalid_credentials", "detail": "LDAP bind failed or server unavailable."}, status_code=401)

            token = secrets.token_urlsafe(32)
            expiry = time.time() + SESSION_TTL_SECONDS
            self.sessions[token] = [username, list(roles), expiry]
            print(f"[lab-mcp-server] /login OK: {username} → roles={roles}")
            return JSONResponse({
                "token": token,
                "subject": username,
                "roles": sorted(set(roles)),
                "expires_at": int(expiry),
                "usage": "Send this as `Authorization: Bearer <token>` on http://shannon.local:9100/mcp",
            })

        async def whoami(request) -> Any:
            auth_header = request.headers.get("authorization") or ""
            if not auth_header.lower().startswith("bearer "):
                return JSONResponse({"error": "missing bearer token"}, status_code=401)
            info = await self.verify_token(auth_header[7:].strip())
            if info is None:
                return JSONResponse({"error": "invalid_credentials"}, status_code=401)
            claims = getattr(info, "claims", {}) or {}
            return JSONResponse({
                "subject": info.subject, "client_id": info.client_id,
                "roles": list(claims.get("roles") or []),
                "token_type": claims.get("token_type") or "static",
                "expires_at": info.expires_at,
            })

        async def metrics(request) -> Any:
            from starlette.responses import PlainTextResponse

            with AUTH_METRICS_LOCK:
                snapshot = dict(AUTH_METRICS)
            lines = [
                "# HELP lab_mcp_auth_total Successful authentications by credential type.",
                "# TYPE lab_mcp_auth_total counter",
                "# NOTES static = break-glass MCP_AUTH_TOKEN entry; oauth2 = authentik-issued token.",
            ]
            for key in sorted(snapshot):
                lines.append(f'lab_mcp_auth_total{{auth_type="{key}"}} {snapshot[key]}')
            lines.append("lab_mcp_up 1")
            lines.append(f'lab_mcp_info{{version="{VERSION}"}} 1')
            return PlainTextResponse(
                "\n".join(lines) + "\n",
                media_type="text/plain; version=0.0.4; charset=utf-8",
            )

        async def health(request) -> Any:
            """Unauthenticated liveness + identity endpoint for probes and clients.

            `writes_enabled` is ALWAYS reported as false when the MCP_AUTH_TOKEN
            default is still in place — a dev-mode container must never advertise
            write capability it does not actually have for real callers.
            """
            dev_mode = (
                not MCP_AUTH_TOKEN or MCP_AUTH_TOKEN == "dev-insecure-token-change-me"
            )
            writes = ALLOW_WRITES and not dev_mode
            return JSONResponse({
                "status": "ok",
                "version": VERSION,
                "auth": "none (dev)" if dev_mode else ("bearer" if self.static_tokens else "session/oauth2"),
                "writes_enabled": writes,
                "uptime_seconds": round(time.time() - _STARTED_AT, 1),
            })

        return [
            Route("/login", endpoint=login, methods=["POST"]),
            Route("/whoami", endpoint=whoami, methods=["GET"]),
            Route("/metrics", endpoint=metrics, methods=["GET"]),
            Route("/health", endpoint=health, methods=["GET"]),
        ]


def _build_auth():
    """Build the role-aware auth provider. Returns None only in dev (no tokens configured)."""
    if not MCP_AUTH_TOKEN or MCP_AUTH_TOKEN == "dev-insecure-token-change-me":
        print("[lab-mcp-server] WARNING: no MCP_AUTH_TOKEN set — running WITHOUT authentication (insecure!).")
        return None
    provider = LabAuthProvider()
    oauth_state = (
        f"OAuth2 introspection at {OAUTH_INTROSPECT_URL}"
        if (OAUTH_CLIENT_ID and OAUTH_CLIENT_SECRET)
        else "OAuth2 introspection DISABLED (set LAB_MCP_OAUTH_CLIENT_ID/SECRET to enable)"
    )
    print(
        f"[lab-mcp-server] auth active: {len(provider.static_tokens)} static token(s), "
        f"LDAP login at POST /login ({LDAP_BASE_URL}), {oauth_state}, "
        f"roles=[{ROLE_USER},{ROLE_OPERATOR},{ROLE_ADMIN}]"
    )
    return provider


LAB_AUTH_PROVIDER = _build_auth()

# Per-tool role gate helper. Roles are CUMULATIVE (admin ⊃ operator ⊃ user), so a tool is
# gated on the single highest tier it needs; any higher-tier token already carries that name.
# When the server runs unauthenticated (dev) all gates are off, matching pre-auth behavior.
def _gate(required_role: str):
    if LAB_AUTH_PROVIDER is None:
        return None
    from fastmcp.server.auth import require_roles

    def extract(claims: dict[str, Any]) -> list[str]:
        roles = claims.get("roles") or []
        return [str(r).lower() for r in roles]

    return require_roles(required_role.lower(), extract=extract)


# ----------------------------------------------------------------------------- server --

mcp = FastMCP(
    "lab-gateway",
    version=VERSION,
    instructions=(
        "Canonical MCP endpoint for the robotics-lab gateway (shannon.local). Use these tools to read and "
        "(when enabled) operate Vault, Portainer CE, authentik, UPSnap power control, Nginx Proxy Manager, "
        "and Prometheus without SSH-ing into shannon. Authenticate with a static bearer token or log in via "
        "POST /login {username,password} (LDAP/authentik credentials); your role determines which tools you "
        "can call — see `whoami`. Destructive actions require confirm=true AND the server running with "
        "MCP_ALLOW_WRITES=1."
    ),
    auth=LAB_AUTH_PROVIDER,
)


@mcp.tool(auth=_gate(ROLE_USER))
async def whoami() -> dict[str, Any]:
    """Show WHO is currently authenticated: subject + granted roles. Call this first to learn what you can do."""
    from fastmcp.server.dependencies import get_access_token

    token = get_access_token()
    if token is None:
        return {"subject": None, "roles": [], "note": "no access token in context (server may be running unauthenticated)."}
    claims = getattr(token, "claims", {}) or {}
    return {
        "subject": token.subject,
        "client_id": token.client_id,
        "roles": list(claims.get("roles") or []),
        "expires_at": token.expires_at,
    }


@mcp.tool(auth=_gate(ROLE_USER))
async def deploy_group_status() -> dict[str, Any]:
    """Show the caller's deploy authorization status (read-only, no side effects).

    Reports the caller's subject + MCP roles and the two independent gates that
    control deployments: (1) the MCP role tier (deploy_promote needs
    mcp-developer; mgmt_converge needs mcp-operator) and (2) the in-repo
    deploy group — the dispatch workflows (promote/release-deploy/mgmt-converge)
    refuse any github.actor not listed in deployments/deploy-group.txt on main.
    A true `can_dispatch` requires BOTH. The GitHub-side check also reports the
    live allowlist membership when the deploy token is configured; it is the
    authoritative check (the workflow preflight re-verifies at dispatch time).
    """
    from fastmcp.server.dependencies import get_access_token

    token = get_access_token()
    if token is None:
        return {"subject": None, "roles": [], "note": "no access token in context."}
    claims = getattr(token, "claims", {}) or {}
    roles = list(claims.get("roles") or [])
    subject = token.subject or str(claims.get("preferred_username") or "")
    out: dict[str, Any] = {
        "subject": subject,
        "roles": roles,
        "gates": {
            "mcp_promote": {"required_tier": ROLE_DEVELOPER, "granted": ROLE_DEVELOPER in roles},
            "mcp_mgmt_converge": {"required_tier": ROLE_OPERATOR, "granted": ROLE_OPERATOR in roles},
        },
    }
    # Live authentik group membership (fail-closed: None => unverifiable, not "granted").
    live_groups = await _authentik_groups_for(subject) if subject else None
    if live_groups is not None:
        out["authentik_groups"] = live_groups
        out["gates"]["mcp_promote"]["granted"] = any(g in LDAP_GROUP_DEVELOPER for g in live_groups)
        out["gates"]["mcp_mgmt_converge"]["granted"] = any(g in LDAP_GROUP_OPERATOR for g in live_groups)
    else:
        out["authentik_groups"] = None
        out["authentik_groups_note"] = (
            "live authentik group lookup unavailable — role grants above come from the token claims only."
        )
    # GitHub-side deploy-group gate (deployments/deploy-group.txt on main).
    if not MCP_GITHUB_DEPLOY_TOKEN:
        out["github_deploy_group"] = {"verifiable": False, "note": "server has no deploy token configured."}
        out["can_dispatch"] = False
        return out
    try:
        code, payload = await request(
            "GET", GITHUB_API_BASE,
            f"repos/{GITHUB_DISPATCH_REPO}/contents/{DEPLOY_GROUP_ALLOWLIST_PATH}",
            headers={
                "Authorization": f"Bearer {MCP_GITHUB_DEPLOY_TOKEN}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
            },
            params={"ref": "main"},
        )
        if code != 200 or not isinstance(payload, dict):
            out["github_deploy_group"] = {"verifiable": False, "detail": err(code, payload)}
            out["can_dispatch"] = False
            return out
        raw = base64.b64decode(payload.get("content") or "").decode("utf-8", "replace")
        members = sorted(
            line.strip() for line in raw.splitlines()
            if line.strip() and not line.strip().startswith("#")
        )
        in_group = bool(subject) and subject.lower() in {m.lower() for m in members}
        out["github_deploy_group"] = {
            "verifiable": True,
            "allowlist_path": DEPLOY_GROUP_ALLOWLIST_PATH,
            "members": members,
            "actor_in_group": in_group,
        }
    except Exception as exc:  # noqa: BLE001 - unreachable GitHub => unverifiable
        out["github_deploy_group"] = {"verifiable": False, "detail": str(exc)[:200]}
    mcp_ok = any(gate["granted"] for gate in out["gates"].values())
    gh_ok = bool(out.get("github_deploy_group", {}).get("actor_in_group"))
    out["can_dispatch"] = mcp_ok and gh_ok
    return out


@mcp.tool
async def vault_health() -> dict[str, Any]:
    """Vault cluster health + seal status (`/v1/sys/health`). No auth required."""
    code, payload = await request("GET", VAULT_BASE_URL, "v1/sys/health")
    if not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    return {
        "http_status": code,
        "initialized": payload.get("initialized"),
        "sealed": payload.get("sealed"),
        "standby": payload.get("standby"),
        "version": payload.get("version"),
        "ha_mode": payload.get("ha_enabled"),
    }


@mcp.tool
async def vault_list_secrets(path: str = Field(default="secret/", description='KV v2 mount path prefix, e.g. "secret/" or "infra/".')) -> list[str]:
    """List secret keys under a KV v2 mount (e.g. `secret/data/<key>`). Requires VAULT_TOKEN."""
    if not VAULT_TOKEN:
        return ["ERROR: server has no VAULT_TOKEN configured — set it on the mcp container env."]
    # KV v2 listing requires the HTTP LIST verb (not GET) — GET /metadata returns 404.
    code, payload = await request(
        "LIST", VAULT_BASE_URL, f"v1/{path.rstrip('/')}/metadata", headers={"X-Vault-Token": VAULT_TOKEN}
    )
    if code != 200:
        raise RuntimeError(err(code, payload))
    data = payload.get("data") or {}
    if isinstance(data, dict):
        keys = sorted(data.get("keys") or list(data.keys()))
    else:
        keys = sorted(str(k) for k in data)
    return [f"{path}{k}" for k in keys]


@mcp.tool(auth=_gate(ROLE_ADMIN))
async def vault_read_secret(path: str) -> dict[str, Any]:
    """Read one KV v2 secret's data (e.g. path="secret/fermi-minio"). Requires mcp-admin role + server VAULT_TOKEN."""
    if not VAULT_TOKEN:
        raise RuntimeError("server has no VAULT_TOKEN configured — set it on the mcp container env.")
    clean = path.rstrip("/")
    # Accept both "secret/mykey" and explicit "secret/data/mykey"; KV v2 reads live under /data/.
    candidates = [f"v1/{clean}"]
    parts = clean.split("/")
    if len(parts) >= 2 and "/data/" not in f"/{clean}/":
        candidates.append(f"v1/{parts[0]}/data/{'/'.join(parts[1:])}")
    last_err = ""
    for api_path in candidates:
        code, payload = await request(
            "GET", VAULT_BASE_URL, api_path, headers={"X-Vault-Token": VAULT_TOKEN}
        )
        if code == 200:
            return {"request_id": payload.get("request_id"), "path": path, "data": payload.get("data")}
        last_err = err(code, payload)
    raise RuntimeError(last_err or f"could not read {path}")


@mcp.tool(auth=_gate(ROLE_ADMIN))
async def vault_write_secret(path: str, data_json: str) -> str:
    """Write/merge a KV v2 secret. DESTRUCTIVE — requires mcp-admin role AND MCP_ALLOW_WRITES=1 (server-side)."""
    blocked = require_writes(f"vault write {path}")
    if blocked:
        raise PermissionError(blocked)
    if not VAULT_TOKEN:
        raise RuntimeError("server has no VAULT_TOKEN configured.")
    clean = path.rstrip("/")
    parts = clean.split("/")
    # KV v2 writes live under <mount>/data/<key>; accept both forms.
    api_path = (f"v1/{clean}" if "/data/" in f"/{clean}/" or len(parts) < 2
                else f"v1/{parts[0]}/data/{'/'.join(parts[1:])}")
    code, payload = await request(
        "POST", VAULT_BASE_URL, api_path, headers={"X-Vault-Token": VAULT_TOKEN}, json_body=json.loads(data_json)
    )
    return err(code, payload) if code >= 400 else f"wrote secret at {path}"

# -------------------------------------------------------------------- portainer tools --


_portainer_jwt_cache: tuple[str, float] | None = None  # (token, expiry_epoch_seconds)

def _now() -> float:
    import time as _t
    return _t.time()


async def _portainer_login_token() -> str:
    code, payload = await request(
        "POST", PORTAINER_BASE_URL, "api/auth", json_body={"username": PORTAINER_USERNAME, "password": PORTAINER_PASSWORD}
    )
    token = None if not isinstance(payload, dict) else (payload.get("jwt") or payload.get("token"))
    if code != 200 or not token:
        raise RuntimeError(f"Portainer auth failed (no API key configured and user/pass login returned {code}).")
    return token


def _invalidate_portainer_cache() -> None:
    global _portainer_jwt_cache
    _portainer_jwt_cache = None


async def _portainer_headers(force_relogin: bool = False) -> dict[str, str]:
    h: dict[str, str] = {}
    if PORTAINER_API_KEY:
        h["Authorization"] = f"Bearer {PORTAINER_API_KEY}"
        return h

    # Cache the JWT for ~10 min to avoid hammering /api/auth on every tool call —
    # repeated rapid logins from a single IP can trip Portainer's auth rate-limit
    # and produce intermittent 403s even though an isolated login succeeds.
    global _portainer_jwt_cache
    if not force_relogin and _portainer_jwt_cache is not None:
        token, expiry = _portainer_jwt_cache
        if expiry > _now():
            h["Authorization"] = f"Bearer {token}"
            return h

    try:
        token = await _portainer_login_token()
    except RuntimeError as first_err:
        # One retry with a fresh attempt before giving up (transient network/limit blip).
        await asyncio.sleep(1)
        token = await _portainer_login_token()  # raises again on real failure
        del first_err
    import time as _t
    _portainer_jwt_cache = (token, _t.time() + 600)
    h["Authorization"] = f"Bearer {token}"
    return h


_local_endpoint_id: int | None = None

async def _local_endpoint(headers: dict[str, str]) -> int:
    """Resolve the local Docker endpoint ID dynamically (not always 1 after a fresh init)."""
    global _local_endpoint_id
    if _local_endpoint_id is not None:
        return _local_endpoint_id
    code, payload = await request("GET", PORTAINER_BASE_URL, "api/endpoints", headers=headers)
    if code == 200 and isinstance(payload, list):
        # Prefer an explicit docker-type (Type==1) endpoint; fall back to first non-edge entry.
        for e in payload:
            if e.get("Type") == 1:
                _local_endpoint_id = int(e["Id"])
                break
        else:
            for e in payload:
                opts = e.get("Options") or {}
                if not opts.get("edgeMode"):
                    _local_endpoint_id = int(e["Id"])
                    break
    if _local_endpoint_id is None:
        raise RuntimeError(f"Could not resolve local Portainer endpoint (status {code}).")
    return _local_endpoint_id


@mcp.tool
async def portainer_endpoints() -> list[dict[str, Any]]:
    """List Portainer CE endpoints/edge nodes with their status."""
    headers = await _portainer_headers()
    code, payload = await request("GET", PORTAINER_BASE_URL, "api/endpoints", headers=headers)
    if code != 200 or not isinstance(payload, list):
        # A 401 here usually means the cached JWT expired mid-call — retry once fresh.
        if code in (401, 403):
            global _local_endpoint_id
            _invalidate_portainer_cache()
            _local_endpoint_id = None
            headers = await _portainer_headers(force_relogin=True)
            code, payload = await request("GET", PORTAINER_BASE_URL, "api/endpoints", headers=headers)
            if code != 200 or not isinstance(payload, list):
                raise RuntimeError(err(code, payload))
        else:
            raise RuntimeError(err(code, payload))

    def _status_label(s: Any) -> str:
        # Portainer returns an int status (1=connected/healthy for docker endpoints); map common values.
        try:
            s_int = int(s)
        except Exception:
            return str(s)
        return {1: "connected"}.get(s_int, f"{s_int}")

    slim = [
        {"id": e.get("Id"), "name": e.get("Name"), "type": e.get("Type"),
         "status": _status_label(e.get("Status")),
         "mode": ((e.get("Options") or {}).get("edgeMode"))}
        for e in payload
    ]
    return slim


def _gitops_workflow_slim(w: dict[str, Any]) -> dict[str, Any]:
    """Reduce a GitOps workflow payload to the fields agents need (no secrets in responses)."""
    st = w.get("status") or {}
    arts = []
    for a in w.get("artifacts") or []:
        ast = a.get("status") or {}
        arts.append(
            {
                "id": a.get("id"),
                "type": a.get("type"),
                "name": a.get("name"),
                "platform": a.get("platform"),
                "status": {k: (v or {}).get("status") for k, v in ast.items() if isinstance(v, dict)},
                "targetEndpointId": (a.get("target") or {}).get("endpointId"),
                "lastSyncDate": a.get("lastSyncDate"),
                "files": [
                    {
                        "path": f.get("path"),
                        "ref": f.get("ref"),
                        "hash": (f.get("hash") or "")[:12],
                        "refStatus": f.get("refStatus"),
                        "pathStatus": f.get("pathStatus"),
                    }
                    for f in (a.get("files") or [])
                ],
            }
        )
    return {
        "id": w.get("id"),
        "name": w.get("name"),
        "status": {k: (v or {}).get("status") for k, v in st.items() if isinstance(v, dict)},
        "creationDate": w.get("creationDate"),
        "lastSyncDate": w.get("lastSyncDate"),
        "artifacts": arts,
    }


@mcp.tool
async def gitops_sources() -> list[dict[str, Any]]:
    """List Portainer GitOps sources (git repo connections) with sync status.

    Each source is a repo Portainer polls (interval, e.g. 60s); workflows deploy
    files from a source to endpoints. A source whose status is not 'healthy' is
    usually an auth/connection problem (expired GitHub token).
    """
    headers = await _portainer_headers()
    code, payload = await request("GET", PORTAINER_BASE_URL, "api/gitops/sources", headers=headers)
    if code != 200 or not isinstance(payload, list):
        raise RuntimeError(err(code, payload))
    # Note: the LIST endpoint omits `connection` (auth method etc.); only the
    # single-source endpoint (/api/gitops/sources/{id}) includes it — so no
    # auth detail is surfaced here, by design (no secrets in responses).
    return [
        {
            "id": s.get("id"),
            "name": s.get("name"),
            "url": s.get("url"),
            "status": s.get("status"),
            "lastSync": s.get("lastSync"),
            "interval": s.get("interval"),
            "usedBy": s.get("usedBy"),
        }
        for s in payload
    ]


@mcp.tool
async def gitops_workflows(name: str | None = Field(default=None, description="Optional exact workflow-name filter (e.g. 'spark-stack').")) -> list[dict[str, Any]]:
    """List Portainer GitOps workflows — the merge-to-main deploy pipelines.

    One workflow per host: artifact = the host's docker-compose.yml at `main` in
    source lab-infra, target = that host's edge endpoint. Status is layered:
    source (repo reachable + synced), artifact (file exists at ref+path), target
    (endpoint connected + deploy succeeded). Any 'error'/'unknown' layer is
    where you start debugging a failed deploy.
    """
    headers = await _portainer_headers()
    code, payload = await request("GET", PORTAINER_BASE_URL, "api/gitops/workflows", headers=headers)
    if code != 200 or not isinstance(payload, list):
        raise RuntimeError(err(code, payload))
    ws = [_gitops_workflow_slim(w) for w in payload]
    if name is not None:
        ws = [w for w in ws if w.get("name") == name]
    return ws


@mcp.tool
async def gitops_workflow(id: int) -> dict[str, Any]:
    """Inspect a single Portainer GitOps workflow by id (detail view)."""
    headers = await _portainer_headers()
    code, payload = await request("GET", PORTAINER_BASE_URL, f"api/gitops/workflows/{int(id)}", headers=headers)
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    return _gitops_workflow_slim(payload)


@mcp.tool
async def portainer_containers(endpoint_id: int | None = Field(default=None, description="Portainer endpoint ID; omit to use the local Docker endpoint.")) -> list[dict[str, Any]]:
    """List containers on a Portainer endpoint with state + image."""
    headers = await _portainer_headers()
    eid = endpoint_id if endpoint_id else await _local_endpoint(headers)
    code, payload = await request(
        "GET", PORTAINER_BASE_URL, f"api/endpoints/{eid}/docker/containers/json?all=true&limit=200", headers=headers
    )
    if code != 200 or not isinstance(payload, list):
        raise RuntimeError(err(code, payload))
    slim = [
        # Portainer may hand back numeric IDs (int); str() so [:12] never TypeErrors.
        {"id": str(c.get("Id"))[:12], "names": (c.get("Names") or [""])[0].lstrip("/"),
         "image": c.get("Image"), "state": c.get("State"),
         "status": c.get("Status")}
        for c in payload
    ]
    return slim


@mcp.tool
async def portainer_container_logs(container_id: str, tail_lines: int = Field(default=80, ge=1, le=5000), endpoint_id: int | None = None) -> str:
    """Tail a container's combined logs via Portainer."""
    headers = await _portainer_headers()
    eid = endpoint_id if endpoint_id else await _local_endpoint(headers)
    code, payload = await request(
        "GET", PORTAINER_BASE_URL, f"api/endpoints/{eid}/docker/containers/{container_id}/logs?stdout=true&stderr=true&tail={int(tail_lines)}",
        headers=headers,
    )
    if code != 200:
        raise RuntimeError(err(code, payload))
    text = payload if isinstance(payload, str) else json.dumps(payload)[:20_000]
    text = _decode_docker_stream(text)
    return text[-40_000:]

# ---------------------------------------------------------------------- deploy tools --


@mcp.tool(auth=_gate(ROLE_DEVELOPER))
async def deploy_promote(
    node: str,
    sha: str = Field(default="", description="Optional 40-char commit sha; empty = node mode (promotes the node's current tracking ref)."),
    confirm: bool = False,
) -> str:
    """Trigger a deploy promote for one node — the ONLY way code reaches a host (peg-model v2).

    Dispatches the `promote.yml` workflow (validate → build → repin deploy/<node> → forced
    GitOps redeploy → probe suite). DESTRUCTIVE — requires mcp-developer role,
    confirm=true, AND MCP_ALLOW_WRITES=1 (server-side). A run takes ~8-10 minutes; watch it
    with `gh run list --workflow promote.yml` or the gitops_workflows() target layer.
    A FAILED promote files a ci-deployment alert issue — roll back with
    scripts/ci-rollback.sh (operator) before retrying. Shannon deploys LAST fleet-wide:
    a shannon promote refuses while any other node's promote is in flight (the workflow
    guard, not this tool). Cutover and rollback scripts remain operator-only.
    """
    blocked = require_writes(f"deploy promote {node}")
    if blocked or not confirm:
        raise PermissionError(blocked or f"confirm=true required to promote node {node!r}.")
    node_l = node.strip().lower()
    if node_l not in DEPLOY_NODES:
        raise ValueError(f"unknown node {node!r}; valid nodes: {', '.join(DEPLOY_NODES)}")
    sha = sha.strip()
    if sha and not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError(f"sha must be empty or a full 40-char commit sha, got {sha!r}")
    if not MCP_GITHUB_DEPLOY_TOKEN:
        raise RuntimeError(
            "server has no MCP_GITHUB_DEPLOY_TOKEN — an operator must configure a fine-grained PAT "
            "(repo-scoped, Actions: read/write only) on the mcp container env before deploys can dispatch."
        )
    inputs: dict[str, str] = {"node": node_l}
    if sha:
        inputs["sha"] = sha
    code, payload = await request(
        "POST", GITHUB_API_BASE,
        f"repos/{GITHUB_DISPATCH_REPO}/actions/workflows/{GITHUB_DISPATCH_WORKFLOW}/dispatches",
        headers={
            "Authorization": f"Bearer {MCP_GITHUB_DEPLOY_TOKEN}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
        json_body={"ref": "main", "inputs": inputs},
    )
    if code not in (200, 201, 204):
        return err(code, payload)
    # Audit line on the server log: who dispatched, at what target (token identity is
    # the PAT — the caller identity lives in the auth logs / lab_mcp_auth_total).
    print(f"[lab-mcp-server] AUDIT deploy_promote: node={node_l} sha={sha or '(node mode)'} dispatch={code}")
    out = (
        f"promote dispatched: node={node_l} sha={sha or '(node mode)'} ref=main. "
        f"The run takes ~8-10 min — watch it with `gh run list --workflow promote.yml` "
        f"or gitops_workflows(name=\"{node_l}-stack\") (target layer)."
    )
    if node_l == "shannon":
        out += " NOTE: shannon is the fleet's last deploy target — a forced redeploy bounces the gateway ~30-60s and Vault returns sealed (auto-unsealed by the pipeline)."
    return out


@mcp.tool(auth=_gate(ROLE_DEVELOPER))
async def deploy_release(
    tag: str = Field(description="Release tag to deploy fleet-wide, e.g. v0.2.0 — must already exist as a GitHub release on a main ancestor."),
    scope: str = Field(description="Deploy order: 'all' = fleet in order spark,fermi,oppy,shannon (shannon last); or one node name to deploy only that node (shannon still last fleet-wide)."),
    confirm: bool = False,
) -> str:
    """Roll a tagged GitHub release out to hosts via the release-deploy workflow, ONE node at a time, shannon last.

    Safe-by-design: a failing node stops the sequence automatically; roll it back first
    (scripts/ci-rollback.sh — operator-only) before advancing the next node. This is the
    RELEASE path: each node pins the release's commit (recorded in deployments/pegs.env).
    For normal main-tip deploys of one node use deploy_promote instead.
    """
    blocked = require_writes(f"deploy_release {tag} ({scope})")
    if blocked or not confirm:
        raise PermissionError(blocked or "confirm=true required for release deployments.")
    if not MCP_GITHUB_DEPLOY_TOKEN:
        raise RuntimeError("MCP_GITHUB_DEPLOY_TOKEN is not configured on this server.")
    tag_l = (tag or "").strip()
    if not RELEASE_TAG_RE.match(tag_l):
        raise ValueError(f"'{tag}' is not a release tag — expected vMAJOR.MINOR.PATCH(-prerelease), e.g. v0.2.0.")
    scope_l = (scope or "all").strip().lower()
    if scope_l != "all" and scope_l not in DEPLOY_NODES:
        raise ValueError(f"unknown scope '{scope}' — use 'all' or one of {', '.join(DEPLOY_NODES)}.")
    headers = {"Authorization": f"Bearer {MCP_GITHUB_DEPLOY_TOKEN}", "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
    code, _payload = await request(
        "POST", GITHUB_API_BASE,
        f"/repos/{GITHUB_DISPATCH_REPO}/actions/workflows/{GITHUB_RELEASE_DEPLOY_WORKFLOW}/dispatches",
        json_body={"ref": "main", "inputs": {"tag": tag_l, "scope": scope_l}},
        headers=headers,
    )
    if code >= 400:
        return f"release-deploy dispatch FAILED ({code}) — check the workflow exists and the token has Actions:write."
    out = f"Release deploy of {tag_l} (scope={scope_l}) dispatched — watch: gh run list --workflow release-deploy.yml -R {GITHUB_DISPATCH_REPO}"
    if scope_l == "all":
        out += " Fleet order spark -> fermi -> oppy -> shannon; shannon is promoted LAST and bounces the gateway ~30-60s (Vault returns sealed, auto-unsealed). A failing node stops the sequence — roll it back before advancing."
    elif scope_l == "shannon":
        out += " NOTE: shannon is the fleet's last deploy target — the redeploy bounces the gateway ~30-60s."
    else:
        out += " Promote the remaining nodes one at a time after verifying this one."
    return out


@mcp.tool(auth=_gate(ROLE_OPERATOR))
async def mgmt_converge(
    node: str = Field(description="'all' or one node name (spark, fermi, oppy, shannon) — the Ansible hosts to converge."),
    tags: str = Field(default="", description="Space-separated Ansible tags to run (access, gateway, stack, monitoring, backup, shares); empty = full converge."),
    check: bool = Field(default=False, description="True = dry run (--check): report what would change without touching the hosts."),
    confirm: bool = False,
) -> str:
    """Run the Ansible management converge for a node (host setup via the web interface — no terminal access).

    Dispatches the `mgmt-converge.yml` workflow on the shannon-ci runner, which holds the SSH
    keys to every mesh node. Converges host setup (sudoers/ssh access, the mgmt stack,
    monitoring) — it does NOT deploy app code (that is deploy_promote) and does not rotate
    secrets. Requires mcp-operator role, confirm=true, AND MCP_ALLOW_WRITES=1 (server-side):
    a converge rewrites host-level config fleet-wide, so it carries the operator tier.
    The workflow itself also enforces the in-repo deploy group
    (deployments/deploy-group.txt — see deploy_group_status()).
    The runner's vault passphrase is a sentinel placeholder today, so secret-bearing tasks
    (e.g. the gateway .env) are skipped on runner converges by design — fail-safe.
    All four mesh nodes (spark, fermi, oppy, shannon) pass check-mode converges from
    the runner as of 2027-01-01; fermi is dialed over IPv4 (its ADM sshd refuses
    link-local IPv6). Use check=true to preview safely.
    """
    blocked = require_writes(f"mgmt converge {node} tags={tags or '(all)'}")
    if blocked or not confirm:
        raise PermissionError(blocked or f"confirm=true required to converge {node!r}.")
    node_l = (node or "").strip().lower()
    if node_l not in MGMT_NODES:
        raise ValueError(f"unknown node {node!r}; valid nodes: {', '.join(MGMT_NODES)}")
    tags_l = " ".join((tags or "").split())
    if tags_l:
        if not MGMT_TAG_RE.match(tags_l):
            raise ValueError(f"tags {tags!r} must be space-separated lowercase tag names.")
        unknown = sorted(set(tags_l.split()) - set(MGMT_TAGS))
        if unknown:
            raise ValueError(f"unknown tag(s) {', '.join(unknown)}; valid tags: {', '.join(MGMT_TAGS)}")
    if not MCP_GITHUB_DEPLOY_TOKEN:
        raise RuntimeError(
            "server has no MCP_GITHUB_DEPLOY_TOKEN — an operator must configure a fine-grained PAT "
            "(repo-scoped, Actions: read/write only) on the mcp container env before converges can dispatch."
        )
    inputs: dict[str, str] = {"node": node_l, "tags": tags_l}
    inputs["check"] = "true" if check else "false"
    code, payload = await request(
        "POST", GITHUB_API_BASE,
        f"repos/{GITHUB_DISPATCH_REPO}/actions/workflows/{GITHUB_MGMT_CONVERGE_WORKFLOW}/dispatches",
        headers={
            "Authorization": f"Bearer {MCP_GITHUB_DEPLOY_TOKEN}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
        json_body={"ref": "main", "inputs": inputs},
    )
    if code not in (200, 201, 204):
        return err(code, payload)
    print(f"[lab-mcp-server] AUDIT mgmt_converge: node={node_l} tags={tags_l or '(all)'} check={check} dispatch={code}")
    out = (
        f"mgmt converge dispatched: node={node_l} tags={tags_l or '(all)'} check={check}. "
        f"Watch it with `gh run list --workflow {GITHUB_MGMT_CONVERGE_WORKFLOW}` — "
        f"the leg runs on the shannon-ci runner."
    )
    if "fermi" in node_l:
        out += " NOTE: fermi's ADM sshd only accepts the IPv4 path (192.168.0.148); the inventory pins that."
    return out


@mcp.tool(auth=_gate(ROLE_OPERATOR))
async def portainer_container_action(container_id: str, action: str, endpoint_id: int | None = Field(default=None), confirm: bool = False) -> str:
    """Start/stop/restart/remove a container. DESTRUCTIVE — requires mcp-operator role AND MCP_ALLOW_WRITES=1 (server-side)."""
    blocked = require_writes(f"portainer {action} {container_id}")
    if blocked or not confirm:
        raise PermissionError(blocked or "confirm=true required for destructive Portainer actions.")
    headers = await _portainer_headers()
    eid = endpoint_id if endpoint_id else await _local_endpoint(headers)
    code, payload = await request("POST", PORTAINER_BASE_URL, f"api/endpoints/{eid}/docker/containers/{container_id}/{action}", headers=headers)
    return err(code, payload) if code >= 400 else f"{action} -> ok ({payload})"

# ------------------------------------------------------------------- authentik tools --


# authentik's internal API moved between /if/v2 (<=2025.x) and /api/v3 (2026.x):
# users -> core/users/, apps -> core/applications/, outposts -> outposts/instances/.
# Resolve the live layout once (probe the new path; only fall back to the legacy
# prefix when the route genuinely does not exist, i.e. 404/405 — not on 401/403).
_AUTHENTIK_API: tuple[str, dict[str, str]] | None = None
_AUTHENTIK_PATHS_NEW = {"users": "core/users", "apps": "core/applications", "outposts": "outposts/instances"}
_AUTHENTIK_PATHS_OLD = {"users": "users", "apps": "apps", "outposts": "outposts"}


async def _authentik_headers() -> dict[str, str]:
    h: dict[str, str] = {}
    if AUTHENTIK_API_TOKEN:
        h["Authorization"] = f"Bearer {AUTHENTIK_API_TOKEN}"
        return h
    raise RuntimeError(
        "server has no AUTHENTIK_API_TOKEN — create a token in authentik (Admin → Tokens) and set it on the mcp container env."
    )


async def _authentik_api() -> tuple[str, dict[str, str]]:
    global _AUTHENTIK_API
    if _AUTHENTIK_API:
        return _AUTHENTIK_API
    headers = await _authentik_headers()
    code, _ = await request("GET", AUTHENTIK_BASE_URL, "api/v3/core/users/?limit=1", headers=headers)
    if code in (404, 405):
        _AUTHENTIK_API = ("if/v2", _AUTHENTIK_PATHS_OLD)
    else:
        _AUTHENTIK_API = ("api/v3", _AUTHENTIK_PATHS_NEW)
    return _AUTHENTIK_API


@mcp.tool
async def authentik_users(limit: int = Field(default=50, ge=1, le=200)) -> list[dict[str, Any]]:
    """List directory users from authentik's internal API."""
    base, paths = await _authentik_api()
    code, payload = await request("GET", AUTHENTIK_BASE_URL, f"{base}/{paths['users']}/?limit={int(limit)}", headers=await _authentik_headers())
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    return [
        {"pk": u.get("pk"), "username": u.get("username"), "name": u.get("name"),
         "email": u.get("email"), "is_active": u.get("is_active")}
        for u in (payload.get("results") or [])
    ]


@mcp.tool
async def authentik_apps() -> list[dict[str, Any]]:
    """List applications registered in authentik."""
    base, paths = await _authentik_api()
    code, payload = await request("GET", AUTHENTIK_BASE_URL, f"{base}/{paths['apps']}/?limit=100", headers=await _authentik_headers())
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    return [
        {"pk": a.get("pk"), "name": a.get("name"), "slug": a.get("slug"),
         "protocol": (a.get("proto") or "").split(".")[-1],
         "enabled": a.get("enabled", a.get("is_active"))}
        for a in (payload.get("results") or [])
    ]


@mcp.tool
async def authentik_outposts() -> list[dict[str, Any]]:
    """List outposts (proxy/LDAP/... instances) with their type and status."""
    base, paths = await _authentik_api()
    code, payload = await request("GET", AUTHENTIK_BASE_URL, f"{base}/{paths['outposts']}/?limit=50", headers=await _authentik_headers())
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    return [
        {"pk": o.get("pk"), "name": o.get("name"), "type": o.get("component_type") or o.get("type"),
         "mode": o.get("mode")}
        for o in (payload.get("results") or [])
    ]


_AUTHENTIK_APPS_PATH: tuple[str, str] | None = None


async def _authentik_apps_path() -> tuple[str, str]:
    """Discover (api-base, applications-endpoint-path) for the 2026.x layout.

    Prefer the live-adapted base from _authentik_api; probe the new
    `roots/partner/application` path first and fall back to
    `core/applications` (same adaptation dance as _authentik_api).
    """
    global _AUTHENTIK_APPS_PATH
    if _AUTHENTIK_APPS_PATH:
        return _AUTHENTIK_APPS_PATH
    base, _ = await _authentik_api()
    headers = await _authentik_headers()
    code, payload = await request("GET", AUTHENTIK_BASE_URL, f"{base}/roots/partner/application/?limit=1", headers=headers)
    if code == 200 and isinstance(payload, dict):
        _AUTHENTIK_APPS_PATH = (base, "roots/partner/application")
        return _AUTHENTIK_APPS_PATH
    _AUTHENTIK_APPS_PATH = (base, "core/applications")
    return _AUTHENTIK_APPS_PATH

# Lab SSO catalog: tool-slug -> (expected NPM domain, authentik app slug, mode).
# Keep in sync with docs/security-auth.md §SSO matrix.
# mode "proxy"  = outpost forward-auth gate (dockge/prometheus today); the
#   proxy provider's external_host is always the NPM domain and NPM must
#   forward the domain to the outpost's published port.
# mode "oidc"   = the app serves raw and logs in via its OWN native OIDC/OAuth
#   against an authentik OAuth2 provider (portainer/upsnap/vault); the provider
#   must carry a non-empty redirect_uri for the app's domain. The catalog
#   value here must be the LIVE authentik application slug (verified via the
#   core/applications listing: e.g. portainer's slug is "portainer-oidc").
# internal_target: what the app speaks on its raw port — reporting only; the
# proxy check never compares it.
_SSO_APPS = {
"portainer": ("portainer.robotics-lab.org", "portainer-oidc", "oidc", "https://192.168.0.15:9443"),
    "dockge": ("dockge.robotics-lab.org", "dockge", "proxy", "http://192.168.0.15:5001"),
    "prometheus": ("prometheus.robotics-lab.org", "prometheus", "proxy", "http://192.168.0.15:9090"),
    "upsnap": ("upsnap.robotics-lab.org", "upsnap-oidc", "oidc", "http://192.168.0.15:8090"),
    "vault": ("vault.robotics-lab.org", "vault-oidc", "oidc", "http://192.168.0.15:8200"),
    "netdata": ("netdata.robotics-lab.org", "netdata", "proxy", "http://192.168.0.163:19999"),
}
# NOTE: docker.robotics-lab.org was deleted from NPM on 2026-12-31 (the
# ungated Dockge domain alias); direct IP :5001 on shannon is the only
# remaining break-glass path. Do NOT re-add a raw docker.* alias.

# Proxy-gated apps must be served by a LOCAL proxy outpost, never the embedded one.
_SSO_OUTPOST_NAME = "Outpost Admin Plane Outpost"

# Proxy-gated domains must be fronted by the outpost, so the NPM forward port
# must be the outpost's published port (9302:9000 in hosts/shannon/docker-compose.yml),
# NOT the app's raw internal port.
_SSO_OUTPOST_NPM_PORT = "9302"


@mcp.tool
async def sso_status(app: str = Field(default="", description="Filter by app slug (portainer/dockge/prometheus/upsnap/vault/netdata); empty = all")) -> dict[str, Any]:
    """Unified-auth health for the lab's SSO apps: per app, whether the authentik
    application + provider exist and are wired correctly, and whether NPM has a
    proxy rule for the domain. For proxy-gated apps (dockge/prometheus/netdata): the
    proxy provider points at the domain, is bound to the proxy outpost, signs
    with the internal JWT certificate, and NPM forwards the domain to the
    outpost port. For native-OIDC apps (portainer/upsnap/vault): the OAuth2
    provider carries a non-empty client_id and a redirect URI for the app's
    domain, and NPM routes the domain (raw to the app is correct here)."""
    if app and app not in _SSO_APPS:
        raise RuntimeError(f"unknown app slug '{app}' — known apps: {', '.join(sorted(_SSO_APPS))}")
    # FastMCP hands the FieldInfo sentinel through for omitted defaults; treat
    # anything non-string (or empty) as "no filter".
    if not isinstance(app, str) or not app:
        app = ""
    slugs, apps_path = await _authentik_apps_path()
    headers = await _authentik_headers()
    wanted = {s: v for s, v in _SSO_APPS.items() if not app or s == app}

    code, payload = await request("GET", AUTHENTIK_BASE_URL, f"{slugs}/{apps_path}/?limit=100", headers=headers)
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    apps = {}
    for a in payload.get("results") or []:
        if not isinstance(a, dict):
            continue
        # 2026.x roots/partner/application may render slug nested under
        # attributes; check both shapes.
        slug = a.get("slug") or (a.get("attributes") or {}).get("slug")
        apps[slug] = a

    code, payload = await request("GET", AUTHENTIK_BASE_URL, f"{slugs}/providers/proxy/?limit=100", headers=headers)
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    providers = [p for p in (payload.get("results") or []) if isinstance(p, dict)]
    # 2026.x proxy-provider serializers hide application/properties/service_connection;
    # fetch each provider's detail to see assigned_application_slug and outpost_set.
    provider_details: dict[int, dict[str, Any]] = {}
    for p in providers:
        pk = p.get("pk")
        if not isinstance(pk, int):
            continue
        d_code, d = await request("GET", AUTHENTIK_BASE_URL, f"{slugs}/providers/proxy/{pk}/", headers=headers)
        provider_details[pk] = d if (d_code == 200 and isinstance(d, dict)) else p

    code, payload = await request("GET", AUTHENTIK_BASE_URL, f"{slugs}/providers/oauth2/?limit=100", headers=headers)
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    oauth_providers: dict[int, dict[str, Any]] = {}
    for p in (payload.get("results") or []):
        if isinstance(p, dict) and isinstance(p.get("pk"), int):
            oauth_providers[p["pk"]] = p

    # NPM cross-check needs the operator-tier token; skip gracefully otherwise.
    npm_by_domain: dict[str, dict[str, Any]] = {}
    npm_note = ""
    try:
        code, payload = await request("GET", NPM_BASE_URL, "api/nginx/proxy-hosts/", headers=_npm_headers())
        if code != 200 or not isinstance(payload, list):
            npm_note = f"NPM check failed: {err(code, payload)}"
        else:
            for h in payload:
                if not isinstance(h, dict):
                    continue
                for name in h.get("domain_names") or []:
                    npm_by_domain[str(name)] = h
    except (PermissionError, RuntimeError) as e:
        npm_note = str(e)

    report: dict[str, Any] = {}
    for slug, (domain, ak_slug, mode, target) in wanted.items():
        issues: list[str] = []
        a = apps.get(ak_slug)
        if a is None:
            issues.append(f"no authentik application with slug '{ak_slug}'")
        else:
            # 2026.x application serializer carries the provider pk as `provider`
            # (the proxy provider table has no reverse `application` field).
            prov_pk = a.get("provider")
            if mode == "proxy":
                prov = provider_details.get(prov_pk) if isinstance(prov_pk, int) else None
                if prov is None:
                    issues.append(f"application has no proxy provider (provider={prov_pk!r})")
                else:
                    if (prov.get("external_host") or "").rstrip("/") != f"https://{domain}":
                        issues.append(f"provider external_host is '{prov.get('external_host')}', expected https://{domain}")
                    outposts = prov.get("outpost_set") or []
                    if not outposts:
                        issues.append("provider is not bound to a proxy outpost")
                    elif _SSO_OUTPOST_NAME not in outposts:
                        issues.append(f"provider is served by outposts {outposts}, expected '{_SSO_OUTPOST_NAME}'")
            else:  # oidc
                prov = oauth_providers.get(prov_pk) if isinstance(prov_pk, int) else None
                if prov is None:
                    issues.append(f"application has no OAuth2 provider (provider={prov_pk!r})")
                else:
                    if not prov.get("client_id"):
                        issues.append("OAuth2 provider has no client_id")
                    # redirect_uris items vary by serializer: plain strings, or
                    # dicts with a `url` field (detail serializer) or a
                    # `redirect_uri` field — check all keys.
                    uris = []
                    for u in (prov.get("redirect_uris") or []):
                        if isinstance(u, str):
                            uris.append(u)
                        elif isinstance(u, dict):
                            uris.append(str(u.get("url") or u.get("redirect_uri") or ""))
                    if not any(domain in u for u in uris):
                        issues.append(f"OAuth2 provider redirect URIs {uris} contain no entry for {domain}")
        h = npm_by_domain.get(domain)
        if h is None:
            if not npm_note:
                issues.append(f"no NPM proxy host for {domain}")
        elif mode == "proxy" and str(h.get("forward_port")) != _SSO_OUTPOST_NPM_PORT:
            issues.append(f"NPM {domain} forwards to port {h.get('forward_port')}, expected the SSO outpost port {_SSO_OUTPOST_NPM_PORT} (still on raw internal port — reroute pending)")
        report[slug] = {"npm_domain": domain, "mode": mode, "internal_target": target, "npm_rule": h, "ok": not issues, "issues": issues}
    out: dict[str, Any] = {"apps": report, "all_ok": all(r["ok"] for r in report.values())}
    if npm_note:
        out["npm_note"] = npm_note
    return out

# ---------------------------------------------------------------------- upsnap tools --


async def _upsnap_headers() -> dict[str, str]:
    """Authenticate against UPSNap's PocketBase API and cache the token."""
    global _UPSNAP_TOKEN  # noqa: PLW0603
    if getattr(_upsnap_state, "token", None):
        return {"Authorization": _upsnap_state.token}
    code, payload = await request(
        "POST", UPSNAP_BASE_URL, "api/collections/_superusers/auth-with-password",
        json_body={"identity": UPSNAP_SUPERUSER_EMAIL, "password": UPSNAP_SUPERUSER_PASSWORD},
    )
    if code != 200 or not isinstance(payload, dict) or "token" not in payload:
        raise RuntimeError(f"UPSnap login failed ({code}). Check UPSNAP_SUPERUSER_EMAIL/PASSWORD env. Note: body field must be 'identity'.")
    _upsnap_state.token = payload["token"]
    return {"Authorization": payload["token"]}


class _State: token: str | None = None
_upsnap_state = _State()


@mcp.tool
async def upsnap_devices() -> list[dict[str, Any]]:
    """List UPSNap device records (hosts + NICs) with their monitoring commands."""
    headers = await _upsnap_headers()
    code, payload = await request("GET", UPSNAP_BASE_URL, "api/collections/devices/records?perPage=100&sort=-updated", headers=headers)
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    out = []
    for item in payload.get("items") or []:
        # UPSNap v5 returns each record's fields flat on the list item; older builds
        # wrapped them under a "record" key — handle both.
        rec = item if isinstance(item, dict) and ("id" in item or "name" in item) else (item.get("record") or {})
        out.append({
            "id": rec.get("id"), "name": rec.get("name"), "ip": rec.get("ip"),
            "mac": rec.get("mac"), "description": (rec.get("description") or "")[:160],
            "status": rec.get("status"),
            "ping_cmd": rec.get("ping_cmd"), "shutdown_cmd": bool(rec.get("shutdown_cmd")),
            "wake_cmd": rec.get("wake_cmd"),
        })
    return out


@mcp.tool
async def upsnap_ports() -> list[dict[str, Any]]:
    """List all monitored service ports and their current online/offline status."""
    headers = await _upsnap_headers()
    code, payload = await request("GET", UPSNAP_BASE_URL, "api/collections/ports/records?perPage=200&sort=number", headers=headers)
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    out = []
    for item in payload.get("items") or []:
        # UPSNap v5 returns each record's fields flat on the list item; older builds
        # wrapped them under a "record" key — handle both.
        rec = item if isinstance(item, dict) and ("id" in item or "name" in item) else (item.get("record") or {})
        out.append({
            "id": rec.get("id"), "name": rec.get("name"),
            "port": rec.get("number") or rec.get("port"), "status": rec.get("status"),
        })
    return out


@mcp.tool(auth=_gate(ROLE_OPERATOR))
async def upsnap_power_action(device_id: str, action: str, confirm: bool = False) -> str:
    """Trigger UPSNap's stored wake/shutdown/reboot/sleep command for a device. DESTRUCTIVE — requires mcp-operator role AND MCP_ALLOW_WRITES=1 (server-side)."""
    actions = {"wake", "shutdown", "reboot", "sleep"}
    if action not in actions:
        raise ValueError(f"action must be one of {sorted(actions)}, got '{action}'")
    blocked = require_writes(f"upsnap {action} on {device_id}")
    if blocked or not confirm:
        raise PermissionError(blocked or f"confirm=true required before running '{action}' against UPSNap device {device_id}.")
    headers = await _upsnap_headers()
    # Real UPSNap API (verified against v5 binary): GET api/upsnap/<action>/<device-id>.
    # (Earlier code posted to api/collections/devices/actions/execute-command, which
    # does not exist in UPSNap — 404/405.)
    code, payload = await request("GET", UPSNAP_BASE_URL, f"api/upsnap/{action}/{device_id}", headers=headers)
    return err(code, payload) if code >= 400 else f"{action} dispatched for device {device_id}"

# ------------------------------------------------------------------- prometheus tools --


@mcp.tool
async def promql_query(promql: str, time_iso8601: str | None = Field(default=None, description="Optional RFC3339 timestamp; defaults to now.")) -> dict[str, Any]:
    """Run an instant PromQL query against the lab Prometheus."""
    params = {"query": promql}
    if time_iso8601:
        params["time"] = time_iso8601
    code, payload = await request("GET", PROMETHEUS_BASE_URL, "api/v1/query", params=params)
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    return {"status": payload.get("status"), "data": (payload.get("data") or {}).get("result")}


@mcp.tool
async def promql_query_range(promql: str, start_iso8601: str | None = None, end_iso8601: str | None = None, step_seconds: int = Field(default=300, ge=5)) -> list[dict[str, Any]]:
    """Run a range PromQL query. Defaults to the last hour at `step` resolution."""
    import datetime as _dt

    now = _dt.datetime.now(_dt.timezone.utc)
    params = {
        "query": promql,
        "start": (start_iso8601 or (now - _dt.timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ")),
        "end": end_iso8601 or now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "step": int(step_seconds),
    }
    code, payload = await request("GET", PROMETHEUS_BASE_URL, "api/v1/query_range", params=params)
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    return (payload.get("data") or {}).get("result") or []


@mcp.tool
async def prometheus_targets() -> list[dict[str, Any]]:
    """List scrape targets and their health — quick way to see which exporters are up."""
    code, payload = await request("GET", PROMETHEUS_BASE_URL, "api/v1/targets?state=active")
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    out = []
    for t in ((payload.get("data") or {}).get("activeTargets")) or []:
        labels = t.get("labels") or {}
        out.append({
            "job": labels.get("job"), "instance": labels.get("instance"),
            "health": t.get("health"), "last_error": (t.get("lastError") or "")[:160],
        })
    return sorted(out, key=lambda r: str(r["job"]))


@mcp.tool
async def prometheus_rules() -> list[dict[str, Any]]:
    """List configured alerting/recording rules and their state."""
    code, payload = await request("GET", PROMETHEUS_BASE_URL, "api/v1/rules")
    if code != 200 or not isinstance(payload, dict):
        raise RuntimeError(err(code, payload))
    out = []
    for group in ((payload.get("data") or {}).get("groups")) or []:
        for rule in group.get("rules") or []:
            out.append({
                "group": group.get("name"), "type": rule.get("type"), "name": rule.get("name"),
                "state": rule.get("state"), "health": rule.get("health"),
                "query": (rule.get("query") or "")[:160],
            })
    return out

# -------------------------------------------------------------------------- npm tools --

_NPM_SETUP_HINT = (
    "NPM_API_TOKEN is not configured on this server. To enable NPM tools: mint an API token from the "
    f"Nginx Proxy Manager at {NPM_BASE_URL} — POST /api/tokens with {{\"identity\": \"user@example.com\", "
    "\"secret\": \"password\"}} to get a short-lived JWT, then GET /api/tokens?expiry=365d&scope=user with that "
    "JWT as `Authorization: Bearer ...` for a long-lived one (v2.15 has no tokens UI section). Then set "
    "NPM_API_TOKEN=<token> in ~/gateway-stack/.env next to MCP_AUTH_TOKEN and restart lab_mcp "
    "(docker-compose up -d --force-recreate lab_mcp)."
)


def _npm_headers() -> dict[str, str]:
    if not NPM_API_TOKEN:
        raise PermissionError(_NPM_SETUP_HINT)
    return {"Authorization": f"Bearer {NPM_API_TOKEN}"}


def _npm_list(code: int, payload: Any) -> list[dict[str, Any]]:
    """NPM v2.15 GET endpoints return a BARE JSON array — validate and hand it back."""
    if code != 200 or not isinstance(payload, list):
        raise RuntimeError(err(code, payload))
    return [x for x in payload if isinstance(x, dict)]


@mcp.tool(auth=_gate(ROLE_OPERATOR))
async def npm_hosts() -> list[dict[str, Any]]:
    """List proxy hosts (domain names + forward target) configured in Nginx Proxy Manager."""
    headers = _npm_headers()
    # NB: NPM's REST API lives under /api/... — without the prefix it falls through to the SPA.
    # As of 2026-12-22 these endpoints fail while NPM's MySQL `user` table is
    # missing its admin row (2026-12-21 control-plane wipe collateral): token
    # verification succeeds but access.js can't load the user, so every
    # authed call 500s with "User cannot be loaded for Token". See
    # docs/remote-ops-runbook.md § "NPM API outage" for diagnosis + recovery.
    code, payload = await request("GET", NPM_BASE_URL, "api/nginx/proxy-hosts/", headers=headers)
    out = []
    for h in _npm_list(code, payload):
        out.append({
            "id": h.get("id"),
            "name": " ".join(h.get("domain_names") or []) or f"host-{h.get('id')}",
            "forward_host": h.get("forward_host"),
            "forward_port": h.get("forward_port"),
            "scheme": h.get("forward_scheme"),
            "enabled": bool(h.get("enabled")),
            "has_certificate": bool(h.get("certificate_id")),
        })
    return sorted(out, key=lambda r: str(r["name"]))


@mcp.tool(auth=_gate(ROLE_OPERATOR))
async def npm_proxies() -> list[dict[str, Any]]:
    """List all proxy hosts with their location rules — the full routing table of the lab gateway."""
    headers = _npm_headers()
    # NB: NPM's REST API lives under /api/... — without the prefix it falls through to the SPA.
    # (For current outage caveats, see the note in npm_hosts.)
    code, payload = await request("GET", NPM_BASE_URL, "api/nginx/proxy-hosts/", headers=headers)
    out = []
    for p in _npm_list(code, payload):
        locations = [
            {"path": l.get("location_name"), "target_host": l.get("forward_host"),
             "port": l.get("forward_port"), "ws": bool(l.get("websockets"))}
            for l in (p.get("locations") or []) if isinstance(l, dict)
        ]
        out.append({
            "id": p.get("id"),
            "name": " ".join(p.get("domain_names") or []) or f"host-{p.get('id')}",
            "enabled": bool(p.get("enabled")),
            "has_certificate": bool(p.get("certificate_id")),
            "ssl_forced": bool(p.get("ssl_forced")),
            "http2_support": bool(p.get("http2_support")),
            "allow_websocket_upgrade": bool(p.get("allow_websocket_upgrade")),
            "locations": locations,
        })
    return sorted(out, key=lambda r: str(r["name"]))


@mcp.tool(auth=_gate(ROLE_OPERATOR))
async def npm_certificates() -> list[dict[str, Any]]:
    """List SSL certificates managed by NPM with their expiry dates."""
    headers = _npm_headers()
    # NB: NPM's REST API lives under /api/... — without the prefix it falls through to the SPA.
    code, payload = await request("GET", NPM_BASE_URL, "api/nginx/certificates/", headers=headers)
    out = []
    for c in _npm_list(code, payload):
        out.append({
            "id": c.get("id"),
            "name": c.get("nice_name") or f"cert-{c.get('id')}",
            "domains": c.get("domain_names") or [],
            "provider": c.get("provider"),
            "expires_at": c.get("expires_on"),
        })
    return sorted(out, key=lambda r: str(r["expires_at"] or ""))


@mcp.tool(auth=_gate(ROLE_OPERATOR))
async def npm_redirections() -> list[dict[str, Any]]:
    """List HTTP→HTTPS / domain redirection rules in NPM."""
    headers = _npm_headers()
    # NB: NPM's REST API lives under /api/... — without the prefix it falls through to the SPA.
    code, payload = await request("GET", NPM_BASE_URL, "api/nginx/redirection-hosts/", headers=headers)
    out = []
    for r in _npm_list(code, payload):
        target_host = r.get("target_host")
        if isinstance(target_host, dict):  # tolerate both {host,port} object and plain string shapes
            to = f"{target_host.get('host')}:{target_host.get('port')}"
        else:
            to = str(target_host) if target_host else None
        out.append({
            "id": r.get("id"),
            "name": " ".join(r.get("domain_names") or []) or f"redir-{r.get('id')}",
            "to": to,
            "type": r.get("type"),
            "enabled": bool(r.get("enabled")),
            "preserve_path": bool(r.get("preserve_path")),
        })
    return sorted(out, key=lambda r: str(r["name"]))

# ------------------------------------------------------------------------ generic tool --


@mcp.tool
async def lab_http_get(base_url: str, path: str, token_header_value: str | None = Field(default=None), header_name: str = Field(default="Authorization")) -> dict[str, Any]:
    """Escape hatch: GET any JSON endpoint on the lab LAN and return parsed body.

    Use for service APIs not covered by a dedicated tool above (e.g. MinIO admin API, MLflow, FiftyOne).
    `token_header_value` is sent verbatim as `<header_name>: <value>` — pass "Bearer x" when needed.
    Only safe to use with read-only endpoints; this server does NOT restrict which base_url you hit, so be deliberate.
    """
    headers = {header_name: token_header_value} if token_header_value else None
    code, payload = await request("GET", base_url.rstrip("/"), path.lstrip("/"), headers=headers)
    return {"status": code, "body": payload}

# ----------------------------------------------------------------------------- entry --


def _vault_token_renew_loop() -> None:
    """Daemon thread: keep the module-level VAULT_TOKEN alive via renew-self.

    Uses stdlib urllib (not the async httpx helper) so it can run on a plain
    thread without touching the event loop. Failures are logged and retried on
    the next cycle; the thread never exits on its own.
    """
    import urllib.request

    time.sleep(5)  # let the HTTP server come up first
    while True:
        try:
            req = urllib.request.Request(
                f"{VAULT_BASE_URL}/v1/auth/token/renew-self",
                data=json.dumps({"lease_duration": VAULT_TOKEN_RENEW_LEASE}).encode(),
                headers={"X-Vault-Token": VAULT_TOKEN, "Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
                info = json.loads(resp.read() or b"{}")
            auth = info.get("auth") or {}
            print(
                f"[lab-mcp] vault token renewed "
                f"(lease {auth.get('lease_duration')}s, "
                f"explicit_max {auth.get('client_token_meta', {}).get('explicit_max_ttl')}s)",
                flush=True,
            )
        except Exception as exc:  # keep the daemon alive across outages/reseals
            print(f"[lab-mcp] vault token renew failed (retrying next cycle): {exc}", flush=True)
        time.sleep(VAULT_TOKEN_RENEW_EVERY)


def main() -> None:
    host = _env("LAB_MCP_HOST", "0.0.0.0")
    port = int(_env("LAB_MCP_PORT", "9100"))
    auth_mode = "bearer" if (MCP_AUTH_TOKEN and MCP_AUTH_TOKEN != "dev-insecure-token-change-me") else "NONE (insecure!)"
    print(f"[lab-mcp-server] listening on http://{host}:{port}/mcp (auth={auth_mode}, writes={'ON' if ALLOW_WRITES else 'OFF'})")
    if VAULT_TOKEN and _env("LAB_MCP_VAULT_TOKEN_RENEW", "1") != "0":
        threading.Thread(target=_vault_token_renew_loop, name="vault-token-renew", daemon=True).start()
        print(f"[lab-mcp] vault token auto-renewal started (every {VAULT_TOKEN_RENEW_EVERY}s)", flush=True)
    mcp.run(transport="http", host=host, port=port)


if __name__ == "__main__":
    main()
