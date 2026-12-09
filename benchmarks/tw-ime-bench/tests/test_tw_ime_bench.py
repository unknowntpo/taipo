# SPDX-License-Identifier: Apache-2.0
"""Fast lightweight unit tests (positive & negative controls) for TW-IME-Bench v0.1."""
from __future__ import annotations

import json
import math
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parent.parent
if str(BENCH_DIR) not in sys.path:
    sys.path.insert(0, str(BENCH_DIR))

from adapters.cli_taipo import (  # noqa: E402
    DEFAULT_CLEAN_USER_DICT,
    MockTaipoAdapter,
    TaipoKey2TextAdapter,
    TaipoRuleCLIAdapter,
    validate_clean_user_dict,
)
from scorer.leak_check import check_corpus_leakage, main as leak_check_main  # noqa: E402
from scorer.metrics import (  # noqa: E402
    char_accuracy,
    compare_runs,
    has_tone_digit_leak,
    mcnemar_exact,
    paired_bootstrap_ci,
    poisson_upper_95,
    score_d5_scenarios,
    score_dataset,
    score_sentence_item,
)
from scorer.normalize import (  # noqa: E402
    count_en_intact,
    load_variant_tables,
    moe_lenient_normalize,
    strict_norm,
    strict_raw,
)
from scorer.validate import (  # noqa: E402
    validate_benchmark,
    validate_d5_scenario,
    validate_leakage_hashes_file,
    validate_sentence_item,
)


class TestValidation(unittest.TestCase):
    def test_real_v01_benchmark_passes_and_meets_counts(self) -> None:
        ok, errors, summary = validate_benchmark(BENCH_DIR)
        self.assertTrue(ok, f"Validation failed with errors: {errors}")
        self.assertEqual(summary["error_count"], 0)
        self.assertGreaterEqual(summary["files"]["public_dev/d1_pure_zh_seed.jsonl"], 80)
        self.assertGreaterEqual(summary["files"]["public_dev/d2_code_switch_dev.jsonl"], 55)
        self.assertGreaterEqual(summary["files"]["public_dev/d3_tone_space_digits_collide.jsonl"], 30)
        self.assertGreaterEqual(summary["files"]["public_dev/d4_muscle_memory_6axis.jsonl"], 70)
        self.assertGreaterEqual(summary["files"]["public_dev/d5_personalization_scenarios.jsonl"], 15)

    def test_negative_controls_schema_validation(self) -> None:
        valid_item = {
            "schema_version": "0.1",
            "id": "twime-v0.1-d2-9999",
            "split": "public_dev",
            "dimension": "D2",
            "subcat": "short_en_ext",
            "register": "technical",
            "left_context": "",
            "keys_dachen": "5k4ek7md",
            "keys_dachen_trailing_space": "5k4ek7md ",
            "bopomofo_syllables": None,
            "expected": "這個 md",
            "acceptable_variants": [],
            "en_tokens": ["md"],
            "tags": ["test"],
            "provenance": "original_cc0_2026_12",
            "license": "CC0-1.0",
            "notes": "",
        }
        self.assertEqual(validate_sentence_item(valid_item, "ok"), [])

        # Missing required field must fail
        missing = dict(valid_item)
        del missing["keys_dachen"]
        self.assertTrue(validate_sentence_item(missing, "missing"))

        # Wrong license (non-CC0) must fail
        bad_lic = dict(valid_item, license="CC-BY-SA-4.0")
        self.assertTrue(validate_sentence_item(bad_lic, "bad_lic"))

        # en_tokens not present in expected must fail
        bad_en = dict(valid_item, en_tokens=["missing_token"])
        self.assertTrue(validate_sentence_item(bad_en, "bad_en"))

        # Invalid D5 step missing target_text must fail
        bad_d5 = {
            "schema_version": "0.1",
            "id": "twime-v0.1-d5-9999",
            "split": "public_dev",
            "dimension": "D5",
            "subcat": "single_forget",
            "license": "CC0-1.0",
            "provenance": "original_cc0_2026_12",
            "notes": "",
            "steps": [
                {"op": "teach", "left_context": "買飯", "keys_dachen": "wj06"},
                {"op": "eval_probe", "left_context": "買飯", "keys_dachen": "wj06", "expected": "糰", "role": "one_shot_hit"},
            ],
        }
        self.assertTrue(validate_d5_scenario(bad_d5, "bad_d5"))

    def test_negative_controls_leakage_hashes_raw_text_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "bad_hashes.json"
            # contains_raw_text=True must fail
            p.write_text(
                json.dumps({
                    "contains_raw_text": True,
                    "hash_algorithm": "sha256",
                    "license": "CC0-1.0",
                    "counts": {"exact_nfc_sha256": 1, "zh_skeleton_sha256": 1, "window10_sha256": 1},
                    "exact_nfc_sha256": ["a" * 64],
                    "zh_skeleton_sha256": ["b" * 64],
                    "window10_sha256": ["c" * 64],
                }),
                encoding="utf-8",
            )
            self.assertTrue(validate_leakage_hashes_file(p))

            # Raw CJK text embedded in hashes file must fail even if contains_raw_text=False
            p.write_text(
                json.dumps({
                    "contains_raw_text": False,
                    "hash_algorithm": "sha256",
                    "license": "CC0-1.0",
                    "note": "這是外洩的原文",
                    "counts": {"exact_nfc_sha256": 1, "zh_skeleton_sha256": 1, "window10_sha256": 1},
                    "exact_nfc_sha256": ["a" * 64],
                    "zh_skeleton_sha256": ["b" * 64],
                    "window10_sha256": ["c" * 64],
                }, ensure_ascii=False),
                encoding="utf-8",
            )
            errs = validate_leakage_hashes_file(p)
            self.assertTrue(any("non-ASCII" in e for e in errs))


