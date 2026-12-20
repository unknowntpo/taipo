"""Deterministic shell: learning, Red Lines A/B, homophones, paging, numbers, verbatim rows, voice hotkey.
Fake backend, no model needed."""
import json
import os
import stat

import pytest

from fakes import FakeBackend, FakeUI, FakeVoice, typ
from taipo_linux import paths
from taipo_linux.composer import Composer
from taipo_linux.config import Config
from taipo_linux.lexicon import Homophones
from taipo_linux.userdict import UserDict

TABLE = {
    "su3cl3": ["你好", "妳好", "擬好"],
    "rex": ["re", "rex"],
    "ji3": ["我", "握"],
    "hk4g4": ["測試", "策士"],
    "184184": ["爸爸", "八八"],
    "/catchup": ["/catchup", "ㄥcatchup"],
    "https://taipo.dev": ["https://taipo.dev"],
    "abc": [f"候選{i}" for i in range(20)],
}


@pytest.fixture
def env(tmp_path):
    ui, be, ud = FakeUI(), FakeBackend(TABLE, {"su3cl3": "你好"}), UserDict(paths.user_dict_file())
    lex = tmp_path / "zh.tsv"
    lex.write_text("ji3\t我\t900\nji3\t握\t50\nji3\t婐\t0\nji3\t捰\t1\nji3cl3\t我好\t3\nji \t窩\t72\n", encoding="utf-8")
    c = Composer(ui, be, log_path=paths.log_file(), userdict=ud, homophones=Homophones(lex), cfg=Config())
    return c, ui, be, ud


def pause(c, be, keys):
    typ(c, keys)
    be.flush()


def test_spec043_audit_resyncs_after_an_unknown_syllable(tmp_path):
    lex = tmp_path / "zh.tsv"
    lex.write_text("su3\t你\t9\ncl3\t好\t9\n", encoding="utf-8")
    ui, be = FakeUI(), FakeBackend()
    c = Composer(ui, be, homophones=Homophones(lex))
    typ(c, "su3" * 48 + "du3cl3su3")
    c.key("Return", None, set())
    assert ui.commits == ["你" * 48 + "du3好你"]


@pytest.mark.parametrize(("keys", "expected"), [
    ("su3cl3 meeting push install slack test email utf8 covid19 14:30 rup wu0 ",
     "你好 meeting push install slack test email utf8 covid19 14:30 今天"),
    ("su3cl3 https://github.com/apache/kafka/pull/18374 https://example.com/v3/su3cl3/ji3 eric.w3@example3.com rup wu0 ",
     "你好 https://github.com/apache/kafka/pull/18374 https://example.com/v3/su3cl3/ji3 eric.w3@example3.com 今天"),
    ("https://example.com/v3/su3cl3/ji3 rup wu0 ", "https://example.com/v3/su3cl3/ji3 今天"),
    ("meeting today rup wu0 ", "meeting today 今天"),
    ("please review up ai ui mp3 x86 before publishing", "please review up ai ui mp3 x86 before publishing"),
])
def test_spec043_round2_real_lexicon_preserves_literals(homophones, keys, expected):
    c = Composer(FakeUI(), FakeBackend(), homophones=homophones)
    assert "".join(piece for piece, _ in c._long_draft_pieces(keys)) == expected


def test_spec043_round2_soft_rollover_requires_model_with_real_lexicon(homophones):
    ui, be = FakeUI(), FakeBackend()
    c = Composer(ui, be, homophones=homophones)
    typ(c, "su3" * 48)
    be.flush()
    typ(c, "cl3")
    assert ui.commits == []
    model = "妳" * 48 + "好"
    c._on_result(c.gen, c.keys, [model])
    typ(c, "s")
    assert ui.commits == [model] and c.keys == "s"


