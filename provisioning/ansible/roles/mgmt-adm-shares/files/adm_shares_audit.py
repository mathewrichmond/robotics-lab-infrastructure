#!/usr/bin/env python3
"""mgmt-adm-shares: read-only audit of fermi's ADM shared-folder layer.

Prints one JSON object on stdout:

  {
    "mounted": {name: "/volumeN", ...},   # /share/<name> bind mounts + source volume
    "history": [{time, user, event, state}, ...],  # recent [Shared Folder] events
    "backing_missing": [path, ...]        # expected backing dirs that don't exist
  }

"mounted" is derived from /proc/mounts: ADM mounts each registered share's
backing directory (on /dev/md1 or /dev/md2) at /share/<name> at boot, so a
/proc/mounts line whose target starts with /share/ IS the ADM registration.
Unregistered directories under /volumeN have no such line and are invisible to
the ADM file app, SMB, and the export UI.

"history" decodes the last N '[Shared Folder]' events from ADM's sqlite log
(/usr/builtin/etc/log/log.sqlite, Log_System table) and computes each share's
last-known state (added -> present, removed -> absent) by walking events newest
first. ADM timestamps are 'N' + a base-36 epoch value, not unix integers.

Read-only: this script never mutates anything. Requires sudo to read the ADM
log database and /proc/mounts is world-readable anyway.
"""

import json
import os
import re
import sqlite3
import sys

LOG_DB = "/usr/builtin/etc/log/log.sqlite"
HISTORY_LIMIT = 40
SHARE_RE = re.compile(r'\[Shared Folder\] (?:New shared folder "([^"]+)" was added|Shared folder "([^"]+)" was removed)')


def decode_adm_time(raw):
    """ADM log timestamps are 'N' + base-36 seconds-since-epoch (e.g. N179...)."""
    s = str(raw)
    if s.startswith("N"):
        s = s[1:]
    try:
        return int(s, 36)
    except ValueError:
        return None


def decode_mount_field(field):
    """/proc/mounts escapes spaces as \\040 and friends."""
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), field)


def mounted_shares():
    # /proc/mounts gives us the /share/<name> lines directly; md device ->
    # volume mapping comes from the md lines in the same file.
    out = {}
    dev_to_vol = {}
    share_lines = []
    with open("/proc/mounts") as fh:
        for line in fh:
            parts = line.split()
            if len(parts) < 3:
                continue
            src, target = decode_mount_field(parts[0]), decode_mount_field(parts[1])
            if re.match(r"^/dev/md\d+$", src) and target in ("/volume1", "/volume2"):
                dev_to_vol[src] = target
            if target.startswith("/share/"):
                share_lines.append((src, target))
    for src, target in share_lines:
        name = target[len("/share/"):]
        if not name or "/" in name:
            continue  # nested or the /share loop itself
        out[name] = {"source": src, "volume": dev_to_vol.get(src, "")}
    return out


def share_history():
    events = []
    if not os.path.exists(LOG_DB):
        return events
    db = sqlite3.connect("file:%s?mode=ro" % LOG_DB, uri=True)
    try:
        rows = db.execute(
            "SELECT time, user, event FROM Log_System "
            "WHERE event LIKE '%[Shared Folder]%' ORDER BY rowid DESC LIMIT ?",
            (HISTORY_LIMIT,),
        ).fetchall()
    finally:
        db.close()
    last_state = {}
    for time_raw, user, event in rows:
        m = SHARE_RE.search(event or "")
        state = None
        if m:
            name = m.group(1) or m.group(2)
            state = "added" if m.group(1) else "removed"
            last_state.setdefault(name, state)
        events.append({
            "time": decode_adm_time(time_raw),
            "user": user,
            "event": event,
            "share": (m.group(1) or m.group(2)) if m else None,
            "state": state,
        })
    return {"events": events, "last_state": last_state}


def main():
    expected_backing = []
    if len(sys.argv) > 1:
        # whitespace-separated expected backing dirs (plain paths, no spaces)
        expected_backing = [p for p in sys.argv[1].split() if p.strip()]
    result = {
        "mounted": mounted_shares(),
        "history": share_history(),
        "backing_missing": [p for p in expected_backing if not os.path.isdir(p)],
    }
    json.dump(result, sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()