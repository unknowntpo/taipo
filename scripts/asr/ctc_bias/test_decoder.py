# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy==2.5.5"]
# ///
"""Spec 032 Stage A: decoder self-tests on synthetic logits (no model, no audio).

Covers Q1 (empty vocabulary = greedy, beam not run; positive control), Q2 (bonus per trie token, take-back
on leaving one token short, exact completion), Q3 (frames 0-3 give no text; sherpa-compat drops a body
token when the tag frames collapse to fewer than 4 tokens), and beam-nobias (lambda 0 path).
Writes the cases to ctc-bias-cases.json next to this file with --write-cases.
Run: uv run --offline scripts/asr/ctc_bias/test_decoder.py [--write-cases]
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
import decoder as D  # noqa: E402

V = 8  # 0 blank, 1-3 tags, 4 a, 5 b, 6 c, 7 d
SYMS = ["<blk>", "<|zh|>", "<|NEU|>", "<|Speech|>", "a", "b", "c", "d"]
TAGS = [1, 2, 3, 1]


def frames(rows: list[dict[int, float]]) -> np.ndarray:
    """Each row: token -> logit; others get -10."""
    out = np.full((len(rows), V), -10.0, dtype=np.float32)
    for t, row in enumerate(rows):
        for k, v in row.items():
            out[t, k] = v
    return out


def tag_rows(tags=TAGS):
    return [{t: 10.0} for t in tags]


CASES = []


def case(name, logits, words, lam, beam, expect_ids, force_beam=False, margin=None):
    CASES.append({"name": name, "logits": logits.tolist(), "words": words, "lambda": lam, "beam": beam,
                  "force_beam": force_beam, "margin": margin, "expect": expect_ids})


def run_case(c):
    trie = D.Trie(c["words"])
    margin = float("inf") if c["margin"] is None else c["margin"]
    return D.bias_decode(np.array(c["logits"], np.float32), trie, c["lambda"], c["beam"], topk=4,
                         force_beam=c["force_beam"], margin=margin)


def main():
    # Q1: body frames where greedy says "a d" but "a b" is a close second.
    body = [{4: 5.0}, {0: 5.0}, {7: 3.0, 5: 2.6}, {0: 5.0}]
    lg = frames(tag_rows() + body)
    g = D.greedy_frame4(lg)
    assert g == [4, 7], g
    called = []
    orig = D._advance
    D._advance = lambda *a: called.append(1) or orig(*a)
    assert D.bias_decode(lg, D.Trie([]), 2.0, 4, topk=4) == g
    assert not called, "beam ran with an empty vocabulary"
    D._advance = orig
    case("q1_empty_vocab_is_greedy", lg, [], 2.0, 4, g)
    case("q1_positive_control_word_ab", lg, [[4, 5]], 2.0, 4, [4, 5])
    case("q1_unrelated_word_keeps_greedy", lg, [[6, 6]], 2.0, 4, [4, 7])

    # Q2: bonus accounting through the trie state machine.
    trie = D.Trie([[4, 5, 6]])
    st = (0, 0.0, 0.0)
    st = D._advance(trie, 1.5, *st, 4)
    st = D._advance(trie, 1.5, *st, 5)
    assert st[1:] == (3.0, 3.0), st                       # one token short: 2 x lambda pending
    left = D._advance(trie, 1.5, *st, 7)
    assert left == (0, 0.0, 0.0), left                    # leaving takes back everything
    done = D._advance(trie, 1.5, *st, 6)
    assert done == (0, 0.0, 4.5), done                    # exact completion keeps lambda x 3
    # Leaving to a token that starts another word: old bonus taken back, new one starts.
    t2 = D.Trie([[4, 5, 6], [7]])
    st2 = D._advance(t2, 1.0, *D._advance(t2, 1.0, 0, 0.0, 0.0, 4), 7)
    assert st2 == (0, 0.0, 1.0), st2
    # A word that is a prefix of a longer word: finished part is kept when the longer one is abandoned.
    t3 = D.Trie([[4, 5], [4, 5, 6]])
    s3 = D._advance(t3, 1.0, *D._advance(t3, 1.0, 0, 0.0, 0.0, 4), 5)
    assert s3[1:] == (0.0, 2.0), s3
    assert D._advance(t3, 1.0, *s3, 7)[2] == 2.0

    # Q2 at decode level: one-token-short evidence is not rewarded at the end.
    body2 = [{4: 5.0}, {0: 5.0}, {7: 3.0, 5: 2.6}, {0: 5.0}]
    case("q2_unfinished_word_gets_no_bonus", frames(tag_rows() + body2), [[4, 5, 6]], 1.0, 4, [4, 7])

    # Q3: tag frames collapse to 3 tokens (one tag frame is blank) -> sherpa-compat drops "a".
    lg3 = frames([{1: 10.0}, {0: 10.0}, {2: 10.0}, {3: 10.0}, {4: 9.0}, {0: 9.0}, {6: 9.0}])
    assert D.greedy_compat(lg3) == [6], D.greedy_compat(lg3)
    assert D.greedy_frame4(lg3) == [4, 6]
    lg4 = frames(tag_rows() + [{4: 9.0}, {0: 9.0}, {6: 9.0}])
    assert D.greedy_compat(lg4) == D.greedy_frame4(lg4) == [4, 6]  # positive control
    assert D.greedy_frame4(frames(tag_rows())) == []          # tags alone give no text
    case("q3_tag_blank_frame4_keeps_first", lg3, [], 1.0, 4, [4, 6])

    # Margin gate: "b" is 0.4 below the best in its frame. Margin 1 keeps the bonus (positive control);
    # margin 0.2 forbids entering the trie with "b", so greedy is kept.
    case("margin_wide_allows_word", lg, [[4, 5]], 2.0, 4, [4, 5], margin=1.0)
    case("margin_narrow_blocks_word", lg, [[4, 5]], 2.0, 4, [4, 7], margin=0.2)
    gated = D._advance(D.Trie([[4, 5]]), 1.0, *D._advance(D.Trie([[4, 5]]), 1.0, 0, 0.0, 0.0, 4), 5, False)
    assert gated == (0, 0.0, 0.0), gated                  # gated-out token leaves the trie: bonus taken back

    # beam-nobias: lambda 0 beam on peaky logits equals greedy.
    case("beam_nobias_equals_greedy_on_peaky", lg4, [], 0.0, 4, [4, 6], force_beam=True)

    for c in CASES:
        got = run_case(c)
        assert got == c["expect"], (c["name"], got, c["expect"])
    print(f"ok: {len(CASES)} decode cases + state-machine asserts")
    if "--write-cases" in sys.argv:
        out = Path(__file__).with_name("ctc-bias-cases.json")
        out.write_text(json.dumps({"vocab": SYMS, "topk": 4, "cases": CASES}, ensure_ascii=False, indent=1) + "\n",
                       encoding="utf-8")
        print(f"wrote {out.name}")


if __name__ == "__main__":
    main()
