#!/usr/bin/env python3
"""litellm-model-sync.py — keep the gateway LiteLLM router's model list in sync
with what the vLLM inference nodes actually serve.

Background
----------
The router config (hosts/shannon/services/litellm/config.yaml) is hand-edited
at model cutover (docs/model-update-runbook.md Phase 3). Between cutovers the
router's model list is static, so a model that appears on a node (or disappears
from one) is invisible to every client of the router (VS Code litellm
extension, OpenHands, Open WebUI, code-server agents) until someone edits the
config and redeploys. This script closes that loop:

  1. reads each upstream's live /v1/models (what is actually running)
  2. reads the router's deployments (GET /v1/model/info)
  3. for every served model, ensures exactly one deployment per serving node
     exists in the router, and removes router deployments whose node no
     longer serves that model

Safety model
------------
* Only touches router deployments it created itself: they carry
  model_info.lab_router_sync = true. Hand-managed aliases from the config
  file (e.g. `qwen3.8-long`) are never touched.
* If an upstream is unreachable, this run makes NO deletions and no
  additions attributed to that upstream — an outage can never shrink the
  router's model list.
* Default mode is DRY-RUN: it prints the planned creates/deletes and exits.
  Pass --apply to execute.

Usage
-----
Run anywhere on the LAN (the router and both nodes are on the control
subnet); stdlib only, so it works on shannon's macOS without pip installs.

  LITELLM_BASE_URL=http://192.168.0.15:4000 \
  LITELLM_MASTER_KEY=... \
  ./litellm-model-sync.py            # dry run: show what would change
  ./litellm-model-sync.py --apply    # execute
  ./litellm-model-sync.py --status   # read-only table: upstreams vs router

Environment:
  LITELLM_BASE_URL        default http://192.168.0.15:4000
  LITELLM_MASTER_KEY      required for anything touching the router; when
                          unset, LITELLM_ENV_FILE (default ~/gateway-stack/.env
                          on shannon) is parsed for it so the launchd job
                          (hosts/shannon/launchd/com.shannon.router-model-sync.plist)
                          needs no key in the plist
  ROUTER_SYNC_UPSTREAMS   "label=url,label=url" pairs. Default:
                          spark=http://192.168.0.163:8000,oppy=http://192.168.0.17:8000

Scheduling (optional, shannon): a launchd/cron job every 15 min running
this with --apply keeps the router listing current within the interval.
"""

import json
import os
import sys
import urllib.error
import urllib.request

DEFAULT_BASE_URL = "http://192.168.0.15:4000"
DEFAULT_UPSTREAMS = "spark=http://192.168.0.163:8000,oppy=http://192.168.0.17:8000"
MARKER = "lab_router_sync"          # model_info flag marking our deployments
TIMEOUT = 30


def http_get(url, key=None):
    req = urllib.request.Request(url, headers={"Accept": "application/json"})
    if key:
        req.add_header("Authorization", "Bearer " + key)
        req.add_header("X-API-Key", key)
    with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
        return json.loads(r.read())


def http_post(url, body, key):
    data = json.dumps(body).encode()
    req = urllib.request.Request(
        url, data=data, method="POST",
        headers={"Content-Type": "application/json",
                 "Authorization": "Bearer " + key, "X-API-Key": key},
    )
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        # non-2xx: surface the body — it names what was wrong
        raise RuntimeError(f"HTTP {e.code} from POST {url.rsplit('/', 1)[-1]}: "
                           f"{e.read()[:300]!r}") from None


def parse_upstreams():
    spec = os.environ.get("ROUTER_SYNC_UPSTREAMS", DEFAULT_UPSTREAMS)
    upstreams = {}
    for pair in spec.split(","):
        if not pair.strip():
            continue
        label, url = pair.split("=", 1)
        upstreams[label.strip()] = url.rstrip("/")
    if not upstreams:
        sys.exit("ROUTER_SYNC_UPSTREAMS parsed to nothing; expected label=url,...")
    return upstreams


def discover(upstreams):
    """Return {label: {model_id: max_model_len}} for the reachable upstreams,
    plus the set of labels that failed."""
    live, down = {}, set()
    for label, url in upstreams.items():
        try:
            d = http_get(url + "/v1/models")
            live[label] = {m["id"]: m.get("max_model_len") for m in d.get("data", [])}
        except Exception as e:
            down.add(label)
            print(f"  UNREACHABLE  {label} ({url}): {e}")
    return live, down


