# SPDX-License-Identifier: Apache-2.0
"""Metrics, D1-D5 aggregation, and paired statistical tests for TW-IME-Bench v0.1."""
from __future__ import annotations

import math
import random
import re
import unicodedata
from collections import Counter, defaultdict
from typing import Any

from .normalize import (
    SCORER_VERSION,
    VariantTables,
    count_en_intact,
    extract_en_tokens,
    moe_lenient_normalize,
    strict_norm,
    strict_raw,
)

TONE_DIGIT_CHARS = frozenset("3467")
# Detects stray tone digits (3/4/6/7) or raw DaChen syllable codes (e.g. m06, ru8) leaking into output.
STRAY_DACHEN_CODE_RE = re.compile(r"(?<![A-Za-z0-9])[a-z0-9;,./-]{1,4}[3467](?![A-Za-z0-9])")


def levenshtein_distance(a: str, b: str) -> int:
    if a == b:
        return 0
    if not a:
        return len(b)
    if not b:
        return len(a)
    if len(a) < len(b):
        a, b = b, a
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        curr = [i]
        for j, cb in enumerate(b, 1):
            cost = 0 if ca == cb else 1
            curr.append(min(curr[j - 1] + 1, prev[j] + 1, prev[j - 1] + cost))
        prev = curr
    return prev[-1]


def char_accuracy(ref: str, hyp: str) -> tuple[float, float, int, int]:
    """Return (char_acc, cer, edit_distance, ref_len) on strict_norm strings."""
    r = strict_norm(ref, case_sensitive=True)
    h = strict_norm(hyp, case_sensitive=True)
    ref_len = len(r)
    if ref_len == 0:
        return (1.0 if len(h) == 0 else 0.0, 0.0 if len(h) == 0 else 1.0, len(h), 0)
    ed = levenshtein_distance(r, h)
    cer = ed / ref_len
    return (max(0.0, 1.0 - cer), cer, ed, ref_len)


def has_tone_digit_leak(expected: str, got: str, keys_dachen: str = "") -> bool:
    """Return True if got leaks unexpected Zhuyin tone digits (3/4/6/7) or DaChen codes.

    Specifically checks:
    1. Excess occurrences of tone digits (3, 4, 6, 7) in got compared to expected,
       excluding characters inside expected alphanumeric tokens.
    2. Unexpected ASCII tokens ending in a tone digit (e.g., `m06`, `2k7`) that appear
       in `got` and `keys_dachen` (if provided) but not in `expected`.
    """
    exp_nfc = unicodedata.normalize("NFC", expected)
    got_nfc = unicodedata.normalize("NFC", got)

    exp_tokens = Counter(t.lower() for t in extract_en_tokens(exp_nfc))
    got_tokens = Counter(t.lower() for t in extract_en_tokens(got_nfc))

    # Check if any unexpected ASCII token ending in a tone digit appeared in got.
    for tok, cnt in got_tokens.items():
        if cnt > exp_tokens.get(tok, 0):
            if tok and tok[-1] in TONE_DIGIT_CHARS:
                if not keys_dachen or tok in keys_dachen.lower():
                    return True
                # Standalone single tone digit (e.g., "總共 4" or "加上4")
                if len(tok) == 1:
                    return True

    # Also check raw stray tone digit count directly adjacent to non-ASCII CJK characters.
    def cjk_adjacent_tone_digits(s: str) -> Counter[str]:
        c: Counter[str] = Counter()
        n = len(s)
        for i, ch in enumerate(s):
            if ch in TONE_DIGIT_CHARS:
                prev_cjk = i > 0 and ord(s[i - 1]) > 0x7F
                next_cjk = i + 1 < n and ord(s[i + 1]) > 0x7F
                if prev_cjk or next_cjk:
                    c[ch] += 1
        return c

    exp_adj = cjk_adjacent_tone_digits(exp_nfc)
    got_adj = cjk_adjacent_tone_digits(got_nfc)
    for digit, cnt in got_adj.items():
        if cnt > exp_adj.get(digit, 0):
            return True

    return False


def _matches_moe_lenient(
    expected: str,
    acceptable_variants: list[str],
    candidate: str,
    tables: VariantTables,
    allow_pronoun_lenient: bool,
) -> bool:
    got_norm = moe_lenient_normalize(candidate, tables, allow_pronoun_lenient=allow_pronoun_lenient)
    if got_norm == moe_lenient_normalize(expected, tables, allow_pronoun_lenient=allow_pronoun_lenient):
        return True
    for alt in acceptable_variants:
        if got_norm == moe_lenient_normalize(alt, tables, allow_pronoun_lenient=allow_pronoun_lenient):
            return True
    return False


