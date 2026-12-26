"""Puts the results of score.py side by side: Taipo v0.1.4 against v0.1.3 in all six test sets, with the p values adjusted together.

  python3 -I compare.py <out>       <out>/<test set>/scores.json from score.py, with the systems taipo-0.1.3 and taipo-0.1.4

p: exact McNemar test on the sentences that only one of the two gets right (score.py), then Holm's method over the six test sets.
"""
import json, sys
from pathlib import Path

SETS = ("mixed", "mixed-varied", "mixed-space", "numbers", "numbers-varied", "numbers-space")
OLD, NEW = "taipo-0.1.3", "taipo-0.1.4"


def holm(p):
    out, last = [0.0] * len(p), 0.0
    for n, i in enumerate(sorted(range(len(p)), key=p.__getitem__)):
        out[i] = last = max(last, min(1.0, (len(p) - n) * p[i]))
    return out


def main(out):
    rows = []
    for s in SETS:
        r = json.loads((Path(out) / s / "scores.json").read_text(encoding="utf-8"))
        all_, q = r["registers"]["all"], next(q for q in r["pairs"] if {q["a"], q["b"]} == {OLD, NEW})
        new, old = ("a_only", "b_only") if q["a"] == NEW else ("b_only", "a_only")
        rows.append((s, all_["rows"], all_["systems"][OLD], all_["systems"][NEW], q[old], q[new], q["mcnemar_p"]))
    print("考題\t句數\t0.1.3 答對\t0.1.4 答對\t0.1.3 一字不差\t0.1.4 一字不差\t只有 0.1.3 對\t只有 0.1.4 對\t校正後 p")
    for (s, n, a, b, x, y, _), p in zip(rows, holm([r[-1] for r in rows])):
        print(s, n, a["right"], b["right"], a["strict"], b["strict"], x, y, f"{p:.2g}", sep="\t")


if __name__ == "__main__":
    main(*sys.argv[1:])
