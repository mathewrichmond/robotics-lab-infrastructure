"""Integration tests for gateway tools with a mocked backend (mcp_server.request).

Exercises the request/response shaping of every tool family: vault, portainer,
gitops, authentik, upsnap, prometheus, npm, and the generic http escape hatch.
Module-level caches (portainer JWT, endpoint id, authentik layout, upsnap token)
are reset per test to keep runs independent.
"""

from __future__ import annotations

import json
from typing import Any

import pytest

import mcp_server as m
from conftest import MockBackend, make_docker_stream


@pytest.fixture()
def backend(monkeypatch: pytest.MonkeyPatch) -> MockBackend:
    # Reset all module-level caches so tests are order-independent.
    m._portainer_jwt_cache = None
    m._local_endpoint_id = None
    m._AUTHENTIK_API = None
    m._AUTHENTIK_APPS_PATH = None
    m._upsnap_state.token = None
    # Simulate a production-ish env (writes disabled by default per-tool checks below)
    monkeypatch.setattr(m, "ALLOW_WRITES", False)
    monkeypatch.setattr(m, "PORTAINER_API_KEY", "fake-api-key")
    monkeypatch.setattr(m, "AUTHENTIK_API_TOKEN", "fake-authentik-token")
    monkeypatch.setattr(m, "NPM_API_TOKEN", "fake-npm-token")
    monkeypatch.setattr(m, "UPSNAP_SUPERUSER_EMAIL", "admin@lab")
    monkeypatch.setattr(m, "UPSNAP_SUPERUSER_PASSWORD", "pw")
    monkeypatch.setattr(m, "VAULT_TOKEN", "fake-vault-token")
    return MockBackend(monkeypatch)


# FastMCP replaces Field(...) defaults with FieldInfo objects at decoration time,
# so tests must pass plain values (or defaults) explicitly.
_DEFAULT_ENDPOINT = None


# --------------------------------------------------------------------- vault --


async def test_vault_health_shapes_dict(backend):
    backend.on("GET", "v1/sys/health", 200, {
        "initialized": True, "sealed": False, "standby": False,
        "version": "1.18.2", "ha_enabled": True,
    })
    out = await m.vault_health()
    assert isinstance(out, dict)  # regression: used to be a json.dumps string
    assert out["sealed"] is False and out["version"] == "1.18.2"


async def test_vault_health_non_dict_raises(backend):
    backend.on("GET", "v1/sys/health", 503, "vault is sealed")
    with pytest.raises(RuntimeError, match="ERROR: backend returned"):
        await m.vault_health()


async def test_vault_list_secrets(backend):
    backend.on("LIST", "metadata", 200, {"data": {"keys": ["beta", "alpha"]}})
    out = await m.vault_list_secrets("secret/")
    assert out == ["secret/alpha", "secret/beta"]


async def test_vault_list_secrets_error(backend):
    backend.on("LIST", "metadata", 403, {"errors": ["permission denied"]})
    with pytest.raises(RuntimeError, match="permission denied"):
        await m.vault_list_secrets("secret/")


async def test_vault_read_secret_data_path_fallback(backend):
    # "secret/key" is accepted; KV v2 GET 404s on that form, /data/ form works
    backend.on("GET", "v1/secret/mykey", 404, {"errors": []})
    backend.on("GET", "v1/secret/data/mykey", 200, {"data": {"data": {"k": "v"}}, "request_id": "r1"})
    out = await m.vault_read_secret("secret/mykey")
    assert out["path"] == "secret/mykey"
    assert out["data"]["data"]["k"] == "v"


async def test_vault_write_secret_requires_writes(backend):
    with pytest.raises(PermissionError, match="REFUSED"):
        await m.vault_write_secret("secret/x", '{"k": "v"}')


