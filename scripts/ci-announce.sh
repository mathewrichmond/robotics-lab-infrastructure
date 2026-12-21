#!/usr/bin/env bash
# =============================================================================
# ci-announce.sh — announce deploy outages as GitHub issues (one per host)
# -----------------------------------------------------------------------------
# WHY: a forced redeploy bounces the node's stack (shannon: ~30-60 s full
# gateway bounce + Vault re-seal), so services ARE briefly down during every
# deploy. Without an announcement, every outage looks like an unexplained
# incident (see the vLLM down-during-deploy incidents tracked only in client
# logs). This script files/updates/closes a `deploy-outage`-labeled issue per
# node so there is a durable, timestamped record of when each host went down
# and came back — queryable via the GitHub UI, `gh issue list --label
# deploy-outage`, or the issues API.
#
# ONE OPEN ISSUE PER NODE: `open` finds the existing open
# "DEPLOY OUTAGE: <node>" issue and comments on it instead of filing a new
# one; `close` closes it and records recovery time. A closed issue is never
# reused, so every outage episode gets its own issue with open/close times.
#
# Usage:
#   ci-announce.sh open  <node> "<reason line>"   # before the disruptive redeploy
#   ci-announce.sh close <node>                   # after probes pass (recovery)
#
# Auth: GH_TOKEN (env) or the gh auth keychain — falls back to `gh` CLI when
# present (works from operator laptops; used by ci-rollback.sh paths).
# promote.yml calls this from the self-hosted runner where gh is NOT
# installed, so the raw-REST python3 path (same pattern as the revert job's
# alert issue) is the primary implementation — stdlib-only, no deps.
# Exit: 0 = success AND for "nothing to do" (announcement is best-effort: API
# failures warn, not die, so a GitHub hiccup can never fail a deploy leg —
# promote.yml additionally wraps every call in continue-on-error), 1 = the
# issue open itself failed, 2 = usage error.
# =============================================================================
set -euo pipefail

LABEL="deploy-outage"
LABEL_COLOR="F9D0C4"
LABEL_DESC="Deploy-time service outage announcements (one open issue per host)"

usage() { sed -n '2,33p' "$0"; exit 2; }

[[ $# -ge 1 ]] || usage
CMD="$1"; shift
case "$CMD" in open|close) ;; *) usage ;; esac
[[ $# -ge 1 ]] || usage
NODE="$1"; shift
case "$NODE" in spark|fermi|oppy|shannon) ;; *) echo "[announce] FATAL: unknown node '$NODE' (spark fermi oppy shannon)" >&2; exit 2 ;; esac

REPO="${REPO:-mathewrichmond/robotics-lab-infrastructure}"
RUN_URL="${RUN_URL:-}"
REASON="${1:-forced redeploy}"
TITLE="DEPLOY OUTAGE: ${NODE}"

log() { echo "[announce] $*"; }

# -----------------------------------------------------------------------------
# Resolve auth: GH_TOKEN wins; otherwise try `gh auth token` (operator hosts).
PY_OUT="$(mktemp)"; trap 'rm -f "$PY_OUT"' EXIT

if [[ -n "${GH_TOKEN:-}" ]]; then
  AUTH_MODE=token
elif command -v gh >/dev/null 2>&1 && TOK="$(gh auth token 2>/dev/null)" && [[ -n "$TOK" ]]; then
  export GH_TOKEN="$TOK"; AUTH_MODE=token
else
  AUTH_MODE=none
fi

if [[ "$AUTH_MODE" == none ]]; then
  log "WARN: no GH_TOKEN and no gh auth — announcement SKIPPED (deploy proceeds)"
  exit 0
fi

# The label may not exist on a fresh fork/repo; creating it is idempotent
# (422 = already exists = fine). Then find-or-handle the open outage issue.
GH_REPO="$REPO" GH_CMD="$CMD" GH_NODE="$NODE" GH_TITLE="$TITLE" \
GH_REASON="$REASON" GH_RUN_URL="$RUN_URL" GH_LABEL="$LABEL" \
GH_LABEL_COLOR="$LABEL_COLOR" GH_LABEL_DESC="$LABEL_DESC" \
python3 - "$CMD" <<'PY' >"$PY_OUT" 2>&1
import datetime, json, os, sys, urllib.request

