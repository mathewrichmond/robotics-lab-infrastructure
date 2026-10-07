#!/usr/bin/env python3
"""One-shot registry push, run inside a throwaway container on fermi.

Talks to the local docker daemon over the Unix socket (http.client over
AF_UNIX — no docker CLI needed in the container). For each (local image,
registry target): tag the local image, then push it to the gateway lab
registry (192.168.0.15:5000, HTTP — the node daemon must have
insecure-registries configured).

Run via the Portainer edge API (one-shot container, image=fermi-mlflow):
  HostConfig.Binds = [
    "/home/LabAdmin/registry-push.py:/t.py:ro",
    "/var/run/docker.sock:/var/run/docker.sock"]
  Entrypoint = ["python3", "/t.py"], Cmd = []
Expect final log line: "ALL PUSHS DONE".
"""
import http.client
import json
import socket
import struct
import urllib.parse

SOCK = "/var/run/docker.sock"
REG = "192.168.0.15:5000"

# (local image on fermi, registry target name, tag)
PAIRS = [
    ("quay.io/minio/minio:latest", "lab/minio", "latest"),
    ("fermi-mlflow:latest", "lab/fermi-mlflow", "latest"),
    ("fermi-model-dispatcher:latest", "lab/fermi-model-dispatcher", "latest"),
    # Docker Hub images mirrored into the lab registry: fermi's egress IP has
    # exhausted Docker Hub's UNAUTHENTICATED pull quota (100/6h), and every
    # GitOps redeploy force-pulls every ref — so the stack's Hub refs must be
    # LAN-served too, or deploys fail with `toomanyrequests`. Pushed from
    # fermi's LOCAL image store (the same images the old project ran on) —
    # no Hub pull involved. Original tags are preserved as the registry tags.
    ("postgres:16-alpine", "lab/postgres", "16-alpine"),
    ("dpage/pgadmin4:latest", "lab/pgadmin4", "latest"),
    ("mariadb:10.11", "lab/mariadb", "10.11"),
    ("netdata/netdata:v2.0.3", "lab/netdata", "v2.0.3"),
]


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("docker")

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(SOCK)


def call(method, path):
    c = UnixHTTP()
    try:
        c.request(method, path)
        r = c.getresponse()
        return r.status, r.read()
    finally:
        c.close()


FATAL = (
    "server gave HTTP response to HTTPS client",  # insecure-registries not set
    "access to the requested resource is not authorized",
    "unauthorized",
    "denied: requested access to the resource is denied",
    "toomanyrequests",
)


def stream_error(data):
    """Scan a push stream body for known-fatal registry errors. A push can
    fail even though the HTTP call returned 200 — the daemon streams the
    registry's error inside the body. We match ONLY on fatal substrings, not
    on the 8-byte-muxed progress frames (fragile to demux and full of benign
    status objects), so a multi-layer push can no longer trip a false error."""
    text = data.decode(errors="replace")
    return "; ".join(m for m in FATAL if m in text) or None


q = urllib.parse.quote
failures = []
for src, dst, tag in PAIRS:
    target = "%s/%s" % (REG, dst)  # 192.168.0.15:5000/lab/<name>
    # (1) Tag the local image under the FULL registry-qualified name.
    #     (Tagging bare `lab/<name>` and passing registry=... to /push does
    #     NOT work on this daemon: the registry query param is not honored,
    #     the push went to docker.io. A host-qualified path is authoritative.)
    s, b = call("POST", "/images/%s/tag?repo=%s&tag=%s" % (q(src, safe=""), q(target, safe=""), tag))
    if s not in (200, 201, 204):
        print("[tag]  FAILED %-44s : HTTP %d %r" % (src, s, b[:120]))
        failures.append("%s (tag HTTP %d)" % (target, s))
        continue
    print("[tag]  ok %-44s -> %s:%s" % (src, target, tag))
    # (2) Push the host-qualified reference (daemon resolves the host itself).
    s, b = call("POST", "/images/%s/push?tag=%s" % (q(target, safe=""), tag))
    err = stream_error(b)
    if s != 200 or err:
        print("[push] FAILED %s:%s : %s" % (target, tag, err or ("HTTP %d" % s)))
        failures.append("%s:%s (%s)" % (target, tag, err or ("HTTP %d" % s)))
        continue
    print("[push] ok   %s:%s" % (target, tag))

if failures:
    print("PUSH FAILED: " + " | ".join(failures))
else:
    print("ALL PUSHS DONE")
