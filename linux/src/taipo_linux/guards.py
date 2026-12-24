"""Deterministic shell rules that run before (or instead of) the model.

- PureDigitVerbatimGuard: port of Sources/TaipoCore/PureDigitVerbatimGuard.swift. Numbers and
  phone numbers that cannot be split into toned pure-digit Zhuyin syllables bypass the model and
  are never learned; `184184` (爸爸) and `28604` (答案) still go to the model.
- Verbatim-first: URLs, e-mail addresses and slash commands keep the exact keys at #1.
- Bare ASCII: one ASCII token without inner spaces (ADR-005 Red Line B).
- Short auto-learnable tail: <= 6 non-ASCII characters and <= 20 keys (Item #179 Safeguard 1).
"""
from __future__ import annotations

import re

PURE_DIGIT_SYLLABLES = frozenset({
    "03", "04", "06",
    "103", "104", "183", "184", "186", "187", "193", "194", "196",
    "203", "204", "283", "284", "286", "293", "294",
    "53", "54", "56", "503", "504", "583", "584", "586", "593", "594", "596",
    "84", "87", "93", "94", "96",
})
_DIGIT_OR_ER = PURE_DIGIT_SYLLABLES | {"-3", "-4", "-6"}
MAX_AUTO_LEARN_KEYS = 20
MAX_AUTO_LEARN_CHARS = 6

_URL = re.compile(r"^(?:[a-z][a-z0-9+.-]*://\S+|www\.\S+\.\S+|[\w.+-]+@[\w-]+\.[\w.-]+)$", re.I)
_SLASH = re.compile(r"^/[A-Za-z][A-Za-z_-]{1,31}$")
_DIGIT_RUN = re.compile(r"[0-9-]+")
_PHONE = re.compile(r"0[1-9](?:-*[0-9]){7}")
_TONES = "3467"
_DIGIT_STEMS = frozenset(s[:-1] for s in _DIGIT_OR_ER)


def _can_partition(s: str, vocab: frozenset) -> bool:
    n = len(s)
    dp = [False] * (n + 1)
    dp[0] = True
    for i in range(n):
        if not dp[i]:
            continue
        for ln in (2, 3):
            if i + ln <= n and s[i:i + ln] in vocab:
                dp[i + ln] = True
    return dp[n]


def is_protected_digits(keys: str) -> bool:
    if not keys or any(c not in "0123456789-" for c in keys):
        return False
    if "-" not in keys:
        return len(keys) >= 3 and not _can_partition(keys, PURE_DIGIT_SYLLABLES)
    if keys[0] == "-" or keys[-1] == "-":
        return False
    groups = keys.split("-")
    if len(groups) < 2 or any(len(g) < 2 for g in groups) or sum(map(len, groups)) < 4:
        return False
    return not _can_partition(keys, _DIGIT_OR_ER)


def has_phone_number(text: str) -> bool:
    """Match Rust's privacy guard: an area/mobile code and at least nine digits."""
    return _PHONE.search(text) is not None


def _digit_count(run: str) -> int:
    return len(run) - run.count("-")


def has_protected_digits(text: str) -> bool:
    """Detect protected digit runs in committed text, including inside a sentence."""
    for match in _DIGIT_RUN.finditer(text):
        run = match[0].strip("-")
        if (_digit_count(run) >= 7 or is_protected_digits(run)
                or any(is_protected_digits(group) for group in run.split("-"))):
            return True
    return False


def _reads_as_zhuyin(run: str, next_key: str) -> bool:
    at = 0
    while at < len(run):
        remaining = len(run) - at
        # The next key may complete a first-tone syllable or continue an initial.
        if next_key == " " and remaining <= 2 and run[at:] in _DIGIT_STEMS:
            return True
        if (remaining == 1 and run[at] in "125" and next_key.isascii()
                and next_key.lower() in "ujmik,ol.p;/"):
            return True
        for size in (2, 3):
            if at + size <= len(run) and run[at:at + size] in _DIGIT_OR_ER:
                at += size
                break
        else:
            return False
    return True


def _syllable_without_tone(keys: str, before_final: bool) -> bool:
    if not keys or not keys.isascii():
        return False
    slots = ("1qaz2wsxedcrfv5tgbyhn", "ujm", "8ik,9ol.0p;/-")
    rest = keys.lower()
    for slot in slots[:2] if before_final else slots:
        if rest and rest[0] in slot:
            rest = rest[1:]
    return not rest


def has_number_keys(keys: str) -> bool:
    """Apply the same learning check as Rust's number_spans and has_phone_number."""
    # Every phone span already matches the privacy guard, regardless of where it ends.
    if has_phone_number(keys):
        return True
    for match in _DIGIT_RUN.finditer(keys):
        start, end = match.span()
        run = match[0]
        next_key = keys[end:end + 1]
        before = keys[start - 1:start]
        glued = bool(before) and (before.isascii() and before.isalpha() or before in ";,./")
        if glued:
            # The run can start with the preceding Zhuyin syllable's final and tone.
            tone = 0
            if run[0] in _TONES:
                tone = 1
            elif len(run) > 1 and run[0] in "890-" and run[1] in _TONES:
                tone = 2
            syllable_start = max(keys.rfind(key, 0, start) for key in " " + _TONES) + 1
            if tone and _syllable_without_tone(keys[syllable_start:start], before_final=tone == 2):
                run = run[tone:]
                glued = False
        if _reads_as_zhuyin(run, next_key):
            continue
        if _digit_count(run) >= (4 if run.startswith("0") else 7):
            return True
        if not glued and is_protected_digits(run.strip("-")):
            return True
    return False


def is_verbatim_first(keys: str) -> bool:
    """URL / e-mail / slash command: the exact keys rank #1; model rows follow."""
    return bool(_URL.match(keys) or _SLASH.match(keys))


def is_bare_single_token_ascii(text: str) -> bool:
    t = text.strip()
    if not t:
        return bool(text) and text.isascii()
    return all(c.isascii() and not c.isspace() for c in t)


def is_short_auto_learnable(keys: str, text: str) -> bool:
    if not keys or len(keys.encode()) > MAX_AUTO_LEARN_KEYS:
        return False
    non_ascii = sum(1 for c in text if not c.isascii())
    return non_ascii <= MAX_AUTO_LEARN_CHARS and len(text) <= MAX_AUTO_LEARN_KEYS
