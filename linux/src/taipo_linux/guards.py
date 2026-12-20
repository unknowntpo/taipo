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
    """Detect a regional or mobile number inside a digit-and-hyphen run."""
    return any(sum(c.isascii() and c.isdigit() for c in run) >= 9
               for run in re.findall(r"0[1-9][0-9-]*", text))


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
