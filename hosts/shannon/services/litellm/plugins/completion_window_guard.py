"""Completion-window guard — LiteLLM proxy custom callback.

Why: OpenAI-style clients (VS Code Copilot via the LiteLLM extension,
OpenHands, ...) tune `max_completion_tokens` to the LARGEST window in the
`qwen4` group — 262144, spark's 256K. The qwen4 group is mixed-window:
spark serves 256K but oppy only ~70K (max_model_len=71680, re-fit
2026-12-20; was 98304/96K until then). With weighted
routing (2026-12-18) ~70% of requests land on oppy, and vLLM hard-rejects
prompt+completion overruns with a 400 that LiteLLM will NOT fail over:

    OpenAIException - max_completion_tokens=262144 cannot be greater
    than max_model_len=<oppy window>. ... No fallback was attempted.

(the router's pre-call context check filters on PROMPT tokens vs
max_input_tokens only — it never sees the client's completion request).

Fix at the router so any client keeps working without per-client config:
pre-call, clamp max_completion_tokens / max_tokens so that
prompt_estimate + completion <= the SMALLEST window in the group. The
clamped request is then valid on BOTH nodes, so weighted routing and
session affinity are unaffected; spark simply gets a (harmless) smaller
completion ceiling, which no real request needed anyway — the 262144 value
is a client default, not a requirement.

The prompt estimate is deliberately conservative (chars/3 overestimates
tokens for English text, so the clamp lands tighter than needed rather
than overflowing). Huge prompts (>~95K) are the router pre-call check's
job — those go to spark up front, where the clamp never binds.

Wiring: mounted read-only next to the proxy config as
/app/config/completion_window_guard.py and referenced from config.yaml as
    litellm_settings:
      callbacks:
        - qwen_reasoning_effort_map.reasoning_effort_remapper
        - completion_window_guard.completion_window_guard
The proxy's config callback loader resolves dotted names relative to the
config file's directory, so no PYTHONPATH or image change is needed.

Delivery: scripts/model-update/router-sync.sh copies
hosts/shannon/services/litellm/plugins/ -> ~/gateway-stack/services/litellm/plugins/.
"""

from litellm.integrations.custom_logger import CustomLogger

# Only the mixed-window group needs the guard. A future single-window or
# larger-window model must NOT be clamped at oppy's cap, so filter by group.
GUARDED_MODEL_PREFIXES = ("qwen4",)

# oppy max_model_len (~70K window, re-fit 2026-12-20 — was 98304 from
# 2026-12-17). The guard sizes requests to fit the SMALLEST deployment in
# the group; keep in sync if oppy's --max-model-len changes (see
# hosts/oppy/docker-compose.yml VLLM_MAX_MODEL_LEN).
SMALLEST_WINDOW_TOKENS = 71680

# Headroom for chat-template overhead / tokenizer drift between the
# chars/3 estimate and vLLM's real count.
SAFETY_MARGIN_TOKENS = 2048

# Floor: never clamp below this — a request that can't emit even this is
# broken for other reasons and the engine will say so.
MIN_COMPLETION_TOKENS = 512

# Rough fixed token cost per non-text multimodal part (image/audio tokens).
_NON_TEXT_PART_TOKENS = 1024


def _estimate_prompt_tokens(messages) -> int:
    chars = 0
    for m in messages or []:
        content = m.get("content") if isinstance(m, dict) else None
        if isinstance(content, str):
            chars += len(content)
        elif isinstance(content, list):
            for part in content:
                if isinstance(part, dict) and part.get("type") == "text":
                    chars += len(part.get("text") or "")
                elif isinstance(part, dict):
                    chars += _NON_TEXT_PART_TOKENS * 3  # ~3 chars/token equivalent
    # ~3 chars per token (conservative overestimate for English), plus a
    # per-message envelope allowance for roles/wrappers.
    return chars // 3 + len(messages or []) * 8


class CompletionWindowGuard(CustomLogger):
    def _clamp(self, data: dict) -> dict:
        model = str(data.get("model") or "")
        if not model.startswith(GUARDED_MODEL_PREFIXES):
            return data

        try:
            prompt_tokens = _estimate_prompt_tokens(data.get("messages"))
        except Exception:
            # Never let the guard break a request it can't measure.
            return data
        budget = SMALLEST_WINDOW_TOKENS - prompt_tokens - SAFETY_MARGIN_TOKENS

        for key in ("max_completion_tokens", "max_tokens"):
            requested = data.get(key)
            if requested is None:
                continue
            try:
                requested = int(requested)
            except (TypeError, ValueError):
                continue
            capped = max(min(requested, budget), MIN_COMPLETION_TOKENS)
            if capped < requested:
                data[key] = capped
        return data

    def pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        return self._clamp(data)

    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        return self._clamp(data)


completion_window_guard = CompletionWindowGuard()