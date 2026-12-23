"""Talking to a running task, and pausing it: real WebSocket frames, a scripted
model, no OS input."""

import asyncio

import pytest

from brain_host import as_brain_host
from test_server import ack, client, frame, send, until

from freefall.providers.fake import FakeProvider


class Planner(FakeProvider):
    """Each turn's lines from `turns`; "wait" holds the reply until `go` is set."""

    def __init__(self, *turns):
        super().__init__()
        self.turns, self.asked, self.go = list(turns), [], asyncio.Event()

    async def stream(self, messages, **kw):
        self.asked.append(messages[-1].content)
        for line in self.turns.pop(0):
            if line == "wait":
                await self.go.wait()
            else:
                yield line + "\n"


def run(monkeypatch, scenario, *turns, **create):
    async def go():
        planner = Planner(*turns)
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
        async with client(**create) as (ws, s):
            await scenario(ws, s, planner)

    asyncio.run(asyncio.wait_for(go(), 20))


async def command(ws, line):
    c = (await until(ws, "computer.commands"))["cmds"][0]
    assert c["line"] == line
    await ack(ws, c)


async def screens(ws):
    """The app keeps sending the screen."""
    for seq in range(20, 400):
        await ws.send(frame(seq, "white" if seq % 2 else "black"))
        await asyncio.sleep(0.02)


def test_what_is_said_during_a_task_redirects_it(monkeypatch):
    async def scenario(ws, s, planner):
        await send(ws, "input.text.append", text="book the first one")
        await command(ws, "click 4 6")
        feed = asyncio.create_task(screens(ws))
        await send(ws, "input.text.append", text="no, the second one", follow_up=True)
        while not s.planning.steers:
            await asyncio.sleep(0.01)
        planner.go.set()
        await command(ws, "click 40 60")  # never the first plan's "click 9 9"
        await command(ws, 'done "ok"')
        await until(ws, "task.updated", state="done")
        feed.cancel()
        assert "no, the second one" in planner.asked[1] and "book the first one" in planner.asked[1]
        assert "click 4 6" in planner.asked[1]  # it knows what it already did
        assert len(s.tasks.list()) == 1

    run(monkeypatch, scenario, ["click 4 6", "wait", "click 9 9"], ["click 40 60", 'done "ok"'])


def test_without_the_flag_a_second_request_is_still_refused(monkeypatch):
    async def scenario(ws, s, planner):
        await send(ws, "input.text.append", text="one")
        await until(ws, "computer.label.updated", label="Thinking")
        await send(ws, "input.text.append", text="two")
        assert "busy" in (await until(ws, "error"))["message"]

    run(monkeypatch, scenario, ["wait"])


def test_what_comes_as_the_task_ends_is_a_task_of_its_own(monkeypatch):
    async def scenario(ws, s, planner):
        await send(ws, "input.text.append", text="look at the weather")
        c = (await until(ws, "computer.commands"))["cmds"][0]
        s.planning.steer("and go to the news")  # `done` is already on its way
        await ack(ws, c)
        await until(ws, "task.updated", title="and go to the news")
        await command(ws, 'done "there"')
        await until(ws, "task.updated", title="and go to the news", state="done")
        assert "look at the weather" in planner.asked[1]

    run(monkeypatch, scenario, ['done "open"'], ['done "there"'])


def test_pause_holds_the_task_and_resume_looks_again(monkeypatch):
    async def scenario(ws, s, planner):
        await send(ws, "input.text.append", text="fill the form")
        await command(ws, "click 4 6")
        feed = asyncio.create_task(screens(ws))
        await send(ws, "task.pause", paused=True)
        while not s.planning.paused:
            await asyncio.sleep(0.01)
        planner.go.set()
        await until(ws, "computer.label.updated", label="Paused", resumable=True)
        await asyncio.sleep(0.2)
        assert len(planner.asked) == 1 and s.time_limit.when() is None  # no model call, no clock
        await send(ws, "task.pause", paused=False)
        await until(ws, "computer.label.updated", label="Thinking")
        await command(ws, 'done "ok"')
        feed.cancel()
        assert "re-check the screen" in planner.asked[1]

    run(monkeypatch, scenario, ["click 4 6", "wait", "click 9 9"], ['done "ok"'])


