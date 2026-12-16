"""IBus-free composition state machine (Daqian Zhuyin + English mixed in one buffer, as on macOS).

Keys:
- printable ASCII  -> appended to the buffer (Space is the tone-1 key, so it is a key too)
- 150 ms pause     -> Beam=4 request; preedit shows #1
- Enter            -> commit what is shown: highlighted row when the list is open, else #1;
                      before the pause result: learned entry, else Greedy within 200 ms, else raw keys
- Down / Tab       -> open the candidate list; again moves the highlight down (Up moves up)
- Left/Right, PgUp/PgDn -> previous / next page while the list is open
- Space / 1-9      -> while the list is open: Space commits the highlight, 1-9 the row on this page
- Esc              -> clear;  BackSpace -> delete one key
- Shift tap        -> toggle English pass-through (configurable)
- voice hotkey held (opt-in, default OFF) -> record; release -> transcribe and commit

Candidate order: learned exact match, verbatim keys (URL / e-mail / slash command), Key2Text
Beam=4, remaining single-syllable homophones, verbatim keys. Protected numbers skip the model.

Red Line A: in a password/PIN field (`set_secure(True)`) every key passes through untouched; nothing
is buffered, learned, logged or recorded. Red Line B: a bare single ASCII token committed with Enter
is never learned; an explicit pick (Space, 1-9) of a non-#1 row is.
"""
from __future__ import annotations

import json
import os
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Protocol

from . import guards
from .config import Config

PAUSE_MS = 150
COMMIT_WAIT_MS = 200
SHIFTS = ("Shift_L", "Shift_R")


class UI(Protocol):
    def preedit(self, text: str) -> None: ...
    def candidates(self, items: list[str], cursor: int, visible: bool) -> None: ...
    def commit(self, text: str) -> None: ...
    def status(self, text: str) -> None: ...


class Backend(Protocol):
    """Async inference. `request` returns at once; `done(gen, keys, cands)` is called later on the UI thread."""
    def request(self, gen: int, keys: str, beam: int, done: Callable) -> None: ...
    def convert_sync(self, gen: int, keys: str, timeout_ms: int) -> str | None: ...
    def schedule(self, ms: int, fn: Callable[[], None]) -> object: ...
    def cancel_schedule(self, handle: object) -> None: ...


class Voice(Protocol):
    def available(self) -> bool: ...
    def start(self) -> bool: ...
    def stop(self, done: Callable[[str], None]) -> None: ...
    def cancel(self) -> None: ...


