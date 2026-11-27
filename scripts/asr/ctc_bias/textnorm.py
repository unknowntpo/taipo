"""Spec 032 Stage A: Python ports of the TaipoSpeech scoring helpers that the vocabulary builder needs.

- `mer_tokenize`: `MER.tokenize` (Sources/TaipoSpeech/MER.swift).
- `homophone_positions`: the backtrace of `ErrorBreakdown.classify` (Sources/TaipoSpeech/EvalStats.swift),
  returning the reference-token indices counted as `zh_homophone_or_near` (OD6), plus all category totals so
  the port can be checked against `taipo-asr score`.
- `filler_clean`: `FillerFilter.clean` (Sources/TaipoIME/Voice.swift).
Not a script; imported by the other ctc_bias modules.
"""
from __future__ import annotations

import unicodedata

_IDEO_RANGES = [(0x3006, 0x3007), (0x3021, 0x3029), (0x3038, 0x303A), (0x3400, 0x4DBF), (0x4E00, 0x9FFF),
                (0xF900, 0xFAFF), (0x20000, 0x3FFFF)]


def is_ideographic(ch: str) -> bool:
    o = ord(ch)
    return any(lo <= o <= hi for lo, hi in _IDEO_RANGES)


def _normalize(text: str) -> str:
    out = []
    for ch in text:
        o = ord(ch)
        if 0xFF01 <= o <= 0xFF5E:
            out.append(chr(o - 0xFEE0))
        elif o == 0x3000:
            out.append(" ")
        else:
            out.append(ch)
    return "".join(out).lower()


def mer_tokenize(text: str) -> list[str]:
    tokens, word = [], ""
    for ch in _normalize(text):
        if is_ideographic(ch):
            if word:
                tokens.append(word)
                word = ""
            tokens.append(ch)
        elif ch.isalpha() or ch.isnumeric():
            word += ch
        else:
            if word:
                tokens.append(word)
                word = ""
    if word:
        tokens.append(word)
    return tokens


def _latin_alnum(tok: str) -> bool:
    return bool(tok) and all(c.isascii() and (c.isalpha() or c.isnumeric()) for c in tok)


def classify(reference: str, final_text: str) -> tuple[dict[str, int], list[int]]:
    """Alignment categories of `ErrorBreakdown.classify` for the final (s2twp + filler) text only.

    Returns (counts for zh_homophone_or_near / en_term_oov_or_split / omission_or_truncation /
    insertion (alignment part only), reference indices of zh_homophone_or_near substitutions).
    """
    a, b = mer_tokenize(reference), mer_tokenize(final_text)
    m, n = len(a), len(b)
    dp = [[0] * (n + 1) for _ in range(m + 1)]
    for i in range(m + 1):
        dp[i][0] = i
    for j in range(n + 1):
        dp[0][j] = j
    for i in range(1, m + 1):
        for j in range(1, n + 1):
            cost = 0 if a[i - 1] == b[j - 1] else 1
            dp[i][j] = min(dp[i - 1][j] + 1, dp[i][j - 1] + 1, dp[i - 1][j - 1] + cost)
    counts = {"zh_homophone_or_near": 0, "en_term_oov_or_split": 0, "omission_or_truncation": 0,
              "insertion_alignment": 0}
    zh_pos: list[int] = []
    i, j = m, n
    while i > 0 or j > 0:
        if i > 0 and j > 0:
            cost = 0 if a[i - 1] == b[j - 1] else 1
            if dp[i][j] == dp[i - 1][j - 1] + cost:
                if cost == 1:
                    if _latin_alnum(a[i - 1]) or _latin_alnum(b[j - 1]):
                        counts["en_term_oov_or_split"] += 1
                    else:
                        counts["zh_homophone_or_near"] += 1
                        zh_pos.append(i - 1)
                i -= 1
                j -= 1
                continue
        if i > 0 and dp[i][j] == dp[i - 1][j] + 1:
            counts["omission_or_truncation"] += 1
            i -= 1
        else:
            counts["insertion_alignment"] += 1
            j -= 1
    return counts, sorted(zh_pos)


FILLERS = set("嗯呃欸")


def _is_sep(c: str) -> bool:
    return c.isspace() or unicodedata.category(c)[0] in ("P", "S", "Z")


def filler_clean(text: str) -> str:
    runs: list[list] = []
    for c in text:
        sep = _is_sep(c)
        if runs and runs[-1][1] == sep:
            runs[-1][0] += c
        else:
            runs.append([c, sep])
    i = 0
    while i < len(runs):
        t, sep = runs[i]
        if sep or not all(ch in FILLERS for ch in t):
            i += 1
            continue
        if i > 0:
            del runs[i - 1:i + 1]
            i -= 1
        else:
            del runs[0:min(1, len(runs) - 1) + 1]
    joined = "".join(r[0] for r in runs).strip()
    return joined if any(not _is_sep(c) for c in joined) else ""


def s2twp(texts: list[str]) -> list[str]:
    """OpenCC s2twp through the committed scripts/asr/s2twp.py (same converter `taipo-asr score` uses)."""
    import subprocess
    repo = __import__("pathlib").Path(__file__).resolve().parents[3]
    body = "".join(t.replace("\n", " ").replace("\r", " ") + "\n" for t in texts)
    p = subprocess.run(["uv", "run", "--offline", "-q", str(repo / "scripts/asr/s2twp.py")], input=body,
                       capture_output=True, text=True, check=True, cwd=repo)
    out = p.stdout.split("\n")[:len(texts)]
    if len(out) != len(texts):
        raise RuntimeError("s2twp line count mismatch")
    return out
