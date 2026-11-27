"""Spec 032 Stage A: word lists and word -> token conversion (Behavior 6, 7; OD6, OD7, OD8=A).

- English terms: same rule as Exp 3 `PromptBuilder.englishTerms`.
- Chinese words: forward longest match over the Taipo Chinese lexicon (Sources/TaipoCore/Resources/zh.tsv),
  2-4 character words kept.
- Distractor sampling: per-sentence SplitMix64 seeded with Exp 3 `stableSeed(2026, id|kind)`; Fisher-Yates.
- English word -> tokens: case-insensitive longest match on the upper-case tokens of tokens.txt (the model
  emits only those), first token starts with U+2581; mode "any" keeps the literal all-token reading.
- Chinese word -> tokens (OD7): "A" traditional -> simplified (reverse of the bundled OpenCC STCharacters and
  TWVariants), "B" traditional tokens as is, "C" both paths in the trie. Every character must be one token.
Not a script; imported by run.py.
"""
from __future__ import annotations

from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
ZH_TSV = REPO / "Sources/TaipoCore/Resources/zh.tsv"
EN_TSV = REPO / "Sources/TaipoCore/Resources/en.tsv"
OPENCC = REPO / "Sources/TaipoVoice/Resources/opencc"
MASK64 = (1 << 64) - 1


def english_terms(text: str) -> list[str]:
    terms, seen, cur = [], set(), []

    def flush():
        while cur and cur[-1] in ".'-":
            cur.pop()
        if cur:
            w = "".join(cur)
            if w.lower() not in seen:
                seen.add(w.lower())
                terms.append(w)
        cur.clear()

    for ch in text:
        if ch.isascii() and ch.isalpha():
            cur.append(ch)
        elif cur and ch.isascii() and (ch.isdigit() or ch in "'+.-"):
            cur.append(ch)
        else:
            flush()
    flush()
    return terms


class Lexicon:
    def __init__(self):
        self.zh: set[str] = set()
        for line in open(ZH_TSV, encoding="utf-8"):
            parts = line.rstrip("\n").split("\t")
            if len(parts) == 3:
                self.zh.add(parts[1])
        self.en: set[str] = set()
        for line in open(EN_TSV, encoding="utf-8"):
            parts = line.rstrip("\n").split("\t")
            if parts and parts[0]:
                self.en.add(parts[0].lower())
        self.max_len = 8


def zh_words(lex: Lexicon, text: str) -> list[tuple[str, int]]:
    """(word, start index among the Han characters of text) for 2-4 character longest-match words."""
    from textnorm import is_ideographic
    out, run, han_seen = [], [], 0
    for ch in text + "\n":
        if is_ideographic(ch):
            run.append(ch)
            han_seen += 1
            continue
        s = "".join(run)
        base = han_seen - len(s)
        i = 0
        while i < len(s):
            for k in range(min(lex.max_len, len(s) - i), 0, -1):
                if k == 1 or s[i:i + k] in lex.zh:
                    if 2 <= k <= 4:
                        out.append((s[i:i + k], base + i))
                    i += k
                    break
        run = []
    return out


class SplitMix64:
    def __init__(self, seed: int):
        self.state = seed & MASK64

    def next(self) -> int:
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK64
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK64
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK64
        return z ^ (z >> 31)


def stable_seed(base: int, key: str) -> int:
    h = 0xCBF29CE484222325
    for byte in key.encode("utf-8"):
        h ^= byte
        h = (h * 0x00000100000001B3) & MASK64
    return h ^ ((base * 0x9E3779B97F4A7C15) & MASK64)


def shuffled(items: list[str], seed: int) -> list[str]:
    rng = SplitMix64(seed)
    out = list(items)
    for i in range(len(out) - 1, 0, -1):
        j = rng.next() % (i + 1)
        out[i], out[j] = out[j], out[i]
    return out


class Tokenizer:
    """Word -> token-id sequences."""

    def __init__(self, syms: list[str]):
        self.syms = syms
        self.lower: dict[str, list[int]] = {}
        for i, s in enumerate(syms):
            if s.startswith("<") and s.endswith(">"):
                continue
            self.lower.setdefault(s.lower(), []).append(i)
        self.max_piece = max(len(s) for s in self.lower)
        self.upper: dict[str, int] = {}
        for i, s in enumerate(syms):
            core = s.replace("\u2581", "")
            if (not s.startswith("<") and core and core == core.upper()
                    and any(c.isascii() and c.isalpha() for c in core)):
                self.upper.setdefault(s.lower(), i)
        self.t2s = self._t2s_table()

    def english(self, word: str, mode: str = "upper") -> list[int] | None:
        """Case-insensitive longest match; the first piece starts with U+2581. None when no split exists.

        mode "upper": only upper-case letter tokens (SenseVoice emits only these, see the Stage A report).
        mode "any": every token, lower-case token preferred when a piece exists in both cases
        (literal Behavior 7 reading; kept as a comparison condition).
        """
        w = word.lower()
        out, i = [], 0
        while i < len(w):
            found = None
            for k in range(min(len(w) - i, self.max_piece), 0, -1):
                piece = ("\u2581" if i == 0 else "") + w[i:i + k]
                tok = self.upper.get(piece) if mode == "upper" else self._pick_any(piece)
                if tok is not None:
                    found = (tok, k)
                    break
            if found is None:
                return None
            out.append(found[0])
            i += found[1]
        return out

    def _pick_any(self, piece: str) -> int | None:
        ids = self.lower.get(piece)
        if not ids:
            return None
        return sorted(ids, key=lambda i: (self.syms[i] != self.syms[i].lower(), i))[0]

    @staticmethod
    def _t2s_table() -> dict[str, str]:
        st: dict[str, list[str]] = {}
        for line in open(OPENCC / "STCharacters.tsv", encoding="utf-8"):
            parts = line.rstrip("\n").split("\t")
            if len(parts) == 2:
                st[parts[0]] = parts[1].split(" ")
        t2s: dict[str, str] = {}
        for simp, trads in st.items():
            for rank, trad in enumerate(trads):
                # prefer identity, then a simplified char whose first traditional candidate is this char
                cur = t2s.get(trad)
                score = 0 if simp == trad else (1 if rank == 0 else 2)
                if cur is None or score < cur[1]:
                    t2s[trad] = (simp, score)
        table = {t: s for t, (s, _) in t2s.items()}
        for line in open(OPENCC / "TWVariants.tsv", encoding="utf-8"):
            parts = line.rstrip("\n").split("\t")
            if len(parts) == 2:
                std, tw_variants = parts[0], parts[1].split(" ")
                for v in tw_variants:
                    table.setdefault(v, table.get(std, std))
        return table

    def to_simplified(self, word: str) -> str:
        return "".join(self.t2s.get(c, c) for c in word)

    def _chars(self, word: str) -> list[int] | None:
        out = []
        for c in word:
            ids = [i for i in self.lower.get(c, []) if self.syms[i] == c]
            if not ids:
                return None
            out.append(ids[0])
        return out

    def chinese(self, word: str, variant: str) -> list[list[int]] | None:
        """OD7 variant A/B/C -> list of token sequences (C may give two); None when no path exists."""
        paths = []
        if variant in ("A", "C"):
            a = self._chars(self.to_simplified(word))
            if a is not None:
                paths.append(a)
        if variant in ("B", "C"):
            b = self._chars(word)
            if b is not None and b not in paths:
                paths.append(b)
        return paths or None
