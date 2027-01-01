#!/usr/bin/env python3
"""backup-freshness-exporter — publishes nightly backup freshness as Prometheus metrics.

WHY: the backups were invisible to the monitoring stack. A backup can silently
stop producing runs (cron lost — spark/oppy had NO cron at all until the
2027-01 audit — a script dying pre-manifest, the sink unmounted) and nothing
would say a word. This exporter reads the sink manifests on fermi and exposes
one series per host so the `lab-backups` alert rule can page on staleness.

WHERE IT RUNS: fermi, as root, from cron every 10 minutes (the freshness
signal only needs 10-minute resolution; a scrape every 15 s of a cron-driven
number adds nothing). fermi owns the sink, so no NFS client mount is needed —
the manifests are local at /volume1/lab-backups/<host>/manifest.json.

The scrape target is the GATEWAY's Prometheus (shannon) reaching fermi on
:19998 — the exporter only needs to be reachable from shannon, never from
the LAN.

METRICS (plain text exposition format on :19998/metrics — the same port
convention as netdata's :19999, kept distinct to avoid colliding with it):

  lab_backup_last_ok_timestamp_seconds{host="spark"}   unix ts of last_ok
  lab_backup_last_ok_age_seconds{host="spark"}         now - last_ok
  lab_backup_last_run_kb{host="spark"}                 size of the last_ok run
  lab_backup_manifest_present{host="spark"}            1 if the manifest parsed

A host whose manifest is missing/unparseable gets manifest_present=0 and NO
timestamp series — that's the "backup hasn't run in living memory" case the
rule pages on via absent().

Modes: --serve (default; cron-driven refresh writes the snapshot, serve loop
re-reads it) | --run (one-shot refresh + exit, used by cron) | --check.
Python-only (no docker): fermi's ADM python exists at the seeded
LabAdmin interpreter path, but this script uses ONLY the stdlib so any
python3 works.

Install (also done by the mgmt-backup converge role):
  sudo ./scripts/backup-freshness-exporter.py --install
"""

import json
import os
import sys
import time
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SINK = os.environ.get("BACKUP_SINK", "/volume1/lab-backups")
HOSTS = os.environ.get("BACKUP_HOSTS", "shannon fermi spark oppy").split()
PORT = int(os.environ.get("BACKUP_EXPORTER_PORT", "19998"))
SNAPSHOT = "/tmp/backup-freshness.prom"
CRON_NAME = "backup-freshness-exporter"
CRON_LINE = (
    "*/10 * * * * PATH=/usr/local/bin:/usr/bin:/bin; "
    "/usr/local/bin/backup-freshness-exporter.py --run "
    f">> {SINK}/backup-freshness.log 2>&1"
)
SBIN = "/usr/local/bin/backup-freshness-exporter.py"


def read_manifest(host):
    """Return (last_ok_epoch|None, last_run_kb|None, ok:bool) for one host."""
    path = os.path.join(SINK, host, "manifest.json")
    try:
        with open(path) as f:
            m = json.load(f)
        last_ok = m.get("last_ok")
        if not last_ok:
            return None, None, False
        # Manifest timestamps are YYYYmmdd-HHMMSS in lab-local time.
        dt = datetime.strptime(last_ok, "%Y%m%d-%H%M%S")
        epoch = dt.timestamp()
        kb = None
        for run in m.get("runs", []):
            if run.get("ts") == last_ok:
                kb = run.get("kb")
                break
        return epoch, kb, True
    except (OSError, ValueError, KeyError):
        return None, None, False


def render():
    now = time.time()
    lines = []
    for host in HOSTS:
        epoch, kb, ok = read_manifest(host)
        lines.append(f'lab_backup_manifest_present{{host="{host}"}} {1 if ok else 0}')
        if ok:
            lines.append(f'lab_backup_last_ok_timestamp_seconds{{host="{host}"}} {epoch:.0f}')
            lines.append(f'lab_backup_last_ok_age_seconds{{host="{host}"}} {now - epoch:.0f}')
            if kb is not None:
                lines.append(f'lab_backup_last_run_kb{{host="{host}"}} {kb}')
    return "\n".join(lines) + "\n"


def refresh():
    with open(SNAPSHOT + ".tmp", "w") as f:
        f.write(render())
    os.replace(SNAPSHOT + ".tmp", SNAPSHOT)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.rstrip("/") not in ("", "/metrics"):
            self.send_error(404)
            return
        try:
            refresh()
            with open(SNAPSHOT, "rb") as f:
                body = f.read()
        except OSError as e:
            body = f"# refresh failed: {e}\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "--serve"
    if mode == "--run":
        refresh()
        return 0
    if mode == "--check":
        print(f"sink={SINK} hosts={HOSTS}")
        for host in HOSTS:
            epoch, kb, ok = read_manifest(host)
            print(f"  {host}: {'ok' if ok else 'MISSING MANIFEST'} last_ok={epoch}")
        return 0
    if mode == "--install":
        os.chmod(__file__, 0o755)
        import shutil
        shutil.copy2(__file__, SBIN)
        os.chmod(SBIN, 0o755)
        print(f"copied to {SBIN}")
        print(f"install cron: {CRON_LINE}")
        print("(the mgmt-backup ansible role installs the cron; the exporter "
              "is served by the fermi stack compose)")
        return 0
    if mode != "--serve":
        print("usage: backup-freshness-exporter.py [--serve|--run|--check|--install]")
        return 2
    # serve: refresh on every scrape so the age is always scrape-fresh
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"backup-freshness-exporter serving :{PORT} (sink {SINK})")
    srv.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())