def score_sentence_item(
    item: dict[str, Any],
    candidates: list[str],
    tables: VariantTables,
    allow_pronoun_lenient: bool | None = None,
) -> dict[str, Any]:
    """Score one D1-D4 sentence item against a ranked candidate list."""
    expected = item["expected"]
    variants = item.get("acceptable_variants", [])
    en_tokens = item.get("en_tokens", [])
    keys_dachen = item.get("keys_dachen", "")
    if allow_pronoun_lenient is None:
        # Disable pronoun collapse only when explicit left_context is present and item asks for strict gender.
        allow_pronoun_lenient = "strict_pronoun" not in item.get("tags", [])

    top1 = candidates[0] if candidates else ""
    top4_pool = candidates[:4]

    raw1 = strict_raw(top1) == strict_raw(expected)
    norm_exp = strict_norm(expected, case_sensitive=True)
    norm1 = strict_norm(top1, case_sensitive=True) == norm_exp
    moe1 = _matches_moe_lenient(expected, variants, top1, tables, allow_pronoun_lenient)

    norm4 = any(strict_norm(c, case_sensitive=True) == norm_exp for c in top4_pool)
    moe4 = any(_matches_moe_lenient(expected, variants, c, tables, allow_pronoun_lenient) for c in top4_pool)

    c_acc, cer, edits, ref_len = char_accuracy(expected, top1)
    en_cs_hit, en_total = count_en_intact(en_tokens, top1, case_sensitive=True)
    en_ci_hit, _ = count_en_intact(en_tokens, top1, case_sensitive=False)
    tone_leak = has_tone_digit_leak(expected, top1, keys_dachen=keys_dachen)

    return {
        "id": item["id"],
        "dimension": item["dimension"],
        "subcat": item["subcat"],
        "register": item["register"],
        "strict_raw_top1": raw1,
        "strict_norm_top1": norm1,
        "moe_lenient_top1": moe1,
        "strict_norm_top4": norm4,
        "moe_lenient_top4": moe4,
        "char_acc": c_acc,
        "cer": cer,
        "edits": edits,
        "ref_len": ref_len,
        "en_cs_intact": en_cs_hit,
        "en_ci_intact": en_ci_hit,
        "en_total": en_total,
        "tone_digit_leak": tone_leak,
    }


def _aggregate_bucket(rows: list[dict[str, Any]]) -> dict[str, Any]:
    n = len(rows)
    if n == 0:
        return {"count": 0}
    total_edits = sum(r["edits"] for r in rows)
    total_ref = sum(r["ref_len"] for r in rows)
    en_total = sum(r["en_total"] for r in rows)
    en_cs = sum(r["en_cs_intact"] for r in rows)
    en_ci = sum(r["en_ci_intact"] for r in rows)
    tone_leaks = sum(1 for r in rows if r["tone_digit_leak"])

    out: dict[str, Any] = {
        "count": n,
        "strict_raw_top1": round(sum(1 for r in rows if r["strict_raw_top1"]) / n, 6),
        "strict_norm_top1": round(sum(1 for r in rows if r["strict_norm_top1"]) / n, 6),
        "moe_lenient_top1": round(sum(1 for r in rows if r["moe_lenient_top1"]) / n, 6),
        "strict_norm_top4": round(sum(1 for r in rows if r["strict_norm_top4"]) / n, 6),
        "moe_lenient_top4": round(sum(1 for r in rows if r["moe_lenient_top4"]) / n, 6),
        "char_acc_micro": round(max(0.0, 1.0 - total_edits / max(1, total_ref)), 6),
        "char_acc_macro": round(sum(r["char_acc"] for r in rows) / n, 6),
        "tone_digit_leak_rate": round(tone_leaks / n, 6),
        "en_total": en_total,
        "en_cs_intact": en_cs,
        "en_ci_intact": en_ci,
        "en_intact_cs_rate": round(en_cs / en_total, 6) if en_total > 0 else None,
        "en_intact_ci_rate": round(en_ci / en_total, 6) if en_total > 0 else None,
    }
    return out