@pytest.mark.parametrize(("prefix", "rendered", "token"), [
    ("su3" * 50 + " ", "你" * 50 + " ", "0912345684"),
    ("rup " + "su3" * 50, "今" + "你" * 50, "03-4184184"),
    ("rup " + "su3" * 50, "今" + "你" * 50, "14:30"),
    ("rup " + "su3" * 50, "今" + "你" * 50, "2026-12-20"),
])
def test_spec043_round3_carries_numeric_tokens_at_the_hard_wall(homophones, prefix, rendered, token):
    ui, be = FakeUI(), FakeBackend()
    c = Composer(ui, be, homophones=homophones)
    typ(c, prefix + token)
    assert ui.commits == [rendered]
    assert c.keys == token
    c.key("Return", None, set())
    assert ui.commits == [rendered, token]


@pytest.mark.parametrize(("keys", "expected"), [
    ("rup wu0 wu0 fu4cp3cl3" * 8 + "rup wu0 fm4", "今天天氣很好" * 8 + "今天去"),
    ("su3" * 43 + "0912345678 rup wu0 fm4", "你" * 43 + "0912345678 今天去"),
    ("su3" * 42 + "rup wu0 ji3 0912345678", "你" * 42 + "今天我 0912345678"),
])
def test_spec043_round3_converts_toned_syllables_in_mixed_drafts(homophones, keys, expected):
    ui, be = FakeUI(), FakeBackend()
    c = Composer(ui, be, homophones=homophones)
    typ(c, keys)
    c.key("Return", None, set())
    assert "".join(ui.commits) == expected


def test_spec043_round3_enter_does_not_send_oversized_draft():
    ui, be = FakeUI(), FakeBackend()
    c = Composer(ui, be, keys="a" * 158)
    c.key("Return", None, set())
    assert be.calls == [] and ui.commits == ["a" * 158]


@pytest.mark.parametrize("ready", [False, True])
def test_spec043_round2_real_lexicon_mixed_rollover_with_and_without_model(homophones, ready):
    tokens = "x86 mp3" if ready else "ssd usb"
    words = f"meeting push install slack test email {tokens} utf8 covid19 14:30"
    prefix = "su3cl3" * 14 + f" {words} "
    rendered = "你好" * 14 + f" {words} "
    ui, be = FakeUI(), FakeBackend()
    c = Composer(ui, be, homophones=homophones)
    typ(c, prefix)
    if ready:
        c._on_result(c.gen, c.keys, [rendered])
    typ(c, "rup wu0 ")
    c.key("Return", None, set())
    assert ui.commits == ([rendered, "今天"] if ready else [rendered + "今", "天"])


# ------------------------------------------------------------------ personal learning
def test_digit_pick_of_second_row_learns_and_ranks_first_next_time(env):
    c, ui, be, ud = env
    pause(c, be, "su3cl3")
    c.key("Down", None, set())
    c.key("2", "2", set())
    assert ui.commits == ["妳好"]
    assert ud.best("su3cl3") == "妳好"
    pause(c, be, "su3cl3")
    assert ui.pre == "妳好" and ui.items[0] == "妳好" and "你好" in ui.items


def test_learned_entry_wins_fast_enter_before_model(env):
    c, ui, be, ud = env
    ud.record("su3cl3", "妳好")
    typ(c, "su3cl3")
    c.key("Return", None, set())
    assert ui.commits == ["妳好"]
    assert be.calls == []  # deterministic: never reached the model


def test_enter_on_top_row_does_not_learn(env):
    c, ui, be, ud = env
    pause(c, be, "su3cl3")
    c.key("Return", None, set())
    assert ui.commits == ["你好"] and len(ud) == 0


def test_user_json_is_0600_and_reset_clears(env):
    c, ui, be, ud = env
    pause(c, be, "su3cl3")
    c.key("Down", None, set()); c.key("Down", None, set()); c.key("space", " ", set())
    p = paths.user_dict_file()
    assert stat.S_IMODE(p.stat().st_mode) == 0o600
    from taipo_linux import userdict
    assert userdict.reset() == 1
    ud.maybe_reload()
    assert ud.best("su3cl3") is None


