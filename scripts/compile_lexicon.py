#!/usr/bin/env python3
"""Compile zh.tsv and en.tsv into read-only memory-mapped binary lexicons (.tlex).

Usage:
  uv run python scripts/compile_lexicon.py [Sources/TaipoCore/Resources]

Outputs (deterministic, little-endian, read-only mmap format v1):
  zh.tlex  Chinese Zhuyin key -> phrase table (~3.44 MiB)
  en.tlex  English word + prefix block-max table (~1.60 MiB)

Each file embeds the raw SHA-256 of its source TSV in the 96-byte header so
unit tests can fail closed if a TSV is edited without recompiling.
"""

from __future__ import annotations

import hashlib
import math
import struct
import sys
from pathlib import Path

MAGIC = b"TLEX"
VERSION = 1
KIND_ZH = 1
KIND_EN = 2
HEADER_SIZE = 96
BLOCK_SIZE = 32


def f32(value: float) -> float:
    """Round a Python float64 to exact IEEE-754 float32."""
    return struct.unpack("<f", struct.pack("<f", value))[0]


def f32_bits(value: float) -> int:
    return struct.unpack("<I", struct.pack("<f", value))[0]


def align4(offset: int) -> int:
    return (offset + 3) & ~3


def compile_zh(tsv_path: Path, out_path: Path) -> tuple[int, int, int]:
    raw_bytes = tsv_path.read_bytes()
    sha256 = hashlib.sha256(raw_bytes).digest()

    grouped: list[tuple[bytes, list[tuple[bytes, float]]]] = []
    total_weight = 0.0
    row_count = 0

    for line_no, line in enumerate(raw_bytes.splitlines(), 1):
        if not line:
            continue
        parts = line.split(b"\t")
        if len(parts) != 3 or not parts[0]:
            raise ValueError(f"{tsv_path}:{line_no}: expected 3 non-empty tab columns")
        key, phrase, count_bytes = parts
        count = int(count_bytes.decode("ascii"))
        if count < 0:
            raise ValueError(f"{tsv_path}:{line_no}: negative count")
        weight = float(count) + 1.0
        total_weight += weight
        raw_logp = f32(math.log(weight))
        row_count += 1

        if grouped and grouped[-1][0] == key:
            grouped[-1][1].append((phrase, raw_logp))
        else:
            if grouped and not (grouped[-1][0] < key):
                raise ValueError(
                    f"{tsv_path}:{line_no}: keys must be strictly sorted by UTF-8 bytes "
                    f"({grouped[-1][0]!r} >= {key!r})"
                )
            grouped.append((key, [(phrase, raw_logp)]))

    if row_count == 0:
        raise ValueError(f"{tsv_path}: empty file")

    logp_offset = -f32(math.log(total_weight))

    key_arena = bytearray()
    text_arena = bytearray()
    text_offsets: dict[bytes, tuple[int, int]] = {}
    key_index = bytearray()
    entry_table = bytearray()

    min_logp = math.inf
    max_logp = -math.inf
    entry_cursor = 0

    for key, entries in grouped:
        adjusted = [(phrase, f32(raw_logp + logp_offset)) for phrase, raw_logp in entries]
        # Stable descending sort by Float32 logp matches Swift's `entries[range].sort { $0.logp > $1.logp }`.
        adjusted.sort(key=lambda item: -item[1])

        key_offset = len(key_arena)
        key_arena.extend(key)
        key_index.extend(struct.pack("<II", key_offset, entry_cursor))

        for phrase, logp in adjusted:
            if logp < min_logp:
                min_logp = logp
            if logp > max_logp:
                max_logp = logp
            loc = text_offsets.get(phrase)
            if loc is None:
                loc = (len(text_arena), len(phrase))
                if loc[1] > 0xFFFF:
                    raise ValueError(f"{tsv_path}: phrase exceeds UInt16 length")
                text_offsets[phrase] = loc
                text_arena.extend(phrase)
            entry_table.extend(struct.pack("<IHf", loc[0], loc[1], logp))
            entry_cursor += 1

    # Sentinel record at index `key_count`.
    key_index.extend(struct.pack("<II", len(key_arena), entry_cursor))

    key_count = len(grouped)
    entry_count = entry_cursor
    key_index_offset = HEADER_SIZE
    entry_table_offset = key_index_offset + len(key_index)
    key_arena_offset = entry_table_offset + len(entry_table)
    text_arena_offset = key_arena_offset + len(key_arena)

    header = struct.pack(
        "<4sHH32sIIIIIIIIIIIIQ",
        MAGIC,
        VERSION,
        KIND_ZH,
        sha256,
        key_count,
        entry_count,
        key_index_offset,
        entry_table_offset,
        key_arena_offset,
        len(key_arena),
        text_arena_offset,
        len(text_arena),
        0,
        0,
        f32_bits(min_logp),
        f32_bits(max_logp),
        0,
    )
    assert len(header) == HEADER_SIZE

    payload = bytearray()
    payload.extend(header)
    payload.extend(key_index)
    payload.extend(entry_table)
    payload.extend(key_arena)
    payload.extend(text_arena)
    out_path.write_bytes(payload)
    return key_count, entry_count, len(payload)


