"""Two-stage routing simulation (future Spec 034): SenseVoice by default, low-confidence sentences to Qwen3-ASR.

Usage (from the repo root; needs .build/release/taipo-asr; standard library only, run with python3 -B):
  python3 -B scripts/asr/routing/routing_sim.py EVAL_ROOT QWEN_ROOT FEAT_DIR OUT_DIR
EVAL_ROOT: Spec 032 Stage A round 2 eval dirs (ascend_mixed, common_voice_zh_tw, ascend_test,
ascend_test_tune, ascend_test_report), each with sentences.tsv and results/greedy-frame4.jsonl.
QWEN_ROOT/<set>/results/<engine>.jsonl: Qwen3-ASR outputs for the full sets.
FEAT_DIR/<full set>.jsonl: features.py output.

Steps:
1. Copy the Qwen rows into EVAL_ROOT/<set>/results/ (subsets filtered by id).
2. Per-sentence errors with the Python port of MER.errors on s2twp + FillerFilter text; label
   "Qwen better" = Qwen errors < SenseVoice errors.
3. AUROC (Mann-Whitney, ties = 1/2) of every feature, both directions shown as "route when high".
4. Rule = feature and direction with the highest AUROC on ascend_test_tune (primary Qwen engine only).
   Thresholds = quantiles of that score on ascend_test_tune.
5. Curves on each report set: rule by rank (exact fraction), rule by tune threshold (actual fraction),
   oracle by gain rank, random (mean of 1000 permutations, seed 2026).
6. Writes combined result files and scores the key points with `taipo-asr score` vs SenseVoice and vs Qwen.
OUT_DIR/routing.json and OUT_DIR/curve.svg hold numbers only. Prints numbers only.
"""
from __future__ import annotations

import hashlib
import json
import math
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ctc_bias"))
import score as SC  # noqa: E402
from textnorm import filler_clean, mer_tokenize, s2twp  # noqa: E402

SV = "greedy-frame4"
QWEN = ["qwen3-asr-0.6b-mlx4-zh", "qwen3-asr-0.6b-int8-zh"]
PRIMARY = QWEN[0]
TUNE = "ascend_test_tune"
REPORT = ["ascend_mixed", "common_voice_zh_tw", "ascend_test_report"]
PARENT = {"ascend_test_tune": "ascend_test", "ascend_test_report": "ascend_test"}
FEATS = ["tok_post_min", "tok_post_mean", "tok_post_p10", "frame_entropy_mean", "ascii_share", "n_tokens",
         "audio_s"]
FRACS = list(range(0, 101, 5))
KEY = [20, 30, 50]
SEED = 2026


def rows(path: Path) -> dict[str, dict]:
    return {json.loads(ln)["id"]: json.loads(ln) for ln in path.read_text(encoding="utf-8").splitlines() if ln}


def edit(a: list[str], b: list[str]) -> int:
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i]
        for j, y in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y)))
        prev = cur
    return prev[-1]


def auroc(score: list[float], label: list[bool]) -> float | None:
    pos = sum(label)
    neg = len(label) - pos
    if not pos or not neg:
        return None
    order = sorted(range(len(score)), key=lambda i: score[i])
    ranks = [0.0] * len(score)
    i = 0
    while i < len(order):
        j = i
        while j + 1 < len(order) and score[order[j + 1]] == score[order[i]]:
            j += 1
        for k in range(i, j + 1):
            ranks[order[k]] = (i + j) / 2 + 1
        i = j + 1
    rp = sum(r for r, y in zip(ranks, label) if y)
    return (rp - pos * (pos + 1) / 2) / (pos * neg)


def tiebreak(uid: str) -> str:
    return hashlib.sha256(uid.encode()).hexdigest()