def test_learning_off_never_writes(env):
    c, ui, be, ud = env
    c.cfg.learning = False
    pause(c, be, "su3cl3")
    c.key("Down", None, set()); c.key("2", "2", set())
    assert not paths.user_dict_file().exists()


def test_long_sentence_pick_is_not_learned(env):
    c, ui, be, ud = env
    be.table["ji3m/4 npm 5j; wl4ru04"] = ["我用 npm 裝套件", "我用npm裝套件啦啦"]
    pause(c, be, "ji3m/4 npm 5j; wl4ru04")
    c.key("Down", None, set()); c.key("2", "2", set())
    assert len(ud) == 0  # 22 keys > 20


# ------------------------------------------------------------------ Red Line B (bare ASCII)
def test_red_line_b_enter_on_bare_ascii_row_never_learns(env):
    c, ui, be, ud = env
    pause(c, be, "rex")
    c.key("Down", None, set()); c.key("Down", None, set())  # highlight "rex" (row 2)
    assert ui.items[ui.cursor] == "rex"
    c.key("Return", None, set())
    assert ui.commits == ["rex"] and len(ud) == 0


def test_red_line_b_popup_closed_enter_never_learns(env):
    c, ui, be, ud = env
    typ(c, "rex")
    c.key("Return", None, set())
    assert len(ud) == 0


def test_red_line_b_explicit_digit_pick_of_ascii_learns(env):
    c, ui, be, ud = env
    pause(c, be, "rex")
    c.key("Tab", None, set()); c.key("2", "2", set())
    assert ui.commits == ["rex"] and ud.best("rex") == "rex"


# ------------------------------------------------------------------ Red Line A (password / PIN)
def test_red_line_a_secure_field_passes_every_key_and_stores_nothing(env):
    c, ui, be, ud = env
    c.set_secure(True)
    for ch in "su3cl3":
        assert c.key(ch, ch, set()) is False
    assert c.key("Return", None, set()) is False
    assert c.keys == "" and ui.commits == [] and be.calls == [] and be.timers == []
    assert not paths.user_dict_file().exists() and not paths.log_file().exists()


def test_red_line_a_turning_secure_mid_buffer_drops_without_commit(env):
    c, ui, be, ud = env
    typ(c, "su3")
    c.set_secure(True)
    assert c.keys == "" and ui.pre == "" and ui.commits == []
    c._on_result(c.gen, "su3", ["你"])  # late model result is ignored
    assert ui.pre == ""


def test_red_line_a_blocks_voice(env):
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = FakeVoice(), True
    c.set_secure(True)
    c.key("Shift_R", None, set())
    be.flush()
    assert c.voice.started == 0


def test_red_line_a_secure_off_types_again(env):
    c, ui, be, ud = env
    c.set_secure(True)
    c.set_secure(False)
    typ(c, "su3cl3")
    c.key("Return", None, set())
    assert ui.commits == ["你好"]


def test_commit_log_has_no_text_by_default(env):
    c, ui, be, ud = env
    pause(c, be, "su3cl3")
    c.key("Return", None, set())
    rec = json.loads(paths.log_file().read_text(encoding="utf-8").splitlines()[-1])
    assert "text" not in rec and "keys" not in rec and rec["n_keys"] == 6


# ------------------------------------------------------------------ homophones
def test_single_syllable_down_offers_all_homophones(env):
    c, ui, be, ud = env
    pause(c, be, "ji3")
    c.key("Down", None, set())
    assert ui.items[:2] == ["我", "握"]
    assert ui.items[2:4] == ["捰", "婐"]  # remaining homophones by frequency
    assert ui.items[-1] == "ji3"


