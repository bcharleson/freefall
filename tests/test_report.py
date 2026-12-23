"""`freefall report`: the numbers come from the logs, and a broken log never breaks it."""

import json
import os

from freefall import report
from freefall.cli import main


def write(path, *events, tail=""):
    path.write_text("".join(json.dumps(e) + "\n" for e in events) + tail, encoding="utf-8")


def line(command, **clocks):
    return {"type": "timing", "t": 2.0, "command": command, "clocks": clocks}


def logs(tmp_path):
    write(
        tmp_path / "s_1.jsonl",
        {"type": "task_start", "t": 1.0, "task_id": 1, "title": "open a tab", "wall": 100.0, "mode": "drive"},
        {"type": "turn_done", "t": 2.0, "ttft_ms": 400, "input_tokens": 10, "output_tokens": 5},
        *[line("press cmd+t", inference=100 * i) for i in (1, 2, 3)],
        {"type": "run_done", "t": 31.0, "status": "max_turns", "error": "Stopped after 10 turns"},
        {"type": "task_start", "t": 40.0, "task_id": 2, "title": "hello", "wall": 200.0},
        {"type": "run_done", "t": 41.0, "status": "done"},
        {"type": "task_start", "t": 50.0, "task_id": 3, "instant": "scroll", "wall": 300.0},
        tail='{"type": "run_d',
    )
    write(
        tmp_path / "app-2026-12-19.jsonl",
        {"type": "heard", "action": "ignore", "why": "not addressed", "wait_ms": 900},
        {"type": "heard", "action": "request", "why": "named", "wait_ms": 1000, "text": "hello"},
        {"type": "mark", "via": "hands-free", "what": "reply", "ms": 2500},
        {"type": "mark", "via": "hands-free", "what": "end", "ms": 2600, "replied": True},
        {"type": "mark", "via": "typed", "what": "end", "ms": 900, "replied": False},
    )


def test_report_counts_ends_loops_and_latency(tmp_path):
    logs(tmp_path)
    d = report.build(tmp_path)
    assert d["tasks"]["total"] == 3 and d["tasks"]["instant"] == 1
    assert d["tasks"]["by_status"] == {"max_turns": 1, "done": 1, "unfinished": 1}
    assert d["tasks"]["seconds"] == {"n": 2, "p50": 1.0, "p95": 30.0, "max": 30.0}
    assert d["stages_ms"]["inference"] == {"n": 3, "p50": 200, "p95": 300, "max": 300}
    assert d["model"]["input_tokens"] == 10
    worst = d["trouble"][-1]
    assert worst["title"] == "task 1" and worst["repeated"] == {"press cmd+t": 3}
    assert d["hands_free"]["decisions"] == {"ignore: not addressed": 1, "request: named": 1}
    assert d["requests_ms"]["hands-free"]["reply"]["p50"] == 2500
    assert (d["no_reply"], d["ended"]) == (1, 2)


def test_report_prints_and_takes_json(tmp_path, capsys):
    logs(tmp_path)
    assert main(["report", str(tmp_path)]) == 0
    out = capsys.readouterr().out
    assert "ran 3 times: press cmd+t" in out and "From your last word (hands-free)" in out
    assert main(["report", str(tmp_path), "--json"]) == 0
    assert json.loads(capsys.readouterr().out)["tasks"]["total"] == 3


def test_report_skips_old_logs_and_survives_an_empty_folder(tmp_path, capsys):
    logs(tmp_path)
    for p in tmp_path.iterdir():
        os.utime(p, (1, 1))
    assert report.build(tmp_path, days=7)["tasks"]["total"] == 0
    assert report.build(tmp_path, days=0)["tasks"]["total"] == 3
    assert main(["report", str(tmp_path)]) == 0
    assert main(["report", str(tmp_path / "none")]) == 1
    assert "Settings > Telemetry" in capsys.readouterr().err


