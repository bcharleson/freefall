"""App telemetry holds what Freefall did, never what was said, typed, read or opened.

Every value here is made up."""

import json

import pytest

from freefall import report
from freefall.clock import ActionTiming, SessionClock
from freefall.telemetry import Telemetry, read_run
from freefall.telemetry_filter import ContentFilter, command, error_code

SECRET = "hunter2-SYNTHETIC"


def test_no_text_field_reaches_the_file(tmp_path):
    tele = Telemetry(tmp_path, SessionClock(), session_id="s_x", content=False)
    tele.event("task_start", task_id=1, mode="drive", title=f"log in with {SECRET}", provider="anthropic:claude-x")
    tele.event("turn", turn=1, context=f"Task: {SECRET}", front="Safari", elements=4)
    tele.event("turn_done", turn=1, text=f'type "{SECRET}"', prose=[SECRET], ttft_ms=400)
    timing = ActionTiming(1, 0, f'type #3 "{SECRET}"', extra={"error": f"ax_failed: {SECRET}", "verdict": "deny"})
    tele.event("timing", **timing.to_dict())
    tele.event("timing", **ActionTiming(1, 1, f'open "https://x.test/?token={SECRET}"').to_dict())
    tele.event("rejected", raw=f"my password is {SECRET}", reason=f"unknown {SECRET}")
    tele.event("provider_error", error=f"HTTPStatusError: 401 {SECRET}")
    tele.event("point", instruction=SECRET, detail=SECRET, lines=[SECRET], step_ms=[1.0])
    tele.event("a_later_event", something_new=SECRET, nested={"deep": SECRET}, status=f"{SECRET} with spaces")
    tele.event("run_done", status="done", summary=SECRET, error=None)
    tele.close()
    assert SECRET not in tele.path.read_text() and "x.test" not in tele.path.read_text()
    events = read_run(tele.path)
    assert events[1]["front"] == "Safari" and events[0]["provider"] == "anthropic:claude-x"
    assert events[3]["command"] == "type" and events[3]["extra"] == {"error": "ax_failed", "verdict": "deny"}
    assert events[6]["error"] == "http_401"


@pytest.mark.parametrize(
    "line, kept",
    [
        ('type "a b"', "type"),
        ("press cmd+shift+t", "press cmd+shift+t"),
        ("press return", "press return"),
        ("press h", "press <key>"),
        ("press shift+h", "press <key>"),
        ("press option+2", "press <key>"),
        ("press 7", "press <key>"),
        ("press #12", "press"),
        ("click 10 20", "click"),
        ("my password is x", "other"),
        ("", "other"),
    ],
)
def test_command_keeps_the_verb_and_shortcuts_only(line, kept):
    assert command(line) == kept


def test_filtering_twice_changes_nothing():
    f = ContentFilter()
    for line in ('type "a"', "press h", "press cmd+t", "press return", "nonsense"):
        once = f({"type": "timing", "command": line, "extra": {"error": "ax_failed: x"}})
        assert ContentFilter()(once) == once


def test_error_code_never_keeps_the_message():
    assert error_code("stale_target: 'Pay 300'") == "stale_target"
    assert error_code("ReadTimeout: api.example") == "ReadTimeout"
    assert error_code("The server said 529 overloaded") == "http_529"
    assert error_code("Could not find Aunt May") == "other"


def test_repeats_show_without_the_words():
    f = ContentFilter()
    same = [f({"type": "timing", "command": c})["same"] for c in ('say "a"', 'say "b"', 'say "a"')]
    assert same == [1, 2, 1]
    f({"type": "task_start"})
    assert f({"type": "timing", "command": 'say "b"'})["same"] == 1
    assert f({"type": "timing", "command": "say", "same": 7})["same"] == 7


def test_report_hides_words_an_older_version_logged(tmp_path):
    old = [
        {"type": "task_start", "t": 1.0, "task_id": 1, "title": SECRET, "wall": 1.0},
        *[{"type": "timing", "command": f'type "{SECRET}"', "clocks": {}}] * 3,
        {"type": "run_done", "t": 2.0, "status": "error", "error": f"Oops {SECRET}"},
    ]
    (tmp_path / "s_old.jsonl").write_text("".join(json.dumps(e) + "\n" for e in old))
    (tmp_path / "app-2026-12-18.jsonl").write_text(
        json.dumps({"type": "request", "via": "typed", "text": SECRET})
        + "\n"
        + json.dumps({"type": "mic_failed", "error": f"Device {SECRET}"})
        + "\n"
    )
    d = report.build(tmp_path)
    assert SECRET not in json.dumps(d) + report.text(d)
    assert d["trouble"][0]["repeated"] == {"type": 3}


def test_an_error_class_after_a_prefix_is_kept_and_a_reason_is_a_code():
    from freefall.safety.gate import reason_code
    from freefall.telemetry_filter import ContentFilter, error_code

    assert error_code("Task failed: ConnectError: [Errno 8] api.example.test") == "ConnectError"
    assert reason_code('target is button "Delete Q3 report"') == "risky_target"
    assert reason_code('target is button "OK" in dialog "Delete it?"') == "risky_target_in_dialog"
    assert reason_code("sends: cmd+return") == "sends"
    assert reason_code("risk 0.81 >= 0.5") == "risk_score"
    assert reason_code("sends again: a message was already sent in turn 2 of this task") == "sends_again"
    assert reason_code('always asks: payment: button "Pay Ann 40"') == "payment"
    assert reason_code("always asks: credentials: the focused field is a password field, or could not be read") == "credentials"
    assert reason_code("always asks: the element table for this frame could not be read") == "unread_target"
    assert reason_code("something new") == "other" and reason_code("") == ""
    kept = ContentFilter()({"type": "confirm", "reason_code": "risky_target", "command": 'click #4 "Delete Q3"', "how": "voice"})
    assert kept["reason_code"] == "risky_target" and kept["command"] == "click" and "Delete" not in json.dumps(kept)
