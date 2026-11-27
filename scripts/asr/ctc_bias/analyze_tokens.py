"""Spec 032 Stage A: English case source and longest-match coverage (Behavior 7, FC11, FC12).

Usage: python3 scripts/asr/ctc_bias/analyze_tokens.py EVAL_ROOT VOCAB_JSON [TOKENS_SET [IDS_SET]]
Reads stats/greedy-frame4.tokens.jsonl of ascend_mixed and ascend_test (token ids, outside git); with
TOKENS_SET IDS_SET, only the sentences of EVAL_ROOT/IDS_SET/sentences.tsv from TOKENS_SET (tuning subset).
- case: emitted English-letter tokens that are upper-case vs lower-case; tokens.txt counts.
- coverage: for each (sentence, gold English word) where greedy-frame4 emits a token span that spells the
  word (case-insensitive, span starts with a U+2581 token, next token starts a new word or ends), whether
  the longest-match split equals the emitted ids (exact) or the same pieces ignoring case.
Prints only counts.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import frontend as F  # noqa: E402
from vocab import Tokenizer  # noqa: E402

B = "▁"


def main() -> None:
    root, vocab = Path(sys.argv[1]), json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
    syms = F.load_tokens()
    tok = Tokenizer(syms)
    letters = lambda s: not s.startswith("<") and any(c.isascii() and c.isalpha() for c in s)  # noqa: E731
    tt_up = sum(1 for s in syms if letters(s) and s.replace(B, "") == s.replace(B, "").upper()
                and s.replace(B, "") != s.replace(B, "").lower())
    tt_low = sum(1 for s in syms if letters(s) and s.replace(B, "") == s.replace(B, "").lower())
    both = sum(1 for k, v in tok.lower.items() if len(v) > 1 and letters(k))
    up = low = mixed = 0
    cov = {"pairs": 0, "exact_any_split": 0, "exact_upper_split": 0, "same_pieces_ignoring_case": 0,
           "no_split": 0, "upper_no_split": 0}
    sets = [sys.argv[3]] if len(sys.argv) > 3 else ["ascend_mixed", "ascend_test"]
    only = None
    if len(sys.argv) > 4:
        only = {ln.split("\t", 1)[0] for ln in (root / sys.argv[4] / "sentences.tsv").read_text(encoding="utf-8")
                .splitlines() if ln}
    for ds in sets:
        for ln in (root / ds / "stats" / "greedy-frame4.tokens.jsonl").read_text().splitlines():
            r = json.loads(ln)
            if only is not None and r["id"] not in only:
                continue
            ids = r["frame4"]
            for i in ids:
                s = syms[i].replace(B, "")
                if letters(s):
                    if s == s.upper() and s != s.lower():
                        up += 1
                    elif s == s.lower():
                        low += 1
                    else:
                        mixed += 1
            for word in vocab[r["id"]]["_gold"]["en"]:
                w = word.lower()
                for st in range(len(ids)):
                    if not syms[ids[st]].startswith(B):
                        continue
                    acc, en = "", st
                    while en < len(ids) and len(acc) < len(w) + 1:
                        piece = syms[ids[en]].lower()
                        if en > st and piece.startswith(B):
                            break
                        acc += piece.replace(B, "")
                        en += 1
                        if acc == w:
                            break
                    if acc == w and (en == len(ids) or syms[ids[en]].startswith(B)
                                     or not letters(syms[ids[en]])):
                        span = ids[st:en]
                        cov["pairs"] += 1
                        lo, hi = tok.english(word, "any"), tok.english(word, "upper")
                        if lo is None:
                            cov["no_split"] += 1
                            break
                        cov["exact_any_split"] += lo == span
                        cov["exact_upper_split"] += hi == span
                        cov["same_pieces_ignoring_case"] += [syms[i].lower() for i in lo] == [syms[i].lower() for i in span]
                        cov["upper_no_split"] += hi is None
                        break
    print(f"tokens.txt: letter tokens upper={tt_up} lower={tt_low} pieces_in_both_cases={both}")
    print(f"greedy-frame4 emitted English-letter tokens: upper={up} lower={low} mixed={mixed}")
    print("coverage:", cov)


if __name__ == "__main__":
    main()
