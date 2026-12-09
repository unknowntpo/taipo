# SPDX-License-Identifier: Apache-2.0
"""Normalization, Taiwan orthographic variant tables, EN multiset extraction, and leakage hashing."""
from __future__ import annotations

import hashlib
import re
import unicodedata
from dataclasses import dataclass
from pathlib import Path

SCORER_VERSION = "0.1.0"
DEFAULT_BENCH_DIR = Path(__file__).resolve().parent.parent
DEFAULT_CHAR_TABLE = DEFAULT_BENCH_DIR / "tables" / "tw_moe_variants_char.tsv"
DEFAULT_WORD_TABLE = DEFAULT_BENCH_DIR / "tables" / "tw_moe_variants_word.tsv"

EN_TOKEN_RE = re.compile(r"[A-Za-z0-9]+(?:[-._][A-Za-z0-9]+)*")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def strict_raw(text: str) -> str:
    """Tier 1A normalization: Unicode NFC (never NFKC) with only leading/trailing CR/LF removed."""
    return unicodedata.normalize("NFC", text).strip("\r\n")


def strict_norm(text: str, case_sensitive: bool = True) -> str:
    """Tier 1B normalization aligned with Taipo Key2TextScoring.strictNormalize.

    1. Unicode NFC only (never NFKC), trim leading/trailing whitespace.
    2. Collapse runs of Unicode whitespace to a single ASCII space.
    3. Keep an ASCII space iff both neighbors are ASCII (ord <= 0x7F); drop CJK-adjacent spaces.
    4. Preserve ASCII case when case_sensitive=True.
    """
    s = unicodedata.normalize("NFC", text).strip()
    if not case_sensitive:
        s = s.lower()

    collapsed: list[str] = []
    prev_space = False
    for ch in s:
        if ch.isspace():
            if not prev_space:
                collapsed.append(" ")
                prev_space = True
        else:
            collapsed.append(ch)
            prev_space = False

    out: list[str] = []
    n = len(collapsed)
    for i, ch in enumerate(collapsed):
        if ch == " ":
            prev_ascii = i > 0 and ord(collapsed[i - 1]) <= 0x7F
            next_ascii = i + 1 < n and ord(collapsed[i + 1]) <= 0x7F
            if prev_ascii and next_ascii:
                out.append(ch)
        else:
            out.append(ch)
    return "".join(out)


@dataclass(frozen=True)
class VariantTables:
    char_map: dict[str, str]
    pronoun_map: dict[str, str]
    word_pairs: tuple[tuple[str, str], ...]
    char_sha256: str
    word_sha256: str

    def scorer_sig(self, scorer_ver: str = SCORER_VERSION) -> str:
        return f"{scorer_ver}:{self.char_sha256[:8]}:{self.word_sha256[:8]}"


def load_variant_tables(
    char_path: Path | None = None,
    word_path: Path | None = None,
) -> VariantTables:
    cpath = Path(char_path) if char_path is not None else DEFAULT_CHAR_TABLE
    wpath = Path(word_path) if word_path is not None else DEFAULT_WORD_TABLE

    char_map: dict[str, str] = {}
    pronoun_map: dict[str, str] = {}
    with cpath.open("r", encoding="utf-8") as f:
        for line_no, raw in enumerate(f, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if line_no <= 10 and parts[0] == "variant" and parts[1] == "canonical":
                continue
            if len(parts) < 3:
                raise ValueError(f"{cpath}:{line_no}: expected at least 3 tab-separated columns")
            variant, canonical, category = parts[0], parts[1], parts[2]
            if len(variant) != 1 or len(canonical) != 1:
                raise ValueError(f"{cpath}:{line_no}: char table entries must be single characters")
            if category == "pronoun_uncontextualized":
                pronoun_map[variant] = canonical
            elif category == "orthographic":
                char_map[variant] = canonical
            else:
                raise ValueError(f"{cpath}:{line_no}: unknown category {category!r}")

    word_list: list[tuple[str, str]] = []
    with wpath.open("r", encoding="utf-8") as f:
        for line_no, raw in enumerate(f, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if line_no <= 10 and parts[0] == "variant" and parts[1] == "canonical":
                continue
            if len(parts) < 2:
                raise ValueError(f"{wpath}:{line_no}: expected at least 2 tab-separated columns")
            variant, canonical = parts[0], parts[1]
            if not variant or not canonical:
                raise ValueError(f"{wpath}:{line_no}: empty variant or canonical")
            word_list.append((variant, canonical))

    # Longest-first deterministic ordering for word replacements.
    word_list.sort(key=lambda pair: (-len(pair[0]), pair[0]))

    return VariantTables(
        char_map=char_map,
        pronoun_map=pronoun_map,
        word_pairs=tuple(word_list),
        char_sha256=sha256_file(cpath),
        word_sha256=sha256_file(wpath),
    )


def moe_lenient_normalize(
    text: str,
    tables: VariantTables,
    allow_pronoun_lenient: bool = True,
) -> str:
    """Tier 2 Taiwan orthographic lenient normalization on top of strict_norm."""
    s = strict_norm(text, case_sensitive=True)
    # Apply word-level replacements first (longest-first).
    for variant, canonical in tables.word_pairs:
        if variant in s:
            s = s.replace(variant, canonical)
    # Apply character-level replacements.
    mapping = dict(tables.char_map)
    if allow_pronoun_lenient:
        mapping.update(tables.pronoun_map)
    if mapping:
        s = s.translate(str.maketrans(mapping))
    return s


def extract_en_tokens(text: str) -> list[str]:
    """Extract ASCII alphanumeric / joined technical tokens on NFC-normalized text."""
    return EN_TOKEN_RE.findall(unicodedata.normalize("NFC", text))


def count_en_intact(
    expected_tokens: list[str],
    got: str,
    case_sensitive: bool = True,
) -> tuple[int, int]:
    """Multiset-accurate English/alphanumeric token retention count."""
    haystack = unicodedata.normalize("NFC", got)
    if not case_sensitive:
        haystack = haystack.lower()
    counts: dict[str, int] = {}
    for tok in EN_TOKEN_RE.findall(haystack):
        counts[tok] = counts.get(tok, 0) + 1

    intact = 0
    total = 0
    for token in expected_tokens:
        trimmed = unicodedata.normalize("NFC", token).strip()
        if not trimmed:
            continue
        total += 1
        key = trimmed if case_sensitive else trimmed.lower()
        if counts.get(key, 0) > 0:
            counts[key] -= 1
            intact += 1
    return intact, total


def leakage_hashes_for_text(text: str) -> tuple[str, str, list[str]]:
    """Return (exact_nfc_sha256, zh_skeleton_sha256, window10_sha256_list) for text.

    Never returns raw text alongside hashes when serialized into firewall artifacts.
    """
    nfc = unicodedata.normalize("NFC", text).strip()
    exact = hashlib.sha256(nfc.encode("utf-8")).hexdigest()

    skel = "".join(
        ch
        for ch in nfc
        if not ch.isspace() and unicodedata.category(ch)[0] not in ("P", "S", "C")
    )
    skel_h = hashlib.sha256(skel.encode("utf-8")).hexdigest()

    compact = "".join(ch for ch in nfc if not ch.isspace())
    windows: list[str] = []
    if len(compact) >= 10:
        for i in range(len(compact) - 10 + 1):
            w = compact[i : i + 10]
            windows.append(hashlib.sha256(w.encode("utf-8")).hexdigest())
    return exact, skel_h, windows
