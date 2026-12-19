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
    assert worst["title"] == "open a tab" and worst["repeated"] == {"press cmd+t": 3}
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
    assert "Keep a detailed log" in capsys.readouterr().err