def test_multi_syllable_gets_no_homophones(env):
    c, ui, be, ud = env
    be.table["ji3cl3"] = ["我好"]
    pause(c, be, "ji3cl3")
    assert ui.items == ["我好", "ji3cl3"]


def test_homophones_without_model_result(env):
    c, ui, be, ud = env
    pause(c, be, "ji ")  # tone-1 key is a trailing space
    assert ui.items == ["窩", "ji "]


def test_real_lexicon_single_syllables(homophones):
    assert homophones.is_single_syllable("su3") and homophones.is_single_syllable("ji ")
    assert not homophones.is_single_syllable("su3cl3") and not homophones.is_single_syllable("npm")
    h = homophones.lookup("su3")
    assert h[0] == "你" and "妳" in h and len(h) >= 10
    assert len(homophones.lookup("su3")) > 9  # needs paging


# ------------------------------------------------------------------ paging & selection
def test_paging_and_page_relative_digits(env):
    c, ui, be, ud = env
    pause(c, be, "abc")
    c.key("Down", None, set())
    assert len(ui.items) == 21  # 20 model rows + verbatim, no 9-row cap
    c.key("Right", None, set())
    assert ui.cursor == 9
    c.key("3", "3", set())
    assert ui.commits == ["候選11"]


def test_page_keys_wrap(env):
    c, ui, be, ud = env
    pause(c, be, "abc")
    c.key("Tab", None, set())
    c.key("Page_Up", None, set())
    assert ui.cursor == 18  # last page start
    c.key("Page_Down", None, set())
    assert ui.cursor == 0
    c.cfg.page_size = 5
    c.key("Next", None, set())
    assert ui.cursor == 5


def test_up_moves_back_and_space_commits_highlight(env):
    c, ui, be, ud = env
    pause(c, be, "su3cl3")
    c.key("Down", None, set()); c.key("Down", None, set()); c.key("Down", None, set()); c.key("Up", None, set())
    assert ui.cursor == 1
    c.key("space", " ", set())
    assert ui.commits == ["妳好"]


def test_digits_are_keys_while_list_closed(env):
    c, ui, be, ud = env
    typ(c, "184184")
    assert c.keys == "184184"


# ------------------------------------------------------------------ numbers, URLs, slash commands
@pytest.mark.parametrize("keys", ["0912345678", "02-2345-6789", "2026", "482910"])
def test_protected_numbers_skip_model_and_commit_verbatim(env, keys):
    c, ui, be, ud = env
    typ(c, keys)
    be.flush()
    c.key("Return", None, set())
    assert ui.commits == [keys] and be.calls == []


def test_protected_number_pick_never_learns(env):
    c, ui, be, ud = env
    typ(c, "0912345678")
    c.key("Down", None, set()); c.key("1", "1", set())
    assert len(ud) == 0


def test_pure_digit_zhuyin_still_uses_model(env):
    c, ui, be, ud = env
    pause(c, be, "184184")
    assert ui.pre == "爸爸" and be.calls == ["184184"]


@pytest.mark.parametrize("keys", ["/catchup", "https://taipo.dev"])
def test_url_and_slash_command_stay_verbatim_first(env, keys):
    c, ui, be, ud = env
    pause(c, be, keys)
    assert ui.items[0] == keys
    c.key("Return", None, set())
    assert ui.commits == [keys]


def test_url_fast_enter_is_verbatim_without_model(env):
    c, ui, be, ud = env
    typ(c, "https://example.com/a?b=1")
    c.key("Return", None, set())
    assert ui.commits == ["https://example.com/a?b=1"] and be.calls == []


# ------------------------------------------------------------------ voice hotkey (opt-in)
def test_voice_off_by_default_right_shift_tap_still_toggles_english(env):
    c, ui, be, ud = env
    c.voice = FakeVoice()
    assert c.cfg.voice_enabled is False
    c.key("Shift_R", None, set()); be.flush(); c.key("Shift_R", None, set(), release=True)
    assert c.english and c.voice.started == 0


