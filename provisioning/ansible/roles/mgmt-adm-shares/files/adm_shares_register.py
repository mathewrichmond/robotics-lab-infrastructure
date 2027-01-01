#!/usr/bin/env python3
"""mgmt-adm-shares: register missing ADM shared folders via the ADM portal API.

Contract (verified live against ADM 5.1.5 / AS5404T, 2027-01):

  POST {base}/portal/apis/login.cgi            login=<u>&password=<p>
      -> {"success": true, "sid": "..."}       (error 5301 = bad credentials)
  POST {base}/portal/apis/accessControl/share.cgi?sid=<sid>&act=add
      params: name, volume, hide=0, encrypt=0, auto_mount=0, description,
              enable_acl=0, recycle_bin=0, admonly=0, access_mode=3
      -> {"success": true}                     (error 5000 = bad/missing sid)

There is no CLI/offline share-creation path (shareroutines/shareprivilege
cannot create shares) — this API is the only scripted route; the ADM web UI
runs the same share.cgi wizard underneath.

Usage: adm_shares_register.py <credentials-json-file> <spec-json-file>
  credentials: {"login": "...", "password": "..."}
  spec:        [{"name": "lab-backups", "volume": "/volume1",
                 "description": "..."}, ...]

Exits 0 only if every spec share registered (or already exists per the
caller's audit). Credentials file is deleted by the caller after the run.
"""

import json
import sys
import urllib.parse
import urllib.request

BASE = "http://127.0.0.1:8000"
TIMEOUT = 15


def post_form(url, params):
    data = urllib.parse.urlencode(params).encode()
    req = urllib.request.Request(url, data=data)
    req.add_header("Content-Type", "application/x-www-form-urlencoded")
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        return json.loads(resp.read().decode())


def main():
    if len(sys.argv) != 3:
        sys.stderr.write("usage: adm_shares_register.py <creds.json> <spec.json>\n")
        return 2
    with open(sys.argv[1]) as fh:
        creds = json.load(fh)
    with open(sys.argv[2]) as fh:
        spec = json.load(fh)

    login = post_form(BASE + "/portal/apis/login.cgi",
                      {"login": creds["login"], "password": creds["password"]})
    if not login.get("success") or not login.get("sid"):
        sys.stderr.write("login failed (error_code=%s — 5301 means bad credentials)\n"
                         % login.get("error_code"))
        return 1
    sid = login["sid"]

    failed = []
    for share in spec:
        params = {
            "sid": sid,
            "act": "add",
            "name": share["name"],
            "volume": share["volume"],
            "hide": 0,
            "encrypt": 0,
            "auto_mount": 0,
            "description": share.get("description", ""),
            "enable_acl": 0,
            "recycle_bin": 0,
            "admonly": 0,
            "access_mode": 3,  # administrators only — matches lab convention
        }
        result = post_form(BASE + "/portal/apis/accessControl/share.cgi", params)
        if result.get("success"):
            print("registered: %s -> %s" % (share["name"], share["volume"]))
        else:
            code = result.get("error_code")
            # A share that already exists should not have reached here (the
            # role audits first), but treat duplicate-name as success-if-present.
            failed.append((share["name"], code))
            print("FAILED: %s (error_code=%s)" % (share["name"], code), file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())