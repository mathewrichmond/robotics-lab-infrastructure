#!/usr/bin/env bash
# node-probe.sh — per-node vLLM test battery for model-update rollouts
# (used by docs/model-update-runbook.md; reusable for any future model update).
#
# Run ON the inference node (or anywhere that can reach its ports):
#   ./node-probe.sh MODEL [BASE_URL] [METRICS_URL] [SENTINEL]
#     MODEL       served model name to probe (e.g. qwen3.8, qwen4)
#     BASE_URL    default http://localhost:8000
#     METRICS_URL default http://localhost:8000 (vLLM serves /metrics on the
#                 main API port; the old :9005 publish is stale - nothing
#                 listens on container 8005)
#     SENTINEL    expected reply word; default NODE-OK (the router probe
#                 uses ROUTER-OK to prove the request took the router path)
#
# Probes: (1) /v1/models lists MODEL, (2) /health, (3) chat completion
# (non-streaming, reasoning on), (4) tool-call, (5) engine metrics counters.
# Prints a PASS/FAIL summary and exits non-zero on any failure.
# Dependencies: curl, python3. No secrets required.
# NOTE: deliberately flat (no function defs, no `local`, no mixed single- and
# double-quote word segments) so it also runs on macOS bash 3.2 from the
# gateway; works unchanged on the lab hosts (bash 5.x). No `set -u`:
# positional-default assignments (`${4:-...}`) plus set -u trigger
# false "unbound variable" errors on both macOS bash 3.2 and host bash 5.2.

MODEL="${1:?usage: node-probe.sh MODEL [BASE_URL] [METRICS_URL] [SENTINEL]}"
BASE="${2:-http://localhost:8000}"
METRICS="${3:-http://localhost:8000}"
SENTINEL="${4:-NODE-OK}"
PASS=0
FAIL=0
NP_BODY=/tmp/node-probe-body.json
NP_METRICS=/tmp/node-probe-metrics.txt

# request payloads: built with printf %s (NOT in-string variable expansion).
# macOS bash 3.2 silently mangles $VAR expansions inside long escaped-quote
# words (the sentinel came through empty); printf arguments are safe.

CHAT_MSGS=$(printf '[{"role":"user","content":"Reply with exactly: %s"}]' "$SENTINEL")
CHAT_BODY=$(printf '{"model":"%s","messages":%s,"max_tokens":1024,"extra_body":{"reasoning_effort":"low"}}' "$MODEL" "$CHAT_MSGS")
TOOL_BODY=$(printf '{"model":"%s","max_tokens":120,"tools":[{"type":"function","function":{"name":"get_weather","description":"Get the weather","parameters":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}}],"messages":[{"role":"user","content":"What is the weather in Tokyo? Use the tool."}]}' "$MODEL")

echo "== node-probe: model=$MODEL base=$BASE sentinel=$SENTINEL"

# 1. /v1/models lists MODEL
code="$(curl -s --max-time 30 -o "$NP_BODY" -w '%{http_code}' "$BASE/v1/models")" || code="ERR"
echo "  /v1/models -> $code"
if [ "$code" = "200" ] && python3 - "$MODEL" "$NP_BODY" <<'PYEOF'
import json, sys
want, body = sys.argv[1], sys.argv[2]
d = json.load(open(body))
sys.exit(0 if any(m.get("id") == want for m in d.get("data", [])) else 1)
PYEOF
then echo "  PASS: /v1/models lists '$MODEL'"; PASS=$((PASS+1))
else echo "  FAIL: /v1/models does not list '$MODEL' (http $code)"; FAIL=$((FAIL+1))
fi

# 2. /health
code="$(curl -s --max-time 30 -o /dev/null -w '%{http_code}' "$BASE/health")" || code="ERR"
if [ "$code" = "200" ]; then echo "  PASS: /health -> 200"; PASS=$((PASS+1))
else echo "  FAIL: /health -> $code"; FAIL=$((FAIL+1))
fi

# 3. chat completion (reasoning on, low effort)
START=$(date +%s)
code="$(curl -s --max-time 300 -o "$NP_BODY" -w '%{http_code}' -X POST "$BASE/v1/chat/completions" -H 'Content-Type: application/json' -d "$CHAT_BODY")" || code="ERR"
ELAPSED=$(( $(date +%s) - START ))
echo "  chat -> $code (${ELAPSED}s)"
if [ "$code" = "200" ]; then
  if python3 - "$NP_BODY" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
m = d["choices"][0]["message"]
content = (m.get("content") or "").strip()
reason = m.get("reasoning_content") or m.get("reasoning") or ""
print("    content:", content[:100])
print("    reasoning:", reason[:80])
print("    usage:", d.get("usage"))
sys.exit(0 if content else 1)
PYEOF
  then echo "  PASS: chat completion returned content in ${ELAPSED}s"; PASS=$((PASS+1))
  else echo "  FAIL: chat completion returned no content"; FAIL=$((FAIL+1))
  fi
else echo "  FAIL: chat completion failed (http $code)"; FAIL=$((FAIL+1))
fi

# 4. tool call
code="$(curl -s --max-time 300 -o "$NP_BODY" -w '%{http_code}' -X POST "$BASE/v1/chat/completions" -H 'Content-Type: application/json' -d "$TOOL_BODY")" || code="ERR"
echo "  tool-call -> $code"
if [ "$code" = "200" ] && python3 - "$NP_BODY" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
tc = (d["choices"][0].get("message") or {}).get("tool_calls")
print("    tool_calls:", json.dumps(tc)[:160] if tc else None)
sys.exit(0 if tc else 1)
PYEOF
then echo "  PASS: tool-call returned a function call"; PASS=$((PASS+1))
else echo "  FAIL: tool-call probe failed (http $code)"; FAIL=$((FAIL+1))
fi

# 5. engine metrics counters
code="$(curl -s --max-time 15 -o "$NP_METRICS" -w '%{http_code}' "$METRICS/metrics")" || code="ERR"
echo "  metrics -> $code"
if [ "$code" = "200" ]; then
  echo "  PASS: metrics endpoint reachable"; PASS=$((PASS+1))
  grep -E '^vllm:generation_tokens_total|^vllm:num_requests_running' "$NP_METRICS" | head -4 | sed 's/^/    /' || true
else echo "  WARN: metrics endpoint unreachable (http $code) - non-fatal"; fi

echo "== summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
