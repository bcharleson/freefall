"""`freefall report`: what the local logs say about speed and failures.

Reads two kinds of JSONL from one folder, and nothing else:

- the brain's, one file per session (telemetry.py): every turn, command and
  clock, and how each task ended;
- the app's, `app-YYYY-MM-DD.jsonl` (EventLog.swift): what hands-free heard and
  decided, and how long each request took from the user's last word to the
  first thing on screen and the first action.

A line that cannot be read ends that file, never the report.
"""

from __future__ import annotations

import time
from collections import Counter
from pathlib import Path
from typing import Any

from .telemetry import RunRecordError, iter_run

APP_LOGS = Path.home() / "Library/Logs/Freefall/sessions"
GOOD = {"done", "asked"}
# One line run this often in one task is a loop, not progress.
REPEATED = 3
STAGES = {
    "observation": "see the screen",
    "transport": "reach the model",
    "inference": "model's first line",
    "dispatch": "check and send",
    "app_response": "app reacts",
}
MARKS = {"thinking": "thinking shown", "reply": "reply on screen", "action": "first action", "end": "finished"}


def _stat(values: list[float]) -> dict[str, float] | None:
    if not values:
        return None
    v = sorted(values)

    def at(q: float) -> float:
        return round(v[min(len(v) - 1, round(q * (len(v) - 1)))], 1)

    return {"n": len(v), "p50": at(0.5), "p95": at(0.95), "max": round(v[-1], 1)}


def _events(path: Path) -> list[dict[str, Any]]:
    out = []
    try:
        for e in iter_run(path):
            out.append(e)
    except (RunRecordError, OSError):
        pass  # an interrupted last write: keep what came before it
    return out


