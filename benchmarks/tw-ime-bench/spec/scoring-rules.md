# TW-IME-Bench v0.1 Scoring Rules & Statistical Tests

All official TW-IME-Bench scorers MUST emit every tier simultaneously and stamp the report header with a deterministic scorer signature:

```text
scorer_sig = <scorer_ver>:<char_table_sha8>:<word_table_sha8>
```

where `<char_table_sha8>` and `<word_table_sha8>` are the first 8 lowercase hex characters of the SHA-256 digests of `tables/tw_moe_variants_char.tsv` and `tables/tw_moe_variants_word.tsv`.

---

## 1. Whole-Sentence Match Tiers

### Tier 1A: `strict_raw`
- Apply Unicode **NFC** normalization (NEVER NFKC, so full-width punctuation is never folded into half-width ASCII).
- Strip leading and trailing line endings (`\r`, `\n`).
- Compare exact character-for-character equality, including case and every space (including CJK/ASCII boundary spaces).
- Primary use: layout and spacing fidelity (especially D2 multi-word English spacing and D3 tone-space/digit transitions).

### Tier 1B: `strict_norm` (Primary Cross-Engine Headline Metric)
Aligned with Taipo `Key2TextScoring.strictNormalize`:
1. Apply Unicode **NFC** (never NFKC) and trim leading/trailing whitespace.
2. Collapse consecutive Unicode whitespace runs into a single ASCII space (`U+0020`).
3. Keep an ASCII space **if and only if** both adjacent characters are ASCII (`ord(ch) <= 0x7F`). Spaces adjacent to any non-ASCII character (such as CJK) are removed.
   - Example: `"這個 tricky"` and `"這個tricky"` normalize identically to `"這個tricky"`.
   - Example: `"rate limit"` preserves the space; `"ratelimit"` does **not** match `"rate limit"`.
4. Preserve ASCII case strictly (`strict_norm` is case-sensitive).

### Tier 2: `moe_lenient` (Taiwan Orthographic Variant Tolerance)
Built on top of `strict_norm`:
1. Apply `strict_norm(text, case_sensitive=True)` first.
2. Apply conservative word-level equivalences from `tables/tw_moe_variants_word.tsv` (longest-match first, e.g., `計劃→計畫`, `身份→身分`, `帳戶→帳號`, `登錄→登入`).
3. Apply conservative character-level equivalences from `tables/tw_moe_variants_char.tsv` (`orthographic` entries such as `臺→台`, `裏→裡`, `爲→為`, `着→著`, `佔→占`, `羣→群`, `綫→線`, `啓→啟`, `峯→峰`, `却→卻`, `纔→才`, `嚐→嘗`, `週→周`, `託→托`, `菸→煙`, `麪→麵`).
4. Apply `pronoun_uncontextualized` equivalences (`妳→你`, `她/牠/它→他`) **only when** the item has no explicit gender cue (`allow_pronoun_lenient = true`, default for uncontextualized single sentences without explicit gender lock).
5. Also accept any explicit `acceptable_variants` listed on the test item (normalized under the same `moe_lenient` rule).

---

## 2. Fine-Grained & Ranking Metrics

1. **`CharAcc` (`1 - CER`)**:
   - Computed on `strict_norm` strings via Levenshtein edit distance `d(ref, hyp)`:
   - `CER = d(ref, hyp) / max(1, len(ref))`
   - `CharAcc = max(0.0, 1.0 - CER)`
   - Corpus `CharAcc` is reported both as micro-averaged `max(0.0, 1.0 - sum(edits) / max(1, sum(len(ref))))` and macro-averaged across items.

2. **`EN_Intact` (`en_cs` & `en_ci`)**:
   - Token regex: `[A-Za-z0-9]+(?:[-._][A-Za-z0-9]+)*` (applied to Unicode NFC output).
   - Multiset (bag) exact matching against the item's `en_tokens` list: if `en_tokens` contains `["foo", "foo"]` and the output only contains one `"foo"`, only 1 of 2 is counted intact.
   - Reported both case-sensitive (`en_cs`, primary) and case-insensitive (`en_ci`).

3. **`Top-1` and `Top-4`**:
   - `Top-1`: candidate rank 1 matches the reference under the given tier.
   - `Top-4`: any of the top 4 returned candidates matches the reference under the given tier.
   - Track B closed-source GUI IMEs without candidate-list access report `N/A` for `Top-4`.

4. **`tone_digit_leak_rate` (D3 diagnostic)**:
   - Flags an output as having a tone-digit leak if either:
     - Any Zhuyin tone digit (`3`, `4`, `6`, `7`) appears in `got` more times than in `expected` as a stray digit outside expected alphanumeric tokens, OR
     - An expected Chinese syllable's raw DaChen ASCII key sequence (such as `m06` for 元) leaks verbatim into `got` when absent from `expected`.

5. **Paired D4 Guard (`same_slot_overwrite` vs `same_slot_en_guard`)**:
   - Every D4 report MUST display `same_slot_fix_rate` alongside `en_overtrigger_rate = 1.0 - same_slot_en_guard_en_intact` so aggressive overwrite heuristics cannot game D4 by corrupting English words like `rebase`, `rate`, `dead`, `cache`, `env`, `grep`.

6. **D5 Personalization Metrics**:
   - `one_shot_hit_rate`: fraction of `role == "one_shot_hit"` probes passing `strict_norm` after a single `teach` step.
   - `contamination_reg_rate`: strictly conditioned on controls where `baseline_probe` passed (`baseline_ok == True`). Only items that were **originally right** and became **wrong** in `anti_contamination_check` count as contamination regressions.
   - `forget_restore_rate`: fraction of `role == "forget_restore"` probes returning to the expected default after `forget`.

---

## 3. Paired Statistical Significance Tests

When comparing System B against baseline System A on the same `N` items:

1. **Exact Two-Sided McNemar Test**:
   - Let `b` = count of items where A is right and B is wrong (`broken`).
   - Let `c` = count of items where A is wrong and B is right (`fixed`).
   - Let `n = b + c`. If `n == 0`, `p = 1.0`.
   - Otherwise, exact two-sided binomial p-value under `H0: p = 0.5`:
     `p = min(1.0, 2.0 * sum_{i=0}^{min(b, c)} C(n, i) * 0.5^n)`.

2. **Exact 95% One-Sided Poisson Upper Bound on Broken Rate**:
   - For `k = b` broken items out of `N` total items, compute the exact 95% one-sided Poisson upper bound `lambda_upper` satisfying `P(Pois(lambda_upper) <= k) = 0.05`, and report `broken_rate_upper95 = lambda_upper / N`.
   - For `k = 0`, `lambda_upper = -ln(0.05) ≈ 2.995732`.

3. **Paired Bootstrap 95% Confidence Interval**:
   - Resample `(a_i, b_i)` pairs with replacement (`B = 2000`, fixed deterministic seed) to compute the 2.5th and 97.5th percentiles of `mean(B) - mean(A)`.