cmd = sys.argv[1]
repo = os.environ["GH_REPO"]
node, title = os.environ["GH_NODE"], os.environ["GH_TITLE"]
reason, run_url = os.environ["GH_REASON"], os.environ["GH_RUN_URL"]
label = os.environ["GH_LABEL"]
tok = os.environ["GH_TOKEN"]
base = "https://api.github.com/repos/" + repo
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")

def call(method, path, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(
        base + path, data=data, method=method,
        headers={"Authorization": "Bearer " + tok,
                 "Accept": "application/vnd.github+json",
                 "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            body = r.read()
            return json.loads(body) if body else None
    except urllib.error.HTTPError as e:
        return {"_error": e.code, "_body": e.read().decode()[:200]}
    except Exception as e:
        return {"_error": str(e)}

def warn(msg):
    print(f"::warning::announce: {msg}")

# 1. label (idempotent)
r = call("POST", "/labels", {"name": label, "color": os.environ["GH_LABEL_COLOR"],
                             "description": os.environ["GH_LABEL_DESC"]})
if isinstance(r, dict) and r.get("_error") not in (422, None):
    warn(f"label create failed: {r}")

if cmd == "open":
    # 2. find an existing OPEN outage issue for this node
    r = call("GET", f"/issues?state=open&labels={label}&per_page=20")
    open_issue = None
    if isinstance(r, list):
        for it in r:
            if it.get("title") == title:
                open_issue = it
                break
    else:
        warn(f"issue search failed: {r}")

    if open_issue:
        line = (f"**{now}** — redeploy in progress on `{node}` ({reason})."
                f"\n\nSee run: {run_url}" if run_url else
                f"**{now}** — redeploy in progress on `{node}` ({reason}).")
        r = call("POST", f"/issues/{open_issue['number']}/comments", {"body": line})
        if isinstance(r, dict) and r.get("_error"):
            warn(f"comment failed: {r}")
        print(f"UPDATED {open_issue['html_url']}")
    else:
        body = (f"Services on `{node}` are being **redeployed** and will be "
                f"briefly unavailable.\n\n"
                f"- Started: {now}\n- Reason: {reason}\n")
        if run_url:
            body += f"- Run: {run_url}\n"
        body += ("\nThis issue auto-closes when the post-deploy probe suite "
                 "passes (or manually with `scripts/ci-announce.sh close "
                 f"{node}`).\n")
        r = call("POST", "/issues", {"title": title, "body": body, "labels": [label]})
        if isinstance(r, dict) and r.get("html_url"):
            print(f"OPENED {r['html_url']}")
        else:
            warn(f"issue create failed: {r}")
            print("::error::announce: could not open outage issue")
            sys.exit(1)

elif cmd == "close":
    r = call("GET", f"/issues?state=open&labels={label}&per_page=20")
    open_issue = None
    if isinstance(r, list):
        for it in r:
            if it.get("title") == title:
                open_issue = it
                break
    if not open_issue:
        print(f"NONE (no open '{title}' issue — nothing to close)")
        sys.exit(0)
    line = f"**{now}** — redeploy complete, probes passed. `{node}` services are back up."
    call("POST", f"/issues/{open_issue['number']}/comments", {"body": line})
    r = call("PATCH", f"/issues/{open_issue['number']}", {"state": "closed", "state_reason": "completed"})
    if isinstance(r, dict) and r.get("_error"):
        warn(f"close failed: {r}")
        print(f"UPDATED {open_issue['html_url']}")
    else:
        print(f"CLOSED {open_issue['html_url']}")
PY

OUT="$(cat "$PY_OUT")"
echo "$OUT"
if printf '%s' "$OUT" | grep -q '::error::'; then
  exit 1
fi
exit 0