def compile_en(tsv_path: Path, out_path: Path) -> tuple[int, int, int]:
    raw_bytes = tsv_path.read_bytes()
    sha256 = hashlib.sha256(raw_bytes).digest()

    words: list[tuple[bytes, float]] = []
    total_weight = 0.0

    for line_no, line in enumerate(raw_bytes.splitlines(), 1):
        if not line:
            continue
        parts = line.split(b"\t")
        if len(parts) != 2 or not parts[0]:
            raise ValueError(f"{tsv_path}:{line_no}: expected 2 non-empty tab columns")
        word, size_bytes = parts
        scowl_size = int(size_bytes.decode("ascii"))
        if scowl_size < 0:
            raise ValueError(f"{tsv_path}:{line_no}: negative SCOWL size")
        weight = math.pow(10.0, (70.0 - float(scowl_size)) / 10.0)
        total_weight += weight
        raw_logp = f32(math.log(weight))

        if words and not (words[-1][0] < word):
            raise ValueError(
                f"{tsv_path}:{line_no}: English words must be strictly sorted "
                f"({words[-1][0]!r} >= {word!r})"
            )
        words.append((word, raw_logp))

    if not words:
        raise ValueError(f"{tsv_path}: empty file")

    logp_offset = -f32(math.log(total_weight))

    key_offsets = bytearray()
    entry_logps = bytearray()
    key_arena = bytearray()
    final_logps: list[float] = []

    min_logp = math.inf
    max_logp = -math.inf

    for word, raw_logp in words:
        logp = f32(raw_logp + logp_offset)
        if logp < min_logp:
            min_logp = logp
        if logp > max_logp:
            max_logp = logp
        key_offsets.extend(struct.pack("<I", len(key_arena)))
        key_arena.extend(word)
        entry_logps.extend(struct.pack("<f", logp))
        final_logps.append(logp)

    # Sentinel offset at index `key_count`.
    key_offsets.extend(struct.pack("<I", len(key_arena)))

    # Precomputed block maxima (block size 32) for zero-heap EnglishPrefixIndex range queries.
    block_max = bytearray()
    block_count = (len(final_logps) + BLOCK_SIZE - 1) // BLOCK_SIZE
    for b in range(block_count):
        start = b * BLOCK_SIZE
        end = min(start + BLOCK_SIZE, len(final_logps))
        block_max.extend(struct.pack("<f", max(final_logps[start:end])))

    key_count = len(words)
    key_index_offset = HEADER_SIZE
    entry_table_offset = key_index_offset + len(key_offsets)
    key_arena_offset = entry_table_offset + len(entry_logps)
    block_max_offset = align4(key_arena_offset + len(key_arena))
    pad_len = block_max_offset - (key_arena_offset + len(key_arena))

    header = struct.pack(
        "<4sHH32sIIIIIIIIIIIIQ",
        MAGIC,
        VERSION,
        KIND_EN,
        sha256,
        key_count,
        key_count,
        key_index_offset,
        entry_table_offset,
        key_arena_offset,
        len(key_arena),
        key_arena_offset,
        len(key_arena),
        block_max_offset,
        block_count,
        f32_bits(min_logp),
        f32_bits(max_logp),
        0,
    )
    assert len(header) == HEADER_SIZE

    payload = bytearray()
    payload.extend(header)
    payload.extend(key_offsets)
    payload.extend(entry_logps)
    payload.extend(key_arena)
    if pad_len:
        payload.extend(b"\x00" * pad_len)
    payload.extend(block_max)
    out_path.write_bytes(payload)
    return key_count, key_count, len(payload)


def main() -> int:
    res_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("Sources/TaipoCore/Resources")
    zh_keys, zh_entries, zh_bytes = compile_zh(res_dir / "zh.tsv", res_dir / "zh.tlex")
    en_keys, en_entries, en_bytes = compile_en(res_dir / "en.tsv", res_dir / "en.tlex")
    print(
        f"compiled zh.tlex: {zh_keys} keys, {zh_entries} entries, {zh_bytes:,} bytes ({zh_bytes / 1048576:.2f} MiB)\n"
        f"compiled en.tlex: {en_keys} keys, {en_entries} entries, {en_bytes:,} bytes ({en_bytes / 1048576:.2f} MiB)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