class Set:
    def __init__(self, root: Path, name: str, feat_dir: Path):
        self.d = root / name
        self.name = name
        self.ids = [ln.split("\t", 1)[0] for ln in (self.d / "sentences.tsv").read_text(encoding="utf-8").splitlines()
                    if ln]
        self.refs = dict(ln.split("\t", 1) for ln in (self.d / "sentences.tsv").read_text(encoding="utf-8").splitlines()
                         if ln)
        feat = rows(feat_dir / f"{PARENT.get(name, name)}.jsonl")
        self.feat = {u: feat[u] for u in self.ids}
        self.res = {e: rows(self.d / "results" / f"{e}.jsonl") for e in [SV, *QWEN]}
        flat = [(e, u) for e in self.res for u in self.ids]
        conv = s2twp([self.res[e][u]["text"] for e, u in flat])
        self.err: dict[str, dict[str, int]] = {e: {} for e in self.res}
        self.tok = {}
        for (e, u), c in zip(flat, conv):
            ref = mer_tokenize(self.refs[u])
            self.tok[u] = len(ref)
            self.err[e][u] = edit(ref, mer_tokenize(filler_clean(c)))
        self.n_tok = sum(self.tok.values())

    def mer(self, routed: set[str], q: str) -> float:
        return sum(self.err[q if u in routed else SV][u] for u in self.ids) / self.n_tok

    def write(self, engine: str, routed: set[str], q: str) -> None:
        with (self.d / "results" / f"{engine}.jsonl").open("w", encoding="utf-8") as f:
            for u in self.ids:
                s, r = self.res[SV][u], self.res[q][u]
                row = {"id": u, "engine": engine, "text": (r if u in routed else s)["text"],
                       "seconds": s["seconds"] + (r["seconds"] if u in routed else 0.0),
                       "audio_seconds": s["audio_seconds"]}
                f.write(json.dumps(row, ensure_ascii=False) + "\n")


def scores(s: Set, feat: str, sign: int) -> dict[str, float]:
    return {u: sign * float(s.feat[u][feat]) for u in s.ids}


def by_rank(s: Set, sc: dict[str, float], frac: int) -> set[str]:
    order = sorted(s.ids, key=lambda u: (-sc[u], tiebreak(u)))
    return set(order[:round(len(order) * frac / 100)])


def copy_qwen(root: Path, qroot: Path) -> None:
    for name in [TUNE, *REPORT]:
        d = root / name
        ids = {ln.split("\t", 1)[0] for ln in (d / "sentences.tsv").read_text(encoding="utf-8").splitlines() if ln}
        for e in QWEN:
            src = qroot / PARENT.get(name, name) / "results" / f"{e}.jsonl"
            keep = [ln for ln in src.read_text(encoding="utf-8").splitlines() if ln and json.loads(ln)["id"] in ids]
            assert len(keep) == len(ids), (name, e, len(keep))
            (d / "results" / f"{e}.jsonl").write_text("\n".join(keep) + "\n", encoding="utf-8")


def svg(curves: dict, out: Path) -> None:
    w, h, pad = 300, 220, 40
    colors = {"rule_rank": "#1f77b4", "oracle": "#2ca02c", "random": "#999999"}
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{3 * (w + 20)}" height="{h + 60}" '
             'font-family="sans-serif" font-size="10">']
    for k, (name, c) in enumerate(curves.items()):
        x0 = k * (w + 20)
        vals = [v for key in colors for v in c[key]]
        lo, hi = min(vals), max(vals)
        span = (hi - lo) or 1.0

        def pt(f, v):
            return x0 + pad + (w - pad - 10) * f / 100, 20 + (h - 40) * (1 - (v - lo) / span)
        parts.append(f'<text x="{x0 + pad}" y="12">{name} ({PRIMARY}) MER% vs routed%</text>')
        parts.append(f'<rect x="{x0 + pad}" y="20" width="{w - pad - 10}" height="{h - 40}" fill="none" stroke="#ccc"/>')
        for key, col in colors.items():
            pts = " ".join(f"{a:.1f},{b:.1f}" for a, b in (pt(f, v) for f, v in zip(FRACS, c[key])))
            parts.append(f'<polyline points="{pts}" fill="none" stroke="{col}" stroke-width="1.5"/>')
        parts.append(f'<text x="{x0 + 2}" y="24">{hi * 100:.1f}</text><text x="{x0 + 2}" y="{h - 20}">{lo * 100:.1f}</text>')
        parts.append(f'<text x="{x0 + pad}" y="{h - 5}">0</text><text x="{x0 + w - 20}" y="{h - 5}">100</text>')
    parts.append(f'<text x="5" y="{h + 40}">blue = chosen rule (rank), green = oracle, grey = random (mean of 1000)</text>')
    out.write_text("\n".join(parts) + "</svg>\n", encoding="utf-8")


