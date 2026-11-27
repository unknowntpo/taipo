# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy==2.5.5", "onnxruntime==1.32.0", "kaldi-native-fbank==1.23.3"]
# ///
"""Spec 032 Stage A runner: one ORT pass per sentence, every requested condition decoded on the same logits.

Usage (corpus, JSONL and logs stay outside the git tree):
  uv run --offline scripts/asr/ctc_bias/run.py --evaldir DIR --conditions greedy-compat,greedy-frame4
  uv run --offline scripts/asr/ctc_bias/run.py --evaldir DIR --vocab VOCAB.json \
      --conditions beam-nobias,leak-en-10,distract-100 --lam 2.0 --beam 8 [--od7 A] [--margin 5] [--grid 1.0:4,2.0:8:5]

DIR holds sentences.tsv, <id>.wav (or symlinks) and results/. Writes results/<condition>.jsonl
(ResultRecord: id, engine, text, seconds, audio_seconds) and stats/<condition>.jsonl (per-sentence
decode ms, greedy ms on the same logits, vocabulary size, skipped words; no text). With --grid each
condition is also run per lambda:beam[:margin] and named <condition>@l<lambda>b<beam>[m<margin>].
Suffixes: leak-zh-10-A/-B/-C pick the OD7 path; <condition>-anysplit uses the literal all-token English split.
Greedy conditions also write stats/greedy-frame4.tokens.jsonl (token ids) for the coverage analysis.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import decoder as D  # noqa: E402
import frontend as F  # noqa: E402
from vocab import Tokenizer  # noqa: E402

GREEDY = {"greedy-compat", "greedy-frame4"}


def build_trie(words, tok: Tokenizer, od7: str, en_split: str):
    seqs, skipped = [], 0
    for word, lang in words:
        if lang == "en":
            s = tok.english(word, en_split)
            if s is None:
                skipped += 1
            else:
                seqs.append(s)
        else:
            paths = tok.chinese(word, od7)
            if paths is None:
                skipped += 1
            else:
                seqs.extend(paths)
    return D.Trie(seqs), skipped, len(seqs)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--evaldir", type=Path, required=True)
    ap.add_argument("--conditions", required=True)
    ap.add_argument("--vocab", type=Path)
    ap.add_argument("--lam", type=float, default=2.0)
    ap.add_argument("--beam", type=int, default=8)
    ap.add_argument("--topk", type=int, default=16)
    ap.add_argument("--od7", default="A", help="Chinese word -> token path: A, B or C")
    ap.add_argument("--en-split", default="upper", choices=["upper", "any"],
                    help="English word -> tokens: upper-case tokens only (default) or every token")
    ap.add_argument("--grid", default="", help="comma list of lambda:beam[:margin]")
    ap.add_argument("--margin", type=float, default=float("inf"),
                    help="trie gate: logp within this of the frame best (inf = off)")
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--fbank", default="knf", choices=["knf", "numpy"],
                    help="front end: kaldi-native-fbank (round 2, default) or the numpy port (round 1)")
    args = ap.parse_args()

    conds = [c for c in args.conditions.split(",") if c]
    grid = []
    for p in args.grid.split(","):
        if p:
            f = p.split(":")
            grid.append((float(f[0]), int(f[1]), float(f[2]) if len(f) > 2 else None))
    runs = []  # (engine name, base condition, lam, beam)
    for c in conds:
        if c in GREEDY:
            runs.append((c, c, 0.0, 0, args.margin))
        elif grid:
            runs.extend((f"{c}@l{lam:g}b{bw}" + ("" if mg is None else f"m{mg:g}"), c, lam, bw,
                         args.margin if mg is None else mg) for lam, bw, mg in grid)
        else:
            runs.append((c, c, args.lam, args.beam, args.margin))
    vocab = json.loads(args.vocab.read_text(encoding="utf-8")) if args.vocab else {}

    ids = [line.split("\t", 1)[0] for line in (args.evaldir / "sentences.tsv").read_text(encoding="utf-8").splitlines()
           if line.strip()]
    sv = F.SenseVoice(threads=args.threads, fbank=args.fbank)
    syms = F.load_tokens()
    tok = Tokenizer(syms)
    (args.evaldir / "results").mkdir(exist_ok=True)
    (args.evaldir / "stats").mkdir(exist_ok=True)
    outs = {name: open(args.evaldir / "results" / f"{name}.jsonl", "w", encoding="utf-8") for name, *_ in runs}
    stats = {name: open(args.evaldir / "stats" / f"{name}.jsonl", "w", encoding="utf-8") for name, *_ in runs}
    tok_out = (open(args.evaldir / "stats" / "greedy-frame4.tokens.jsonl", "w", encoding="utf-8")
               if "greedy-frame4" in conds else None)
    tries: dict[tuple, tuple] = {}
    t_start = time.perf_counter()
    for n, uid in enumerate(ids, 1):
        samples = F.read_wav(args.evaldir / f"{uid}.wav")
        audio = len(samples) / F.SAMPLE_RATE
        t0 = time.perf_counter()
        logits = sv.logits(samples)
        front_s = time.perf_counter() - t0
        if tok_out:
            tok_out.write(json.dumps({"id": uid, "frame4": D.greedy_frame4(logits),
                                      "compat": D.greedy_compat(logits)}) + "\n")
        for name, cond, lam, bw, mg in runs:
            g0 = time.perf_counter()
            g_ids = D.greedy_frame4(logits)
            greedy_ms = (time.perf_counter() - g0) * 1000
            row = {"id": uid, "frames": int(logits.shape[0])}
            if cond == "greedy-compat":
                out_ids, dec_ms = D.greedy_compat(logits), greedy_ms
            elif cond == "greedy-frame4":
                out_ids, dec_ms = g_ids, greedy_ms
            else:
                base, od7, en_split = cond, args.od7, args.en_split
                if base.endswith("-anysplit"):
                    base, en_split = base[:-len("-anysplit")], "any"
                if base.startswith("leak-zh-10-"):
                    od7 = base[-1]
                words = [] if base == "beam-nobias" else vocab[uid][base]
                key = (uid, cond)
                if key not in tries:
                    tries[key] = build_trie(words, tok, od7, en_split)
                trie, skipped, nseq = tries[key]
                b0 = time.perf_counter()
                out_ids = D.bias_decode(logits, trie, lam, bw, args.topk, force_beam=(cond == "beam-nobias"),
                                         margin=mg)
                dec_ms = (time.perf_counter() - b0) * 1000
                row.update(vocab_words=len(words), skipped=skipped, trie_seqs=nseq,
                           bias_applied=not trie.empty, lam=lam, beam=bw,
                           margin=None if mg == float("inf") else mg)
            row.update(decode_ms=dec_ms, greedy_ms=greedy_ms)
            stats[name].write(json.dumps(row) + "\n")
            outs[name].write(json.dumps({"id": uid, "engine": name, "text": D.tokens_to_text(out_ids, syms),
                                         "seconds": front_s + dec_ms / 1000, "audio_seconds": audio},
                                        ensure_ascii=False) + "\n")
        if n % 50 == 0:
            print(f"{n}/{len(ids)} {time.perf_counter() - t_start:.0f}s", flush=True)
    for f in [*outs.values(), *stats.values()] + ([tok_out] if tok_out else []):
        f.close()
    print(f"done {len(ids)} sentences x {len(runs)} runs in {time.perf_counter() - t_start:.1f}s "
          f"ort={sv.ort_version} threads={args.threads} fbank={args.fbank}")


if __name__ == "__main__":
    main()
