"""Shared fixtures for the lab-mcp-server test suite.

The server module reads its configuration from environment variables AT IMPORT
TIME, so tests must set env before the first import of `mcp_server` and share
one module instance across the whole run (module-level caches like the auth
provider and the oauth cache are intentionally singleton-ish).
"""

from __future__ import annotations

import os
import sys
from typing import Any

import pytest

os.environ.setdefault("LAB_MCP_VERSION", "9.9.9-test")
os.environ.setdefault("LAB_MCP_SESSION_TTL", "3600")
# Make helper imports work when pytest is invoked from the repo root
# (`python -m pytest mcp/tests`) as well as from inside mcp/.
sys.path.insert(0, os.path.dirname(__file__))

import mcp_server  # noqa: E402  (env must be set before import)


@pytest.fixture()
def auth_provider():
    """A freshly-built LabAuthProvider with a known static token."""
    provider = mcp_server.LabAuthProvider()
    provider.static_tokens = {
        "test-static-token": ("static:test-st", [mcp_server.ROLE_USER]),
    }
    return provider


def make_docker_stream(chunks: list[tuple[int, bytes]]) -> str:
    """Encode (stream_type, payload) chunks the way the Docker engine API does:
    8-byte header = [type, 0,0,0, len(4 bytes BE)] followed by payload bytes.
    Returned as a latin-1 str like httpx would hand back from resp.text."""
    out = bytearray()
    for stream_type, payload in chunks:
        out.append(stream_type)
        out.extend(b"\x00\x00\x00")
        out.extend(len(payload).to_bytes(4, "big"))
        out.extend(payload)
    return out.decode("latin-1")


class MockBackend:
    """Route-table mock for mcp_server.request().

    Register handlers as backend.on(method, url_substring, code, payload).
    First matching substring wins; unmatched calls raise (tests should be explicit).
    """

    def __init__(self, monkeypatch: pytest.MonkeyPatch):
        self.routes: dict[tuple[str, str], tuple[int, Any]] = {}
        self.calls: list[tuple[str, str, str]] = []
        monkeypatch.setattr(mcp_server, "request", self._fake_request)

    def on(self, method: str, url_substring: str, code: int, payload: Any) -> None:
        self.routes[(method.upper(), url_substring)] = (code, payload)

    async def _fake_request(self, method, base_url, path, *, headers=None, json_body=None, params=None):
        self.calls.append((method.upper(), base_url, path))
        # Match against the full URL the real httpx client would build, so a caller
        # passing a prefixed base (e.g. https://api.github.com) still routes on path.
        full_url = base_url.rstrip("/") + "/" + path.lstrip("/")
        for (m, sub), resp in self.routes.items():
            if m == method.upper() and (sub in path or sub in full_url):
                return resp
        raise AssertionError(f"unexpected request {method} {full_url}")