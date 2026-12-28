#!/usr/bin/env python3
"""litellm-model-sync.py — keep the gateway LiteLLM router's model list in step
with what the vLLM inference nodes actually serve, by managing the config file
the router loads.

Why config-file based
--------------------
The gateway router (shannon, container `core_litellm`) is a *file-config,
no-database* LiteLLM proxy: /health/readiness reports db "Not connected", so
the proxy's DB-backed model-management API (/model/new, /model/delete) cannot
persist anything. Its model list is exactly the model_list section of the
config.yaml it bind-mounts, reloaded on container restart. This script
therefore manages that file:

  target config = hand-managed section (deployed by router-sync.sh from the
                  repo) + a generated "lab_router_sync" block

The block holds one deployment per (model, node) the node is currently
serving, with two exceptions:
  * models the hand-managed section already names — the operator's own
    entries (e.g. the qwen3.8 two-node pool, the qwen4 rollout lane) are
    authoritative and are never duplicated;
  * nodes that are unreachable — an outage must not shrink the model list,
    so that node's last known managed entries are kept.

Each run recomputes the block and rewrites the target config atomically,
restarting core_litellm ONLY if the block actually changed. Steady state is a
cheap no-op (no write, no restart) — that is what the 15-min LaunchDaemon
runs.

Usage:
  ./litellm-model-sync.py --status            read-only overview
  ./litellm-model-sync.py --apply              regenerate block; restart if changed
  ./litellm-model-sync.py --apply --no-restart
                                               rewrite the file only
                                               (router-sync.sh batches the restart)

Environment:
  LITELLM_CONFIG_TARGET   router config file to manage
                          (default /Users/labadmin/gateway-stack/services/litellm/config.yaml)
  LITELLM_UPSTREAMS       "label=url,label=url" vLLM nodes
                          (default spark=http://192.168.0.163:8000,oppy=http://192.168.0.17:8000)
  LITELLM_CONTAINER       container to restart on change (default core_litellm)
  LITELLM_BASE_URL        router root, used for the live model table
                          (default http://192.168.0.15:4000)
  LITELLM_MASTER_KEY      optional; when set --status also fetches the
                          router's current /v1/model/info
  LITELLM_ENV_FILE        file holding LITELLM_MASTER_KEY=...
                          (default ~/gateway-stack/.env)

Stdlib only (shannon's /usr/bin/python3 has no pip installs).
"""

import json
import os
import re
import subprocess
import sys
import time
import urllib.request

DEFAULT_TARGET = "/Users/labadmin/gateway-stack/services/litellm/config.yaml"
DEFAULT_UPSTREAMS = "spark=http://192.168.0.163:8000,oppy=http://192.168.0.17:8000"
DEFAULT_CONTAINER = "core_litellm"
DEFAULT_BASE_URL = "http://192.168.0.15:4000"
DEFAULT_ENV_FILE = "~/gateway-stack/.env"

MARK_BEGIN = "# >>> lab_router_sync"
MARK_END = "# <<< lab_router_sync"

NODE_TIMEOUT = 30
HEALTH_TIMEOUT = 10
RESTART_WAIT_S = 120


def http_json(url, key=None, timeout=HEALTH_TIMEOUT):
    req = urllib.request.Request(url, headers={"Accept": "application/json"})
    if key:
        req.add_header("Authorization", "Bearer " + key)
        req.add_header("X-API-Key", key)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())


def get_key():
    key = os.environ.get("LITELLM_MASTER_KEY", "")
    if not key:
        envfile = os.path.expanduser(os.environ.get("LITELLM_ENV_FILE", DEFAULT_ENV_FILE))
        try:
            with open(envfile) as fh:
                for line in fh:
                    if line.startswith("LITELLM_MASTER_KEY="):
                        key = line.split("=", 1)[1].strip().strip("\"'")
                        break
        except OSError:
            pass
    return key


def parse_upstreams():
    spec = os.environ.get("LITELLM_UPSTREAMS", DEFAULT_UPSTREAMS)
    upstreams = {}
    for pair in spec.split(","):
        if not pair.strip():
            continue
        label, url = pair.split("=", 1)
        upstreams[label.strip()] = url.strip().rstrip("/")
    if not upstreams:
        sys.exit("LITELLM_UPSTREAMS parsed to nothing; expected label=url,...")
    return upstreams