@dataclass
class Composer:
    ui: UI
    backend: Backend
    log_path: Path | None = None
    userdict: object = None          # UserDict | None
    homophones: object = None        # Homophones | None
    voice: Voice | None = None
    cfg: Config = field(default_factory=Config)
    keys: str = ""
    english: bool = False
    secure: bool = False
    gen: int = 0
    cands: list[str] = field(default_factory=list)
    cands_for: str | None = None  # buffer the candidates belong to
    cursor: int = 0
    list_open: bool = False
    recording: bool = False
    _timer: object = None
    _hold_timer: object = None
    _hold_key: str | None = None
    _voice_token: int = 0
    _shift_alone: bool = False
    _t_last_key: float = 0.0

    # ------------------------------------------------------------ public entry
    def key(self, name: str, ch: str | None, mods: set[str], release: bool = False) -> bool:
        """`name` is an IBus keysym name (e.g. 'Return', 'a'); `ch` the printable char or None."""
        if self.secure:
            return False  # Red Line A: no buffering, no learning, no logging, no voice
        if self._voice_hotkey_event(name, release):
            return False
        if name in SHIFTS:
            if not release:
                self._shift_alone = True
                return False
            if self._shift_alone:
                self._shift_alone = False
                if self.cfg.shift_toggles_english:
                    self.toggle_english()
            return False
        if release:
            return False
        self._shift_alone = False
        if mods & {"ctrl", "alt", "super"}:
            return False
        if self.english:
            return False

        if self.list_open and self.cands:
            n, ps = len(self.cands), self.cfg.page_size
            if name in ("Down", "Tab"):
                self.cursor = (self.cursor + 1) % n
                return self._show() or True
            if name in ("Up", "ISO_Left_Tab"):
                self.cursor = (self.cursor - 1) % n
                return self._show() or True
            if name in ("Right", "Page_Down", "Next"):
                start = (self.cursor // ps + 1) * ps
                self.cursor = start if start < n else 0
                return self._show() or True
            if name in ("Left", "Page_Up", "Prior"):
                start = (self.cursor // ps - 1) * ps
                self.cursor = start if start >= 0 else ((n - 1) // ps) * ps
                return self._show() or True
            if name == "space":
                return self._commit(self.cands[self.cursor], "list", index=self.cursor, pick=True) or True
            if ch and ch in "123456789":
                i = (self.cursor // ps) * ps + int(ch) - 1
                if int(ch) <= ps and i < n:
                    return self._commit(self.cands[i], "digit", index=i, pick=True) or True

        if name in ("Return", "KP_Enter"):
            if not self.keys:
                return False
            return self._enter() or True
        if name == "Escape":
            if not self.keys:
                return False
            return self._reset() or True
        if name == "BackSpace":
            if not self.keys:
                return False
            self._edit(self.keys[:-1])
            return True
        if name in ("Down", "Tab") and self.keys:
            if self.cands_for == self.keys and self.cands:
                self.list_open = True
                self.cursor = 0
                self._show()
            else:
                self.list_open = True  # opens as soon as the result lands
                self._request_now()
            return True
        if ch and len(ch) == 1 and 0x20 <= ord(ch) <= 0x7E:
            if ch == " " and not self.keys:
                return False
            self._edit(self.keys + ch)
            return True
        # Arrows/Home/etc. while composing are swallowed so the app cursor does not move.
        return bool(self.keys)

    def select(self, i: int) -> bool:
        """A candidate row clicked in the panel (IBus candidate-clicked, Fcitx5 CandidateWord::select).
        Same as picking it with 1-9: an explicit choice, so a non-#1 row is learned."""
        if self.secure or not self.cands or not 0 <= i < len(self.cands):
            return False
        self._commit(self.cands[i], "click", index=i, pick=True)
        return True

    def toggle_english(self) -> None:
        if self.keys:
            self._commit(self.keys, "toggle-raw")
        self.english = not self.english

    def set_secure(self, on: bool) -> None:
        """Password/PIN purpose. Turning it on drops the buffer without commit, learning or log."""
        if on and not self.secure:
            self._cancel_voice()
            self._reset()
        self.secure = on

    def reset(self) -> None:
        self._cancel_voice()
        self._reset()

    # ------------------------------------------------------------ voice hotkey
    def _voice_on(self) -> bool:
        return bool(self.cfg.voice_enabled and self.voice is not None and self.voice.available())

    def _voice_hotkey_event(self, name: str, release: bool) -> bool:
        """Hold-to-talk. Returns True when the event is fully handled here. A press shorter than
        `voice_hold_ms` falls through as a normal tap (Shift tap still toggles English)."""
        hk = self.cfg.voice_hotkey
        if self._hold_key is None:
            if release or name != hk or not self._voice_on() or self.keys:
                return False
            self._hold_key = name
            self._hold_timer = self.backend.schedule(self.cfg.voice_hold_ms, self._voice_begin)
            return False  # let Shift bookkeeping see the press too
        if name == self._hold_key:
            if not release:
                return True  # key repeat: idempotent
            self._hold_key = None
            if self.recording:
                self._voice_end()
                self._shift_alone = False
                return True
            if self._hold_timer is not None:
                self.backend.cancel_schedule(self._hold_timer)
                self._hold_timer = None
            return False  # short tap: normal handling
        if not release:  # another key while holding: this is a chord, not voice
            self._cancel_voice()
        return False

    def _voice_begin(self) -> None:
        self._hold_timer = None
        # Re-check at fire time: settings may have turned voice off since the hold was armed.
        if self.secure or self.keys or self._hold_key is None or not self.cfg.voice_enabled:
            return
        self._shift_alone = False  # held past the threshold: the release is not a Shift tap
        if self.voice and self.voice.start():
            self.recording = True
            self.ui.status("🎙 錄音中…放開以辨識")
        else:
            self.ui.status("語音無法使用（請在 taipo-settings 下載模型）")

    def _voice_end(self) -> None:
        self.recording = False
        self.ui.status("辨識中…")
        gen = self.gen
        self._voice_token += 1
        token = self._voice_token

        def done(text: str) -> None:
            if token != self._voice_token:  # reset / secure / focus change / disable since the stop
                return
            self._voice_token += 1
            self.ui.status("")
            if text and not self.secure and not self.keys and gen == self.gen and self.cfg.voice_enabled:
                self.ui.commit(text)
        self.voice.stop(done)

    def focus_changed(self) -> None:
        """Focus moved: a hold, recording or pending transcript belongs to the old field."""
        self._cancel_voice()

    def apply_config(self, cfg) -> None:
        self.cfg = cfg
        if not cfg.voice_enabled:
            self._cancel_voice()

    def _cancel_voice(self) -> None:
        self._voice_token += 1  # a transcript still on its way is dropped
        if self._hold_timer is not None:
            self.backend.cancel_schedule(self._hold_timer)
            self._hold_timer = None
        self._hold_key = None
        if self.recording:
            self.recording = False
            if self.voice:
                self.voice.cancel()
            self.ui.status("")

    # ------------------------------------------------------------ internals
    def _edit(self, new: str) -> None:
        self.keys = new
        self.gen += 1
        self.list_open = False
        self.cursor = 0
        if not new:
            self._reset()
            return
        if self._timer is not None:
            self.backend.cancel_schedule(self._timer)
            self._timer = None
        self._t_last_key = time.perf_counter()
        if guards.is_protected_digits(new):  # 0 ms, never reaches the model
            self.cands, self.cands_for = [new], new
            self.ui.preedit(new)
            self.ui.candidates([], 0, False)
            return
        self.ui.preedit(self._display())
        self.ui.candidates([], 0, False)
        self._timer = self.backend.schedule(PAUSE_MS, self._request_now)

    def _display(self) -> str:
        return self.cands[0] if self.cands_for == self.keys and self.cands else self.keys

    def _request_now(self) -> None:
        self._timer = None
        if not self.keys:
            return
        if self.cands_for == self.keys and self.cands:  # protected digits: already final
            self._show()
            return
        self.backend.request(self.gen, self.keys, 4, self._on_result)

    def _learned(self, keys: str) -> str | None:
        if self.userdict is None or not self.cfg.learning:
            return None
        try:
            return self.userdict.best(keys)
        except Exception:
            return None

    def build(self, keys: str, model: list[str]) -> list[str]:
        out: list[str] = []

        def add(t: str) -> None:
            if t and t not in out:
                out.append(t)
        learned = self._learned(keys)
        if learned:
            add(learned)
        if guards.is_verbatim_first(keys):
            add(keys)
        for c in model:
            add(c)
        if self.homophones:
            for h in self.homophones.lookup(keys):
                add(h)
        add(keys)  # verbatim fallback row
        return out

    def _on_result(self, gen: int, keys: str, cands: list[str]) -> None:
        if gen != self.gen or keys != self.keys or self.secure:
            return  # stale
        self.cands, self.cands_for = self.build(keys, [c for c in cands if c]), keys
        self.ui.preedit(self.cands[0])
        self._show()

    def _show(self) -> None:
        self.ui.candidates(self.cands, self.cursor, self.list_open)
        if self.list_open and self.cands:
            self.ui.preedit(self.cands[self.cursor])

    def _enter(self) -> None:
        t0 = time.perf_counter()
        if self.cands_for == self.keys and self.cands:
            i = self.cursor if self.list_open else 0
            return self._commit(self.cands[i], "ready", t0, index=i)
        learned = self._learned(self.keys)
        if learned:
            return self._commit(learned, "learned", t0, index=0)
        if guards.is_verbatim_first(self.keys):
            return self._commit(self.keys, "verbatim", t0, index=0)
        text = self.backend.convert_sync(self.gen, self.keys, COMMIT_WAIT_MS)
        if text:
            return self._commit(text, "greedy", t0, index=0)
        return self._commit(self.keys, "fail-open", t0, index=0)

    def _commit(self, text: str, source: str, t0: float | None = None, index: int = 0, pick: bool = False) -> None:
        keys = self.keys
        self.ui.commit(text)
        learned = self._maybe_learn(keys, text, index, pick)
        self._log(keys, text, source, t0, learned)
        self._reset()

    def _maybe_learn(self, keys: str, text: str, index: int, pick: bool) -> bool:
        """macOS commitShown parity: only an explicit non-#1 choice learns."""
        if self.userdict is None or not self.cfg.learning or self.secure:
            return False
        if index == 0 or not keys or not text:
            return False
        if not pick and guards.is_bare_single_token_ascii(text):  # Red Line B: Enter never learns bare ASCII
            return False
        if guards.is_protected_digits(keys) or guards.is_protected_digits(text):
            return False
        if not guards.is_short_auto_learnable(keys, text):
            return False
        try:
            self.userdict.record(keys, text)
        except OSError:
            return False
        return True

    def _reset(self) -> None:
        if self._timer is not None:
            self.backend.cancel_schedule(self._timer)
            self._timer = None
        self.keys = ""
        self.gen += 1
        self.cands, self.cands_for = [], None
        self.cursor = 0
        self.list_open = False
        self.ui.preedit("")
        self.ui.candidates([], 0, False)

    def _log(self, keys: str, text: str, source: str, t0: float | None, learned: bool = False) -> None:
        """Latency log, mode 0600. TAIPO_LOG_TEXT=1 adds keys and text, except for anything in the
        personal dictionary (just learned, a learned row, or keys the dictionary holds any entry for)."""
        if not self.log_path or self.secure:
            return
        rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S"), "source": source, "n_keys": len(keys),
               "commit_wait_ms": round((time.perf_counter() - t0) * 1000, 1) if t0 else None,
               "since_last_key_ms": round((time.perf_counter() - self._t_last_key) * 1000, 1)}
        if os.environ.get("TAIPO_LOG_TEXT") == "1":
            # Any dictionary entry for these keys, not only the top one.
            personal = learned or source == "learned" or (
                self.userdict is not None and self.userdict.has(keys))
            if personal:
                rec["text_omitted"] = "personal dictionary"
            else:
                rec.update(keys=keys, text=text)
        try:
            self.log_path.parent.mkdir(parents=True, exist_ok=True)
            fd = os.open(self.log_path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
            with os.fdopen(fd, "a", encoding="utf-8") as f:
                os.fchmod(fd, 0o600)  # an older log may have been created 0644
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        except OSError:
            pass