async def test_vault_write_secret_ok_when_enabled(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    backend.on("POST", "v1/secret/data/x", 204, {})
    out = await m.vault_write_secret("secret/x", '{"k": "v"}')
    assert out == "wrote secret at secret/x"


# ---------------------------------------------------------------- portainer --


async def test_portainer_endpoints_slim(backend):
    backend.on("GET", "api/endpoints", 200, [
        {"Id": 1, "Name": "local", "Type": 1, "Status": 1, "Options": {}},
        {"Id": 2, "Name": "edge-spark", "Type": 2, "Status": 2, "Options": {"edgeMode": True}},
    ])
    out = await m.portainer_endpoints()
    assert out[0] == {"id": 1, "name": "local", "type": 1, "status": "connected", "mode": None}
    assert out[1]["status"] == "2" and out[1]["mode"] is True


async def test_portainer_containers_slim(backend):
    backend.on("GET", "containers/json", 200, [
        {"Id": 42, "Names": ["/lab_mcp"], "Image": "lab-mcp-server:v2", "State": "running", "Status": "Up 2 days"},
    ])
    out = await m.portainer_containers(endpoint_id=7)
    assert out == [{"id": "42", "names": "lab_mcp", "image": "lab-mcp-server:v2",
                    "state": "running", "status": "Up 2 days"}]


async def test_portainer_logs_decode_docker_stream(backend):
    framed = make_docker_stream([(1, b"starting up\n"), (2, b"warn: thing\n")])
    backend.on("GET", "logs", 200, framed)
    out = await m.portainer_container_logs("abc123", tail_lines=80, endpoint_id=7)
    assert out == "starting up\nwarn: thing\n"
    assert "\x00" not in out


async def test_portainer_action_requires_confirm(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    with pytest.raises(PermissionError, match="confirm=true"):
        await m.portainer_container_action("abc", "restart", confirm=False, endpoint_id=_DEFAULT_ENDPOINT)


async def test_portainer_action_requires_writes_flag(backend):
    with pytest.raises(PermissionError, match="REFUSED"):
        await m.portainer_container_action("abc", "restart", confirm=True, endpoint_id=_DEFAULT_ENDPOINT)


# ------------------------------------------------------------------- gitops --


async def test_gitops_sources_slim(backend):
    backend.on("GET", "api/gitops/sources", 200, [
        {"id": 1, "name": "lab-infra", "url": "https://github.com/x/y.git", "status": "healthy",
         "lastSync": "2026-02-14T00:00:00Z", "interval": 60, "usedBy": 3,
         "connection": {"authentication": {"token": "SECRET"}}},
    ])
    out = await m.gitops_sources()
    assert out[0]["name"] == "lab-infra"
    assert "connection" not in out[0]  # no secrets surfaced


async def test_gitops_workflow_slim_filters_nested_status(backend):
    # Portainer shapes: status={"source":{"status":...},"artifact":{...},"target":{...}}
    backend.on("GET", "api/gitops/workflows/5", 200, {
        "id": 5, "name": "shannon-stack",
        "status": {"source": {"status": "ok"}, "artifact": {"status": "ok"}, "target": {"status": "ok"}},
        "creationDate": "2026-01-01", "lastSyncDate": "2026-02-14",
        "artifacts": [{
            "id": 11, "type": "compose", "name": "shannon", "platform": "unix",
            "status": {"source": {"status": "ok"}, "target": {"status": "ok"}, "blob": {"internal": 1}},
            "target": {"endpointId": 1}, "lastSyncDate": "2026-02-14",
            "files": [{"path": "hosts/shannon/docker-compose.yml", "ref": "abc123def456",
                       "hash": "deadbeefcafe1234", "refStatus": "ok", "pathStatus": "ok"}],
        }],
    })
    out = await m.gitops_workflow(5)
    assert out["status"] == {"source": "ok", "artifact": "ok", "target": "ok"}
    art = out["artifacts"][0]
    # dict-valued status layers flatten to their inner status; dict-without-status → None
    assert art["status"] == {"source": "ok", "target": "ok", "blob": None}
    assert art["targetEndpointId"] == 1
    assert art["files"][0]["hash"] == "deadbeefcafe"  # truncated to 12


# --------------------------------------------------------------- authentik --


async def test_authentik_users(backend):
    backend.on("GET", "api/v3/core/users/?limit=1", 200, {"results": []})
    backend.on("GET", "core/users/", 200, {"results": [
        {"pk": "u1", "username": "alice", "name": "Alice", "email": "a@lab", "is_active": True},
    ]})
    out = await m.authentik_users(limit=50)
    assert out == [{"pk": "u1", "username": "alice", "name": "Alice", "email": "a@lab", "is_active": True}]


async def test_authentik_legacy_fallback(backend):
    backend.on("GET", "api/v3/core/users/?limit=1", 404, {"error": "not found"})
    backend.on("GET", "if/v2/users/", 200, {"results": [
        {"pk": "u1", "username": "bob", "name": None, "email": None, "is_active": False},
    ]})
    out = await m.authentik_users(limit=50)
    assert out[0]["username"] == "bob"


# ----------------------------------------------------------------- sso_status --


def _sso_backend(backend: MockBackend, *, external_host=None, outpost_set=None,
                 npm_hosts=None, oidc_redirect_uris=None):
    """Wire an SSO-catalog-shaped mock: v3 applications endpoint, one proxy
    provider per app, one oauth2 provider, NPM.

    The MockBackend returns the FIRST registered matching route, so the
    ?limit=100 list route must be registered BEFORE the ?limit=1 probe
    route whose substring it contains (otherwise the probe swallows the
    list call). Catalog: portainer/upsnap/vault = native-OIDC mode (checked
    against oauth2 providers), dockge/prometheus = proxy mode (checked
    against proxy providers). Pass external_host/outpost_set to override the
    proxy providers (for the misconfig test).
    """
    apps = [
        {"pk": 1, "slug": "portainer-oidc", "name": "Portainer OIDC", "provider": 59},
        {"pk": 2, "slug": "dockge", "name": "Dockge", "provider": 46},
        {"pk": 3, "slug": "prometheus", "name": "Prometheus", "provider": 47},
        {"pk": 4, "slug": "upsnap-oidc", "name": "Upsnap OIDC", "provider": 57},
        {"pk": 5, "slug": "vault-oidc", "name": "Vault OIDC", "provider": 55},
        # netdata's provider pk is 60 (live authentik value; not sequential)
        {"pk": 6, "slug": "netdata", "name": "Netdata", "provider": 60},
    ]
    domains = {
        "portainer": "portainer.robotics-lab.org",
        "dockge": "dockge.robotics-lab.org",
        "prometheus": "prometheus.robotics-lab.org",
        "upsnap": "upsnap.robotics-lab.org",
        "vault": "vault.robotics-lab.org",
        "netdata": "netdata.robotics-lab.org",
    }
    oidc_uris = oidc_redirect_uris if oidc_redirect_uris is not None else {
        "portainer": ["https://portainer.robotics-lab.org"],
        "upsnap": ["https://upsnap.robotics-lab.org/api/oauth2-redirect"],
        "vault": ["https://vault.robotics-lab.org/v1/auth/oidc/oidc/callback"],
    }
    oauth_providers = [
        {"pk": 59, "name": "Portainer OIDC", "assigned_application_slug": "portainer-oidc",
         "client_id": "client-59", "redirect_uris": oidc_uris.get("portainer", [])},
        {"pk": 57, "name": "Upsnap OIDC", "assigned_application_slug": "upsnap-oidc",
         "client_id": "client-57", "redirect_uris": oidc_uris.get("upsnap", [])},
        {"pk": 55, "name": "Vault OIDC", "assigned_application_slug": "vault-oidc",
         "client_id": "client-55", "redirect_uris": oidc_uris.get("vault", [])},
    ]
    proxy_slugs = ("dockge", "prometheus", "netdata")
    proxy_pks = {"dockge": 46, "prometheus": 47, "netdata": 60}
    proxy_providers = []
    proxy_details = []
    for slug in proxy_slugs:
        i = proxy_pks[slug]
        host = external_host if external_host else f"https://{domains[slug]}"
        outposts = outpost_set if outpost_set is not None else [m._SSO_OUTPOST_NAME]
        proxy_providers.append({"pk": i, "name": f"{slug.title()} Proxy", "external_host": host,
                                "outpost_set": outposts})
        proxy_details.append({"pk": i, "name": f"{slug.title()} Proxy", "external_host": host,
                              "assigned_application_slug": slug, "outpost_set": outposts})
    # Route ordering matters (MockBackend is first-match-wins over a dict):
    # register the more specific ?limit=1 probe routes BEFORE the ?limit=100
    # list routes whose substrings they contain.
    backend.on("GET", "api/v3/core/users/?limit=1", 200, {"results": []})
    # 404 on the roots probe drives fallback to core/applications
    backend.on("GET", "api/v3/roots/partner/application/?limit=1", 404, "no such endpoint")
    # Detail routes FIRST: "providers/proxy/60/" is a substring of the list
    # URL "providers/proxy/?limit=100" too, so specific-before-general matters.
    for d in sorted(proxy_details, key=lambda d: str(d["pk"])):
        backend.on("GET", f"providers/proxy/{d['pk']}/", 200, d)
    backend.on("GET", "providers/proxy/", 200, {"results": proxy_providers})
    backend.on("GET", "api/v3/core/applications/?limit=100", 200, {"results": apps})
    backend.on("GET", "providers/oauth2/?limit=100", 200, {"results": oauth_providers})
    backend.on("GET", "api/nginx/proxy-hosts", 200, npm_hosts if npm_hosts is not None else [
        {"id": 1, "domain_names": ["portainer.robotics-lab.org"], "forward_host": "192.168.0.15",
         "forward_port": 9443, "forward_scheme": "https"},
        {"id": 2, "domain_names": ["dockge.robotics-lab.org"], "forward_host": "192.168.0.15",
         "forward_port": 9302, "forward_scheme": "http"},
        {"id": 3, "domain_names": ["prometheus.robotics-lab.org"], "forward_host": "192.168.0.15",
         "forward_port": 9302, "forward_scheme": "http"},
        {"id": 9, "domain_names": ["upsnap.robotics-lab.org"], "forward_host": "192.168.0.15",
         "forward_port": 8090, "forward_scheme": "http"},
        {"id": 10, "domain_names": ["vault.robotics-lab.org"], "forward_host": "192.168.0.15",
         "forward_port": 8200, "forward_scheme": "http"},
        {"id": 12, "domain_names": ["netdata.robotics-lab.org"], "forward_host": "192.168.0.15",
         "forward_port": 9302, "forward_scheme": "http"},
    ])


async def test_sso_status_all_ok(backend):
    _sso_backend(backend)
    # FastMCP hands FieldInfo objects through for defaults; tests pass values explicitly
    out = await m.sso_status(app="")
    assert out["all_ok"] is True
    assert set(out["apps"]) == {"portainer", "dockge", "prometheus", "upsnap", "vault", "netdata"}
    assert out["apps"]["portainer"]["mode"] == "oidc"
    assert out["apps"]["dockge"]["mode"] == "proxy"
    assert out["apps"]["netdata"]["mode"] == "proxy"


async def test_sso_status_flags_bad_proxy_config(backend):
    _sso_backend(
        backend,
        # external_host overrides the shared proxy-provider host for BOTH proxy
        # apps; a trailing slash on dockge's must normalize away without a flag
        external_host="https://dockge.robotics-lab.org/",
        outpost_set=[],
        npm_hosts=[
            {"id": 1, "domain_names": ["portainer.robotics-lab.org"], "forward_host": "192.168.0.15",
             "forward_port": 9443, "forward_scheme": "https"},
            {"id": 2, "domain_names": ["dockge.robotics-lab.org"], "forward_host": "192.168.0.15",
             "forward_port": 5001, "forward_scheme": "http"},
            {"id": 3, "domain_names": ["prometheus.robotics-lab.org"], "forward_host": "192.168.0.15",
             "forward_port": 9302, "forward_scheme": "http"},
            {"id": 9, "domain_names": ["upsnap.robotics-lab.org"], "forward_host": "192.168.0.15",
             "forward_port": 8090, "forward_scheme": "http"},
            {"id": 10, "domain_names": ["vault.robotics-lab.org"], "forward_host": "192.168.0.15",
             "forward_port": 8200, "forward_scheme": "http"},
            {"id": 12, "domain_names": ["netdata.robotics-lab.org"], "forward_host": "192.168.0.15",
             "forward_port": 9302, "forward_scheme": "http"},
        ],
    )
    out = await m.sso_status(app="dockge")
    assert out["all_ok"] is False
    issues = out["apps"]["dockge"]["issues"]
    # trailing-slash external_host must normalize, not false-fail
    assert not any("external_host" in i for i in issues)
    assert any("not bound to a proxy outpost" in i for i in issues)
    assert any("reroute pending" in i for i in issues)


async def test_sso_status_flags_bad_oidc_redirect(backend):
    # oauth2 provider with no redirect URI for the app's domain
    _sso_backend(backend, oidc_redirect_uris={
        "portainer": ["https://portainer.robotics-lab.org"],
        "upsnap": [],
        "vault": ["https://vault.robotics-lab.org/v1/auth/oidc/oidc/callback"],
    })
    out = await m.sso_status(app="upsnap")
    assert out["all_ok"] is False
    issues = out["apps"]["upsnap"]["issues"]
    assert any("redirect URI" in i for i in issues)


async def test_sso_status_missing_app_and_npm_rule(backend):
    # empty authentik directory + no NPM rules: every catalog app reports both gaps
    backend.on("GET", "api/v3/core/users/?limit=1", 200, {"results": []})
    backend.on("GET", "api/v3/roots/partner/application/?limit=1", 404, "no such endpoint")
    backend.on("GET", "api/v3/core/applications/?limit=100", 200, {"results": []})
    backend.on("GET", "providers/proxy/", 200, {"results": []})
    backend.on("GET", "providers/oauth2/?limit=100", 200, {"results": []})
    backend.on("GET", "api/nginx/proxy-hosts", 200, [])
    out = await m.sso_status(app="")
    for slug in ("portainer", "dockge", "prometheus", "upsnap", "vault", "netdata"):
        issues = out["apps"][slug]["issues"]
        assert any("no authentik application" in i for i in issues), slug
        assert any("no NPM proxy host" in i for i in issues), slug
    assert out["all_ok"] is False


async def test_sso_status_npm_skipped_without_token(backend, monkeypatch):
    monkeypatch.setattr(m, "NPM_API_TOKEN", "")
    _sso_backend(backend)
    out = await m.sso_status(app="portainer")
    # NPM cross-check degrades to a note instead of failing the whole report
    assert "npm_note" in out
    assert all("NPM" not in i for i in out["apps"]["portainer"]["issues"])
    assert out["apps"]["portainer"]["ok"] is True


async def test_sso_status_unknown_slug_raises(backend):
    # Guard runs before any backend calls — no mock wiring needed
    with pytest.raises(RuntimeError, match="unknown app slug"):
        await m.sso_status(app="grafana")


# ------------------------------------------------------------------- upsnap --


async def test_upsnap_devices_flat_records(backend):
    backend.on("POST", "auth-with-password", 200, {"token": "upsnap-jwt"})
    backend.on("GET", "devices/records", 200, {"items": [
        {"id": "d1", "name": "shannon", "ip": "192.168.0.10", "mac": "aa:bb", "status": "up",
         "ping_cmd": "ping x", "shutdown_cmd": "cmd", "wake_cmd": "cmd2", "description": "gateway"},
    ]})
    out = await m.upsnap_devices()
    assert out[0]["name"] == "shannon" and out[0]["shutdown_cmd"] is True


async def test_upsnap_power_requires_confirm_and_writes(backend):
    with pytest.raises(PermissionError, match="REFUSED"):
        await m.upsnap_power_action("d1", "shutdown", confirm=True)


async def test_upsnap_power_rejects_unknown_action(backend):
    with pytest.raises(ValueError, match="action must be one of"):
        await m.upsnap_power_action("d1", "explode", confirm=True)


async def test_upsnap_power_uses_upsnap_api_route(backend, monkeypatch):
    # Real UPSNap API: GET api/upsnap/<action>/<device-id> (not a PocketBase action)
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    backend.on("POST", "auth-with-password", 200, {"token": "upsnap-jwt"})
    backend.on("GET", "api/upsnap/wake/", 200, {"id": "d1", "name": "spark"})
    out = await m.upsnap_power_action("d1", "wake", confirm=True)
    assert out == "wake dispatched for device d1"
    method, _, path = backend.calls[-1]
    assert method == "GET" and path == "api/upsnap/wake/d1"


# -------------------------------------------------------------- prometheus --


async def test_promql_query(backend):
    backend.on("GET", "api/v1/query", 200, {
        "status": "success",
        "data": {"resultType": "vector", "result": [{"metric": {"job": "x"}, "value": [1, "2"]}]},
    })
    out = await m.promql_query("up")
    assert out["status"] == "success" and len(out["data"]) == 1


async def test_prometheus_targets_sorted(backend):
    backend.on("GET", "api/v1/targets", 200, {"data": {"activeTargets": [
        {"labels": {"job": "zzz", "instance": "h1"}, "health": "up", "lastError": ""},
        {"labels": {"job": "aaa", "instance": "h2"}, "health": "down", "lastError": "refused"},
    ]}})
    out = await m.prometheus_targets()
    assert [t["job"] for t in out] == ["aaa", "zzz"]
    assert out[0]["last_error"] == "refused"


# ---------------------------------------------------------------------- npm --


async def test_npm_hosts_slim(backend):
    backend.on("GET", "proxy-hosts", 200, [
        {"id": 1, "domain_names": ["vault.lab"], "forward_host": "shannon.local", "forward_port": 8200,
         "forward_scheme": "http", "enabled": 1, "certificate_id": 5},
    ])
    out = await m.npm_hosts()
    assert out[0] == {"id": 1, "name": "vault.lab", "forward_host": "shannon.local",
                      "forward_port": 8200, "scheme": "http", "enabled": True, "has_certificate": True}


async def test_npm_redirections_tolerates_object_target(backend):
    backend.on("GET", "redirection-hosts", 200, [
        {"id": 1, "domain_names": ["old.lab"], "target_host": {"host": "new.lab", "port": 443},
         "type": 0, "enabled": True, "preserve_path": False},
    ])
    out = await m.npm_redirections()
    assert out[0]["to"] == "new.lab:443"


async def test_npm_bad_payload_raises(backend):
    backend.on("GET", "proxy-hosts", 401, {"error": "Unauthorized"})
    with pytest.raises(RuntimeError, match="ERROR"):
        await m.npm_hosts()


# -------------------------------------------------------------- http hatch --


async def test_lab_http_get(backend):
    backend.on("GET", "api/whatever", 200, {"hello": "world"})
    out = await m.lab_http_get("http://shannon.local:8200/", "api/whatever")
    assert out == {"status": 200, "body": {"hello": "world"}}


# ------------------------------------------------------------------- deploy --


async def test_deploy_promote_requires_confirm(backend):
    monkey = pytest.MonkeyPatch()
    monkey.setattr(m, "ALLOW_WRITES", True)
    with pytest.raises(PermissionError, match="confirm=true"):
        await m.deploy_promote("spark", confirm=False)
    monkey.undo()


async def test_deploy_promote_requires_writes_flag(backend):
    with pytest.raises(PermissionError, match="REFUSED"):
        await m.deploy_promote("spark", confirm=True)


async def test_deploy_promote_validates_node(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    with pytest.raises(ValueError, match="unknown node"):
        await m.deploy_promote("gateway", confirm=True)


async def test_deploy_promote_validates_sha(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    with pytest.raises(ValueError, match="40-char"):
        await m.deploy_promote("spark", "deadbeef", confirm=True)


# FastMCP Field(...) defaults arrive as FieldInfo objects when the tool is invoked with
# plain values; the tool itself expects a str, so tests pass "" explicitly.
async def test_deploy_promote_requires_token(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "")
    with pytest.raises(RuntimeError, match="MCP_GITHUB_DEPLOY_TOKEN"):
        await m.deploy_promote("spark", "", confirm=True)


async def test_deploy_promote_dispatches(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    backend.on("POST", "dispatches", 204, "")  # GitHub dispatch API: 204 No Content on success
    out = await m.deploy_promote("spark", "", confirm=True)
    assert "dispatched" in out and "node=spark" in out
    method, base, path = backend.calls[-1]
    assert method == "POST"
    assert (base + "/" + path.lstrip("/")) == (
        m.GITHUB_API_BASE + f"/repos/{m.GITHUB_DISPATCH_REPO}/actions/workflows/{m.GITHUB_DISPATCH_WORKFLOW}/dispatches"
    )


async def test_deploy_promote_shannon_warns_fleet_last(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    backend.on("POST", "dispatches", 204, "")
    out = await m.deploy_promote("shannon", "", confirm=True)
    assert "last deploy target" in out


async def test_deploy_promote_dispatch_error_surfaced(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    backend.on("POST", "dispatches", 422, {"message": "Workflow not found"})
    out = await m.deploy_promote("spark", "", confirm=True)
    assert "422" in out


# --------------------------------------------------------- release deploys --


async def test_deploy_release_requires_confirm(backend):
    monkey = pytest.MonkeyPatch()
    monkey.setattr(m, "ALLOW_WRITES", True)
    with pytest.raises(PermissionError, match="confirm=true"):
        await m.deploy_release("v0.2.0", "all", confirm=False)
    monkey.undo()


async def test_deploy_release_rejects_bad_tag(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    with pytest.raises(ValueError, match="release tag"):
        await m.deploy_release("0.2.0", "all", confirm=True)


async def test_deploy_release_rejects_bad_scope(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    with pytest.raises(ValueError, match="unknown scope"):
        await m.deploy_release("v0.2.0", "gateway", confirm=True)


async def test_deploy_release_dispatches_fleet(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    backend.on("POST", "dispatches", 204, "")
    out = await m.deploy_release("v0.2.0", "all", confirm=True)
    assert "v0.2.0" in out and "scope=all" in out
    method, base, path = backend.calls[-1]
    assert method == "POST"
    assert (base + "/" + path.lstrip("/")) == (
        m.GITHUB_API_BASE + f"/repos/{m.GITHUB_DISPATCH_REPO}/actions/workflows/{m.GITHUB_RELEASE_DEPLOY_WORKFLOW}/dispatches"
    )

# ------------------------------------------------------------ mgmt converge --


async def test_mgmt_converge_requires_confirm(backend):
    monkey = pytest.MonkeyPatch()
    monkey.setattr(m, "ALLOW_WRITES", True)
    with pytest.raises(PermissionError, match="confirm=true"):
        await m.mgmt_converge("spark", "", False, confirm=False)
    monkey.undo()


async def test_mgmt_converge_requires_writes_flag(backend):
    with pytest.raises(PermissionError, match="REFUSED"):
        await m.mgmt_converge("spark", "", False, confirm=True)


async def test_mgmt_converge_validates_node(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    with pytest.raises(ValueError, match="unknown node"):
        await m.mgmt_converge("gateway", "", False, confirm=True)


async def test_mgmt_converge_rejects_unknown_tag(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    with pytest.raises(ValueError, match="unknown tag"):
        await m.mgmt_converge("spark", "destroy everything", False, confirm=True)


async def test_mgmt_converge_requires_token(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "")
    with pytest.raises(RuntimeError, match="MCP_GITHUB_DEPLOY_TOKEN"):
        await m.mgmt_converge("spark", "", False, confirm=True)


async def test_mgmt_converge_dispatches(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    backend.on("POST", "dispatches", 204, "")  # GitHub dispatch API: 204 No Content on success
    out = await m.mgmt_converge("spark", "access stack", False, confirm=True)
    assert "dispatched" in out and "node=spark" in out and "tags=access stack" in out
    method, base, path = backend.calls[-1]
    assert method == "POST"
    assert (base + "/" + path.lstrip("/")) == (
        m.GITHUB_API_BASE + f"/repos/{m.GITHUB_DISPATCH_REPO}/actions/workflows/{m.GITHUB_MGMT_CONVERGE_WORKFLOW}/dispatches"
    )


async def test_mgmt_converge_fermi_notes_ipv4_path(backend, monkeypatch):
    monkeypatch.setattr(m, "ALLOW_WRITES", True)
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")
    backend.on("POST", "dispatches", 204, "")
    out = await m.mgmt_converge("fermi", "", True, confirm=True)
    assert "IPv4" in out


# ------------------------------------------------------ deploy group status --


def _stub_token(subject: str, roles: list[str]):
    """Stand-in for the FastMCP access token object deploy_group_status reads."""
    return type("StubToken", (), {
        "subject": subject,
        "claims": {"roles": roles},
        "client_id": "stub-client",
        "expires_at": None,
    })()


async def test_deploy_group_status_no_token(backend, monkeypatch):
    import fastmcp.server.dependencies as fdeps
    monkeypatch.setattr(fdeps, "get_access_token", lambda: None)
    out = await m.deploy_group_status()
    assert out == {"subject": None, "roles": [], "note": "no access token in context."}


async def test_deploy_group_status_no_deploy_token_cannot_dispatch(backend, monkeypatch):
    import fastmcp.server.dependencies as fdeps
    monkeypatch.setattr(fdeps, "get_access_token", lambda: _stub_token("matr", []))
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "")

    async def _no_groups(username):
        assert username == "matr"
        return []

    monkeypatch.setattr(m, "_authentik_groups_for", _no_groups)
    out = await m.deploy_group_status()
    assert out["subject"] == "matr"
    assert out["gates"]["mcp_promote"]["required_tier"] == m.ROLE_DEVELOPER
    assert out["gates"]["mcp_mgmt_converge"]["required_tier"] == m.ROLE_OPERATOR
    assert out["github_deploy_group"]["verifiable"] is False
    assert out["can_dispatch"] is False


async def test_deploy_group_status_member_can_dispatch(backend, monkeypatch):
    import base64
    import fastmcp.server.dependencies as fdeps
    monkeypatch.setattr(fdeps, "get_access_token", lambda: _stub_token("matr", []))
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")

    async def _groups(username):
        return [m.LDAP_GROUP_DEVELOPER]

    monkeypatch.setattr(m, "_authentik_groups_for", _groups)
    members = "# comment\nmatr\nmathewrichmond\n"
    backend.on("GET", "deploy-group.txt", 200, {"content": base64.b64encode(members.encode()).decode()})
    out = await m.deploy_group_status()
    assert out["authentik_groups"] == [m.LDAP_GROUP_DEVELOPER]
    assert out["gates"]["mcp_promote"]["granted"] is True
    assert out["gates"]["mcp_mgmt_converge"]["granted"] is False
    assert out["github_deploy_group"]["verifiable"] is True
    assert out["github_deploy_group"]["members"] == ["mathewrichmond", "matr"]
    assert out["github_deploy_group"]["actor_in_group"] is True
    assert out["can_dispatch"] is True
    method, base, path = backend.calls[-1]
    assert method == "GET"
    assert (base + "/" + path.lstrip("/")) == (
        m.GITHUB_API_BASE + f"/repos/{m.GITHUB_DISPATCH_REPO}/contents/{m.DEPLOY_GROUP_ALLOWLIST_PATH}"
    )


async def test_deploy_group_status_non_member_refused_by_github_gate(backend, monkeypatch):
    import base64
    import fastmcp.server.dependencies as fdeps
    monkeypatch.setattr(fdeps, "get_access_token", lambda: _stub_token("stranger", []))
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")

    async def _groups(username):
        return [m.LDAP_GROUP_DEVELOPER]  # MCP tier granted, but not in the deploy group

    monkeypatch.setattr(m, "_authentik_groups_for", _groups)
    backend.on("GET", "deploy-group.txt", 200, {
        "content": base64.b64encode(b"matr\n").decode(),
    })
    out = await m.deploy_group_status()
    assert out["gates"]["mcp_promote"]["granted"] is True
    assert out["github_deploy_group"]["actor_in_group"] is False
    assert out["can_dispatch"] is False


async def test_deploy_group_status_github_error_unverifiable(backend, monkeypatch):
    import fastmcp.server.dependencies as fdeps
    monkeypatch.setattr(fdeps, "get_access_token", lambda: _stub_token("matr", [m.ROLE_DEVELOPER]))
    monkeypatch.setattr(m, "MCP_GITHUB_DEPLOY_TOKEN", "fake-pat")

    async def _no_groups(username):
        return None  # live authentik lookup unavailable

    monkeypatch.setattr(m, "_authentik_groups_for", _no_groups)
    backend.on("GET", "deploy-group.txt", 404, {"message": "Not Found"})
    out = await m.deploy_group_status()
    # Token claims still grant the tier when the live lookup is unavailable.
    assert out["gates"]["mcp_promote"]["granted"] is True
    assert out["gates"]["mcp_promote"]["required_tier"] == m.ROLE_DEVELOPER
    assert "authentik_groups_note" in out
    assert out["github_deploy_group"]["verifiable"] is False
    assert "404" in out["github_deploy_group"]["detail"]
    assert out["can_dispatch"] is False


def test_deploy_gated_tools_use_expected_tiers():
    """mgmt_converge was raised to operator tier (2027-01); deploy_release stays
    developer. Assert via source so a silent tier change fails CI."""
    import inspect
    src = inspect.getsource(m.mgmt_converge.fn if hasattr(m.mgmt_converge, "fn") else m.mgmt_converge)
    assert "_gate(ROLE_OPERATOR)" in src or "ROLE_OPERATOR" in src
    # The gate wiring lives on the decorator line above the function; check the
    # module source for the decorator placement instead of relying on FastMCP
    # internals.
    mod_src = inspect.getsource(m)
    assert "@mcp.tool(auth=_gate(ROLE_OPERATOR))\nasync def mgmt_converge" in mod_src
    assert "@mcp.tool(auth=_gate(ROLE_DEVELOPER))\nasync def deploy_release" in mod_src
    assert "@mcp.tool(auth=_gate(ROLE_USER))\nasync def deploy_group_status" in mod_src