def discover(upstreams):
    """Return ({label: [model ids]}, {down labels})."""
    live, down = {}, set()
    for label, url in upstreams.items():
        try:
            d = http_json(url + "/v1/models", timeout=NODE_TIMEOUT)
            live[label] = [m["id"] for m in d.get("data", [])]
        except Exception as e:
            down.add(label)
            print(f"  UNREACHABLE  {label} ({url}): {type(e).__name__}: {e}")
    return live, down


# --- generated-block helpers ------------------------------------------------

def _is_begin(line):
    return line.strip().startswith(MARK_BEGIN)


def _is_end(line):
    return line.strip().startswith(MARK_END)


def strip_block(text):
    out, inb = [], False
    for ln in text.split("\n"):
        if _is_begin(ln):
            inb = True
            continue
        if _is_end(ln):
            inb = False
            continue
        if not inb:
            out.append(ln)
    return "\n".join(out)


def managed_pairs(text):
    """[(model, api_base)] currently inside the generated block."""
    pairs, inb, cur = [], False, None
    for ln in text.split("\n"):
        if _is_begin(ln):
            inb = True
            continue
        if _is_end(ln):
            inb = False
            continue
        if not inb:
            continue
        m = re.match(r"\s*-\s*model_name:\s*(\S+)", ln)
        if m:
            cur = m.group(1)
            continue
        m = re.match(r"\s*api_base:\s*(\S+)", ln)
        if m and cur:
            pairs.append((cur, m.group(1)))
            cur = None
    return pairs


def hand_model_names(text):
    """model names declared OUTSIDE the generated block (the authoritative set)."""
    names = []
    for m in re.finditer(r"^\s*-\s*model_name:\s*(\S+)", strip_block(text), re.M):
        n = m.group(1)
        if n not in names:
            names.append(n)
    return names


def render_block(pairs, labels):
    """YAML lines for the generated block (2-space indent, matches model_list)."""
    if not pairs:
        return None
    ts = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    lines = [
        "  " + MARK_BEGIN,
        f"  # >>> generated {ts} by litellm-model-sync.py — do not edit; regenerated automatically",
        "  # >>> one deployment per (model, node); models named in the hand-managed section are skipped",
    ]
    for model, api_base in sorted(pairs):
        lines += [
            f"  - model_name: {model}",
            "    litellm_params:",
            f"      model: openai/{model}",
            f"      api_base: {api_base}",
            "      api_key: vllm-local",
            "      timeout: 600",
            "    model_info:",
            "      lab_router_sync: true",
            f"      upstream: {labels.get(api_base, 'unknown')}",
        ]
    lines.append("  " + MARK_END)
    return lines


def insert_block(base_text, block_lines):
    """base_text: hand-managed config without the block. block_lines: list or None."""
    base_text = strip_block(base_text).rstrip("\n") + "\n"
    if block_lines is None:
        return base_text
    lines = base_text.split("\n")
    idx = None
    for i, ln in enumerate(lines):
        if ln.startswith("model_list:"):
            idx = i
            break
    if idx is None:
        lines += ["", "model_list:"]
        idx = len(lines) - 1
    # end of the model_list section: next column-0, non-comment line
    end = len(lines)
    for j in range(idx + 1, len(lines)):
        ln = lines[j]
        if ln and not ln[0].isspace() and not ln.startswith("#"):
            end = j
            break
    # insert right after the last content line of the model_list section
    k = idx
    for j in range(idx + 1, end):
        if lines[j].strip() != "":
            k = j
    return "\n".join(lines[: k + 1] + block_lines + lines[k + 1 :])


# --- container management ---------------------------------------------------

def restart_container():
    name = os.environ.get("LITELLM_CONTAINER", DEFAULT_CONTAINER)
    print(f"restarting {name} ...")
    subprocess.run(["docker", "restart", name], check=True)


def wait_ready():
    base = os.environ.get("LITELLM_BASE_URL", DEFAULT_BASE_URL).rstrip("/")
    name = os.environ.get("LITELLM_CONTAINER", DEFAULT_CONTAINER)
    deadline = time.time() + RESTART_WAIT_S
    while time.time() < deadline:
        try:
            r = http_json(base + "/health/liveliness", timeout=HEALTH_TIMEOUT)
            print(f"router live: {json.dumps(r)}")
            return True
        except Exception:
            time.sleep(3)
    print(f"router still not live after {RESTART_WAIT_S}s — check `docker logs {name}`")
    return False