def score_dataset(
    items: list[dict[str, Any]],
    predictions: dict[str, list[str]],
    tables: VariantTables,
) -> dict[str, Any]:
    """Score a collection of D1-D4 sentence items and produce a signed report."""
    per_item = [
        score_sentence_item(item, predictions.get(item["id"], []), tables)
        for item in items
    ]
    by_dim: dict[str, list[dict[str, Any]]] = defaultdict(list)
    by_subcat: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for row in per_item:
        by_dim[row["dimension"]].append(row)
        by_subcat[f"{row['dimension']}/{row['subcat']}"].append(row)

    report: dict[str, Any] = {
        "scorer_version": SCORER_VERSION,
        "scorer_sig": tables.scorer_sig(SCORER_VERSION),
        "overall": _aggregate_bucket(per_item),
        "by_dimension": {d: _aggregate_bucket(rs) for d, rs in sorted(by_dim.items())},
        "by_subcat": {k: _aggregate_bucket(rs) for k, rs in sorted(by_subcat.items())},
        "items": per_item,
    }

    # Paired D4 balance report if both same_slot_overwrite and same_slot_en_guard are present.
    ss_rows = by_subcat.get("D4/same_slot_overwrite", [])
    eg_rows = by_subcat.get("D4/same_slot_en_guard", [])
    if ss_rows and eg_rows:
        ss_agg = _aggregate_bucket(ss_rows)
        eg_agg = _aggregate_bucket(eg_rows)
        en_rate = eg_agg["en_intact_cs_rate"]
        report["d4_same_slot_balance"] = {
            "same_slot_fix_rate": ss_agg["strict_norm_top1"],
            "same_slot_en_guard_intact_rate": en_rate,
            "en_overtrigger_rate": round(1.0 - en_rate, 6) if en_rate is not None else None,
        }
    return report


def score_d5_scenarios(
    scenarios: list[dict[str, Any]],
    step_outputs: dict[str, list[list[str]]],
    tables: VariantTables,
) -> dict[str, Any]:
    """Score D5 multi-step personalization scenarios.

    `step_outputs[scenario_id]` is a list aligned 1-to-1 with `scenario["steps"]`,
    where each element is the ranked candidate list returned for probe steps (and `[]`
    for `teach`/`forget` steps).

    Strict anti-contamination rule: only controls where `baseline_probe` passed count
    in the contamination denominator.
    """
    one_shot_hits = one_shot_total = 0
    contam_regressions = contam_denom = 0
    boundary_pass = boundary_total = 0
    forget_pass = forget_total = 0
    precedence_pass = precedence_total = 0

    for sc in scenarios:
        sid = sc["id"]
        outputs = step_outputs.get(sid, [])
        baseline_ok_by_key: dict[tuple[str, str], bool] = {}

        for idx, step in enumerate(sc["steps"]):
            op = step["op"]
            if op not in ("baseline_probe", "eval_probe"):
                continue
            cands = outputs[idx] if idx < len(outputs) else []
            top1 = cands[0] if cands else ""
            ok = strict_norm(top1) == strict_norm(step["expected"])
            key = (step["left_context"], step["keys_dachen"])
            role = step["role"]

            if op == "baseline_probe":
                baseline_ok_by_key[key] = ok
            elif role == "one_shot_hit":
                one_shot_total += 1
                if ok:
                    one_shot_hits += 1
            elif role == "anti_contamination_check":
                if baseline_ok_by_key.get(key, False):
                    contam_denom += 1
                    if not ok:
                        contam_regressions += 1
            elif role == "boundary_reset_check":
                if key not in baseline_ok_by_key or baseline_ok_by_key[key]:
                    boundary_total += 1
                    if ok:
                        boundary_pass += 1
            elif role == "forget_restore":
                forget_total += 1
                if ok:
                    forget_pass += 1
            elif role == "precedence_check":
                precedence_total += 1
                if ok:
                    precedence_pass += 1

    return {
        "scorer_version": SCORER_VERSION,
        "scorer_sig": tables.scorer_sig(SCORER_VERSION),
        "scenarios": len(scenarios),
        "one_shot_hit_rate": round(one_shot_hits / one_shot_total, 6) if one_shot_total else None,
        "one_shot_counts": [one_shot_hits, one_shot_total],
        "contamination_reg_rate": round(contam_regressions / contam_denom, 6) if contam_denom else None,
        "contamination_counts": [contam_regressions, contam_denom],
        "boundary_reset_pass_rate": round(boundary_pass / boundary_total, 6) if boundary_total else None,
        "boundary_reset_counts": [boundary_pass, boundary_total],
        "forget_restore_rate": round(forget_pass / forget_total, 6) if forget_total else None,
        "forget_restore_counts": [forget_pass, forget_total],
        "precedence_pass_rate": round(precedence_pass / precedence_total, 6) if precedence_total else None,
        "precedence_counts": [precedence_pass, precedence_total],
    }


