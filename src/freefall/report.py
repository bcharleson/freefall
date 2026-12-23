"""`freefall report`: what the local logs say about speed and failures.

Reads two kinds of JSONL from one folder, and nothing else:

- the brain's, one file per session (telemetry.py): every turn, command and
  clock, and how each task ended;
- the app's, `app-YYYY-MM-DD.jsonl` (EventLog.swift): what hands-free heard and
  decided, and how long each request took from the user's last word to the
  first thing on screen and the first action.

Both are read through telemetry_filter.py, so words an earlier version or
`freefall run` wrote are never shown. A line that cannot be read ends that
file, never the report.
"""

from __future__ import annotations

import time
from collections import Counter
from pathlib import Path
from typing import Any

from .telemetry import RunRecordError, iter_run
from .telemetry_filter import ContentFilter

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
    clean = ContentFilter()
    try:
        for e in iter_run(path):
            out.append(clean(e))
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
                "title": f"instant {e['instant']}" if e.get("instant") else f"task {e.get('task_id', '?')}",
                "instant": bool(e.get("instant")),
                "mode": e.get("mode"),
                "provider": e.get("provider"),
                "wall": e.get("wall"),
                "start": e.get("t", 0.0),
                "status": "unfinished",
                "turns": 0,
                "lines": Counter(),
                "clocks": [],
                "tools": [],
                "confirms": [],
                "asked": [],  # (why, how it ended, verb)
                "screens": [],  # (verb, changed)
                "provider_errors": [],
                "ttft": [],
                "turn_ms": [],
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
            if isinstance(e.get("ms"), (int, float)):
                cur["turn_ms"].append(e["ms"])
            for i, k in enumerate(("input_tokens", "output_tokens")):
                cur["tokens"][i] += e.get(k) or 0
        elif kind == "timing":
            cur["lines"][(e.get("same"), str(e.get("command")))] += 1
            cur["clocks"].append(e.get("clocks") or {})
            cur["tools"].append(_tool(e))
        elif kind == "confirm":
            cur["confirms"].append(e.get("ms") or 0)
            ended = "approved" if e.get("approved") else "declined" if e.get("answered", True) else "no answer"
            cur["asked"].append((str(e.get("reason_code") or "unknown"), ended, str(e.get("command") or "?").split(" ")[0]))
        elif kind == "screen":
            cur["screens"].append((str(e.get("command")).split(" ")[0], bool(e.get("changed"))))
        elif kind == "run_done":
            cur["status"] = str(e.get("status"))
            cur["error"] = e.get("error")
            cur["seconds"] = round(e.get("t", cur["start"]) - cur["start"], 1)
        elif kind in ("repeat_skipped", "rejected", "provider_error", "turn_retry", "interrupt", "done_check"):
            cur["notes"][kind] += 1
            if kind == "provider_error":
                cur["provider_errors"].append(str(e.get("error") or "other"))
    return tasks


def _tool(e: dict[str, Any]) -> dict[str, Any]:
    """One command: what it was, how it ended, and how long after the model
    wrote it the app had it. Waiting for the user to confirm counts there too."""
    extra = e.get("extra") or {}
    failed = extra.get("error") or ("refused" if extra.get("verdict") == "deny" else None)
    return {
        "verb": str(e.get("command")).split(" ")[0],
        "failed": failed,
        "ms": (e.get("clocks") or {}).get("dispatch"),
        "check_ms": extra.get("risk_ms"),
    }


def _tools(calls: list[dict[str, Any]]) -> list[dict[str, Any]]:
    out = []
    for verb, n in Counter(c["verb"] for c in calls).most_common():
        mine = [c for c in calls if c["verb"] == verb]
        errors = Counter(c["failed"] for c in mine if c["failed"])
        out.append(
            {
                "verb": verb,
                "calls": n,
                "failed": sum(errors.values()),
                "errors": dict(errors),
                "ms": _stat([c["ms"] for c in mine if isinstance(c["ms"], (int, float))]),
            }
        )
    return out


