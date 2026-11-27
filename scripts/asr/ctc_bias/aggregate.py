"""Spec 032 Stage A: aggregate metrics beyond `taipo-asr score` (Behavior 8; Q27, Q28, Q35).

Usage (from the repo root):
  python3 scripts/asr/ctc_bias/aggregate.py EVAL_ROOT VOCAB_JSON SUMMARY_DIR OUT_JSON SET [SET...] -- COND [COND...]
For each set and condition:
- gold word hits (vocabulary words of this sentence that occur in the reference) in the output vs in
  greedy-frame4, and sentences with >= 1 gold word in the vocabulary;
- false insertions: a distractor in the output that is in neither the reference nor the greedy-frame4
  output (s2twp-normalised; English case-insensitive on letter boundaries; Chinese as substring); the same
  count for the beam-nobias output with the same list (beam effect without the bonus);
- Python decode time on the same logits: decode_ms - greedy_ms per sentence, p50 / p95 / max;
- the Q35 summary: taipo-asr summary fields plus condition, vocabulary size, seed, lambda, beam, top-k,
  OD7 path, git_commit, git_dirty, corpus_sha256, tier.
Also the OD7 A round-trip rate (traditional -> simplified -> s2twp gives the word back).
OUT_JSON holds numbers and condition names only. Prints only counts.
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import frontend as F  # noqa: E402
from textnorm import s2twp  # noqa: E402
from vocab import Tokenizer  # noqa: E402

SEED = 2026


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    k = (len(xs) - 1) * q / 100
    lo = int(k)
    hi = min(lo + 1, len(xs) - 1)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def occurs(word: str, lang: str, text: str) -> bool:
    if lang == "en":
        return re.search(r"(?<![A-Za-z])" + re.escape(word.lower()) + r"(?![A-Za-z])", text.lower()) is not None
    return word in text


def load_rows(path: Path) -> dict[str, dict]:
    return {json.loads(ln)["id"]: json.loads(ln) for ln in path.read_text(encoding="utf-8").splitlines() if ln}


def main() -> None:
    argv = sys.argv[1:]
    sep = argv.index("--")
    root, vocab_path, summ, out_path, *sets = argv[:sep]
    conds = argv[sep + 1:]
    root, summ, out_path = Path(root), Path(summ), Path(out_path)
    vocab = json.loads(Path(vocab_path).read_text(encoding="utf-8"))
    commit = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    out = {"git_commit_at_aggregate": commit, "sets": {}}

    for s in sets:
        d = root / s
        refs = dict(ln.split("\t", 1) for ln in (d / "sentences.tsv").read_text(encoding="utf-8").splitlines() if ln)
        ids = list(refs)
        texts = {c: load_rows(d / "results" / f"{c}.jsonl")
                 for c in dict.fromkeys(["greedy-frame4", "beam-nobias", *conds])}
        flat = [(c, u) for c in texts for u in ids]
        conv = dict(zip(flat, s2twp([texts[c][u]["text"] for c, u in flat])))
        manifest = d / "manifest.json"
        corpus = json.loads(manifest.read_text())["corpus_sha256"] if manifest.exists() else None
        set_out = {}
        for c in conds:
            stats = load_rows(d / "stats" / f"{c}.jsonl")
            base = c.split("@", 1)[0]
            base = base[:-len("-anysplit")] if base.endswith("-anysplit") else base
            gold_cond = gold_greedy = sent_with_gold = fi_words = fi_sent = fi_nobias_sent = 0
            dt = []
            for u in ids:
                st = stats[u]
                dt.append(st["decode_ms"] - st["greedy_ms"])
                if base == "beam-nobias":
                    continue
                words = vocab[u][base]
                ref = refs[u]
                g_out, c_out = conv[("greedy-frame4", u)], conv[(c, u)]
                gold = [(w, lg) for w, lg in words if occurs(w, lg, ref)]
                sent_with_gold += bool(gold)
                gold_cond += sum(occurs(w, lg, c_out) for w, lg in gold)
                gold_greedy += sum(occurs(w, lg, g_out) for w, lg in gold)
                fi = [w for w, lg in words if not occurs(w, lg, ref) and not occurs(w, lg, g_out)
                      and occurs(w, lg, c_out)]
                fi_words += len(fi)
                fi_sent += bool(fi)
                n_out = conv[("beam-nobias", u)]  # same list, beam without bonus: how much is beam alone
                fi_nobias_sent += any(not occurs(w, lg, ref) and not occurs(w, lg, g_out) and occurs(w, lg, n_out)
                                      for w, lg in words)
            sm = json.loads((summ / f"{s}__{c}.json").read_text())
            first = stats[ids[0]]
            row = {
                "condition": c, "tier": sm["tier"], "scored_count": sm["scored_count"],
                "mer_s2twp_filler": sm["mer_s2twp_filler"], "delta_mer": sm["delta_mer"],
                "delta_ci95": sm["delta_ci95"], "p_candidate_better": sm["p_candidate_better"],
                "improved": sm["improved_count"], "tied": sm["tied_count"], "regressed": sm["regressed_count"],
                "error_breakdown": sm["error_breakdown"], "git_commit": sm["git_commit"],
                "git_dirty": sm["git_dirty"], "corpus_sha256": sm["corpus_sha256"] if corpus else
                "subset-of:" + json.loads((root / "ascend_test" / "manifest.json").read_text())["corpus_sha256"],
                "hw_model": sm["hw_model"], "seed": SEED,
                "lambda": 0.0 if base == "beam-nobias" else first.get("lam"), "beam": first.get("beam"),
                "margin": first.get("margin"),
                "topk": 16, "od7": (base[-1] if base.startswith("leak-zh-10-") else "A"),
                "en_split": "any" if c.endswith("-anysplit") else "upper",
                "vocab_words_mean": (sum(stats[u].get("vocab_words", 0) for u in ids) / len(ids)),
                "skipped_words": sum(stats[u].get("skipped", 0) for u in ids),
                "sent_with_gold_in_vocab": sent_with_gold, "gold_hits": gold_cond, "gold_hits_greedy": gold_greedy,
                "false_insertion_words": fi_words, "false_insertion_sentences": fi_sent,
                "false_insertion_sentence_rate": fi_sent / len(ids),
                "false_insertion_sentences_beam_nobias_same_list": fi_nobias_sent,
                "py_bias_minus_greedy_ms_p50": pct(dt, 50), "py_bias_minus_greedy_ms_p95": pct(dt, 95),
                "py_bias_minus_greedy_ms_max": max(dt),
                "max_frames": max(stats[u]["frames"] for u in ids),
            }
            set_out[c] = row
            print(f"{s} {c}: gold {gold_greedy}->{gold_cond} (sent_with_gold={sent_with_gold}) "
                  f"FI sent={fi_sent} ({fi_sent / len(ids) * 100:.1f}%) words={fi_words} nobias_FI_sent={fi_nobias_sent} "
                  f"py dt p50={row['py_bias_minus_greedy_ms_p50']:.1f} p95={row['py_bias_minus_greedy_ms_p95']:.1f} "
                  f"max={row['py_bias_minus_greedy_ms_max']:.1f} ms skipped={row['skipped_words']}")
        out["sets"][s] = set_out

    # OD7 A round trip on every Chinese leak word and pool word
    tok = Tokenizer(F.load_tokens())
    zh = sorted({w for v in vocab.values() for k in ("leak-zh-10", "distract-1000") for w, lg in v[k] if lg == "zh"})
    back = s2twp([tok.to_simplified(w) for w in zh])
    ok = sum(a == b for a, b in zip(zh, back))
    a_path = sum(tok.chinese(w, "A") is not None for w in zh)
    b_path = sum(tok.chinese(w, "B") is not None for w in zh)
    out["od7"] = {"zh_words": len(zh), "a_roundtrip_ok": ok, "a_has_tokens": a_path, "b_has_tokens": b_path}
    print(f"OD7: words={len(zh)} A round-trip ok={ok} A tokenisable={a_path} B tokenisable={b_path}")
    out_path.write_text(json.dumps(out, indent=1, sort_keys=True) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
