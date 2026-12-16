"""Personal dictionary: exact keys -> text, learned from explicit candidate picks.

File: $XDG_DATA_HOME/taipo/user.json, mode 0600, written atomically. Its contents are never logged
or printed. Lookup is exact on the whole key buffer; any entry with count >= 1 ranks #1 ahead of
Key2Text (the macOS single-syllable promotion rule `count >= 3 && distinctDays >= 2` is not ported).
"""
from __future__ import annotations

import json
import os
import time
from pathlib import Path

from . import paths
from .config import atomic_write

VERSION = 1
MAX_ENTRIES = 20000


class UserDict:
    def __init__(self, path: Path | None = None, clock=time.time):
        self.path = path or paths.user_dict_file()
        self.clock = clock
        self.entries: dict[tuple[str, str], dict] = {}
        self._mtime: float | None = None
        self.reload()

    def reload(self) -> None:
        try:
            st = self.path.stat()
            raw = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            self.entries, self._mtime = {}, None
            return
        self._mtime = st.st_mtime
        out = {}
        for e in raw.get("entries", []) if isinstance(raw, dict) else []:
            try:
                k, t, c = str(e["keys"]), str(e["text"]), int(e.get("count", 1))
            except (KeyError, TypeError, ValueError):
                continue
            if k and t and c >= 1:
                out[(k, t)] = {"keys": k, "text": t, "count": c, "last": float(e.get("last", 0))}
        self.entries = out

    def maybe_reload(self) -> None:
        """Pick up an external reset (taipo-settings) without restarting the engine."""
        try:
            m = self.path.stat().st_mtime
        except OSError:
            m = None
        if m != self._mtime:
            self.reload()

    def has(self, keys: str) -> bool:
        """Whether any entry exists for exactly these keys (whatever its count or rank)."""
        return any(k == keys for k, _ in self.entries)

    def best(self, keys: str) -> str | None:
        best = None
        for (k, _), e in self.entries.items():
            if k == keys and e["count"] >= 1 and (best is None or (e["count"], e["last"]) > (best["count"], best["last"])):
                best = e
        return best["text"] if best else None

    def record(self, keys: str, text: str) -> None:
        e = self.entries.get((keys, text))
        now = self.clock()
        if e:
            e["count"] += 1
            e["last"] = now
        else:
            self.entries[(keys, text)] = {"keys": keys, "text": text, "count": 1, "last": now}
            if len(self.entries) > MAX_ENTRIES:
                oldest = min(self.entries, key=lambda x: self.entries[x]["last"])
                del self.entries[oldest]
        self._save()

    def remove(self, keys: str, text: str) -> None:
        if self.entries.pop((keys, text), None):
            self._save()

    def clear(self) -> None:
        self.entries = {}
        self._save()

    def __len__(self) -> int:
        return len(self.entries)

    def _save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        data = {"version": VERSION, "entries": sorted(self.entries.values(), key=lambda e: (e["keys"], e["text"]))}
        atomic_write(self.path, json.dumps(data, ensure_ascii=False, indent=1) + "\n", mode=0o600)
        os.chmod(self.path, 0o600)
        self._mtime = self.path.stat().st_mtime


def reset(path: Path | None = None) -> int:
    """Clear every learned entry. Returns how many were removed."""
    d = UserDict(path)
    n = len(d)
    d.clear()
    return n