# --- commands ----------------------------------------------------------------

def desired_pairs(live, down, last_known, hand, upstreams):
    labels = {u + "/v1": l for l, u in upstreams.items()}
    desired = set()
    for node, models in live.items():
        for m in models:
            if m not in hand:
                desired.add((m, upstreams[node] + "/v1"))
    if down:
        for m, api_base in last_known:
            node = labels.get(api_base)
            if node in down and m not in hand:
                desired.add((m, api_base))
                print(f"  KEPT (node down): {m} @ {api_base}")
    return desired, labels


def apply(no_restart, upstreams):
    target = os.environ.get("LITELLM_CONFIG_TARGET", DEFAULT_TARGET)
    if not os.path.isfile(target):
        print(f"ERROR: target config not found: {target}")
        return 2
    with open(target) as fh:
        text = fh.read()

    last_known = managed_pairs(text)
    live, down = discover(upstreams)
    print("== upstreams (live /v1/models):")
    for label, models in live.items():
        print(f"  {label}: {', '.join(models) if models else '(no models)'}")

    base = strip_block(text)
    hand = hand_model_names(base)
    print(f"hand-managed model names (authoritative; never duplicated): {', '.join(hand) if hand else '(none)'}")

    desired, labels = desired_pairs(live, down, last_known, hand, upstreams)
    desired_sorted = sorted(desired)

    # idempotency: block content already current -> no write, no restart
    if MARK_BEGIN in text and sorted(last_known) == desired_sorted:
        print("\nmanaged block already current — file unchanged, no restart.")
        print("APPLY=UNCHANGED")
        return 0

    block = render_block(desired_sorted, labels)
    new_text = insert_block(base, block)
    if new_text == text:
        print("\nfile already matches desired state — no restart.")
        print("APPLY=UNCHANGED")
        return 0

    mode = os.stat(target).st_mode
    tmp = target + ".tmp"
    with open(tmp, "w") as fh:
        fh.write(new_text)
    os.chmod(tmp, mode & 0o7777)
    os.replace(tmp, target)
    print(f"\nupdated {target} (managed entries: {len(desired_sorted)})")

    if no_restart:
        print("file updated; restart deferred (--no-restart)")
    else:
        restart_container()
        wait_ready()
    print("APPLY=CHANGED")
    return 0


def status(upstreams):
    live, down = discover(upstreams)
    print("== upstreams (live /v1/models):")
    for label, models in live.items():
        print(f"  {label}: {', '.join(models) if models else '(no models)'}")
    for label in sorted(down):
        print(f"  {label}: UNREACHABLE")

    target = os.environ.get("LITELLM_CONFIG_TARGET", DEFAULT_TARGET)
    if os.path.isfile(target):
        with open(target) as fh:
            text = fh.read()
        base = strip_block(text)
        hand = hand_model_names(base)
        cur = managed_pairs(text)
        desired, _ = desired_pairs(live, down, cur, hand, upstreams)
        print(f"\n== target config {target}")
        print(f"hand-managed models: {', '.join(hand) if hand else '(none)'}")
        print(f"current managed entries: {cur if cur else '(none)'}")
        print(f"desired managed entries: {sorted(desired) if desired else '(none)'}")
    else:
        print(f"\ntarget config {target} not present on this host (run --apply on shannon)")

    key = get_key()
    if key:
        base_url = os.environ.get("LITELLM_BASE_URL", DEFAULT_BASE_URL).rstrip("/")
        try:
            d = http_json(base_url + "/v1/model/info", key)
            names = sorted(
                {(x.get("model_name"), (x.get("litellm_params") or {}).get("api_base"))
                 for x in d.get("data", [])}
            )
            print("\n== router currently lists (live /v1/model/info):")
            for n, b in names:
                print(f"  {n} @ {b}")
        except Exception as e:
            print(f"\nrouter: could not read /v1/model/info: {e}")
    return 0


def main():
    args = sys.argv[1:]
    upstreams = parse_upstreams()
    if "--apply" in args:
        return apply("--no-restart" in args, upstreams)
    return status(upstreams)


if __name__ == "__main__":
    sys.exit(main())