class TestNormalizationAndVariants(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tables = load_variant_tables()

    def test_strict_raw_vs_strict_norm(self) -> None:
        # NFC only: full-width punctuation must NOT fold to half-width
        self.assertNotEqual(strict_raw("你好，世界"), strict_raw("你好,世界"))
        self.assertNotEqual(strict_norm("你好，世界"), strict_norm("你好,世界"))

        # CJK-boundary space ignored in strict_norm, preserved in strict_raw
        self.assertNotEqual(strict_raw("這個 tricky"), strict_raw("這個tricky"))
        self.assertEqual(strict_norm("這個 tricky"), strict_norm("這個tricky"))

        # Inter-ASCII space MUST be preserved in strict_norm
        self.assertNotEqual(strict_norm("rate limit"), strict_norm("ratelimit"))
        self.assertEqual(strict_norm("rate   limit"), strict_norm("rate limit"))

        # Case sensitivity enforced by default
        self.assertNotEqual(strict_norm("Swift"), strict_norm("swift"))
        self.assertEqual(strict_norm("Swift", case_sensitive=False), strict_norm("swift", case_sensitive=False))

    def test_moe_lenient_char_and_word_variants(self) -> None:
        pairs = [
            ("臺北捷運", "台北捷運"),
            ("妳覺得這個方案", "你覺得這個方案"),
            ("她在會議室", "他在會議室"),
            ("牠很可愛", "它很可愛"),
            ("程式碼裏面", "程式碼裡面"),
            ("爲了確保品質", "為了確保品質"),
            ("這個計劃很完整", "這個計畫很完整"),
            ("確認身份資料", "確認身分資料"),
            ("重新登錄帳戶", "重新登入帳號"),
        ]
        for a, b in pairs:
            self.assertEqual(
                moe_lenient_normalize(a, self.tables),
                moe_lenient_normalize(b, self.tables),
                f"Expected moe_lenient match for {a!r} vs {b!r}",
            )

        # Negative control 1: pronoun collapse disabled when allow_pronoun_lenient=False
        self.assertNotEqual(
            moe_lenient_normalize("她在開會", self.tables, allow_pronoun_lenient=False),
            moe_lenient_normalize("他在開會", self.tables, allow_pronoun_lenient=False),
        )
        # Negative control 2: semantic homophones must NEVER collapse
        self.assertNotEqual(
            moe_lenient_normalize("我已經寄出信件", self.tables),
            moe_lenient_normalize("我已經祭出信件", self.tables),
        )

    def test_scorer_sig_changes_when_table_changes(self) -> None:
        sig1 = self.tables.scorer_sig()
        parts = sig1.split(":")
        self.assertEqual(len(parts), 3)
        self.assertEqual(len(parts[1]), 8)
        self.assertEqual(len(parts[2]), 8)

        with tempfile.TemporaryDirectory() as td:
            cpath = Path(td) / "char.tsv"
            wpath = Path(td) / "word.tsv"
            cpath.write_text("variant\tcanonical\tcategory\tnote\n臺\t台\torthographic\ttest\n", encoding="utf-8")
            wpath.write_text("variant\tcanonical\tnote\n計劃\t計畫\ttest\n", encoding="utf-8")
            t_custom = load_variant_tables(cpath, wpath)
            self.assertNotEqual(t_custom.scorer_sig(), sig1)


class TestMetricsAndStatistics(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tables = load_variant_tables()

    def test_en_intact_multiset_controls(self) -> None:
        # Multiset duplicate control: two expected "foo", only one present -> 1/2
        self.assertEqual(count_en_intact(["foo", "foo"], "foo bar", case_sensitive=True), (1, 2))
        self.assertEqual(count_en_intact(["foo", "foo"], "foo and foo", case_sensitive=True), (2, 2))
        # Case-sensitive vs case-insensitive
        self.assertEqual(count_en_intact(["HTTP", "404", "mp3"], "http 404 mp3", case_sensitive=True), (2, 3))
        self.assertEqual(count_en_intact(["HTTP", "404", "mp3"], "http 404 mp3", case_sensitive=False), (3, 3))
        # Joined technical tokens
        self.assertEqual(
            count_en_intact(["foo_bar", "dry-run", "notes.md"], "改成 foo_bar 加上 --dry-run 看 notes.md", case_sensitive=True),
            (3, 3),
        )

    def test_char_accuracy_and_tone_digit_leak(self) -> None:
        acc, cer, ed, ref_len = char_accuracy("這件事情我需要再確認", "這件事情我需要再確認")
        self.assertEqual((acc, cer, ed, ref_len), (1.0, 0.0, 0, 10))
        acc2, cer2, ed2, _ = char_accuracy("這件事情我需要再確認", "這件事情我需要再確錯")
        self.assertAlmostEqual(acc2, 0.9, places=6)
        self.assertAlmostEqual(cer2, 0.1, places=6)
        self.assertEqual(ed2, 1)

        # Positive leak detections (real 2026-12-09 bug patterns)
        self.assertTrue(has_tone_digit_leak("加上 rate limit", "加上4 rate limit", "ru8 g;4 rate limit"))
        self.assertTrue(has_tone_digit_leak("總共 100 元", "總共 100 m06", "yj/3ej/4 100 m06"))
        self.assertTrue(has_tone_digit_leak("解決完 conflict", "解決完6 conflict", "ru,3rm,6j06 conflict"))
        # Negative controls (legitimate digits must NOT trigger leak)
        self.assertFalse(has_tone_digit_leak("總共 100 元", "總共 100 元", "yj/3ej/4 100 m06"))
        self.assertFalse(has_tone_digit_leak("遇到 404 錯誤", "遇到 404 錯誤", "m42l4 404 hji4j4"))
        self.assertFalse(has_tone_digit_leak("這個 mp3 player 很好用", "這個 mp3 player 很好用", "5k4ek7 mp3 player cp3cl3m/4"))

    def test_mcnemar_poisson_and_bootstrap_math(self) -> None:
        # Exact McNemar analytical checks
        self.assertEqual(mcnemar_exact(0, 0)["p_value"], 1.0)
        self.assertAlmostEqual(mcnemar_exact(0, 6)["p_value"], 2.0 * (0.5**6), places=12)
        self.assertAlmostEqual(mcnemar_exact(6, 0)["p_value"], 2.0 * (0.5**6), places=12)
        # b=1, c=9 -> n=10, 2 * (C(10,0) + C(10,1)) / 1024 = 22/1024
        self.assertAlmostEqual(mcnemar_exact(1, 9)["p_value"], 22.0 / 1024.0, places=12)

        # Exact 95% Poisson upper bound for k=0 is -ln(0.05) ~= 2.99573227
        p0 = poisson_upper_95(0, 100)
        self.assertAlmostEqual(p0["lambda_upper95"], -math.log(0.05), places=9)
        self.assertAlmostEqual(p0["rate_upper95"], -math.log(0.05) / 100.0, places=9)
        # For k=2, exact 95% upper bound is ~6.2957936
        p2 = poisson_upper_95(2, 100)
        self.assertAlmostEqual(p2["lambda_upper95"], 6.2957936, places=5)

        # Paired bootstrap CI
        ci = paired_bootstrap_ci([0, 0, 0, 0, 1, 1, 0, 0, 0, 0], [1, 1, 1, 1, 1, 1, 1, 1, 0, 0])
        self.assertGreater(ci["delta_mean"], 0.0)
        self.assertGreater(ci["ci95_low"], 0.0)
        self.assertLessEqual(ci["ci95_low"], ci["delta_mean"])
        self.assertLessEqual(ci["delta_mean"], ci["ci95_high"])

    def test_score_dataset_and_paired_d4_balance(self) -> None:
        items = [
            {
                "id": "twime-v0.1-d4-0031",
                "dimension": "D4",
                "subcat": "same_slot_overwrite",
                "register": "diagnostic",
                "keys_dachen": "vu04y.94",
                "expected": "現在",
                "acceptable_variants": [],
                "en_tokens": [],
                "tags": [],
            },
            {
                "id": "twime-v0.1-d4-0061",
                "dimension": "D4",
                "subcat": "same_slot_en_guard",
                "register": "technical",
                "keys_dachen": "vu0 183zp 5 rebase 2l4yjo4vup rup42j4",
                "expected": "先把分支 rebase 到最新進度",
                "acceptable_variants": [],
                "en_tokens": ["rebase"],
                "tags": [],
            },
        ]
        preds_a = {
            "twime-v0.1-d4-0031": ["現走愛", "現在"],
            "twime-v0.1-d4-0061": ["先把分支 rebase 到最新進度"],
        }
        preds_b = {
            "twime-v0.1-d4-0031": ["現在"],
            "twime-v0.1-d4-0061": ["先把分支 rebase 到最新進度"],
        }
        rep_a = score_dataset(items, preds_a, self.tables)
        rep_b = score_dataset(items, preds_b, self.tables)
        self.assertEqual(rep_a["overall"]["strict_norm_top1"], 0.5)
        self.assertEqual(rep_a["overall"]["strict_norm_top4"], 1.0)
        self.assertEqual(rep_b["d4_same_slot_balance"]["same_slot_fix_rate"], 1.0)
        self.assertEqual(rep_b["d4_same_slot_balance"]["en_overtrigger_rate"], 0.0)
        cmp_res = compare_runs(rep_a["items"], rep_b["items"])
        self.assertEqual(cmp_res["mcnemar"]["fixed"], 1)
        self.assertEqual(cmp_res["mcnemar"]["broken"], 0)


class TestLeakageFirewall(unittest.TestCase):
    HASHES_PATH = BENCH_DIR / "datasets" / "hashes" / "leakage_hashes_v0.1.json"

    def test_clean_corpus_passes_and_planted_leaks_caught(self) -> None:
        # Read one real sentence from public_dev to plant in temporary test corpora.
        d1_first = json.loads(
            (BENCH_DIR / "datasets" / "v0.1" / "public_dev" / "d1_pure_zh_seed.jsonl")
            .read_text(encoding="utf-8")
            .splitlines()[0]
        )["expected"]

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)

            # 1. Positive control: 100% clean unrelated corpus -> CLEAN, exit 0
            clean_corpus = td_path / "clean.jsonl"
            clean_corpus.write_text(
                "\n".join([
                    json.dumps({"text": "清晨微風拂過山谷裡的古老松樹林"}, ensure_ascii=False),
                    json.dumps({"text": "天文望遠鏡捕捉到遙遠星雲的微弱光點"}, ensure_ascii=False),
                ]) + "\n",
                encoding="utf-8",
            )
            rep_clean = check_corpus_leakage(clean_corpus, self.HASHES_PATH)
            self.assertEqual(rep_clean["status"], "CLEAN")
            self.assertEqual(rep_clean["hit_lines"], 0)
            self.assertEqual(leak_check_main(["check-leak", "--corpus", str(clean_corpus), "--hashes", str(self.HASHES_PATH)]), 0)

            # 2. Negative control A: exact planted hit -> LEAK_FOUND, exit 1
            exact_corpus = td_path / "exact_leak.jsonl"
            exact_corpus.write_text(json.dumps({"text": d1_first}, ensure_ascii=False) + "\n", encoding="utf-8")
            rep_exact = check_corpus_leakage(exact_corpus, self.HASHES_PATH)
            self.assertEqual(rep_exact["status"], "LEAK_FOUND")
            self.assertEqual(rep_exact["hits_by_layer"]["exact_nfc_sha256"], 1)
            self.assertEqual(leak_check_main(["check-leak", "--corpus", str(exact_corpus), "--hashes", str(self.HASHES_PATH)]), 1)

            # 3. Negative control B: punctuation-mutated skeleton bypass attempt -> caught by zh_skeleton_sha256
            punct_corpus = td_path / "punct_leak.txt"
            mutated = d1_first[:4] + "，" + d1_first[4:] + "！"
            punct_corpus.write_text(mutated + "\n", encoding="utf-8")
            rep_punct = check_corpus_leakage(punct_corpus, self.HASHES_PATH)
            self.assertEqual(rep_punct["status"], "LEAK_FOUND")
            self.assertEqual(rep_punct["hits_by_layer"]["zh_skeleton_sha256"], 1)

            # 4. Negative control C: 10-char substring embedded inside long paragraph -> caught by window10_sha256
            win_corpus = td_path / "window_leak.tsv"
            embedded = f"前面一段完全無關的文字用來偽裝，{d1_first[:10]}，後面再接上另一段長句子。"
            win_corpus.write_text(f"id_1\t{embedded}\n", encoding="utf-8")
            rep_win = check_corpus_leakage(win_corpus, self.HASHES_PATH, tsv_col=1)
            self.assertEqual(rep_win["status"], "LEAK_FOUND")
            self.assertGreaterEqual(rep_win["hits_by_layer"]["window10_sha256"], 1)

            # 5. Output report must NEVER leak raw benchmark text
            serialized = json.dumps(rep_exact, ensure_ascii=True)
            self.assertFalse(rep_exact["contains_raw_text"])
            self.assertNotIn(d1_first, serialized)


class TestTrackAAdapterAndD5(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tables = load_variant_tables()

    def test_isolation_guard_and_command_builders(self) -> None:
        # Must reject personal user.json paths under clean_no_user_dict
        with self.assertRaises(ValueError):
            validate_clean_user_dict("~/Library/Application Support/Taipo/user.json", "clean_no_user_dict")
        self.assertEqual(
            validate_clean_user_dict(DEFAULT_CLEAN_USER_DICT, "clean_no_user_dict"),
            DEFAULT_CLEAN_USER_DICT,
        )

        # TaipoRuleCLIAdapter MUST include --user-dict /tmp/nonexistent-taipo-dict.json
        rule = TaipoRuleCLIAdapter(binary="taipo")
        cmd = rule.build_command("5k4ek7")
        self.assertIn("--user-dict", cmd)
        self.assertIn(DEFAULT_CLEAN_USER_DICT, cmd)

        # TaipoKey2TextAdapter sets TAIPO_USER_DICT env and builds valid convert argv
        k2t = TaipoKey2TextAdapter(binary="taipo-key2text", model_dir="/tmp/fake-model")
        k2t_cmd = k2t.build_command("5k4ek7", top_k=4)
        self.assertEqual(k2t_cmd[:4], ["taipo-key2text", "convert", "/tmp/fake-model", "5k4ek7"])
        self.assertEqual(k2t.build_env()["TAIPO_USER_DICT"], DEFAULT_CLEAN_USER_DICT)

        # Output parsing check
        parsed = TaipoKey2TextAdapter.parse_convert_output("#1\t-0.1200\t這個\n#2\t-1.4000\t這歌\n", top_k=4)
        self.assertEqual(parsed, ["這個", "這歌"])

    def test_mock_adapter_subprocess_jsonl_protocol(self) -> None:
        requests = [
            {"cmd": "init", "profile": "chat", "isolation": "clean_no_user_dict", "top_k": 4},
            {"cmd": "decode", "id": "probe-1", "keys": "wj06", "left_context": "買了一個飯", "top_k": 4},
            {"cmd": "learn", "left_context": "買了一個飯", "keys": "wj06", "target_text": "糰"},
            {"cmd": "decode", "id": "probe-2", "keys": "wj06", "left_context": "吃白飯", "top_k": 4},
            {"cmd": "decode", "id": "probe-3", "keys": "wj06", "left_context": "參加旅行", "top_k": 4},
            {"cmd": "forget", "left_context": "買了一個飯", "keys": "wj06", "target_text": "糰"},
            {"cmd": "decode", "id": "probe-4", "keys": "wj06", "left_context": "買了一個飯", "top_k": 4},
            {"cmd": "stats"},
        ]
        stdin_payload = "\n".join(json.dumps(r, ensure_ascii=False) for r in requests) + "\n"
        proc = subprocess.run(
            [sys.executable, str(BENCH_DIR / "adapters" / "cli_taipo.py"), "--mock"],
            input=stdin_payload,
            capture_output=True,
            text=True,
            check=True,
        )
        resps = [json.loads(ln) for ln in proc.stdout.splitlines() if ln.strip()]
        self.assertEqual(len(resps), len(requests))
        self.assertTrue(resps[0]["ok"])
        self.assertEqual(resps[0]["user_dict"], DEFAULT_CLEAN_USER_DICT)
        self.assertEqual(resps[1]["candidates"][0], "團")
        self.assertEqual(resps[3]["candidates"][0], "糰")  # 1-char suffix hit
        self.assertEqual(resps[4]["candidates"][0], "團")  # anti-contamination
        self.assertEqual(resps[6]["candidates"][0], "團")  # forget restore
        self.assertEqual(resps[7]["decoded_count"], 4)

    def test_d5_full_dataset_scoring_and_contamination_baseline_guard(self) -> None:
        d5_path = BENCH_DIR / "datasets" / "v0.1" / "public_dev" / "d5_personalization_scenarios.jsonl"
        scenarios = [json.loads(ln) for ln in d5_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
        adapter = MockTaipoAdapter()
        step_outputs: dict[str, list[list[str]]] = {}

        for sc in scenarios:
            adapter.cmd_init({"cmd": "init", "isolation": "clean_no_user_dict", "top_k": 4})
            outputs: list[list[str]] = []
            for st in sc["steps"]:
                op = st["op"]
                if op in ("baseline_probe", "eval_probe"):
                    resp = adapter.cmd_decode({"id": sc["id"], "keys": st["keys_dachen"], "left_context": st["left_context"], "top_k": 4})
                    outputs.append(resp["candidates"])
                elif op == "teach":
                    adapter.cmd_learn({"keys": st["keys_dachen"], "left_context": st["left_context"], "target_text": st["target_text"]})
                    outputs.append([])
                elif op == "forget":
                    adapter.cmd_forget({"keys": st["keys_dachen"], "left_context": st["left_context"], "target_text": st["target_text"]})
                    outputs.append([])
            step_outputs[sc["id"]] = outputs

        summary = score_d5_scenarios(scenarios, step_outputs, self.tables)
        self.assertEqual(summary["one_shot_hit_rate"], 1.0)
        self.assertEqual(summary["contamination_reg_rate"], 0.0)
        self.assertEqual(summary["boundary_reset_pass_rate"], 1.0)
        self.assertEqual(summary["forget_restore_rate"], 1.0)

        # Negative control: if baseline_probe was ALREADY wrong, anti_contamination_check must NOT enter denominator
        synthetic_sc = [{
            "id": "twime-v0.1-d5-9998",
            "steps": [
                {"op": "baseline_probe", "left_context": "參加旅行", "keys_dachen": "wj06", "expected": "團", "role": "anti_contamination_control"},
                {"op": "teach", "left_context": "買飯", "keys_dachen": "wj06", "target_text": "糰"},
                {"op": "eval_probe", "left_context": "參加旅行", "keys_dachen": "wj06", "expected": "團", "role": "anti_contamination_check"},
            ],
        }]
        bad_baseline_outputs = {"twime-v0.1-d5-9998": [["錯字"], [], ["錯字"]]}
        res = score_d5_scenarios(synthetic_sc, bad_baseline_outputs, self.tables)
        self.assertEqual(res["contamination_counts"], [0, 0])
        self.assertIsNone(res["contamination_reg_rate"])


if __name__ == "__main__":
    unittest.main()
