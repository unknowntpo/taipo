"""Runner for tests/fixtures/composer_cases.json. One interpreter, several implementations:
`PyComposer` (src/taipo_linux/composer.py) and `RustCore` (libtaipo_core via ctypes). The C++ Fcitx5
adapter and the native IBus engine have their own tests on top of the same core."""
from __future__ import annotations

import ctypes
import json
import os
import stat
from pathlib import Path

from fakes import FakeBackend, FakeUI, FakeVoice

ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "tests" / "fixtures"


def load(name: str) -> dict:
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


def user_dict_path() -> Path:
    from taipo_linux import paths
    return paths.user_dict_file()


def log_path() -> Path:
    from taipo_linux import paths
    return paths.log_file()


# ------------------------------------------------------------------ implementations
class PyComposer:
    def __init__(self, env: dict, tmp: Path):
        from taipo_linux import paths
        from taipo_linux.composer import Composer
        from taipo_linux.config import Config
        from taipo_linux.lexicon import Homophones
        from taipo_linux.userdict import UserDict
        lex = tmp / "zh.tsv"
        lex.write_text(env["lexicon"], encoding="utf-8")
        self.ui, self.be = FakeUI(), FakeBackend(env["table"], env["sync"])
        self.ud = UserDict(paths.user_dict_file())
        self.c = Composer(self.ui, self.be, log_path=paths.log_file(), userdict=self.ud,
                          homophones=Homophones(lex), cfg=Config())
        self.marked = None

    def key(self, name, ch, mods, release):
        return self.c.key(name, ch, set(mods), release)

    def flush(self): self.be.flush()
    def select(self, i): return self.c.select(i)
    def secure(self, on): self.c.set_secure(on)
    def record(self, k, t): self.ud.record(k, t)

    def reset_dict(self):
        from taipo_linux import userdict
        userdict.reset()
        self.ud.maybe_reload()

    def set(self, k, v): setattr(self.c.cfg, k, v)
    def voice(self, spec): self.c.voice = FakeVoice(spec["text"], spec["ok"])
    def mark(self): self.marked = self.c.gen

    def inject(self, which, keys, cands):
        self.c._on_result(self.marked if which == "marked" else self.c.gen, keys, cands)

    def learned(self, keys):
        self.ud.maybe_reload()
        return self.ud.best(keys)

    def state(self) -> dict:
        v = self.c.voice
        return {"commits": self.ui.commits, "pre": self.ui.pre, "items": self.ui.items, "cursor": self.ui.cursor,
                "visible": self.ui.visible, "english": self.c.english, "keys": self.c.keys, "aux": self.ui.aux,
                "recording": self.c.recording, "model_calls": self.be.calls, "timers": len(self.be.timers),
                "voice_started": v.started if v else 0, "voice_cancelled": v.cancelled if v else 0,
                "focus": None}  # review / selection mode is native only


def core_lib_path() -> Path | None:
    env = os.environ.get("TAIPO_CORE_LIB")
    cands = [Path(env)] if env else []
    for prof in ("release", "debug"):
        for name in ("libtaipo_core.so", "libtaipo_core.dylib"):
            cands.append(ROOT / "rust" / "target" / prof / name)
    return next((p for p in cands if p.is_file()), None)


_lib = None


def core_lib():
    global _lib
    if _lib is None:
        p = core_lib_path()
        if p is None:
            return None
        lib = ctypes.CDLL(str(p))
        V, P, S, I, U = None, ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_uint32
        sig = {
            "taipo_core_new_test": (P, [S]), "taipo_core_free": (V, [P]),
            "taipo_core_key": (I, [P, S, U, U, I]), "taipo_core_set_secure": (V, [P, I]),
            "taipo_core_flush_timers": (V, [P]), "taipo_core_select_candidate": (I, [P, U]), "taipo_core_record": (V, [P, S, S]),
            "taipo_core_reset_dict": (V, [P]), "taipo_core_set_config": (I, [P, S, S]),
            "taipo_core_test_voice": (V, [P, S]), "taipo_core_test_mark": (V, [P]),
            "taipo_core_test_inject": (V, [P, I, S, S]), "taipo_core_test_state": (P, [P]),
            "taipo_core_learned": (P, [P, S]), "taipo_string_free": (V, [P]),
            "taipo_guard_protected_digits": (I, [S]), "taipo_guard_verbatim_first": (I, [S]),
            "taipo_guard_bare_ascii": (I, [S]), "taipo_guard_short_learnable": (I, [S, S]),
            "taipo_text_strip_tone_spaces": (P, [S]), "taipo_text_output_filter": (P, [S, S]),
            "taipo_text_collapse_cjk_spaces": (P, [S]), "taipo_text_tone1_syllable": (I, [S]),
            "taipo_text_rerank": (P, [S, S]),
        }
        for n, (r, a) in sig.items():
            f = getattr(lib, n)
            f.restype, f.argtypes = r, a
        _lib = lib
    return _lib


def take_str(ptr) -> str | None:
    if not ptr:
        return None
    try:
        return ctypes.string_at(ptr).decode("utf-8")
    finally:
        core_lib().taipo_string_free(ptr)


MODS = {"shift": 1, "ctrl": 4, "alt": 8, "super": 64}