def test_stop_ends_a_paused_task(monkeypatch):
    async def scenario(ws, s, planner):
        await send(ws, "input.text.append", text="fill the form")
        await until(ws, "computer.label.updated", label="Thinking")
        await send(ws, "task.pause", paused=True)
        while not (s.planning and s.planning.paused):
            await asyncio.sleep(0.01)
        planner.go.set()
        await until(ws, "computer.label.updated", label="Paused", resumable=True)
        await send(ws, "computer.input.nack", scope="escape", cmd_ids=[])
        await until(ws, "task.updated", state="stopped")
        assert s.job.done() and not s.turn_busy()

    run(monkeypatch, scenario, ["wait", "click 4 6"])


@pytest.mark.parametrize("said,ends", [("yes", False), ("Go ahead.", False), ("no", True), ("No, don't.", True)])
def test_speech_can_refuse_a_confirmation_but_not_approve_it(monkeypatch, said, ends):
    async def scenario(ws, s, planner):
        s.cfg.provider = "openrouter:test/planner"  # a scripted one runs in dry-run only
        await send(ws, "input.text.append", text="clear it")
        q = await until(ws, "confirm.request")
        await send(ws, "input.text.append", text=said, follow_up=True)
        if ends:
            await until(ws, "task.updated", state="stopped")
        else:
            assert "Press Allow" in (await until(ws, "error", code="confirm"))["message"]
            assert s.confirming == q["confirm_id"]  # still open

    as_brain_host(monkeypatch, "macos")
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")
    run(monkeypatch, scenario, ["press cmd+delete", 'done "ok"'], mode="background")


def test_stop_during_a_confirmation_leaves_none_open(monkeypatch):
    async def scenario(ws, s, planner):
        s.cfg.provider = "openrouter:test/planner"
        await send(ws, "input.text.append", text="clear it")
        await until(ws, "confirm.request")
        await send(ws, "computer.input.nack", scope="escape", cmd_ids=[])
        await until(ws, "task.updated", state="stopped")
        assert s.confirming is None  # or the next task could not be paused or corrected

    as_brain_host(monkeypatch, "macos")
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")
    run(monkeypatch, scenario, ["press cmd+delete", 'done "ok"'], mode="background")


def test_stop_cancels_every_waiting_follow_up(monkeypatch):
    async def scenario(ws, s, planner):
        never = asyncio.get_running_loop().create_future()
        s.job = asyncio.ensure_future(never)  # an instant command still running
        s.start_after("first")
        s.start_after("second")
        waiting = set(s.afters)
        assert len(waiting) == 2
        await s.stop()
        await asyncio.sleep(0)
        assert all(t.cancelled() or t.done() for t in waiting) and not s.afters

    run(monkeypatch, scenario, ["wait"])


def test_what_is_said_does_not_wait_for_idle_hands(monkeypatch):
    """Upstream waits for idle after a takeover. Speech has no hands on the
    keyboard, so a correction is planned for at once even while the user types."""

    async def scenario(ws, s, planner):
        await send(ws, "input.text.append", text="book the first one")
        await command(ws, "click 4 6")
        s.planning.user_idle = lambda: 0.0  # typing in another app all along
        feed = asyncio.create_task(screens(ws))
        await send(ws, "input.text.append", text="no, the second one", follow_up=True)
        while not s.planning.steers:
            await asyncio.sleep(0.01)
        planner.go.set()
        await command(ws, "click 40 60")
        feed.cancel()
        assert "The user interrupted" not in planner.asked[1]

    run(monkeypatch, scenario, ["click 4 6", "wait", "click 9 9"], ["click 40 60", "wait"])
