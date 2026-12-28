"""Qwen4 reasoning_effort remap — LiteLLM proxy custom callback.

Why: OpenAI-style clients (VS Code Copilot via the LiteLLM extension,
OpenHands, Continue, ...) send `reasoning_effort: "medium"` (OpenAI's
minimal|low|medium|high scale). The Qwen4 vLLM engines only accept
`off | low | high | xhigh` and hard-reject "medium" with a 400 that no
failover can fix (the value is invalid on BOTH nodes):

    OpenAIException - unsupported Qwen4 reasoning_effort "medium";
    expected xhigh, high, low, or off

Fix at the router so every client keeps working without per-client config:
translate OpenAI-style effort levels onto Qwen4's scale pre-call. Unknown
values are dropped (the engines' own default then applies — that is the
behavior every pre-2026-12-17 client saw).

Wiring: mounted read-only next to the proxy config as
/app/config/qwen_reasoning_effort_map.py and referenced from config.yaml as
    litellm_settings:
      callbacks: ["qwen_reasoning_effort_map.reasoning_effort_remapper"]
The proxy's config callback loader resolves dotted names relative to the
config file's directory, so no PYTHONPATH or image change is needed.

Delivery: scripts/model-update/router-sync.sh copies
hosts/shannon/services/litellm/plugins/ -> ~/gateway-stack/services/litellm/plugins/.
"""

from litellm.integrations.custom_logger import CustomLogger

# OpenAI-style effort -> Qwen4 scale (off | low | high | xhigh).
# "medium" is OpenAI's default mid tier; Qwen4's tiers are off < low < high <
# xhigh, so medium lands on high (explicit user intent = quality first; oppy
# decodes ~640 tok/s so the extra thinking tokens are cheap there).
_EFFORT_MAP = {
    "minimal": "low",
    "low": "low",
    "medium": "high",
    "high": "high",
    "xhigh": "xhigh",
    "none": "off",
    "off": "off",
}


class ReasoningEffortRemapper(CustomLogger):
    def _remap(self, data: dict) -> dict:
        effort = data.get("reasoning_effort")
        if effort is not None:
            mapped = _EFFORT_MAP.get(str(effort).strip().lower())
            if mapped is None:
                # Unknown value: drop it and let the engine default apply
                # rather than forwarding something the engine will reject.
                data.pop("reasoning_effort", None)
            else:
                data["reasoning_effort"] = mapped
        return data

    def pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        return self._remap(data)

    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        return self._remap(data)


reasoning_effort_remapper = ReasoningEffortRemapper()