def _tasks(path: Path, events: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """One session's tasks. A session runs one at a time, in order."""
    tasks: list[dict[str, Any]] = []
    cur: dict[str, Any] | None = None
    for e in events:
        kind = e["type"]
        if kind == "task_start":
            cur = {
                "log": path.name,
                "title": e.get("title") or f"instant: {e.get('instant', '?')}",
                "instant": bool(e.get("instant")),
                "mode": e.get("mode"),
                "provider": e.get("provider"),
                "wall": e.get("wall"),
                "start": e.get("t", 0.0),
                "status": "unfinished",
                "turns": 0,
                "lines": Counter(),
                "clocks": [],
                "ttft": [],
                "tokens": [0, 0],
                "notes": Counter(),
            }
            tasks.append(cur)
        elif cur is None:
            continue
        elif kind == "turn_done":
            cur["turns"] += 1
            if isinstance(e.get("ttft_ms"), (int, float)):
                cur["ttft"].append(e["ttft_ms"])
            for i, k in enumerate(("input_tokens", "output_tokens")):
                cur["tokens"][i] += e.get(k) or 0
        elif kind == "timing":
            cur["lines"][str(e.get("command"))] += 1
            cur["clocks"].append(e.get("clocks") or {})
        elif kind == "run_done":
            cur["status"] = str(e.get("status"))
            cur["error"] = e.get("error")
            cur["seconds"] = round(e.get("t", cur["start"]) - cur["start"], 1)
        elif kind in ("repeat_skipped", "rejected", "provider_error", "turn_retry", "interrupt", "done_check"):
            cur["notes"][kind] += 1
    return tasks


def build(folder: str | Path, days: float = 7, now: float | None = None) -> dict[str, Any]:
    since = (time.time() if now is None else now) - days * 86400 if days else 0
    tasks: list[dict[str, Any]] = []
    app: list[dict[str, Any]] = []
    for path in sorted(Path(folder).glob("*.jsonl")):
        if not path.is_file() or path.stat().st_mtime < since:
            continue
        events = _events(path)
        if path.name.startswith("app-"):
            app += events
        else:
            tasks += _tasks(path, events)

    planned = [t for t in tasks if not t["instant"]]
    clocks = [c for t in planned for c in t["clocks"]]
    stages = {k: _stat([c[k] for c in clocks if isinstance(c.get(k), (int, float))]) for k in STAGES}
    trouble = []
    for t in tasks:
        loops = {line: n for line, n in t["lines"].most_common() if n >= REPEATED}
        if t["status"] not in GOOD or loops:
            trouble.append(
                {k: t.get(k) for k in ("title", "status", "error", "seconds", "turns", "log", "wall")}
                | {"repeated": loops, "notes": dict(t["notes"])}
            )

    heard = [e for e in app if e["type"] == "heard"]
    marks = {
        via: {
            what: _stat([e["ms"] for e in app if e["type"] == "mark" and e.get("what") == what and e.get("via") == via])
            for what in MARKS
        }
        for via in sorted({str(e.get("via")) for e in app if e["type"] == "mark"})
    }
    ends = [e for e in app if e["type"] == "mark" and e.get("what") == "end"]
    return {
        "folder": str(folder),
        "days": days,
        "tasks": {
            "total": len(tasks),
            "instant": len(tasks) - len(planned),
            "finished": sum(t["status"] in GOOD for t in tasks),
            "by_status": dict(Counter(t["status"] for t in tasks)),
            "seconds": _stat([t["seconds"] for t in planned if "seconds" in t]),
            "turns": _stat([t["turns"] for t in planned]),
        },
        "model": {
            "first_token_ms": _stat([x for t in planned for x in t["ttft"]]),
            "input_tokens": sum(t["tokens"][0] for t in tasks),
            "output_tokens": sum(t["tokens"][1] for t in tasks),
        },
        "stages_ms": stages,
        "requests_ms": marks,
        "no_reply": sum(not e.get("replied") for e in ends),
        "ended": len(ends),
        "hands_free": {
            "decisions": dict(Counter(f"{e.get('action')}: {e.get('why')}" for e in heard)),
            "end_of_speech_ms": _stat([e["wait_ms"] for e in heard if isinstance(e.get("wait_ms"), (int, float))]),
            "failures": [e.get("error") for e in app if e["type"] == "mic_failed"],
        },
        "trouble": sorted(trouble, key=lambda t: t["wall"] or 0, reverse=True),
    }


def _row(name: str, s: dict[str, float] | None, unit: str = "ms") -> str:
    if s is None:
        return f"  {name:<22}{'-':>9}"
    return f"  {name:<22}{s['p50']:>9,.0f}{s['p95']:>9,.0f}{s['max']:>9,.0f} {unit}  (n={s['n']})"


def text(d: dict[str, Any]) -> str:
    t = d["tasks"]
    out = [f"Freefall report: {d['folder']}, " + (f"last {d['days']:g} days" if d["days"] else "all logs"), ""]
    share = f" ({100 * t['finished'] / t['total']:.0f}%)" if t["total"] else ""
    out.append(f"Tasks: {t['total']}, finished {t['finished']}{share}, instant {t['instant']}")
    if t["by_status"]:
        out.append("  " + ", ".join(f"{k} {n}" for k, n in sorted(t["by_status"].items(), key=lambda x: -x[1])))
    head = f"  {'':<22}{'typical':>9}{'slow 5%':>9}{'worst':>9}"
    out += ["", "Planned tasks", head, _row("length", t["seconds"], "s"), _row("turns", t["turns"], "")]
    out += ["", "Each step", head, _row("model's first token", d["model"]["first_token_ms"])]
    out += [_row(name, d["stages_ms"][k]) for k, name in STAGES.items()]
    for via, marks in d["requests_ms"].items():
        start = "your last word" if via == "hands-free" else "the request"
        out += ["", f"From {start} ({via})", head] + [_row(name, marks[k]) for k, name in MARKS.items()]
    if d["ended"]:
        out.append(f"  ended with nothing said on screen: {d['no_reply']} of {d['ended']}")
    h = d["hands_free"]
    if h["decisions"] or h["failures"]:
        out += ["", "Hands-free"]
        out += [f"  {n:>4}  {k}" for k, n in sorted(h["decisions"].items(), key=lambda x: -x[1])]
        out += [head, _row("waits for silence", h["end_of_speech_ms"])]
        out += [f"  microphone failed: {e}" for e in h["failures"]]
    if d["trouble"]:
        out += ["", "Went wrong, newest first"]
        for x in d["trouble"][:10]:
            size = f"{x['seconds']:g} s, {x['turns']} turns" if x["seconds"] is not None else f"{x['turns']} turns"
            out.append(f"  [{x['status']}] {x['title']} ({size}, {x['log']})")
            if x["error"]:
                out.append(f"      {x['error']}")
            out += [f"      ran {n} times: {line}" for line, n in x["repeated"].items()]
        out.append("  Look inside one with: freefall replay FOLDER/LOG")
    return "\n".join(out)
