#!/usr/bin/env python3
"""nvidia-driver-exporter.py — GPU driver/kernel desync guard for the lab Prometheus.

WHY: unattended apt upgrades moved NVIDIA userspace libraries while the loaded
kernel module stayed at the old version (oppy, 2026-12-18 and again with
595.112.07 -> 595.112.13). NVML breaks on that mismatch, so the vLLM container's
GPU prestart hook fails and the model never starts. Nothing detected it for
hours. This exporter runs on every GPU compute node and reports:

  nvidia_driver_userspace_version{version=} 1   # nvidia-smi's view
  nvidia_driver_kernel_version{version=} 1      # /proc/driver/nvidia/version
  nvidia_driver_mismatch                     0/1  # versions differ (or unreadable)
  nvidia_smi_failure                         0/1  # nvidia-smi/NVML broken outright
  nvidia_exporter_scrape_timestamp          epoch seconds of last check

Scraped by the `gpu-driver` job on shannon's central Prometheus; rules in
hosts/shannon/services/prometheus/gpu-driver-rules.yml turn mismatches into
critical alerts. Alert on `nvidia_smi_failure` (NVML dead — the prestart hook
is failing right now) or `nvidia_driver_mismatch` (kernel module readable but
userspace absent/different — the desync states).

Stdlib-only Python, no container image, no third-party deps: deliberately NOT
a container so a driver outage can never take the detector down with it.
Deployed by the gpu-driver-pin Ansible role to /usr/local/bin and run under
systemd (nvidia-driver-exporter.service).
"""

import json
import os
import re
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = int(os.environ.get("NVIDIA_EXPORTER_PORT", "9102"))
INTERVAL = int(os.environ.get("NVIDIA_EXPORTER_INTERVAL", "15"))
NODE_LABEL = os.environ.get("NODE_LABEL", os.uname().nodename)

# /proc/driver/nvidia/version looks like:
#   NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  595.112.13  Release Build ...
KERNEL_VERSION_RE = re.compile(r"NVRM version:.*?\s(\d+\.\d+(?:\.\d+)?)\s")


def kernel_version():
    try:
        with open("/proc/driver/nvidia/version") as f:
            m = KERNEL_VERSION_RE.search(f.read())
        return m.group(1) if m else None
    except OSError:
        return None


def userspace_version():
    try:
        out = subprocess.run(
            ["nvidia-smi", "--query-gpu=driver_version", "--format=csv,noheader"],
            capture_output=True, text=True, timeout=10, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    versions = {line.strip() for line in out.stdout.splitlines() if line.strip()}
    return versions.pop() if len(versions) == 1 else None


def render_metrics(userspace, kernel):
    # smi_failure is the hard "NVML is broken right now" state — this is what
    # actually fails container GPU prestart hooks. mismatch covers the desync
    # family: the kernel module is readable and the userspace version is
    # absent or different (half-loaded driver = the apt-upgrade failure mode).
    # Nothing readable at all (driver not installed) is neither.
    smi_failure = userspace is None
    mismatch = kernel is not None and (userspace is None or userspace != kernel)
    now = int(time.time())
    lines = [
        "# HELP nvidia_driver_userspace_version Userspace driver version reported by nvidia-smi (value is the label; gauge is 1).",
        "# TYPE nvidia_driver_userspace_version gauge",
        "# HELP nvidia_driver_kernel_version Loaded kernel module version from /proc/driver/nvidia/version (value is the label; gauge is 1).",
        "# TYPE nvidia_driver_kernel_version gauge",
        "# HELP nvidia_driver_mismatch 1 when userspace and kernel driver versions differ or are unreadable.",
        "# TYPE nvidia_driver_mismatch gauge",
        "# HELP nvidia_smi_failure 1 when nvidia-smi/NVML itself is broken (the state that fails container GPU prestart hooks).",
        "# TYPE nvidia_smi_failure gauge",
        "# HELP nvidia_exporter_scrape_timestamp Unix time of the last check.",
        "# TYPE nvidia_exporter_scrape_timestamp gauge",
    ]
    if userspace is not None:
        lines.append(
            f'nvidia_driver_userspace_version{{node="{NODE_LABEL}",version="{userspace}"}} 1'
        )
    if kernel is not None:
        lines.append(
            f'nvidia_driver_kernel_version{{node="{NODE_LABEL}",version="{kernel}"}} 1'
        )
    lines.append(f'nvidia_driver_mismatch{{node="{NODE_LABEL}"}} {int(mismatch)}')
    lines.append(f'nvidia_smi_failure{{node="{NODE_LABEL}"}} {int(smi_failure)}')
    lines.append(f'nvidia_exporter_scrape_timestamp{{node="{NODE_LABEL}"}} {now}')
    return "\n".join(lines) + "\n", mismatch, smi_failure


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802 — stdlib handler naming
        if self.path in ("/metrics", "/"):
            userspace, kernel = userspace_version(), kernel_version()
            body, _, _ = render_metrics(userspace, kernel)
            payload = body.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, fmt, *args):  # keep journal quiet; scrape every 15s
        pass


def main():
    # Fail fast on a bad port/permission problem so systemd surfaces it.
    server = HTTPServer(("0.0.0.0", PORT), Handler)
    print(f"nvidia-driver-exporter listening on :{PORT} (node={NODE_LABEL})", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())