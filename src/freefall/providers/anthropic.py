"""Anthropic Messages API (streaming SSE) over httpx."""

from __future__ import annotations

from typing import AsyncIterator, Sequence

from ._http import sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

API_VERSION = "2023-06-01"

# Thinking delays the first command and counts against max_tokens, so it is off
# where the model allows that and at low effort where it does not (the same as
# the other providers). Sent only to models known to take it.
THINKING_HEADROOM = 2048
_OFF = {"thinking": {"type": "disabled"}}
_LOW = {"output_config": {"effort": "low"}}
THINKING = {
    "claude-haiku-5-5": _OFF,
    "claude-sonnet-5-5": {"thinking": {"type": "between_tools"}},  # its "off"
    "claude-sonnet-5": _OFF,
    "claude-opus-5-5": _LOW,
    "claude-opus-5": _LOW,  # takes "disabled", but then writes stray tags into the reply
    "claude-fable-5-2": _LOW,
    "claude-fable-5-1": _LOW,
    "claude-fable-5": _LOW,
}


def thinking_settings(model: str, effort: str = "") -> dict:
    """The request fields for thinking; `effort` is the user's reasoning_effort."""
    if model not in THINKING:
        return {}
    if effort and effort != "none":
        return {"output_config": {"effort": effort}}
    return dict(THINKING[model])


def _thinking_refused(exc: ProviderError) -> bool:
    text = str(exc).lower()
    return text.startswith("http 400 from ") and ("thinking" in text or "effort" in text)


def build_payload(
    model: str, messages: list[Message], images: Sequence[Frame], max_tokens: int, thinking: dict | None = None
) -> dict:
    system = "\n\n".join(m.content for m in messages if m.role == "system")
    convo: list[dict] = []
    for m in messages:
        if m.role == "system":
            continue
        convo.append({"role": m.role, "content": [{"type": "text", "text": m.content}]})
    if images:
        if not convo or convo[-1]["role"] != "user":
            convo.append({"role": "user", "content": []})
        blocks = [
            {"type": "image", "source": {"type": "base64", "media_type": f.mime, "data": f.b64()}} for f in images
        ]
        # Images before the text of the last user turn, as Anthropic recommends.
        convo[-1]["content"] = blocks + convo[-1]["content"]
    thinking = thinking or {}
    if "output_config" in thinking:  # the model may think: room for it on top of the reply
        max_tokens += THINKING_HEADROOM
    payload = {"model": model, "max_tokens": max_tokens, "messages": convo, "stream": True, **thinking}
    if system:
        payload["system"] = system
    return payload


class AnthropicProvider:
    supports_images = True
    supports_audio_in = False

    def __init__(self, model: str, api_key: str | None, base_url: str, effort: str = ""):
        self.model = model
        self.thinking = thinking_settings(model, effort.strip().lower())
        self.name = f"anthropic:{model}"
        self._key = api_key
        self.base_url = base_url
        self.timing = StreamTiming()

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
    ) -> AsyncIterator[str]:
        if not self._key:
            raise ProviderError("no Anthropic API key (set ANTHROPIC_API_KEY)")
        self.timing = StreamTiming()
        headers = {"x-api-key": self._key, "anthropic-version": API_VERSION, "content-type": "application/json"}
        payload = build_payload(self.model, messages, images, max_tokens, self.thinking)
        try:
            async for text in self._events(headers, payload):
                yield text
            return
        except ProviderError as exc:
            # An HTTP 400 comes before any text, so nothing was yielded yet.
            if not self.thinking or not _thinking_refused(exc):
                raise
        self.thinking = {}
        async for text in self._events(headers, build_payload(self.model, messages, images, max_tokens + THINKING_HEADROOM)):
            yield text

    async def _events(self, headers: dict, payload: dict) -> AsyncIterator[str]:
        async for ev in sse_json(
            f"{self.base_url}/messages",
            headers=headers,
            payload=payload,
            timing=self.timing,
            base_url=self.base_url,
            model_spec=self.name,
        ):
            kind = ev.get("type")
            if kind == "content_block_delta":
                delta = ev.get("delta")
                if not isinstance(delta, dict):
                    raise ProviderError("Anthropic sent an invalid content block delta")
                if delta.get("type") != "text_delta":
                    continue
                text = delta.get("text")
                if not isinstance(text, str):
                    raise ProviderError("Anthropic sent an invalid content block delta")
                if text:
                    self.timing.mark_token()
                    yield text
            elif kind == "message_start":
                usage = ev.get("message", {}).get("usage", {})
                self.timing.input_tokens = usage.get("input_tokens")
            elif kind == "message_delta":
                self.timing.output_tokens = ev.get("usage", {}).get("output_tokens")
                if (ev.get("delta") or {}).get("stop_reason") == "max_tokens":
                    self.timing.truncated = True
            elif kind == "error":
                raise ProviderError(f"Anthropic error: {ev.get('error', {}).get('type', 'unknown')}")
            elif kind == "message_stop":
                self.timing.mark_done()
                return
        raise ProviderError("Anthropic stream ended before message_stop")


def create(model: str, config) -> AnthropicProvider:
    return AnthropicProvider(model, config.api_key("anthropic"), config.base_url("anthropic"), config.reasoning_effort)
