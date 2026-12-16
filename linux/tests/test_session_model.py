"""Headless keystroke sessions through Composer with the real ONNX model (no IBus)."""
import pytest

from fakes import FakeUI, SyncModelBackend, typ
from taipo_linux.composer import Composer
from taipo_linux.userdict import UserDict


@pytest.fixture
def s(k2t_model, homophones):
    ui, be = FakeUI(), SyncModelBackend(k2t_model)
    return Composer(ui, be, userdict=UserDict(), homophones=homophones), ui, be


def test_fast_enter_greedy(s):
    c, ui, be = s
    typ(c, "su3cl3"); assert ui.pre == "su3cl3"
    c.key("Return", None, set()); assert ui.commits == ["你好"] and ui.pre == ""


def test_pause_then_enter(s):
    c, ui, be = s
    typ(c, "ji3m/4 npm 5j; wl4ru04"); be.flush()
    assert ui.pre == "我用 npm 裝套件" and "ji3m/4 npm 5j; wl4ru04" in ui.items
    c.key("Return", None, set()); assert ui.commits == ["我用 npm 裝套件"]


def test_down_down_enter_picks_second(s):
    c, ui, be = s
    typ(c, "su3cl3"); be.flush()
    c.key("Down", None, set()); assert ui.visible and ui.cursor == 0
    c.key("Down", None, set()); assert ui.cursor == 1
    second = ui.items[1]; c.key("Return", None, set()); assert ui.commits == [second]


def test_digit_select_when_open(s):
    c, ui, be = s
    typ(c, "184184"); assert c.keys == "184184"
    be.flush(); c.key("Tab", None, set())
    row2 = ui.items[1]; c.key("2", "2", set()); assert ui.commits == [row2]


def test_single_syllable_full_homophones_with_model(s):
    c, ui, be = s
    typ(c, "su3"); be.flush(); c.key("Down", None, set())
    assert ui.items[0] == "你" and "妳" in ui.items and "抳" in ui.items and len(ui.items) > 9


def test_learning_roundtrip_with_model(s):
    c, ui, be = s
    typ(c, "su3"); be.flush(); c.key("Down", None, set())
    i = ui.items.index("妳")
    c.cursor = i; c.key("space", " ", set())
    typ(c, "su3"); c.key("Return", None, set())
    assert ui.commits == ["妳", "妳"]


def test_space_is_tone_key_then_commits_in_list(s):
    c, ui, be = s
    typ(c, "rup wu0 "); assert c.keys == "rup wu0 "
    be.flush(); c.key("Down", None, set()); c.key("space", " ", set())
    assert len(ui.commits) == 1


def test_phone_number_verbatim(s):
    c, ui, be = s
    typ(c, "0912345678"); c.key("Return", None, set())
    assert ui.commits == ["0912345678"]


def test_fail_open_when_model_too_slow(k2t_model):
    ui, be = FakeUI(), SyncModelBackend(k2t_model, slow_ms=10_000)
    c = Composer(ui, be)
    typ(c, "su3cl3"); c.key("Return", None, set()); assert ui.commits == ["su3cl3"]


def test_stale_result_ignored(s):
    c, ui, be = s
    typ(c, "su3"); stale = c.gen; typ(c, "cl3")
    c._on_result(stale, "su3", ["你"]); assert ui.pre == "su3cl3"
