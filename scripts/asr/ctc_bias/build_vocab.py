"""Spec 032 Stage A: per-sentence vocabularies for every biasing condition (Behavior 6; OD1=A, OD6).

Usage: python3 scripts/asr/ctc_bias/build_vocab.py EVAL_ROOT OUT_JSON
Needs EVAL_ROOT/<dataset>/results/greedy-frame4.jsonl for ascend_mixed, common_voice_zh_tw, ascend_test.
- gold English: Exp 3 englishTerms of the reference.
- Chinese leak words (OD6): 2-4 character longest-match words of the reference that overlap a
  zh_homophone_or_near position of greedy-frame4 (after s2twp and FillerFilter, same alignment as
  `taipo-asr score`).
- oolex: gold English words not in en.tsv, Chinese leak words not in zh.tsv.
- distractors: English terms and 2-4 character words of every other Tier 1 reference, minus words that
  occur in this reference; one shuffled list per sentence (seed 2026, key id|mix); N=100 is a prefix of
  N=1,000. leak-en-10 / leak-zh-10 draw 10 from the English / Chinese pool only.
OUT_JSON holds reference-derived words of the public Tier 1 corpus; keep it outside the git tree.
Prints only counts.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from textnorm import classify, filler_clean, is_ideographic, mer_tokenize, s2twp  # noqa: E402
from vocab import Lexicon, english_terms, shuffled, stable_seed, zh_words  # noqa: E402

DATASETS = ["ascend_mixed", "common_voice_zh_tw", "ascend_test"]
NS = [100, 1000]
SEED = 2026


def main() -> None:
    root, out_path = Path(sys.argv[1]), Path(sys.argv[2])
    lex = Lexicon()
    refs, hyps, order = {}, {}, []
    for ds in DATASETS:
        for ln in (root / ds / "sentences.tsv").read_text(encoding="utf-8").splitlines():
            if ln.strip():
                uid, text = ln.split("\t", 1)
                refs[uid] = text
                order.append((ds, uid))
        for ln in (root / ds / "results" / "greedy-frame4.jsonl").read_text(encoding="utf-8").splitlines():
            r = json.loads(ln)
            hyps[r["id"]] = r["text"]
    uids = [u for _, u in order]
    conv = s2twp([hyps[u] for u in uids])
    finals = {u: filler_clean(c) for u, c in zip(uids, conv)}

    en_pool, zh_pool, seen_en, seen_zh = [], [], set(), set()
    gold_en, zh_all = {}, {}
    for u in uids:
        gold_en[u] = english_terms(refs[u])
        zh_all[u] = zh_words(lex, refs[u])
        for w in gold_en[u]:
            if w.lower() not in seen_en:
                seen_en.add(w.lower())
                en_pool.append(w)
        for w, _ in zh_all[u]:
            if w not in seen_zh:
                seen_zh.add(w)
                zh_pool.append(w)

    check = {ds: {"zh_homophone_or_near": 0, "en_term_oov_or_split": 0, "omission_or_truncation": 0}
             for ds in DATASETS}
    vocab, meta_rows = {}, []
    for ds, u in order:
        counts, zh_pos = classify(refs[u], finals[u])
        for k in check[ds]:
            check[ds][k] += counts[k]
        # reference MER token index -> index among Han characters
        han_of_tok, h = {}, 0
        for ti, t in enumerate(mer_tokenize(refs[u])):
            if len(t) == 1 and is_ideographic(t):
                han_of_tok[ti] = h
                h += 1
        bad_han = {han_of_tok[p] for p in zh_pos if p in han_of_tok}
        leak_zh = []
        for w, start in zh_all[u]:
            if any(start + k in bad_han for k in range(len(w))) and w not in leak_zh:
                leak_zh.append(w)
        g_en = gold_en[u]
        own_en = {w.lower() for w in g_en}
        ref = refs[u]
        excl_en = [w for w in en_pool if w.lower() not in own_en]
        excl_zh = [w for w in zh_pool if w not in ref]
        d_en = [[w, "en"] for w in shuffled(excl_en, stable_seed(SEED, f"{u}|en"))[:10]]
        d_zh = [[w, "zh"] for w in shuffled(excl_zh, stable_seed(SEED, f"{u}|zh"))[:10]]
        mix = [[w, "en"] for w in excl_en] + [[w, "zh"] for w in excl_zh]
        rng_mix = shuffled(list(range(len(mix))), stable_seed(SEED, f"{u}|mix"))
        d_mix = [mix[i] for i in rng_mix]
        oolex_en = [w for w in g_en if w.lower() not in lex.en]
        oolex_zh = [w for w in leak_zh if w not in lex.zh]
        gold = [[w, "en"] for w in g_en]
        lzh = [[w, "zh"] for w in leak_zh]
        oo = [[w, "en"] for w in oolex_en] + [[w, "zh"] for w in oolex_zh]
        v = {"leak-en-10": gold + d_en, "leak-zh-10": lzh + d_zh}
        for n in NS:
            v[f"leak-mixed-{n}"] = gold + lzh + d_mix[:n]
            v[f"leak-oolex-{n}"] = oo + d_mix[:n]
            v[f"distract-{n}"] = d_mix[:n]
        for c in list(v):
            if c.startswith("leak-zh"):
                for var in "ABC":
                    v[f"{c}-{var}"] = v[c]
        v["_gold"] = {"en": g_en, "zh": leak_zh, "oolex": oolex_en + oolex_zh}
        vocab[u] = v
        meta_rows.append((ds, len(g_en), len(leak_zh), len(oolex_en), len(oolex_zh), len(d_mix)))
    out_path.write_text(json.dumps(vocab, ensure_ascii=False), encoding="utf-8")
    print(f"pools: en={len(en_pool)} zh={len(zh_pool)}")
    for ds in DATASETS:
        rows = [r for r in meta_rows if r[0] == ds]
        print(f"{ds}: n={len(rows)} gold_en_words={sum(r[1] for r in rows)} sent_with_en={sum(r[1] > 0 for r in rows)} "
              f"leak_zh_words={sum(r[2] for r in rows)} sent_with_leak_zh={sum(r[2] > 0 for r in rows)} "
              f"oolex_en={sum(r[3] for r in rows)} sent_with_oolex={sum(r[3] + r[4] > 0 for r in rows)} "
              f"oolex_zh={sum(r[4] for r in rows)} min_distractor_pool={min(r[5] for r in rows)}")
        print(f"  python alignment check {ds}: {check[ds]}")


if __name__ == "__main__":
    main()