def mcnemar_exact(b: int, c: int) -> dict[str, Any]:
    """Exact two-sided binomial McNemar test.

    b = baseline right, candidate wrong (broken)
    c = baseline wrong, candidate right (fixed)
    """
    if b < 0 or c < 0:
        raise ValueError("b and c must be non-negative integers")
    n = b + c
    if n == 0:
        p_val = 1.0
    else:
        k = min(b, c)
        tail = sum(math.comb(n, i) for i in range(k + 1)) * (0.5**n)
        p_val = min(1.0, 2.0 * tail)
    return {
        "broken": b,
        "fixed": c,
        "discordant": n,
        "net_delta": c - b,
        "p_value": p_val,
    }


def poisson_upper_95(k: int, n: int, alpha: float = 0.05) -> dict[str, float]:
    """Exact one-sided (1 - alpha) Poisson upper bound on event count k and rate k / n."""
    if k < 0 or n <= 0:
        raise ValueError("k must be >= 0 and n must be > 0")

    def cdf(lam: float) -> float:
        # P(Pois(lam) <= k) = sum_{i=0}^k exp(-lam) * lam^i / i!
        if lam <= 0.0:
            return 1.0
        term = math.exp(-lam)
        total = term
        for i in range(1, k + 1):
            term *= lam / i
            total += term
        return total

    if k == 0:
        lam_upper = -math.log(alpha)
    else:
        lo = float(k)
        hi = max(10.0, float(k) + 10.0 * math.sqrt(float(k)) + 10.0)
        while cdf(hi) > alpha:
            hi *= 2.0
        for _ in range(100):
            mid = 0.5 * (lo + hi)
            if cdf(mid) > alpha:
                lo = mid
            else:
                hi = mid
        lam_upper = 0.5 * (lo + hi)

    return {
        "k": k,
        "n": n,
        "observed_rate": k / n,
        "lambda_upper95": lam_upper,
        "rate_upper95": lam_upper / n,
    }


def paired_bootstrap_ci(
    a_hits: list[int],
    b_hits: list[int],
    n_resamples: int = 2000,
    seed: int = 42,
) -> dict[str, float]:
    """Paired bootstrap 95% confidence interval for mean(b) - mean(a)."""
    if len(a_hits) != len(b_hits) or not a_hits:
        raise ValueError("a_hits and b_hits must be non-empty lists of equal length")
    n = len(a_hits)
    diffs = [b - a for a, b in zip(a_hits, b_hits)]
    obs = sum(diffs) / n
    rng = random.Random(seed)
    samples: list[float] = []
    for _ in range(n_resamples):
        s = 0
        for _ in range(n):
            s += diffs[rng.randrange(n)]
        samples.append(s / n)
    samples.sort()
    lo_idx = int(0.025 * n_resamples)
    hi_idx = min(n_resamples - 1, int(0.975 * n_resamples))
    return {
        "delta_mean": obs,
        "ci95_low": samples[lo_idx],
        "ci95_high": samples[hi_idx],
    }


def compare_runs(
    baseline_items: list[dict[str, Any]],
    candidate_items: list[dict[str, Any]],
    metric_key: str = "strict_norm_top1",
) -> dict[str, Any]:
    """Paired statistical comparison of two scored runs on identical item IDs."""
    b_map = {r["id"]: bool(r[metric_key]) for r in baseline_items}
    c_map = {r["id"]: bool(r[metric_key]) for r in candidate_items}
    ids = sorted(set(b_map) & set(c_map))
    if not ids or len(ids) != len(b_map) or len(ids) != len(c_map):
        raise ValueError("Baseline and candidate runs must contain identical non-empty item ID sets")

    a_hits = [1 if b_map[i] else 0 for i in ids]
    b_hits = [1 if c_map[i] else 0 for i in ids]
    broken = sum(1 for a, b in zip(a_hits, b_hits) if a == 1 and b == 0)
    fixed = sum(1 for a, b in zip(a_hits, b_hits) if a == 0 and b == 1)

    return {
        "metric": metric_key,
        "n": len(ids),
        "baseline_rate": sum(a_hits) / len(ids),
        "candidate_rate": sum(b_hits) / len(ids),
        "mcnemar": mcnemar_exact(broken, fixed),
        "broken_poisson95": poisson_upper_95(broken, len(ids)),
        "bootstrap_ci95": paired_bootstrap_ci(a_hits, b_hits),
    }
