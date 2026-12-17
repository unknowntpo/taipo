"""Settings shared by the engine and taipo-settings. Plain JSON, atomic writes, unknown keys kept,
bad values replaced by defaults. The engine re-reads the file when its mtime changes."""
from __future__ import annotations

import json
import os
import tempfile
from dataclasses import asdict, dataclass, fields
from pathlib import Path

from . import paths

VARIANTS = ("int8_lmfp32", "int8")
ORIENTATIONS = ("vertical", "horizontal")
VOICE_HOTKEYS = ("Shift_R", "Control_R", "Alt_R")


def _int_in(v, lo: int, hi: int) -> bool:
    """A JSON integer in [lo, hi]. bool is an int subclass in Python (True == 1), but JSON true is not
    a number: reject it, like taipo-core config.rs (serde_json as_u64)."""
    return type(v) is int and lo <= v <= hi


@dataclass
class Config:
    variant: str = "int8_lmfp32"          # Key2Text ONNX variant
    orientation: str = "vertical"         # candidate list layout
    page_size: int = 9                    # candidates per page (1-9 select within the page)
    shift_toggles_english: bool = True    # a bare Shift tap toggles English pass-through
    learning: bool = True                 # personal dictionary learning
    voice_enabled: bool = False           # opt-in offline voice; OFF by default
    voice_hotkey: str = "Shift_R"         # hold to talk
    voice_hold_ms: int = 350              # a press shorter than this is a tap, not voice
    voice_provider: str = "auto"          # auto | cpu | cuda
    vim_mode: bool = False                # h/l/j/k and Tab in review / selection mode (native engines)

    def normalized(self) -> "Config":
        d = Config()
        if self.variant not in VARIANTS:
            self.variant = d.variant
        if self.orientation not in ORIENTATIONS:
            self.orientation = d.orientation
        if not _int_in(self.page_size, 1, 9):
            self.page_size = d.page_size
        if self.voice_hotkey not in VOICE_HOTKEYS:
            self.voice_hotkey = d.voice_hotkey
        if not _int_in(self.voice_hold_ms, 150, 2000):
            self.voice_hold_ms = d.voice_hold_ms
        if self.voice_provider not in ("auto", "cpu", "cuda"):
            self.voice_provider = d.voice_provider
        for f in ("shift_toggles_english", "learning", "voice_enabled", "vim_mode"):
            if not isinstance(getattr(self, f), bool):
                setattr(self, f, getattr(d, f))
        return self


def load(path: Path | None = None) -> Config:
    path = path or paths.config_file()
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return Config()
    if not isinstance(raw, dict):
        return Config()
    known = {f.name for f in fields(Config)}
    return Config(**{k: v for k, v in raw.items() if k in known}).normalized()


def save(cfg: Config, path: Path | None = None) -> None:
    path = path or paths.config_file()
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        extra = json.loads(path.read_text(encoding="utf-8"))
        extra = extra if isinstance(extra, dict) else {}
    except (OSError, ValueError):
        extra = {}
    extra.update(asdict(cfg.normalized()))
    atomic_write(path, json.dumps(extra, ensure_ascii=False, indent=2) + "\n", mode=0o644)


def atomic_write(path: Path, text: str, mode: int) -> None:
    fd, tmp = tempfile.mkstemp(prefix="." + path.name, dir=path.parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


class Watcher:
    """Returns a fresh Config when the file's mtime changed since the last call."""

    def __init__(self, path: Path | None = None):
        self.path = path or paths.config_file()
        self._mtime: float | None = None
        self.cfg = self.poll(force=True) or Config()

    def poll(self, force: bool = False) -> Config | None:
        try:
            m = self.path.stat().st_mtime
        except OSError:
            m = None
        if not force and m == self._mtime:
            return None
        self._mtime = m
        self.cfg = load(self.path)
        return self.cfg
