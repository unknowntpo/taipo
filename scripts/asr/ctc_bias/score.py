"""Spec 032 Stage A: score conditions with the committed scorer (Behavior 8). Standard library only.

Usage (from the repo root; needs a built .build/release/taipo-asr):
  python3 scripts/asr/ctc_bias/score.py EVALDIR SUMMARY_DIR CHAMPION CANDIDATE [CANDIDATE...]
Runs `taipo-asr score --tier public_tier1 --compare CHAMPION:CANDIDATE --summary-out` per candidate
(`--verify-manifest` when EVALDIR has manifest.json) and writes SUMMARY_DIR/<set>__<candidate>.json.
Also `subset` mode copies result rows into a subset directory:
  python3 scripts/asr/ctc_bias/score.py subset FROM_EVALDIR TO_EVALDIR ENGINE [ENGINE...]
Prints one line per run (no text).
"""
from __future__ import annotations

import hashlib
import json
import subprocess
import sys
from pathlib import Path

BIN = Path(".build/release/taipo-asr")


def subset(src: Path, dst: Path, engines: list[str]) -> None:
    ids = {ln.split("\t", 1)[0] for ln in (dst / "sentences.tsv").read_text(encoding="utf-8").splitlines() if ln}
    for eng in engines:
        rows = [ln for ln in (src / "results" / f"{eng}.jsonl").read_text(encoding="utf-8").splitlines()
                if json.loads(ln)["id"] in ids]
        (dst / "results" / f"{eng}.jsonl").write_text("\n".join(rows) + "\n", encoding="utf-8")
        print(f"{dst.name}/{eng}: {len(rows)} rows")


def score(evaldir: Path, out: Path, champion: str, candidates: list[str]) -> None:
    out.mkdir(parents=True, exist_ok=True)
    bin_sha = hashlib.sha256(BIN.read_bytes()).hexdigest()[:16]
    for cand in candidates:
        dest = out / f"{evaldir.name}__{cand}.json"
        cmd = [str(BIN), "score", "--dir", str(evaldir), "--tier", "public_tier1", "--compare",
               f"{champion}:{cand}", "--summary-out", str(dest), "--quiet"]
        if (evaldir / "manifest.json").exists():
            cmd += ["--verify-manifest", str(evaldir / "manifest.json")]
        p = subprocess.run(cmd, capture_output=True, text=True)
        if p.returncode != 0 or "skipping s2twp" in p.stdout:
            sys.exit(f"score failed for {cand}: rc={p.returncode} {p.stderr.strip()[-300:]}")
        d = json.loads(dest.read_text())
        d["champion_engine_arg"] = champion
        d["taipo_asr_sha256_16"] = bin_sha
        dest.write_text(json.dumps(d, indent=1, sort_keys=True) + "\n")
        lo, hi = d["delta_ci95"]
        print(f"{evaldir.name} {champion}->{cand}: mer={d['mer_s2twp_filler']*100:.2f}% "
              f"dMER={d['delta_mer']*100:+.2f}pp ci=[{lo*100:+.2f},{hi*100:+.2f}] "
              f"P(better)={d['p_candidate_better']:.3f} en_oov={d['error_breakdown']['en_term_oov_or_split']} "
              f"zh_h={d['error_breakdown']['zh_homophone_or_near']} bin={bin_sha}")


def main() -> None:
    if sys.argv[1] == "subset":
        subset(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4:])
    else:
        score(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4:])


if __name__ == "__main__":
    main()