def main() -> None:
    root, qroot, feat_dir, out = map(Path, sys.argv[1:5])
    out.mkdir(parents=True, exist_ok=True)
    copy_qwen(root, qroot)
    sets = {n: Set(root, n, feat_dir) for n in [TUNE, *REPORT]}
    res: dict = {"seed": SEED, "fracs": FRACS, "primary": PRIMARY, "sets": {}}

    # 1. AUROC per feature and direction (route when sign*feature is high)
    for n, s in sets.items():
        res["sets"][n] = {"n": len(s.ids), "ref_tokens": s.n_tok, "q": {}}
        for q in QWEN:
            lab = [s.err[q][u] < s.err[SV][u] for u in s.ids]
            r = {"qwen_better": sum(lab), "sv_better": sum(s.err[q][u] > s.err[SV][u] for u in s.ids),
                 "mer_sv": s.mer(set(), q), "mer_qwen": s.mer(set(s.ids), q), "auroc": {}}
            for f in FEATS:
                r["auroc"][f] = auroc([float(s.feat[u][f]) for u in s.ids], lab)
            res["sets"][n]["q"][q] = r

    # 2. rule on the tuning subset only (primary Qwen)
    tune = res["sets"][TUNE]["q"][PRIMARY]["auroc"]
    cand = [(max(a, 1 - a), f, 1 if a >= 0.5 else -1) for f, a in tune.items() if a is not None]
    best_auc, feat, sign = max(cand)
    t = sets[TUNE]
    res["tune_candidates"] = [
        {"feature": f, "sign": sg, "auroc_oriented": a,
         "mer_at": {str(fr): t.mer(by_rank(t, scores(t, f, sg), fr), PRIMARY) for fr in KEY}}
        for a, f, sg in sorted(cand, reverse=True)]
    tsc = sorted(scores(t, feat, sign).values(), reverse=True)
    thr = {f: (math.inf if f == 0 else tsc[min(len(tsc), round(len(tsc) * f / 100)) - 1]) for f in FRACS}
    res["rule"] = {"feature": feat, "sign": sign, "tune_auroc_oriented": best_auc,
                   "route_when": f"{'-' if sign < 0 else ''}{feat} >= threshold",
                   "thresholds": {str(f): (None if v == math.inf else sign * v) for f, v in thr.items()}}
    print(f"rule: {res['rule']['route_when']} tune AUROC={best_auc:.3f}")

    # 3. curves and combined files
    curves = {}
    for n in REPORT:
        s = sets[n]
        sc = scores(s, feat, sign)
        rng = random.Random(SEED)
        perms = []
        for _ in range(1000):
            p = list(s.ids)
            rng.shuffle(p)
            perms.append(p)
        one = random.Random(SEED)
        fixed = list(s.ids)
        one.shuffle(fixed)
        for q in QWEN:
            r = res["sets"][n]["q"][q]
            gain = {u: s.err[SV][u] - s.err[q][u] for u in s.ids}
            orc_order = sorted(s.ids, key=lambda u: (-gain[u], tiebreak(u)))
            c = {"rule_rank": [], "rule_thr": [], "rule_thr_frac": [], "oracle": [], "random": []}
            for f in FRACS:
                k = round(len(s.ids) * f / 100)
                c["rule_rank"].append(s.mer(by_rank(s, sc, f), q))
                routed_thr = {u for u in s.ids if sc[u] >= thr[f]}
                c["rule_thr"].append(s.mer(routed_thr, q))
                c["rule_thr_frac"].append(len(routed_thr) / len(s.ids))
                c["oracle"].append(s.mer(set(orc_order[:k]), q))
                c["random"].append(sum(s.mer(set(p[:k]), q) for p in perms) / len(perms))
            oracle_best = {u for u in s.ids if gain[u] > 0}
            r["oracle_best"] = {"frac": len(oracle_best) / len(s.ids), "mer": s.mer(oracle_best, q)}
            r["curve"] = c
            if q == PRIMARY:
                curves[n] = c
            tag = "mlx4" if "mlx4" in q else "int8"
            engines = []
            for f in KEY:
                for e, routed in ((f"route-{tag}-rank{f}", by_rank(s, sc, f)),
                                  (f"route-{tag}-thr{f}", {u for u in s.ids if sc[u] >= thr[f]}),
                                  (f"route-{tag}-random{f}", set(fixed[:round(len(s.ids) * f / 100)]))):
                    s.write(e, routed, q)
                    engines.append((e, s.mer(routed, q), len(routed)))
            s.write(f"route-{tag}-oracle", oracle_best, q)
            engines.append((f"route-{tag}-oracle", s.mer(oracle_best, q), len(oracle_best)))
            r["scored"] = {}
            # fail fast: SenseVoice -> Qwen checks the per-sentence label behind AUROC and the oracle
            summ = out / f"vs_sv_{tag}"
            SC.score(s.d, summ, SV, [q])
            dq = json.loads((summ / f"{n}__{q}.json").read_text())
            assert abs(dq["mer_s2twp_filler"] - r["mer_qwen"]) < 1e-9, (n, q, dq["mer_s2twp_filler"], r["mer_qwen"])
            assert (dq["improved_count"], dq["regressed_count"]) == (r["qwen_better"], r["sv_better"]), (n, q)
            den = r["mer_sv"] - r["mer_qwen"]
            r["gain_kept"] = {k: [None if den <= 0 else (r["mer_sv"] - m) / den for m in c[k]]
                              for k in ("rule_rank", "rule_thr", "oracle", "random")}
            for champ, sub in ((SV, "vs_sv"), (q, "vs_qwen")):
                summ = out / f"{sub}_{tag}"
                names = [e for e, *_ in engines]
                SC.score(s.d, summ, champ, names)
                for e in names:
                    d = json.loads((summ / f"{n}__{e}.json").read_text())
                    r["scored"].setdefault(e, {})[sub] = {k: d[k] for k in (
                        "mer_s2twp_filler", "delta_mer", "delta_ci95", "p_candidate_better", "improved_count",
                        "tied_count", "regressed_count", "git_commit", "git_dirty", "hw_model", "rtf")}
            r["scored"][q] = {"vs_sv": {k: dq[k] for k in (
                "mer_s2twp_filler", "delta_mer", "delta_ci95", "p_candidate_better", "improved_count",
                "tied_count", "regressed_count", "git_commit", "git_dirty", "hw_model", "rtf")}}
            for e, m, k in engines + [(q, r["mer_qwen"], len(s.ids))]:
                r["scored"][e]["py_mer"] = m
                r["scored"][e]["routed"] = k
                tm = r["scored"][e]["vs_sv"]["mer_s2twp_filler"]
                assert abs(tm - m) < 1e-9, (n, e, tm, m)
    res["port_check"] = "every scored engine: Python MER == taipo-asr mer_s2twp_filler within 1e-9"
    svg(curves, out / "curve.svg")
    (out / "routing.json").write_text(json.dumps(res, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    for n in [TUNE, *REPORT]:
        for q in QWEN:
            r = res["sets"][n]["q"][q]
            au = " ".join(f"{f}={a:.3f}" if a is not None else f"{f}=na" for f, a in r["auroc"].items())
            print(f"{n} {q}: n={len(sets[n].ids)} qwen_better={r['qwen_better']} sv_better={r['sv_better']} "
                  f"mer sv={r['mer_sv'] * 100:.2f} qwen={r['mer_qwen'] * 100:.2f} | {au}")


if __name__ == "__main__":
    main()
