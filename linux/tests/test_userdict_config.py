"""Personal dictionary file + settings persistence (shared by engine and taipo-settings)."""
import json
import stat

import pytest

from taipo_linux import config, paths, userdict
from taipo_linux.userdict import UserDict


def test_paths_follow_xdg(isolated_xdg):
    assert str(paths.user_dict_file()).startswith(str(isolated_xdg))
    assert paths.user_dict_file().name == "user.json"
    assert paths.voice_models_dir() == paths.data_dir() / "models"


def test_best_prefers_count_then_recency():
    t = [100.0]
    d = UserDict(clock=lambda: t[0])
    d.record("su3", "妳"); t[0] += 1
    d.record("su3", "你"); t[0] += 1
    assert d.best("su3") == "你"  # same count, newer
    d.record("su3", "妳")
    assert d.best("su3") == "妳"  # higher count
    assert d.best("su") is None  # exact match only


def test_file_mode_and_roundtrip():
    d = UserDict()
    d.record("hk4g4", "測試")
    p = paths.user_dict_file()
    assert stat.S_IMODE(p.stat().st_mode) == 0o600
    assert UserDict().best("hk4g4") == "測試"
    data = json.loads(p.read_text(encoding="utf-8"))
    assert data["version"] == 1 and data["entries"][0]["count"] == 1


def test_external_reset_is_picked_up():
    d = UserDict()
    d.record("hk4g4", "測試")
    assert userdict.reset() == 1
    d.maybe_reload()
    assert d.best("hk4g4") is None and len(d) == 0


def test_corrupt_file_is_ignored():
    p = paths.user_dict_file()
    p.parent.mkdir(parents=True)
    p.write_text("{not json", encoding="utf-8")
    assert len(UserDict()) == 0


def test_remove():
    d = UserDict()
    d.record("a", "b")
    d.remove("a", "b")
    assert d.best("a") is None


def test_config_defaults_voice_off():
    c = config.load()
    assert c.voice_enabled is False and c.voice_hotkey == "Shift_R"
    assert c.variant == "int8_lmfp32" and c.orientation == "vertical" and c.page_size == 9


def test_config_persistence_keeps_unknown_keys():
    p = paths.config_file()
    p.parent.mkdir(parents=True)
    p.write_text(json.dumps({"future_key": 1}), encoding="utf-8")
    c = config.load()
    c.orientation, c.variant, c.voice_enabled = "horizontal", "int8", True
    config.save(c)
    raw = json.loads(p.read_text(encoding="utf-8"))
    assert raw["future_key"] == 1 and raw["orientation"] == "horizontal"
    c2 = config.load()
    assert (c2.orientation, c2.variant, c2.voice_enabled) == ("horizontal", "int8", True)


def test_config_bad_values_fall_back():
    p = paths.config_file()
    p.parent.mkdir(parents=True)
    p.write_text(json.dumps({"variant": "fp64", "orientation": 3, "page_size": 99, "voice_enabled": "yes",
                             "voice_hotkey": "F13"}), encoding="utf-8")
    c = config.load()
    assert (c.variant, c.orientation, c.page_size, c.voice_enabled, c.voice_hotkey) == \
        ("int8_lmfp32", "vertical", 9, False, "Shift_R")


@pytest.mark.parametrize("key,bad", [("page_size", True), ("page_size", False), ("page_size", 5.0),
                                     ("page_size", "5"), ("voice_hold_ms", True), ("voice_hold_ms", 400.0)])
def test_config_rejects_bool_and_float_as_int(key, bad):
    """isinstance(True, int) is True in Python; JSON true is not a number (Rust config.rs agrees)."""
    p = paths.config_file()
    p.parent.mkdir(parents=True)
    p.write_text(json.dumps({key: bad}), encoding="utf-8")
    c = config.load()
    assert getattr(c, key) == getattr(config.Config(), key) and type(getattr(c, key)) is int
    config.save(c)
    assert json.loads(p.read_text(encoding="utf-8"))[key] == getattr(config.Config(), key)


def test_config_accepts_good_ints():
    p = paths.config_file()
    p.parent.mkdir(parents=True)
    p.write_text(json.dumps({"page_size": 5, "voice_hold_ms": 400}), encoding="utf-8")
    c = config.load()
    assert (c.page_size, c.voice_hold_ms) == (5, 400)


def test_config_rejects_int_as_bool():
    p = paths.config_file()
    p.parent.mkdir(parents=True)
    p.write_text(json.dumps({"learning": 0, "voice_enabled": 1, "shift_toggles_english": 0}), encoding="utf-8")
    c = config.load()
    assert (c.learning, c.voice_enabled, c.shift_toggles_english) == (True, False, True)


@pytest.mark.parametrize("raw", [b"{", b'{"page_size": 5', b"\xff\xfe{}", b"[1, 2]", b'"text"', b"null", b""])
def test_config_damaged_file_gives_defaults_and_save_repairs_it(raw):
    p = paths.config_file()
    p.parent.mkdir(parents=True)
    p.write_bytes(raw)
    c = config.load()
    assert c == config.Config()
    c.orientation = "horizontal"
    config.save(c)
    saved = json.loads(p.read_text(encoding="utf-8"))
    assert saved["orientation"] == "horizontal" and saved["page_size"] == 9
    assert config.load().orientation == "horizontal"


def test_watcher_sees_changes():
    import os
    w = config.Watcher()
    assert w.poll() is None
    c = config.Config(orientation="horizontal")
    config.save(c)
    os.utime(paths.config_file(), (1, 1))
    assert w.poll().orientation == "horizontal"


def test_config_vim_mode_off_by_default_and_bool_only(tmp_path):
    """vim_mode (review / selection keys h/l/j/k, Tab): off by default, a JSON bool only, like config.rs."""
    p = tmp_path / "c.json"
    assert config.load(p).vim_mode is False
    p.write_text(json.dumps({"vim_mode": 1}), encoding="utf-8")
    assert config.load(p).vim_mode is False
    p.write_text(json.dumps({"vim_mode": True}), encoding="utf-8")
    assert config.load(p).vim_mode is True
