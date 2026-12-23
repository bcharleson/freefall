"""A model that takes few images still gets the newest screenshot (config.max_images)."""

import pytest

from freefall.brain.loop import within_image_limit
from freefall.config import ConfigError, load_config


def test_no_limit_keeps_everything():
    assert within_image_limit([1, 2], ["z"], 0) == ([1, 2], ["z"])
    assert within_image_limit([1, 2], ["z"], 3) == ([1, 2], ["z"])


def test_the_newest_screenshot_stays_then_zooms_then_older_ones():
    assert within_image_limit([1, 2, 3], ["a", "b"], 3) == ([3], ["a", "b"])
    assert within_image_limit([1, 2, 3], ["a"], 3) == ([2, 3], ["a"])
    assert within_image_limit([1, 2, 3], ["a", "b", "c", "d"], 3) == ([3], ["a", "b"])
    assert within_image_limit([1, 2], [], 1) == ([2], [])


def test_a_negative_limit_is_refused(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)
    with pytest.raises(ConfigError):
        load_config(overrides={"max_images": -1})


def test_the_setting_reaches_the_brain_loop():
    from dataclasses import fields

    from freefall.brain.loop import BrainConfig

    assert "max_images" in {f.name for f in fields(BrainConfig)}
