"""Docker HEALTHCHECK helper for lab-mcp-server.

Any HTTP response (2xx, 401, 406, ...) proves the server is up and answering —
that's what we care about here; auth semantics are exercised by real clients.
Only connection errors / timeouts count as unhealthy.
"""
import sys
import urllib.request


def main() -> int:
    try:
        urllib.request.urlopen("http://127.0.0.1:9100/mcp", timeout=4)
        return 0
    except Exception as e:  # noqa: BLE001 - any non-HTTP failure = down
        code = getattr(e, "code", None)
        if isinstance(code, int):  # got an HTTP response → server is alive
            return 0
        print(f"healthcheck failed: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