def router_deployments(base, key):
    d = http_get(base + "/v1/model/info", key)
    out = []
    for dep in d.get("data", []):
        info = dep.get("model_info") or {}
        lp = dep.get("litellm_params") or {}
        out.append({
            "model_name": dep.get("model_name"),
            "model_id": dep.get("model_id"),
            "api_base": lp.get("api_base"),
            "marker": bool(info.get(MARKER)),
        })
    return out


def main():
    apply = "--apply" in sys.argv
    status = "--status" in sys.argv
    base = os.environ.get("LITELLM_BASE_URL", DEFAULT_BASE_URL).rstrip("/")
    key = os.environ.get("LITELLM_MASTER_KEY", "")
    if not key:  # launchd path: read from the gateway stack's .env
        envfile = os.environ.get("LITELLM_ENV_FILE",
                                 os.path.expanduser("~/gateway-stack/.env"))
        try:
            with open(envfile) as fh:
                for line in fh:
                    if line.startswith("LITELLM_MASTER_KEY="):
                        key = line.split("=", 1)[1].strip().strip("\"'")
                        break
        except OSError:
            pass
    upstreams = parse_upstreams()

    print(f"== litellm-model-sync: base={base} apply={apply}")
    print("== upstreams (live /v1/models):")
    live, down = discover(upstreams)
    for label, models in live.items():
        print(f"  {label}: " + ", ".join(models) if models else f"  {label}: (no models)")

    # --status without a key still prints the upstream table; proxy needs a key.
    if not key:
        print("\n== router: LITELLM_MASTER_KEY not set — router state not checked.")
        print("   (upstream discovery above is key-free; set the key to diff/sync the router)")
        return 0

    try:
        deps = router_deployments(base, key)
    except Exception as e:
        print(f"\nrouter: could not read /v1/model/info ({e}) — check LITELLM_BASE_URL and the key")
        return 2
    managed = {}
    for d in deps:
        if d["marker"]:
            managed.setdefault(d["model_name"], []).append(d)

    # which upstream serves which model, keyed by the label that owns the api_base
    base_to_label = {u.rstrip("/") + "/v1": l for l, u in upstreams.items()}

    print("\n== router diff (managed deployments only; hand-managed aliases untouched):")
    creates, deletes = [], []
    groups = sorted(set().union(*[m.keys() for m in live.values()])) if live else []
    for m in groups:
        want = [l for l in live if m in live[l]]          # available nodes serving m
        have = {base_to_label.get(d["api_base"]): d for d in managed.get(m, [])}
        for l in list(have):
            if l is None or (l in down) or m not in live.get(l, {}):
                if l is not None and l not in down and m not in live.get(l, {}):
                    deletes.append((m, l, have[l]["model_id"]))
                del have[l]
        for l in want:
            if l not in have:
                mlen = live[l][m]
                creates.append((m, l, upstreams[l], mlen))
    # managed groups no one serves anymore (all serving nodes available)
    for m, ds in managed.items():
        if m not in groups and not down:
            for d in ds:
                deletes.append((m, base_to_label.get(d["api_base"], "?"), d["model_id"]))

    for m, l, _url, _mlen in creates:
        print(f"  + create  model_name={m} on {l} ({upstreams[l]})")
    for m, l, _mid in deletes:
        print(f"  - delete  model_name={m} on {l} (node no longer serves it)")
    if not creates and not deletes:
        print("  (router already in sync — nothing to do)")

    if not apply:
        print(f"\nDRY RUN — pass --apply to execute {len(creates)} create / {len(deletes)} delete.")
        return 0

    for m, l, url, mlen in creates:
        body = {
            "model_name": m,
            "litellm_params": {
                "model": f"openai/{m}",
                "api_base": url + "/v1",
                "api_key": "vllm-local",   # vLLM does no key auth; non-empty satisfies the client
                "timeout": 600,
            },
            "model_info": {MARKER: True, MARKER + "_upstream": l},
        }
        if mlen:
            body["model_info"]["max_input_tokens"] = mlen
        http_post(base + "/model/new", body, key)
        print(f"  created {m} on {l}")
    for m, l, mid in deletes:
        http_post(base + "/model/delete", {"id": mid}, key)
        print(f"  deleted {m} on {l}")
    print(f"== done: {len(creates)} created, {len(deletes)} deleted.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
