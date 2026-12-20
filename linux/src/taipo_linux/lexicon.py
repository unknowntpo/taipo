"""Single-syllable homophone table, read from the public Zhuyin lexicon (zh.tsv: keys<TAB>text<TAB>freq;
repo copy Sources/TaipoCore/Resources/zh.tsv). Only one-character entries are kept (~14k rows,
a few MB), which is all the `↓` homophone fallback needs. Mirrors TaipoCore Decoder
`isSingleZhuyinSyllable(includePersonal: false)` and `appendRemainingExactSingleSyllableHomophones`."""
from __future__ import annotations

from pathlib import Path

ZHUYIN_KEYS = frozenset("1qaz2wsxedcrfv5tgbyhnujm8ik,9ol.0p;/-6347 ")
TONE_KEYS = frozenset("6347 ")


class Homophones:
    def __init__(self, path: Path | None):
        self.table: dict[str, list[str]] = {}
        if path is None:
            return
        rows: dict[str, list[tuple[int, int, str]]] = {}
        with Path(path).open(encoding="utf-8") as f:
            for i, line in enumerate(f):
                parts = line.rstrip("\n").split("\t")
                if len(parts) != 3 or len(parts[1]) != 1:
                    continue
                try:
                    freq = int(parts[2])
                except ValueError:
                    continue
                rows.setdefault(parts[0], []).append((-freq, i, parts[1]))
        for k, v in rows.items():
            v.sort()
            seen: list[str] = []
            for _, _, t in v:
                if t not in seen:
                    seen.append(t)
            self.table[k] = seen

    def __bool__(self) -> bool:
        return bool(self.table)

    @staticmethod
    def shape_ok(keys: str) -> bool:
        """Only Zhuyin keys, at most one tone key, and only at the end."""
        if not keys or any(c not in ZHUYIN_KEYS for c in keys):
            return False
        tones = [i for i, c in enumerate(keys) if c in TONE_KEYS]
        return len(tones) <= 1 and (not tones or tones[0] == len(keys) - 1)

    def is_single_syllable(self, keys: str) -> bool:
        return self.shape_ok(keys) and keys in self.table

    def lookup(self, keys: str) -> list[str]:
        return list(self.table.get(keys, ())) if self.shape_ok(keys) else []

    def starts_toned_syllable(self, keys: str) -> bool:
        return len(keys) <= 4 and any(k.startswith(keys) and k[-1] in TONE_KEYS for k in self.table if k)
