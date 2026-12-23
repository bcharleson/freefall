"""Repeat detection also applies to failed completion checks and app sessions (#95)."""

import asyncio

import pytest

from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import Session
from freefall.types import Frame
from test_brain import _clicks, _live, _screen_moves_after_each_action


@pytest.mark.parametrize("limit", [3, 6])
def test_a_failed_done_check_does_not_reset_repeated_clicks(limit):
    brain, provider, backend, _ = _live('click 746 519\ndone "opened"\n', max_turns=limit)
    result = asyncio.run(brain.run("open the video"))
    assert result.status == "stuck" and result.turns == 3
    assert _clicks(backend) == 2 and len(provider.calls) == 3
    assert "click 746 519" in result.error
    feedback = provider.calls[2]["messages"][1].content
    # The click changed nothing, so done was refused before the verifier (public #624).
    assert "changed nothing on screen" in feedback and "exactly the same actions" in feedback


def test_a_failed_verifier_check_does_not_reset_repeated_actions():
    """Typing is outside the no-change check: the verifier refuses the first
    done. The second turn types the same text again, so its done is refused
    before the verifier (public #1313), and the repeat still counts."""
    brain, provider, backend, _ = _live('type "video"\ndone "opened"\n', max_turns=6)
    result = asyncio.run(brain.run("open the video"))
    assert result.status == "stuck" and result.turns == 3 and len(provider.calls) == 3
    assert "Verifier thinks" in provider.calls[1]["messages"][1].content
    feedback = provider.calls[2]["messages"][1].content
    assert "done after typing exactly the same text" in feedback and "exactly the same actions" in feedback


def test_shorter_third_attempt_reports_only_the_skipped_prefix():
    pair = "click 1 1\nclick 20 20\n"
    brain, _, backend, _ = _live([pair, pair, "click 1 1\n"])
    result = asyncio.run(brain.run("select"))
    assert result.status == "stuck" and _clicks(backend) == 4
    assert "third attempt" in result.error and "click 1 1" in result.error and "click 20 20" not in result.error


def test_a_repeated_done_batch_is_stuck_even_when_the_screen_moves():
    """Live (public #95): a skip-ad click under a playing video, and a chat
    that keeps scrolling, move the screen every turn. Once the model said done
    for these actions, the same batch again is a loop, not progress. A wizard
    that clicks Next without claiming done is still progress (see
    test_the_same_click_that_keeps_changing_the_screen_is_not_stuck)."""
    brain, provider, backend, _ = _live('click 746 519\ndone "finished"\n', max_turns=6)
    _screen_moves_after_each_action(brain)
    result = asyncio.run(brain.run("skip the ad"))
    assert result.status == "stuck" and result.turns == 3 and len(provider.calls) == 3
    assert _clicks(backend) == 2 and "click 746 519" in result.error


def test_retries_with_a_changed_screen_can_make_progress():
    """Main's wizard case, kept beside the skip-ad one above (found in
    review): one done the verifier refused does not make the next clicks a
    loop. Next is clicked again without claiming done, and each click changes
    the screen: that is progress, as on main."""
    script = ['click 746 519\ndone "finished"\n'] + ["click 746 519\n"] * 4
    brain, _, backend, _ = _live(script, max_turns=5)
    _screen_moves_after_each_action(brain)
    result = asyncio.run(brain.run("finish the setup wizard"))
    assert result.status != "stuck" and result.turns == 5 and _clicks(backend) == 5, result


def test_a_refused_done_then_the_same_click_with_no_screen_change_is_stuck():
    # Without a screen change the old rule still holds: stuck at 3, 2 clicks.
    script = ['click 746 519\ndone "finished"\n'] + ["click 746 519\n"] * 4
    brain, _, backend, _ = _live(script, max_turns=5)
    result = asyncio.run(brain.run("finish the setup wizard"))
    assert result.status == "stuck" and result.turns == 3 and _clicks(backend) == 2


def test_a_failed_done_check_does_not_settle_twice():
    brain, _, _, _ = _live('click 746 519\ndone "opened"\n', max_turns=2)
    calls = []

    async def settle():
        calls.append(True)

    brain._settle = settle
    result = asyncio.run(brain.run("open the video"))
    assert result.status == "unverified" and len(calls) == 2


@pytest.mark.parametrize("verb", ["type", "write"])
def test_stuck_error_omits_typed_text(verb):
    # Regression suggested by @5aranx in #274. Keep comparison on the original lines.
    brain, _, _, _ = _live(f'click 1 1\n{verb} "sample message"\n')
    result = asyncio.run(brain.run("fill the box"))
    assert result.status == "stuck" and "click 1 1" in result.error
    assert "type [redacted]" in result.error and "sample message" not in result.error