def test_voice_hold_records_and_commits(env):
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = FakeVoice("今天天氣很好"), True
    c.key("Shift_R", None, set())
    be.flush()  # hold threshold passed
    assert c.recording and "錄音" in ui.aux
    c.key("Shift_R", None, set())  # key repeat is idempotent
    assert c.voice.started == 1
    c.key("Shift_R", None, set(), release=True)
    assert ui.commits == ["今天天氣很好"] and not c.english and ui.aux == ""


def test_voice_short_tap_is_english_toggle(env):
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = FakeVoice(), True
    c.key("Shift_R", None, set()); c.key("Shift_R", None, set(), release=True)
    be.flush()
    assert c.english and c.voice.started == 0


def test_voice_chord_cancels(env):
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = FakeVoice(), True
    c.key("Shift_R", None, set()); be.flush()
    c.key("K", "K", set())
    assert not c.recording and c.voice.cancelled == 1


def test_voice_not_started_while_composing(env):
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = FakeVoice(), True
    typ(c, "su3")
    c.key("Shift_R", None, set())
    assert c._hold_timer is None


def test_voice_unavailable_falls_back_to_tap(env):
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = FakeVoice(ok=False), True
    c.key("Shift_R", None, set()); be.flush(); c.key("Shift_R", None, set(), release=True)
    assert c.voice.started == 0 and c.english


# ------------------------------------------------------------------ basics kept from the prototype
def test_esc_backspace_and_passthrough(env):
    c, ui, be, ud = env
    typ(c, "su3")
    c.key("BackSpace", None, set())
    assert c.keys == "su"
    c.key("Escape", None, set())
    assert c.keys == "" and ui.commits == []
    assert c.key("BackSpace", None, set()) is False
    assert c.key("c", "c", {"ctrl"}) is False


def test_shift_letter_is_not_a_tap(env):
    c, ui, be, ud = env
    c.key("Shift_L", None, set()); c.key("K", "K", set()); c.key("Shift_L", None, set(), release=True)
    assert not c.english and c.keys == "K"


def test_shift_toggle_can_be_disabled(env):
    c, ui, be, ud = env
    c.cfg.shift_toggles_english = False
    c.key("Shift_L", None, set()); c.key("Shift_L", None, set(), release=True)
    assert not c.english


class SlowVoice(FakeVoice):
    """Holds the transcript until the test releases it (a slow recognizer)."""
    def stop(self, done):
        self.stopped += 1
        self.pending = done


def test_delayed_transcript_after_reset_is_dropped(env):
    # Audit 7817da1 P0-2 (Python engine): stop -> reset -> late text must not be typed.
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = SlowVoice("晚到的字"), True
    c.key("Shift_R", None, set()); be.flush(); c.key("Shift_R", None, set(), release=True)
    c.reset()
    c.voice.pending("晚到的字")
    assert ui.commits == []


def test_delayed_transcript_after_focus_change_is_dropped(env):
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = SlowVoice("晚到的字"), True
    c.key("Shift_R", None, set()); be.flush(); c.key("Shift_R", None, set(), release=True)
    c.focus_changed()
    c.voice.pending("晚到的字")
    assert ui.commits == []


def test_hold_armed_then_voice_disabled_never_starts(env):
    # Audit 7817da1 P1-1: arm hold -> voice=false -> timer fires -> zero start.
    import dataclasses
    c, ui, be, ud = env
    c.voice, c.cfg.voice_enabled = FakeVoice(), True
    c.key("Shift_R", None, set())
    c.apply_config(dataclasses.replace(c.cfg, voice_enabled=False))
    be.flush()
    assert c.voice.started == 0 and not c.recording
    c.cfg.voice_enabled = True
    c.key("Shift_R", None, set())
    c.cfg.voice_enabled = False  # cfg changed without apply_config: start re-checks at fire time
    be.flush()
    assert c.voice.started == 0
