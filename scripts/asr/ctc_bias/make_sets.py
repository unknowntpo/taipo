"""Spec 032 Stage A: build the evaluation directories (Behavior 2, 3). Standard library only.

Usage: python3 scripts/asr/ctc_bias/make_sets.py OUT_ROOT
Reads Tier 1 from ~/Library/Application Support/Taipo/asr-eval-public/<dataset>/ (sentences.tsv,
manifest.json, results/sensevoice-int8-zh.jsonl) and writes, under OUT_ROOT (outside the git tree):
  ascend_mixed/, common_voice_zh_tw/, ascend_test/            full sets (Q26, report sets 1 and 2)
  ascend_test_tune/                                           tuning subset: first 100 ascend_test lines
                                                              whose WAV SHA-256 is not in the
                                                              ascend_mixed manifest
  ascend_test_report/                                         ascend_test minus the tuning subset
Each directory: sentences.tsv (subset, same line order), <id>.wav symlinks, manifest.json (full sets
only), results/greedy-sherpa.jsonl (the frozen Exp 2 sensevoice-int8-zh rows, engine renamed).
Prints only counts.
"""
from __future__ import annotations

import json
import os
import sys
from pathlib import Path

PUBLIC = Path.home() / "Library" / "Application Support" / "Taipo" / "asr-eval-public"
DATASETS = ["ascend_mixed", "common_voice_zh_tw", "ascend_test"]
TUNE_N = 100


def write_set(out: Path, src: Path, lines: list[str], full: bool) -> None:
    (out / "results").mkdir(parents=True, exist_ok=True)
    (out / "sentences.tsv").write_text("".join(lines), encoding="utf-8")
    ids = [ln.split("\t", 1)[0] for ln in lines]
    for uid in ids:
        link = out / f"{uid}.wav"
        if not link.exists():
            os.symlink(src / f"{uid}.wav", link)
    if full:
        (out / "manifest.json").write_bytes((src / "manifest.json").read_bytes())
    keep = set(ids)
    rows = []
    for raw in (src / "results" / "sensevoice-int8-zh.jsonl").read_text(encoding="utf-8").splitlines():
        r = json.loads(raw)
        if r["id"] in keep:
            r["engine"] = "greedy-sherpa"
            rows.append(json.dumps(r, ensure_ascii=False))
    (out / "results" / "greedy-sherpa.jsonl").write_text("\n".join(rows) + "\n", encoding="utf-8")
    print(f"{out.name}: sentences={len(ids)} greedy-sherpa rows={len(rows)}")


def main() -> None:
    root = Path(sys.argv[1])
    for ds in DATASETS:
        src = PUBLIC / ds
        lines = [ln for ln in (src / "sentences.tsv").read_text(encoding="utf-8").splitlines(keepends=True)
                 if ln.strip()]
        write_set(root / ds, src, lines, full=True)
    mixed_sha = set(json.loads((PUBLIC / "ascend_mixed" / "manifest.json").read_text())["wav_sha256"].values())
    test_sha = json.loads((PUBLIC / "ascend_test" / "manifest.json").read_text())["wav_sha256"]
    lines = [ln for ln in (PUBLIC / "ascend_test" / "sentences.tsv").read_text(encoding="utf-8")
             .splitlines(keepends=True) if ln.strip()]
    eligible = [ln for ln in lines if test_sha[ln.split("\t", 1)[0]] not in mixed_sha]
    tune = eligible[:TUNE_N]
    tune_ids = {ln.split("\t", 1)[0] for ln in tune}
    report = [ln for ln in lines if ln.split("\t", 1)[0] not in tune_ids]
    print(f"ascend_test: total={len(lines)} not_in_ascend_mixed={len(eligible)} tune={len(tune)} "
          f"report={len(report)}")
    write_set(root / "ascend_test_tune", PUBLIC / "ascend_test", tune, full=False)
    write_set(root / "ascend_test_report", PUBLIC / "ascend_test", report, full=False)


if __name__ == "__main__":
    main()