def test_report_counts_tools_checks_and_the_users_own_wait(tmp_path):
    write(
        tmp_path / "s_2.jsonl",
        {"type": "task_start", "t": 1.0, "task_id": 1, "provider": "ollama:small"},
        line("click 1 2", dispatch=40) | {"extra": {"verdict": "allow", "risk_ms": 12}},
        line("click 3 4", dispatch=60) | {"extra": {"error": "stale_target: the label changed"}},
        line('type "abc"', dispatch=3000) | {"extra": {"verdict": "deny"}},
        {"type": "confirm", "t": 2.0, "ms": 2900, "approved": False},
        {"type": "run_done", "t": 3.0, "status": "done"},
    )
    d = report.build(tmp_path)
    click, typed = d["tools"]
    assert (click["verb"], click["calls"], click["failed"], click["errors"]) == ("click", 2, 1, {"stale_target": 1})
    assert typed["errors"] == {"refused": 1}
    assert d["safety_check_ms"]["p50"] == 12 and d["your_answer_ms"]["p50"] == 2900
    assert "stale_target 1" in report.text(d)


def test_report_compares_models(tmp_path):
    def task(model, ttft, ms, status, seconds):
        return [
            {"type": "task_start", "t": 0.0, "task_id": 1, "provider": model},
            {"type": "turn_done", "t": 1.0, "ttft_ms": ttft, "ms": ms},
            {"type": "run_done", "t": seconds, "status": status},
        ]

    write(
        tmp_path / "s_3.jsonl",
        *task("anthropic:fast", 400, 900, "done", 2.0),
        *task("ollama:slow", 4000, 9000, "max_turns", 30.0),
        *task("anthropic:fast", 600, 1100, "done", 3.0),
        {"type": "task_start", "t": 40.0, "task_id": 9, "instant": "scroll"},
    )
    d = report.build(tmp_path)
    slow, fast = d["models"]  # slowest first token first
    assert (slow["model"], slow["tasks"], slow["finished"]) == ("ollama:slow", 1, 0)
    assert (fast["model"], fast["tasks"], fast["finished"], fast["first_token_ms"]["n"]) == ("anthropic:fast", 2, 2, 2)
    assert "ollama:slow" in report.text(d)


def test_report_says_why_steps_asked_what_changed_nothing_and_which_errors(tmp_path):
    write(
        tmp_path / "s_2.jsonl",
        {"type": "task_start", "t": 1.0, "task_id": 1, "wall": 100.0},
        {"type": "confirm", "ms": 3020, "approved": False, "answered": True, "command": "press", "reason_code": "sends"},
        {"type": "confirm", "ms": 900, "approved": True, "answered": True, "command": "click", "reason_code": "risky_target"},
        {"type": "screen", "command": "click", "changed": False},
        {"type": "screen", "command": "click", "changed": True},
        {"type": "screen", "command": "scroll", "changed": False},
        {"type": "provider_error", "error": "ConnectError"},
        {"type": "run_done", "t": 4.0, "status": "error", "error": "ConnectError"},
    )
    write(
        tmp_path / "app-2026-12-22.jsonl",
        {"type": "confirm", "how": "timeout", "approved": False, "hands_free": True},
        {"type": "confirm", "how": "voice", "approved": True, "hands_free": True},
        {"type": "heard", "action": "request", "why": "named", "words": 6, "task_running": True, "speech_model": "parakeet-tdt-0.6b-v2"},
        {"type": "speech_model_fallback", "error": "AsrModelsError 1"},
    )
    d = report.build(tmp_path, days=0)
    c = d["confirmations"]
    assert c["why"] == {"sends: declined": 1, "risky_target: approved": 1}
    assert c["pill"] == {"timeout (hands-free)": 1, "voice (hands-free)": 1}
    assert d["unchanged"] == {"click": [1, 2], "scroll": [1, 1]}
    assert d["errors"] == {"ConnectError": 1, "provider ConnectError": 1}
    h = d["hands_free"]
    assert h["words"]["p50"] == 6 and h["during_a_task"] == 1 and h["model_fallbacks"] == ["AsrModelsError"]
    out = report.text(d)
    assert "sends: declined" in out and "Screen unchanged" in out and "fell back" in out