def _models(planned: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """One row per model, the slowest first token first: which one needs work."""
    out = []
    for name in {str(t["provider"]) for t in planned if t["provider"]}:
        mine = [t for t in planned if t["provider"] == name]
        out.append(
            {
                "model": name,
                "tasks": len(mine),
                "finished": sum(t["status"] in GOOD for t in mine),
                "first_token_ms": _stat([x for t in mine for x in t["ttft"]]),
                "turn_ms": _stat([x for t in mine for x in t["turn_ms"]]),
                "seconds": _stat([t["seconds"] for t in mine if "seconds" in t]),
            }
        )
    return sorted(out, key=lambda m: (-(m["first_token_ms"] or {"p50": -1})["p50"], m["model"]))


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
    calls = [c for t in tasks for c in t["tools"]]
    stages = {k: _stat([c[k] for c in clocks if isinstance(c.get(k), (int, float))]) for k in STAGES}
    trouble = []
    for t in tasks:
        loops: Counter[str] = Counter()
        for (_, line), n in t["lines"].items():
            if n >= REPEATED:
                loops[line] = max(loops[line], n)
        if t["status"] not in GOOD or loops:
            trouble.append(
                {k: t.get(k) for k in ("title", "status", "error", "seconds", "turns", "log", "wall")}
                | {"repeated": dict(loops.most_common()), "notes": dict(t["notes"])}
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
    asked = [a for t in tasks for a in t["asked"]]
    screens = [s for t in tasks for s in t["screens"]]
    unchanged = Counter(v for v, changed in screens if not changed)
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
        "models": _models(planned),
        "stages_ms": stages,
        "tools": _tools(calls),
        "safety_check_ms": _stat([c["check_ms"] for c in calls if isinstance(c["check_ms"], (int, float))]),
        "your_answer_ms": _stat([ms for t in tasks for ms in t["confirms"]]),
        # Why steps asked, and how they ended; how the app's pill ended (you, voice, Cancel, countdown).
        "confirmations": {
            "why": dict(Counter(f"{why}: {ended}" for why, ended, _ in asked).most_common()),
            "verbs": dict(Counter(v for _, _, v in asked).most_common()),
            "pill": dict(Counter(f"{e.get('how')}{' (hands-free)' if e.get('hands_free') else ''}" for e in app if e["type"] == "confirm").most_common()),
        },
        # Actions after which the next screenshots showed nothing new.
        "unchanged": {v: [unchanged[v], n] for v, n in Counter(v for v, _ in screens).most_common()},
        "errors": dict(
            Counter([str(t["error"]) for t in tasks if t["status"] == "error" and t.get("error")]
                    + [f"provider {x}" for t in tasks for x in t["provider_errors"]]).most_common()
        ),
        "requests_ms": marks,
        "no_reply": sum(not e.get("replied") for e in ends),
        "ended": len(ends),
        "hands_free": {
            "decisions": dict(Counter(f"{e.get('action')}: {e.get('why')}" for e in heard)),
            "end_of_speech_ms": _stat([e["wait_ms"] for e in heard if isinstance(e.get("wait_ms"), (int, float))]),
            "words": _stat([e["words"] for e in heard if e.get("action") == "request" and isinstance(e.get("words"), int)]),
            "during_a_task": sum(bool(e.get("task_running")) for e in heard if e.get("action") == "request"),
            "speech_models": dict(Counter(str(e.get("speech_model")) for e in heard)),
            "model_fallbacks": [e.get("error") for e in app if e["type"] == "speech_model_fallback"],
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
    out += [_row("safety check", d["safety_check_ms"]), _row("you answer a confirm", d["your_answer_ms"])]
    c = d["confirmations"]
    if c["why"] or c["pill"]:
        out += ["", "Confirmations (why the step asked: how it ended)"]
        out += [f"  {n:>4}  {k}" for k, n in c["why"].items()]
        if c["verbs"]:
            out.append("  steps: " + ", ".join(f"{k} {n}" for k, n in c["verbs"].items()))
        if c["pill"]:
            out.append("  pill: " + ", ".join(f"{k} {n}" for k, n in c["pill"].items()))
    if d["unchanged"]:
        out += ["", "Screen unchanged after (of all)"]
        out += [f"  {v:<22}{bad:>5} of {n}" for v, (bad, n) in d["unchanged"].items()]
    if d["errors"]:
        out += ["", "Errors"] + [f"  {n:>4}  {k}" for k, n in d["errors"].items()]
    if d["models"]:
        out += ["", "Models, slowest first", f"  {'':<38}{'tasks':>6}{'done':>6}{'first token':>13}{'turn':>10}"]
        for m in d["models"]:
            ms = [f"{s['p50']:,.0f} ms" if s else "-" for s in (m["first_token_ms"], m["turn_ms"])]
            out.append(f"  {m['model']:<38}{m['tasks']:>6}{m['finished']:>6}{ms[0]:>13}{ms[1]:>10}")
    if d["tools"]:
        out += ["", "Tool calls", f"  {'':<22}{'calls':>9}{'failed':>9}{'typical':>9}"]
        for x in d["tools"]:
            ms = f"{x['ms']['p50']:>9,.0f} ms" if x["ms"] else f"{'-':>9}"
            why = "  " + ", ".join(f"{k} {n}" for k, n in x["errors"].items()) if x["errors"] else ""
            out.append(f"  {x['verb']:<22}{x['calls']:>9}{x['failed']:>9}{ms}{why}")
    for via, marks in d["requests_ms"].items():
        start = "your last word" if via == "hands-free" else "the request"
        out += ["", f"From {start} ({via})", head] + [_row(name, marks[k]) for k, name in MARKS.items()]
    if d["ended"]:
        out.append(f"  ended with nothing said on screen: {d['no_reply']} of {d['ended']}")
    h = d["hands_free"]
    if h["decisions"] or h["failures"]:
        out += ["", "Hands-free"]
        out += [f"  {n:>4}  {k}" for k, n in sorted(h["decisions"].items(), key=lambda x: -x[1])]
        out += [head, _row("waits for silence", h["end_of_speech_ms"]), _row("words in a request", h["words"], "")]
        if h["during_a_task"]:
            out.append(f"  said while a task ran: {h['during_a_task']}")
        if h["speech_models"]:
            out.append("  speech model: " + ", ".join(f"{k} {n}" for k, n in h["speech_models"].items()))
        out += [f"  full-size speech model fell back: {e}" for e in h["model_fallbacks"]]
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
