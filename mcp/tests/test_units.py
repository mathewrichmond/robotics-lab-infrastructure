"""Unit tests for pure helpers: version resolution, role tiers, static tokens,
docker log-stream decoding, error formatting, and the writes gate."""

from __future__ import annotations

import pytest

import mcp_server as m


class TestVersion:
    def test_env_override_wins(self, monkeypatch):
        monkeypatch.setenv("LAB_MCP_VERSION", "1.2.3-test")
        assert m._resolve_version() == "1.2.3-test"

    def test_package_metadata_or_fallback(self):
        # When installed (editable in CI) this returns the pyproject version;
        # from a bare source tree it must still return a usable string.
        v = m._resolve_version()
        assert isinstance(v, str) and v

    def test_module_version_matches_resolver(self):
        # conftest sets LAB_MCP_VERSION=9.9.9-test before import
        assert m.VERSION == "9.9.9-test"


class TestRoleTiers:
    def test_cumulative_admin(self):
        roles = m._role_set(m.ROLE_ADMIN)
        assert set(roles) == {m.ROLE_USER, m.ROLE_DEVELOPER, m.ROLE_OPERATOR, m.ROLE_ADMIN}

    def test_cumulative_operator(self):
        roles = m._role_set(m.ROLE_OPERATOR)
        assert set(roles) == {m.ROLE_USER, m.ROLE_DEVELOPER, m.ROLE_OPERATOR}

    def test_cumulative_developer(self):
        roles = m._role_set(m.ROLE_DEVELOPER)
        assert set(roles) == {m.ROLE_USER, m.ROLE_DEVELOPER}

    def test_developer_below_operator_in_ladder(self):
        # operator must include developer; developer must NOT include operator
        assert m.ROLE_DEVELOPER in m._role_set(m.ROLE_OPERATOR)
        assert m.ROLE_OPERATOR not in m._role_set(m.ROLE_DEVELOPER)

    def test_unknown_role_gets_base_tier_only(self):
        assert m._role_set("mcp-bogus-tier") == [m.ROLE_USER]


class TestParseStaticTokens:
    def test_dev_mode_yields_no_tokens(self, monkeypatch):
        monkeypatch.setattr(m, "MCP_AUTH_TOKEN", "dev-insecure-token-change-me")
        assert m.parse_static_tokens() == {}

    def test_empty_yields_no_tokens(self, monkeypatch):
        monkeypatch.setattr(m, "MCP_AUTH_TOKEN", "")
        assert m.parse_static_tokens() == {}

    def test_bare_token_defaults_to_static_role(self, monkeypatch):
        monkeypatch.setattr(m, "MCP_AUTH_TOKEN", "abc123token")
        monkeypatch.setattr(m, "_env", lambda name, default="": "mcp-admin" if name == "MCP_STATIC_ROLE" else default)
        out = m.parse_static_tokens()
        assert "abc123token" in out
        subject, roles = out["abc123token"]
        assert subject == "static:abc123to"
        assert set(roles) == {"mcp-user", "mcp-developer", "mcp-operator", "mcp-admin"}

    def test_explicit_role_and_multiple_entries(self, monkeypatch):
        monkeypatch.setattr(m, "MCP_AUTH_TOKEN", "tok-u=mcp-user, tok-o = mcp-operator")
        out = m.parse_static_tokens()
        assert set(out) == {"tok-u", "tok-o"}
        assert out["tok-u"][1] == [m.ROLE_USER]
        assert set(out["tok-o"][1]) == {m.ROLE_USER, m.ROLE_DEVELOPER, m.ROLE_OPERATOR}

    def test_developer_role_accepted(self, monkeypatch):
        monkeypatch.setattr(m, "MCP_AUTH_TOKEN", "tok-d=mcp-developer")
        out = m.parse_static_tokens()
        assert out["tok-d"][1] == sorted([m.ROLE_USER, m.ROLE_DEVELOPER])

    def test_typo_role_fails_closed_to_user(self, monkeypatch, capsys):
        monkeypatch.setattr(m, "MCP_AUTH_TOKEN", "tok-admn=mcp-admnin")
        out = m.parse_static_tokens()
        assert out["tok-admn"][1] == [m.ROLE_USER]
        assert "WARNING" in capsys.readouterr().out


class TestRequireWrites:
    def test_blocked_when_disabled(self, monkeypatch):
        monkeypatch.setattr(m, "ALLOW_WRITES", False)
        msg = m.require_writes("vault write secret/x")
        assert isinstance(msg, str)
        assert "REFUSED" in msg and "MCP_ALLOW_WRITES=1" in msg

    def test_allowed_when_enabled(self, monkeypatch):
        monkeypatch.setattr(m, "ALLOW_WRITES", True)
        assert m.require_writes("anything") is None


