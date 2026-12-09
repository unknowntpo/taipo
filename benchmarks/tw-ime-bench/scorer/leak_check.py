#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Standalone zero-raw-text leakage firewall CLI for any Taiwanese IME training corpus.

Usage:
  python scorer/leak_check.py check-leak --corpus train.jsonl --hashes datasets/hashes/leakage_hashes_v0.1.json [--out audit.json]
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any, Iterator

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from scorer.normalize import leakage_hashes_for_text, sha256_file
else:
    from .normalize import leakage_hashes_for_text, sha256_file


def load_leakage_hashes(hashes_path: Path) -> dict[str, Any]:
    raw = hashes_path.read_text(encoding="utf-8")
    doc = json.loads(raw)
    if doc.get("contains_raw_text") is not False:
        raise ValueError(f"{hashes_path}: contains_raw_text must be false")
    return {
        "exact": frozenset(doc.get("exact_nfc_sha256", [])),
        "skeleton": frozenset(doc.get("zh_skeleton_sha256", [])),
        "window10": frozenset(doc.get("window10_sha256", [])),
        "sha256": sha256_file(hashes_path),
        "benchmark_version": doc.get("benchmark_version", "unknown"),
    }


def iter_corpus_texts(corpus_path: Path, text_field: str | None = None, tsv_col: int = 0) -> Iterator[tuple[int, str]]:
    suffix = corpus_path.suffix.lower()
    with corpus_path.open("r", encoding="utf-8") as f:
        for line_no, raw in enumerate(f, 1):
            line = raw.rstrip("\r\n")
            if not line:
                continue
            if suffix == ".jsonl":
                obj = json.loads(line)
                if isinstance(obj, str):
                    yield line_no, obj
                elif isinstance(obj, dict):
                    fields = (
                        [text_field]
                        if text_field
                        else ["text", "expected", "target", "output", "sentence", "content"]
                    )
                    emitted = False
                    for key in fields:
                        val = obj.get(key)
                        if isinstance(val, str) and val.strip():
                            yield line_no, val
                            emitted = True
                    if not emitted and text_field is None:
                        # Fall back to scanning all string values if no standard key matched.
                        for val in obj.values():
                            if isinstance(val, str) and val.strip():
                                yield line_no, val
            elif suffix == ".tsv":
                parts = line.split("\t")
                if 0 <= tsv_col < len(parts):
                    yield line_no, parts[tsv_col]
            else:
                yield line_no, line


def check_corpus_leakage(
    corpus_path: Path,
    hashes_path: Path,
    text_field: str | None = None,
    tsv_col: int = 0,
    max_sample_lines: int = 50,
) -> dict[str, Any]:
    """Scan a training corpus against pure SHA-256 leakage hashes without exposing raw text."""
    h = load_leakage_hashes(hashes_path)
    exact_set = h["exact"]
    skel_set = h["skeleton"]
    win10_set = h["window10"]

    lines_scanned = 0
    exact_hits = 0
    skel_hits = 0
    win10_hits = 0
    hit_line_numbers: set[int] = set()

    for line_no, text in iter_corpus_texts(corpus_path, text_field=text_field, tsv_col=tsv_col):
        lines_scanned += 1
        ex, sk, windows = leakage_hashes_for_text(text)
        matched = False
        if ex in exact_set:
            exact_hits += 1
            matched = True
        if sk in skel_set:
            skel_hits += 1
            matched = True
        if any(w in win10_set for w in windows):
            win10_hits += 1
            matched = True
        if matched:
            hit_line_numbers.add(line_no)

    sorted_lines = sorted(hit_line_numbers)
    status = "CLEAN" if not sorted_lines else "LEAK_FOUND"
    return {
        "status": status,
        "contains_raw_text": False,
        "benchmark_version": h["benchmark_version"],
        "hashes_sha256": h["sha256"],
        "corpus_file": corpus_path.name,
        "corpus_sha256": sha256_file(corpus_path),
        "records_scanned": lines_scanned,
        "hit_lines": len(sorted_lines),
        "hits_by_layer": {
            "exact_nfc_sha256": exact_hits,
            "zh_skeleton_sha256": skel_hits,
            "window10_sha256": win10_hits,
        },
        "sample_hit_line_numbers": sorted_lines[:max_sample_lines],
    }


def _build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="tw-ime-bench",
        description="Zero-raw-text leakage firewall checker for TW-IME-Bench.",
    )
    sub = ap.add_subparsers(dest="command")

    def add_common(p: argparse.ArgumentParser) -> None:
        p.add_argument("--corpus", type=Path, required=True, help="Path to corpus (.jsonl, .tsv, or .txt)")
        p.add_argument("--hashes", type=Path, required=True, help="Path to leakage_hashes_v0.1.json")
        p.add_argument("--out", type=Path, default=None, help="Optional JSON audit report output path")
        p.add_argument("--text-field", type=str, default=None, help="Optional JSONL text field name")
        p.add_argument("--tsv-col", type=int, default=0, help="0-based column index for TSV corpora (default: 0)")

    p_check = sub.add_parser("check-leak", help="Check a training corpus for overlap with TW-IME-Bench hashes")
    add_common(p_check)
    return ap


def main(argv: list[str] | None = None) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    # Allow both `leak_check.py check-leak --corpus ...` and `leak_check.py --corpus ...`
    if raw_argv and raw_argv[0] != "check-leak" and raw_argv[0].startswith("-"):
        raw_argv = ["check-leak", *raw_argv]
    ap = _build_parser()
    args = ap.parse_args(raw_argv)
    if args.command != "check-leak":
        ap.print_help()
        return 2

    report = check_corpus_leakage(
        corpus_path=args.corpus,
        hashes_path=args.hashes,
        text_field=args.text_field,
        tsv_col=args.tsv_col,
    )
    rendered = json.dumps(report, ensure_ascii=True, indent=2) + "\n"
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(rendered, encoding="utf-8")
    print(rendered, end="")
    return 0 if report["hit_lines"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
