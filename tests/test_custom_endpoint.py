"""custom:<model> against a mock server on loopback. No real keys or servers."""

import asyncio
import json
import threading
from argparse import Namespace
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

from freefall import cli
from freefall.config import ENDPOINT_FORMATS, ConfigError, load_config
from freefall.providers import get_provider
from freefall.providers.base import Frame, Message, ProviderError
from freefall.safety import egress

REPLIES = {
    "openai-chat": [
        {"choices": [{"delta": {"content": "click 1 2"}}]},
        {"choices": [], "usage": {"prompt_tokens": 7, "completion_tokens": 3}},
    ],
    "openai-responses": [
        {"type": "response.output_text.delta", "delta": "click 1 2"},
        {"type": "response.completed", "response": {"usage": {"input_tokens": 7, "output_tokens": 3}}},
    ],
    "anthropic": [
        {"type": "message_start", "message": {"usage": {"input_tokens": 7}}},
        {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "click 1 2"}},
        {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 3}},
        {"type": "message_stop"},
    ],
    "gemini": [
        {
            "candidates": [{"content": {"parts": [{"text": "click 1 2"}]}}],
            "usageMetadata": {"promptTokenCount": 7, "candidatesTokenCount": 3},
        }
    ],
}
PATHS = {
    "openai-chat": "/v1/chat/completions",
    "openai-responses": "/v1/responses",
    "anthropic": "/v1/messages",
    "gemini": "/v1/models/test-model:streamGenerateContent?alt=sse",
}
# Synthetic, and set in the environment to prove none of them leaves.
OTHER_KEYS = {
    name: f"synthetic-{name.lower()}"
    for name in ("OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY", "OPENAI_COMPATIBLE_API_KEY")
}


@pytest.fixture
def server():
    seen = []

    class Handler(BaseHTTPRequestHandler):
        status = 200

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            seen.append((self.path, {k.lower(): v for k, v in self.headers.items()}, body))
            kind = next(k for k, path in PATHS.items() if path == self.path)
            self.send_response(Handler.status)
            self.send_header("content-type", "text/event-stream")
            self.end_headers()
            for event in REPLIES[kind]:
                self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())

        def log_message(self, *args):
            pass

    httpd = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    httpd.seen, httpd.handler = seen, Handler
    httpd.url = f"http://127.0.0.1:{httpd.server_port}/v1"
    yield httpd
    httpd.shutdown()
    httpd.server_close()


@pytest.fixture(autouse=True)
def environment(monkeypatch):
    for name, value in OTHER_KEYS.items():
        monkeypatch.setenv(name, value)
    for name in ("FREEFALL_ENDPOINT_KEY", "FREEFALL_CUSTOM_BASE_URL", "FREEFALL_ALLOW_CLEARTEXT_BASE_URL"):
        monkeypatch.delenv(name, raising=False)


def config(url, kind="openai-chat", **more):
    return load_config(overrides={"base_urls": {"custom": url}, "endpoint_format": kind, **more})


def say(cfg, images=()):
    provider = get_provider("custom:test-model", cfg)

    async def collect():
        return "".join([t async for t in provider.stream([Message("user", "hi")], images=images, max_tokens=64)])

    return asyncio.run(collect()), provider


@pytest.mark.parametrize("kind", ENDPOINT_FORMATS)
def test_each_format_streams_text_usage_and_a_picture(server, kind):
    frame = Frame(jpeg=b"synthetic", width=4, height=3, t=0.0)
    text, provider = say(config(server.url, kind), [frame])
    path, _, body = server.seen[0]
    assert (text, path) == ("click 1 2", PATHS[kind])
    assert provider.name == "custom:test-model"
    assert (provider.timing.input_tokens, provider.timing.output_tokens) == (7, 3)
    assert "c3ludGhldGlj" in json.dumps(body)  # the picture, base64
    limit = "2112" if kind == "gemini" else "64"  # Gemini's counts 2048 tokens of thinking
    assert f": {limit}" in json.dumps(body)


@pytest.mark.parametrize("kind", ENDPOINT_FORMATS)
def test_another_companys_key_never_reaches_the_endpoint(server, kind):
    say(config(server.url, kind))
    sent = json.dumps(server.seen[0][1:])
    assert not [value for value in OTHER_KEYS.values() if value in sent]


@pytest.mark.parametrize("kind", ENDPOINT_FORMATS)
def test_the_endpoints_own_key_is_sent(server, kind, monkeypatch):
    monkeypatch.setenv("FREEFALL_ENDPOINT_KEY", "synthetic-endpoint-key")
    say(config(server.url, kind))
    assert "synthetic-endpoint-key" in " ".join(server.seen[0][1].values())


def test_the_key_is_scrubbed_from_an_error(server, monkeypatch):
    monkeypatch.setenv("FREEFALL_ENDPOINT_KEY", "synthetic-endpoint-key")
    monkeypatch.setitem(REPLIES, "openai-chat", [{"error": {"message": "bad key synthetic-endpoint-key"}}])
    with pytest.raises(ProviderError) as caught:
        say(config(server.url))
    assert "synthetic-endpoint-key" not in str(caught.value)


def test_reasoning_effort_is_sent_only_when_set(server):
    say(config(server.url))
    say(config(server.url, reasoning_effort="low"))
    assert [body.get("reasoning_effort") for _, _, body in server.seen] == [None, "low"]


def test_openais_address_is_not_the_endpoints(server):
    assert config(server.url).base_url("openai") != server.url


@pytest.mark.parametrize("url", ["http://models.example.test/v1", "https://user:pass@models.example.test/v1"])
def test_cleartext_and_credentials_in_the_address_are_refused(url):
    with pytest.raises(ValueError, match="base URL"):
        get_provider("custom:test-model", config(url))


def test_an_address_and_a_known_format_are_needed():
    with pytest.raises(ConfigError, match="no address"):
        get_provider("custom:test-model", config(""))
    with pytest.raises(ConfigError, match="unknown endpoint_format"):
        get_provider("custom:test-model", config("http://127.0.0.1:1/v1", "soap"))


def test_only_a_loopback_endpoint_counts_as_on_this_computer():
    assert egress.is_local("provider", "custom:m", config("http://127.0.0.1:8000/v1"))
    assert not egress.is_local("provider", "custom:m", config("https://models.example.test/v1"))


def test_a_local_endpoint_keeps_the_safety_check_on_this_computer():
    cfg = config("http://127.0.0.1:8000/v1", provider="custom:m")
    egress.keep_local(cfg)
    assert cfg.decider == "local"


def test_serve_takes_the_endpoint_from_flags():
    args = Namespace(
        provider="custom:m",
        endpoint_url="http://127.0.0.1:8000/v1",
        endpoint_format="anthropic",
        reasoning_effort="low",
        max_tokens=500,
    )
    cfg = cli._config_from_args(args)
    assert cfg.base_url("custom") == "http://127.0.0.1:8000/v1"
    assert (cfg.endpoint_format, cfg.reasoning_effort, cfg.max_tokens) == ("anthropic", "low", 500)
