"""Auth tests: static tokens, /login sessions, whoami, OAuth gating.

Uses a freshly-constructed LabAuthProvider per test (module-level singleton is
not reused) and starlette TestClient for the HTTP routes.
"""

from __future__ import annotations

import time

import pytest
from starlette.testclient import TestClient

import mcp_server as m


def client_for(provider: m.LabAuthProvider) -> TestClient:
    from starlette.applications import Starlette

    routes = provider.get_routes(mcp_path=None)
    app = Starlette(routes=routes)
    return TestClient(app, raise_server_exceptions=False)


class TestVerifyToken:
    @pytest.mark.asyncio
    async def test_static_token_accepted(self, auth_provider, monkeypatch):
        # OAuth introspection must never run for a known static token
        async def boom(*a, **k):
            raise AssertionError("oauth_introspect must not be called for static tokens")
        monkeypatch.setattr(m, "oauth_introspect", boom)
        info = await auth_provider.verify_token("test-static-token")
        assert info is not None
        assert info.subject == "static:test-st"
        assert m.ROLE_USER in info.claims["roles"]

    @pytest.mark.asyncio
    async def test_unknown_token_denied(self, auth_provider, monkeypatch):
        async def none_result(*a, **k):
            return None
        monkeypatch.setattr(m, "oauth_introspect", none_result)
        assert await auth_provider.verify_token("totally-unknown") is None

    @pytest.mark.asyncio
    async def test_empty_token_denied(self, auth_provider):
        assert await auth_provider.verify_token("") is None

    @pytest.mark.asyncio
    async def test_session_token_accepted_then_expired(self, auth_provider):
        auth_provider.sessions["sess-tok"] = ["alice", [m.ROLE_USER], time.time() + 60]
        info = await auth_provider.verify_token("sess-tok")
        assert info is not None and info.subject == "alice"
        assert info.claims["token_type"] == "session"

        auth_provider.sessions["sess-exp"] = ["bob", [m.ROLE_USER], time.time() - 1]
        assert await auth_provider.verify_token("sess-exp") is None
        assert "sess-exp" not in auth_provider.sessions  # evicted

    @pytest.mark.asyncio
    async def test_oauth_token_accepted(self, auth_provider, monkeypatch):
        async def fake_oauth(token):
            return ("carol", [m.ROLE_OPERATOR], None)
        monkeypatch.setattr(m, "oauth_introspect", fake_oauth)
        info = await auth_provider.verify_token("oauth-access-token")
        assert info is not None
        assert info.subject == "carol"
        assert m.ROLE_OPERATOR in info.claims["roles"]
        assert info.claims["token_type"] == "oauth2"


class TestLoginRoute:
    def test_missing_fields_400(self, auth_provider):
        r = client_for(auth_provider).post("/login", json={"username": "alice"})
        assert r.status_code == 400

    def test_invalid_json_400(self, auth_provider):
        r = client_for(auth_provider).post(
            "/login", content=b"not json", headers={"content-type": "application/json"}
        )
        assert r.status_code == 400
        assert r.json()["error"] == "invalid_json"

    def test_bad_credentials_401(self, auth_provider, monkeypatch):
        monkeypatch.setattr(m, "ldap_verify", lambda u, p: None)
        r = client_for(auth_provider).post("/login", json={"username": "alice", "password": "pw"})
        assert r.status_code == 401
        assert r.json()["error"] == "invalid_credentials"

    def test_ldap_unavailable_raises_503(self, auth_provider, monkeypatch):
        def boom(u, p):
            raise RuntimeError("ldap down")
        monkeypatch.setattr(m, "ldap_verify", boom)
        r = client_for(auth_provider).post("/login", json={"username": "alice", "password": "pw"})
        assert r.status_code == 503

    def test_successful_login_mints_session(self, auth_provider, monkeypatch):
        monkeypatch.setattr(m, "ldap_verify", lambda u, p: [m.ROLE_OPERATOR])
        r = client_for(auth_provider).post("/login", json={"username": "dave", "password": "pw"})
        assert r.status_code == 200
        body = r.json()
        assert body["subject"] == "dave"
        assert m.ROLE_OPERATOR in body["roles"]
        # The minted token must verify
        import asyncio

        token_info = asyncio.run(auth_provider.verify_token(body["token"]))
        assert token_info is not None and token_info.subject == "dave"


class TestWhoamiRoute:
    def test_missing_bearer_401(self, auth_provider):
        r = client_for(auth_provider).get("/whoami")
        assert r.status_code == 401

    def test_invalid_token_401(self, auth_provider, monkeypatch):
        async def none_result(*a, **k):
            return None
        monkeypatch.setattr(m, "oauth_introspect", none_result)
        r = client_for(auth_provider).get("/whoami", headers={"Authorization": "Bearer nope"})
        assert r.status_code == 401

    def test_static_token_ok(self, auth_provider, monkeypatch):
        async def boom(*a, **k):
            raise AssertionError("must not introspect")
        monkeypatch.setattr(m, "oauth_introspect", boom)
        r = client_for(auth_provider).get(
            "/whoami", headers={"Authorization": "Bearer test-static-token"}
        )
        assert r.status_code == 200
        body = r.json()
        assert body["subject"] == "static:test-st"
        assert body["token_type"] == "static"


class TestHealthAndMetrics:
    def test_health_unauthenticated_ok(self, auth_provider):
        r = client_for(auth_provider).get("/health")
        assert r.status_code == 200
        body = r.json()
        assert body["status"] == "ok"
        assert body["version"] == "9.9.9-test"

    def test_health_wire_format_matches_ci_probe_expectation(self, auth_provider):
        """Regression guard for the gateway-mcp-health probe coupling.

        ci/probes.yml asserts the literal substring '"status":"ok"' against the
        RAW body bytes (bash glob match in scripts/ci-postdeploy-tests.sh — no
        whitespace normalization). A pretty-printed body with a space after the
        colon false-failed every shannon promote on 2026-12-21 despite a healthy
        server. Any change to how /health serializes must keep this passing.
        """
        import pathlib

        import yaml

        r = client_for(auth_provider).get("/health")
        raw = r.text  # exact wire bytes the probe greps
        assert '"status":"ok"' in raw, (
            f"/health raw body no longer matches ci/probes.yml expect_body: {raw[:120]!r}"
        )
        # cross-check against the actual probe config, so a probes.yml edit
        # with incompatible whitespace is caught here too
        probes_path = (
            pathlib.Path(__file__).resolve().parents[2] / "ci" / "probes.yml"
        )
        probes = yaml.safe_load(probes_path.read_text())["probes"]
        expect = next(
            p["expect_body"] for p in probes if p.get("name") == "gateway-mcp-health"
        )
        assert expect != "-", "gateway-mcp-health probe lost its expect_body"
        assert expect in raw, (
            f"gateway-mcp-health expect_body {expect!r} does not match /health raw body {raw[:120]!r}"
        )

    def test_metrics_has_up_and_info(self, auth_provider):
        r = client_for(auth_provider).get("/metrics")
        assert r.status_code == 200
        text = r.text
        assert "lab_mcp_up 1" in text
        assert 'lab_mcp_info{version="9.9.9-test"} 1' in text
        assert "lab_mcp_auth_total" in text