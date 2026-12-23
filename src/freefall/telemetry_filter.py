"""What an app session's log may hold: what Freefall did, never what was said,
typed, read, opened or answered.

An allowlist, not a scrubber: a password in plain words has no shape a pattern
could find, so a string is kept only when its field is listed here and it looks
like a code. Numbers and flags are kept (field names come from the code, never
from the user). Anything new is dropped until it is listed.

`freefall report` reads old logs through the same filter, so words an earlier
version wrote are not shown either. Applying it twice changes nothing.
"""

from __future__ import annotations

import re
from typing import Any

from .act.keys import parse_combo
from .commands import VERB_ALIASES, VERBS

# Fields whose values are the code's own words (a mode, a model, a status).
CODES = frozenset(
    "type mode provider decider stt status instant verdict skipped risk_backend backend result via what state action "
    "task_id cmd_id run version platform speech_model reason_code how".split()
)
COMMANDS = frozenset({"command", "line", "raw"})
# Short fixed phrases, only in these events ("not addressed", "user input").
PHRASES = {"heard": "why", "interrupt": "reason", "interrupt_ignored": "reason"}
NESTED = frozenset({"clocks", "extra"})

_CODE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:/+-]{0,79}")
_PHRASE = re.compile(r"[a-z][a-z ]{0,39}")
_ERROR_CODE = re.compile(r"([a-z][a-z0-9]*(?:_[a-z0-9]+)*)(?::|$)")
_ERROR_CLASS = re.compile(r"([A-Z][A-Za-z]{2,40}(?:Error|Timeout|Exception|Exit|Interrupt))\b")
_HTTP = re.compile(r"(?<![\w.])([45]\d\d)(?![\w.])")
_WORD = re.compile(r"\s*(?:ink\s+)?([A-Za-z_]+)(.*)", re.S)
_KEY_VERBS = frozenset({"press", "hold", "release"})
_SHORTCUT_KEYS = frozenset({"cmd", "control", "fn", "rightcmd", "rightcontrol"})


def command(line: str) -> str:
    """The verb, and the keys of a shortcut ("press cmd+t"). A key that types a
    character shows as "<key>": pressed one by one they would spell a password."""
    m = _WORD.match(line)
    word = m.group(1).lower() if m else ""
    verb = VERB_ALIASES.get(word, word)
    if line in (f"{verb} <key>", "other"):
        return line  # already filtered
    if verb not in VERBS and verb != "repeat":  # an instant command ("again")
        return "other"
    if verb not in _KEY_VERBS:
        return verb
    keys = parse_combo(m.group(2).strip(" ()\"'"))
    if not keys:
        return verb  # `press #4`, `hold mouse`
    typed = [k for k in keys if len(k) == 1]
    if typed and not _SHORTCUT_KEYS.intersection(keys):
        return f"{verb} <key>"
    return f"{verb} {'+'.join(keys)}"


def error_code(text: str) -> str:
    """The kind of error: the client's code, the exception's class or the HTTP
    status. Never the message, which can quote the screen or the request."""
    text = text.strip()
    if m := _ERROR_CODE.match(text):
        return m.group(1)[:40]
    if m := _HTTP.search(text):
        return f"http_{m.group(1)}"
    # "Task failed: ConnectError: ..." names its class after a prefix.
    if m := _ERROR_CLASS.search(text):
        return m.group(1)
    return "other"


class ContentFilter:
    """One per log: it numbers a task's commands, so a repeat shows as the same
    number without the command being written down."""

    def __init__(self) -> None:
        self._seen: dict[int, int] = {}

    def __call__(self, event: dict[str, Any]) -> dict[str, Any]:
        kind = event.get("type")
        if kind == "task_start":
            self._seen = {}
        out = self._fields(event, PHRASES.get(kind) if isinstance(kind, str) else None)
        out["type"] = kind if isinstance(kind, str) and _CODE.fullmatch(kind) else "other"
        raw = event.get("command")
        if isinstance(raw, str) and "same" not in event:
            out["same"] = self._seen.setdefault(hash(raw), len(self._seen) + 1)
        return out

    def _fields(self, fields: dict[str, Any], phrase: str | None = None) -> dict[str, Any]:
        out: dict[str, Any] = {}
        for key, value in fields.items():
            if value is None or isinstance(value, (bool, int, float)):
                out[key] = value
            elif key in NESTED and isinstance(value, dict):
                out[key] = self._fields(value)
            elif not isinstance(value, str):
                continue
            elif key in COMMANDS:
                out[key] = command(value)
            elif key == "error":
                out[key] = error_code(value)
            elif key == "front":  # the app in front, by name
                out[key] = value[:64]
            elif (key in CODES and _CODE.fullmatch(value)) or (key == phrase and _PHRASE.fullmatch(value)):
                out[key] = value
        return out