class TestErr:
    def test_dict_payload_prefers_errors_list(self):
        out = m.err(403, {"errors": ["unsafe cookie-authenticated request"]})
        assert "ERROR" in out and "403" in out and "unsafe" in out

    def test_dict_payload_message_key(self):
        out = m.err(400, {"message": "bad json"})
        assert "bad json" in out

    def test_text_payload(self):
        out = m.err(500, "Internal Server Error")
        assert "500" in out and "Internal Server Error" in out

    def test_long_payload_truncated(self):
        out = m.err(500, "x" * 5000)
        assert len(out) < 1000


DOCKER_LOG_FRAME_SIZES_HINT = m.DOCKER_LOG_FRAME_SIZES


class TestDecodeDockerStream:
    def test_empty_passthrough(self):
        assert m._decode_docker_stream("") == ""

    def test_properly_framed_stdout_stderr(self):
        from conftest import make_docker_stream

        raw = make_docker_stream([
            (1, b"first line\n"),
            (2, b"second line\n"),
            (1, b"third line\n"),
        ])
        assert m._decode_docker_stream(raw) == "first line\nsecond line\nthird line\n"

    def test_framed_preserves_control_chars_in_payload(self):
        from conftest import make_docker_stream

        # A framed payload must survive verbatim even if it contains \x00 etc.
        raw = make_docker_stream([(1, b"ok\x00bin")])
        assert m._decode_docker_stream(raw) == "ok\x00bin"

    def test_truncated_frame_falls_back_to_clean(self):
        from conftest import make_docker_stream

        raw = make_docker_stream([(1, b"tail of log")])
        # Chop mid-frame to simulate `tail` cutting a record
        truncated = raw[: len(raw) - 3]
        out = m._decode_docker_stream(truncated)
        # Fallback strips control chars but keeps whatever visible log text survives
        assert "tail of" in out
        assert "\x00" not in out

    def test_unframed_plain_text_gets_control_chars_stripped(self):
        # Some proxies return already-demultiplexed text with stray control bytes
        raw = "plain log line \x07\x08 with bell"
        out = m._decode_docker_stream(raw)
        assert "\x07" not in out and "\x08" not in out
        assert "plain log line" in out and "with bell" in out

    def test_bad_stream_type_falls_back(self):
        from conftest import make_docker_stream

        raw = make_docker_stream([(0, b"stdin should not appear")])
        out = m._decode_docker_stream(raw)
        # frame type 0 is unknown → fallback cleaning; text still readable
        assert "stdin should not appear" in out


class TestOAuthRolesFromGroups:
    def test_admin_group(self):
        roles = m._oauth_roles_from_groups(["people/users", "mcp-admins"])
        assert set(roles) == {m.ROLE_USER, m.ROLE_DEVELOPER, m.ROLE_OPERATOR, m.ROLE_ADMIN}

    def test_operator_group(self):
        roles = m._oauth_roles_from_groups(["MCP-Operators"])  # case-insensitive
        assert set(roles) == {m.ROLE_USER, m.ROLE_DEVELOPER, m.ROLE_OPERATOR}

    def test_developer_group(self):
        roles = m._oauth_roles_from_groups(["mcp-developers"])
        assert set(roles) == {m.ROLE_USER, m.ROLE_DEVELOPER}

    def test_user_group(self):
        assert m._oauth_roles_from_groups(["everyone", m.LDAP_GROUP_USER]) == [m.ROLE_USER]

    def test_developer_wins_over_user(self):
        roles = m._oauth_roles_from_groups([m.LDAP_GROUP_USER, m.LDAP_GROUP_DEVELOPER])
        assert set(roles) == {m.ROLE_USER, m.ROLE_DEVELOPER}

    def test_no_tier_group_denied(self):
        assert m._oauth_roles_from_groups(["random-group"]) is None

    def test_non_list_denied(self):
        assert m._oauth_roles_from_groups(None) is None
        assert m._oauth_roles_from_groups("mcp-admins") is None

    def test_admin_wins_over_user(self):
        roles = m._oauth_roles_from_groups([m.LDAP_GROUP_USER, m.LDAP_GROUP_ADMIN])
        assert m.ROLE_ADMIN in roles


class TestTLSKnob:
    def test_default_is_false_for_lan_http(self):
        # All lab backends are plain HTTP today; verify=False is the shipped default.
        assert m.TLS_VERIFY is False