def test_different_text_after_two_attempts_is_still_a_new_action():
    brain, _, backend, _ = _live(['type "one"\n', 'type "one"\n', 'type "two"\n'], max_turns=3)
    asyncio.run(brain.run("fill the box"))
    assert [e.text for e in backend.posted if e.kind == "unicode"] == ["one", "one", "two"]


@pytest.mark.parametrize("rest", ["", 'click 30 10\ndone "selected"\n'])
def test_app_skips_just_the_repeated_line_and_finishes_the_check(rest):
    async def run():
        s = Session(Config(provider="fake", decider="fake"))
        s.local = False
        s.ring.push(Frame(b"test", 80, 60, 0))
        sent, started, finished = [], [], []

        async def emit(kind, **data):
            if kind == "computer.safety.started":
                started.append(data["cmd_id"])
            if kind == "computer.safety.finished":
                finished.append((data["cmd_id"], data["outcome"]))

        async def request(key, kind, timeout, *, cmds):
            sent.append(cmds[0]["line"])
            return {"ok": True}

        s.emit, s.request = emit, request
        try:
            click = "click 1 1\n"
            brain = s.brain(model=FakeProvider(script=[click, click, click + rest]))
            result = await brain.run("select the button")
            assert result.status == ("done" if rest else "stuck")
            assert sent == ["click 1 1", "click 1 1", *rest.splitlines()]
            assert [cmd_id for cmd_id, _ in finished] == started
            assert finished[2][1] == "block"
            assert not brain.killswitch.stopped
        finally:
            await s.close()

    asyncio.run(run())


def _opened(provider):
    return [m.content for call in provider.calls for m in call["messages"][1:2]]


def test_a_planner_that_only_opens_tabs_stops_even_though_the_screen_changes():
    """Seen on a Mac: "open a new tab in Safari" opened Safari 9 times and 5 tabs."""
    brain, provider, backend, _ = _live(["press cmd+t\n"] * 6, max_turns=6)
    _screen_moves_after_each_action(brain)
    result = asyncio.run(brain.run("open a new tab"))
    assert result.status == "stuck" and result.turns == 3
    assert sum(e.kind == "key_down" and "t" in str(e).lower() for e in backend.posted) <= 4  # two presses
    assert "only opens another one" in _opened(provider)[2]


def test_openers_are_counted_across_different_turns():
    script = ["press cmd+n\n", "press cmd+t\n", "press cmd+n\n", "press cmd+t\n", "press cmd+n\n", "press cmd+t\n"]
    brain, _, _, _ = _live(script, max_turns=6)
    _screen_moves_after_each_action(brain)
    result = asyncio.run(brain.run("open a new tab"))
    assert result.status == "stuck" and result.turns == 5


def test_opening_again_after_other_work_is_fine():
    script = ["press cmd+t\n", "click 10 10\n", "press cmd+t\n", "click 20 20\n", "press cmd+t\n", 'done "three tabs"\n']
    brain, _, _, _ = _live(script, max_turns=6, verify_done=False)
    _screen_moves_after_each_action(brain)
    assert asyncio.run(brain.run("open sites")).status == "done"


def test_several_tabs_in_one_turn_are_fine():
    brain, _, _, _ = _live('press cmd+t\npress cmd+t\npress cmd+t\ndone "three tabs"\n', verify_done=False)
    _screen_moves_after_each_action(brain)
    assert asyncio.run(brain.run("open three tabs")).status == "done"


def _nudges(provider):
    return ["You only scrolled" in c["messages"][1].content for c in provider.calls]


def test_a_planner_that_only_scrolls_is_told_to_act_or_try_another_way():
    """Seen on a Mac: 12 scrolls that each moved the page, then max_turns."""
    brain, provider, _, _ = _live([f"scroll 60 40 0 {n * 100}\n" for n in range(1, 10)] + ["click 5 5\n"], max_turns=10)
    _screen_moves_after_each_action(brain)
    assert asyncio.run(brain.run("open the pricing page")).status == "max_turns"  # told, never blocked
    told = _nudges(provider)
    assert not any(told[:4]) and told[4] and told[8]


def test_scrolling_between_other_actions_is_not_nudged():
    script = ["scroll 60 40 0 300\n", "scroll 60 40 0 400\n", "scroll 60 40 0 500\n", "click 10 10\n"] * 2
    brain, provider, _, _ = _live(script, max_turns=8)
    _screen_moves_after_each_action(brain)
    asyncio.run(brain.run("read the page"))
    assert not any(_nudges(provider))