class RustCore:
    def __init__(self, env: dict, tmp: Path):
        self.lib = core_lib()
        opts = {"table": env["table"], "sync": env["sync"], "lexicon_text": env["lexicon"]}
        self.h = self.lib.taipo_core_new_test(json.dumps(opts, ensure_ascii=False).encode())
        assert self.h, "taipo_core_new_test failed"

    def close(self):
        self.lib.taipo_core_free(self.h)

    def key(self, name, ch, mods, release):
        m = 0
        for x in mods:
            m |= MODS[x]
        return bool(self.lib.taipo_core_key(self.h, name.encode(), ord(ch) if ch else 0, m, 1 if release else 0))

    def flush(self): self.lib.taipo_core_flush_timers(self.h)
    def select(self, i): return bool(self.lib.taipo_core_select_candidate(self.h, i))
    def secure(self, on): self.lib.taipo_core_set_secure(self.h, 1 if on else 0)
    def record(self, k, t): self.lib.taipo_core_record(self.h, k.encode(), t.encode())
    def reset_dict(self): self.lib.taipo_core_reset_dict(self.h)

    def set(self, k, v):
        assert self.lib.taipo_core_set_config(self.h, k.encode(), json.dumps(v).encode()) == 0, k

    def voice(self, spec): self.lib.taipo_core_test_voice(self.h, json.dumps(spec).encode())
    def mark(self): self.lib.taipo_core_test_mark(self.h)

    def inject(self, which, keys, cands):
        self.lib.taipo_core_test_inject(self.h, 1 if which == "marked" else 0, keys.encode(),
                                        json.dumps(cands, ensure_ascii=False).encode())

    def learned(self, keys):
        return take_str(self.lib.taipo_core_learned(self.h, keys.encode()))

    def state(self) -> dict:
        return json.loads(take_str(self.lib.taipo_core_test_state(self.h)))


# ------------------------------------------------------------------ interpreter
def run_case(impl, case: dict) -> None:
    last = None
    for step in case["steps"]:
        op = step[0]
        if op == "type":
            for ch in step[1]:
                last = impl.key("space" if ch == " " else ch, ch, [], False)
        elif op == "chmod_log":
            os.chmod(log_path(), int(step[1], 8))
        elif op == "env":
            if step[2] is None:
                os.environ.pop(step[1], None)
            else:
                os.environ[step[1]] = step[2]
        elif op == "key":
            name, ch = step[1], step[2] if len(step) > 2 else None
            mods = step[3] if len(step) > 3 else []
            release = step[4] if len(step) > 4 else False
            last = impl.key(name, ch, mods, release)
        elif op == "flush":
            impl.flush()
        elif op == "select":
            last = impl.select(step[1])
        elif op == "secure":
            impl.secure(step[1])
        elif op == "record":
            impl.record(step[1], step[2])
        elif op == "reset_dict":
            impl.reset_dict()
        elif op == "set":
            impl.set(step[1], step[2])
        elif op == "voice":
            impl.voice(step[1])
        elif op == "mark":
            impl.mark()
        elif op == "inject":
            impl.inject(step[1], step[2], step[3])
        elif op == "expect":
            check(impl, step[1], last, case["name"])
        else:
            raise ValueError(f"unknown step {op}")


def check(impl, exp: dict, last, name: str) -> None:
    st = impl.state()
    where = f"{name}: {exp}"
    for k, v in exp.items():
        if k in ("commits", "pre", "items", "cursor", "english", "keys", "aux", "recording", "model_calls",
                 "timers", "voice_started", "voice_cancelled", "visible", "focus"):
            assert st[k] == v, f"{where} -> {k}={st[k]!r}"
        elif k == "items_prefix":
            assert st["items"][:len(v)] == v, f"{where} -> items={st['items']!r}"
        elif k == "items_contains":
            assert all(x in st["items"] for x in v), f"{where} -> items={st['items']!r}"
        elif k == "items_len":
            assert len(st["items"]) == v, f"{where} -> items={st['items']!r}"
        elif k == "cursor_item":
            assert st["items"][st["cursor"]] == v, f"{where} -> items={st['items']!r} cursor={st['cursor']}"
        elif k == "aux_contains":
            assert v in st["aux"], f"{where} -> aux={st['aux']!r}"
        elif k == "handled":
            assert last is v, f"{where} -> handled={last!r}"
        elif k == "learned":
            for kk, vv in v.items():
                assert impl.learned(kk) == vv, f"{where} -> learned[{kk}]={impl.learned(kk)!r}"
        elif k == "dict_entries":
            p = user_dict_path()
            entries = json.loads(p.read_text(encoding="utf-8"))["entries"] if p.exists() else []
            pairs = sorted([e["keys"], e["text"]] for e in entries)
            assert pairs == v, f"{where} -> dict_entries={pairs!r}"
        elif k == "dict_len":
            p = user_dict_path()
            n = len(json.loads(p.read_text(encoding="utf-8"))["entries"]) if p.exists() else 0
            assert n == v, f"{where} -> dict_len={n}"
        elif k == "dict_mode":
            assert oct(stat.S_IMODE(user_dict_path().stat().st_mode))[2:].rjust(4, "0") == v, where
        elif k == "dict_exists":
            assert user_dict_path().exists() is v, where
        elif k == "log_exists":
            assert log_path().exists() is v, where
        elif k == "log_last_has_text":
            rec = json.loads(log_path().read_text(encoding="utf-8").splitlines()[-1])
            assert (("text" in rec) or ("keys" in rec)) is v, f"{where} -> {rec}"
        elif k == "log_mode":
            assert oct(stat.S_IMODE(log_path().stat().st_mode))[2:].rjust(4, "0") == v, where
        elif k == "log_absent":
            body = log_path().read_text(encoding="utf-8")
            assert not any(t in body for t in v), f"{where} -> {body}"
        elif k == "log_last_n_keys":
            rec = json.loads(log_path().read_text(encoding="utf-8").splitlines()[-1])
            assert rec["n_keys"] == v, f"{where} -> {rec}"
        else:
            raise ValueError(f"unknown expectation {k}")
