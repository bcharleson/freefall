"""`custom:<model>`: one endpoint the user set up (Settings > Models, or `serve
--endpoint-url`), in any of the four formats the other adapters speak.

It has its own address and key, apart from every company's: pointing
`openai` at another server would also move the safety check and
speech-to-text there, and `OPENAI_API_KEY` must never reach it.
"""

from __future__ import annotations

from ..commands import model_space
from ..config import ENDPOINT_FORMATS, ConfigError

# The adapters refuse to start without a key, and OpenAI Responses would take
# OPENAI_API_KEY from the environment: a server without one gets this word.
NO_KEY = "no-key"


def create(model: str, config):
    url = config.base_url("custom")  # refuses credentials in it, and http:// to another computer
    if not url:
        raise ConfigError("the custom endpoint has no address (Settings > Models, or serve --endpoint-url)")
    key = config.api_key("custom")
    kind = config.endpoint_format
    if kind == "openai-chat":
        from .openai_compatible import OpenAICompatibleProvider, is_ollama

        think_off = is_ollama("custom", url) and not config.ollama_think(model) and not config.reasoning_effort
        provider = OpenAICompatibleProvider(
            model, key, url, vendor="custom", think_off=think_off, reasoning_effort=config.reasoning_effort
        )
    elif kind == "openai-responses":
        from .openai_responses import OpenAIResponses

        provider = OpenAIResponses(model, api_key=key or NO_KEY, base_url=url)
    elif kind == "anthropic":
        from .anthropic import AnthropicProvider

        provider = AnthropicProvider(model, key or NO_KEY, url, config.reasoning_effort)
    elif kind == "gemini":
        from .gemini import GeminiProvider

        provider = GeminiProvider(model, key or NO_KEY, url)
    else:
        raise ConfigError(f"unknown endpoint_format {kind!r}; use one of {', '.join(ENDPOINT_FORMATS)}")
    provider.name = f"custom:{model}"
    if kind in ("openai-responses", "anthropic"):  # a server of other companies' models
        provider.coordinate_space = model_space(model)
    return provider
