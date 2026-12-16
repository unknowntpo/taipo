#!/usr/bin/env python3
"""Unit tests for scripts/k2t_snapshot_bench.py. No real model and no Swift build are needed.

Run: python3 -I scripts/test_k2t_snapshot_bench.py   (or python3 -m pytest -q scripts/test_k2t_snapshot_bench.py)
Every model folder here is a synthetic fixture; a fake `taipo` script stands in for `taipo sim`.
"""
import importlib.util
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent


def load():
    spec = importlib.util.spec_from_file_location("k2t_snapshot_bench", HERE / "k2t_snapshot_bench.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules["k2t_snapshot_bench"] = module
    spec.loader.exec_module(module)
    return module


kb = load()

# Fake `taipo sim`: mirrors the real `--format json` shape (header strings, per-row keys/mode/profile/elapsedMs)
# and commits `expectCommit` unless the plan (JSON in $FAKE_TAIPO_PLAN) says otherwise.
# Plan: {"<model folder>": {"<domain>/<mode>": {"commits": {id: text}, "drop": [id], "exit": n,
#        "sleep": s, "garbage": true, "modelErrors": [..], "dict": "...", "notoken": true,
#        "down": {id: [text]}, "down_all": [text], "header": {k: v}, "row": {k: v}, "rows": {id: {k: v}},
#        "elapsed": value | "drop"}}}
FAKE_TAIPO = r'''#!/usr/bin/env python3
import json, os, sys, time
args = sys.argv[1:]
assert args[0] == "sim", args
cases = json.load(open(args[1], encoding="utf-8"))
opt = {args[i]: args[i + 1] for i in range(2, len(args) - 1, 2)}
assert opt["--compute-units"] == "cpuOnly" and opt["--format"] == "json"
model = os.path.basename(opt["--model"])
domain, mode, profile = opt["--domain"], opt["--mode"], opt["--profile"]
log = os.environ.get("FAKE_TAIPO_LOG")
if log:
    with open(log, "a") as f:
        f.write(json.dumps([model, domain, profile, mode]) + "\n")
plan = json.load(open(os.environ["FAKE_TAIPO_PLAN"])) if os.environ.get("FAKE_TAIPO_PLAN") else {}
p = plan.get(model, {}).get(domain + "/" + mode, {})
if p.get("sleep"):
    time.sleep(p["sleep"])
if p.get("garbage"):
    print("not json"); sys.exit(1)
if "exit" in p:
    print("boom", file=sys.stderr); sys.exit(p["exit"])
special = json.load(open(os.path.join(opt["--model"], "key_tokenizer.json"))).get("special_ids", {})
results = []
for i, c in enumerate(cases):
    if c["id"] in p.get("drop", []):
        continue
    commit = p.get("commits", {}).get(c["id"], c["expectCommit"])
    texts = p.get("down", {}).get(c["id"], p.get("down_all", [commit]))
    down = [{"text": t, "source": "generated"} for t in texts]
    row = {"id": c["id"], "keys": c["keys"], "profile": profile, "mode": mode, "commit": commit,
           "downCandidates": down, "failures": [] if commit == c["expectCommit"] else ["commit"],
           "elapsedMs": 10.0 + i}
    if p.get("elapsed") == "drop":
        del row["elapsedMs"]
    elif "elapsed" in p:
        row["elapsedMs"] = p["elapsed"]
    row.update(p.get("row", {}))
    row.update(p.get("rows", {}).get(c["id"], {}))
    results.append(row)
if domain == "none":
    domain_text = "none"
elif p.get("notoken") or domain not in special:
    domain_text = domain + " (not in model: ignored)"
else:
    domain_text = "%s (token %d)" % (domain, special[domain])
header = {"model": opt["--model"], "domain": domain_text, "profile": profile, "mode": mode,
          "pause beam": opt.get("--beam", "4"), "personal dictionary": p.get("dict", "empty (isolated)")}
header.update(p.get("header", {}))
summary = {"total": len(cases), "errors": [], "modelErrors": p.get("modelErrors", []), "loadMs": 120.0,
           "runMs": 50.0, "header": header}
print(json.dumps({"summary": summary, "results": results}))
sys.exit(0 if all(r["commit"] == c["expectCommit"] for r, c in zip(results, cases)) else 1)
'''

CASES = [
    {"id": "nihao", "family_id": "nihao", "dimension": 1, "slice": "daily", "keys": "su3cl3", "expect": "你好",
     "kind": "positive", "domains": ["none", "mac", "ios"]},
    {"id": "fcr-log4j", "family_id": "fcr-log4j", "dimension": 5, "slice": "alnum", "keys": "log4j", "expect": "log4j",
     "kind": "negative_fcr", "domains": ["none", "mac", "ios"]},
    {"id": "fcr-pr", "family_id": "fcr-pr", "dimension": 5, "slice": "short", "keys": "pr", "expect": "pr",
     "kind": "negative_fcr", "domains": ["none", "mac", "ios"]},
    {"id": "fcr-ci", "family_id": "fcr-ci", "dimension": 5, "slice": "short", "keys": "ci", "expect": "ci",
     "kind": "negative_fcr", "domains": ["none", "mac", "ios"]},
    {"id": "hellp", "family_id": "hellp", "dimension": 7, "slice": "sentence", "keys": "hellp world",
     "expect": "hello world", "kind": "positive", "domains": ["none", "mac", "ios"]},
    {"id": "thisid", "family_id": "this-is", "dimension": 8, "slice": "compound", "keys": "thisid",
     "expect": "this is", "kind": "diagnostic", "domains": ["none", "mac", "ios"]},
    {"id": "ios-only", "family_id": "ios-only", "dimension": 3, "slice": "abbrev", "keys": "ajw", "expect": "沒問題",
     "kind": "positive", "domains": ["ios"]},
]


def make_model(root: Path, name: str, *, weights: bytes, special=None, soft=True, b4=True, compiled=True,
               mlpackage=False) -> Path:
    d = root / name
    d.mkdir(parents=True)
    special = special if special is not None else {"pad": 0, "bos": 1, "eos": 2, "unk": 3}
    (d / "key_tokenizer.json").write_text(json.dumps({"special_ids": special}))
    (d / "output_tokenizer.json").write_text("{}")
    if compiled:
        (d / "coreml_config.json").write_text(json.dumps({"soft_key_input": soft}))
        for bundle in ["KeyEncoder", "SharedDecoderStep"] + (["SharedDecoderStepB4"] if b4 else []):
            (d / f"{bundle}.mlmodelc" / "weights").mkdir(parents=True)
            (d / f"{bundle}.mlmodelc" / "weights" / "weight.bin").write_bytes(weights + bundle.encode())
            (d / f"{bundle}.mlmodelc" / "model.mil").write_text("program")
    else:
        (d / "best_model.safetensors").write_bytes(weights)
    if mlpackage:
        (d / "SharedDecoderStep.mlpackage").mkdir()
        (d / "SharedDecoderStep.mlpackage" / "Manifest.json").write_bytes(os.urandom(16))
    return d


DUAL = {"pad": 0, "bos": 1, "eos": 2, "unk": 3, "en": 99, "mac": 100, "ios": 101}


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="k2t-bench-test-"))
        self.models = self.tmp / "models"
        self.models.mkdir()
        self.taipo = self.tmp / "taipo"
        self.taipo.write_text(FAKE_TAIPO)
        self.taipo.chmod(self.taipo.stat().st_mode | stat.S_IXUSR)
        self.cases = self.tmp / "cases.json"
        self.cases.write_text(json.dumps({"schema": 1, "cases": CASES}, ensure_ascii=False), encoding="utf-8")
        self.plan_path = self.tmp / "plan.json"
        self.log = self.tmp / "calls.log"
        os.environ["FAKE_TAIPO_PLAN"] = str(self.plan_path)
        os.environ["FAKE_TAIPO_LOG"] = str(self.log)
        self.plan({})

    def tearDown(self):
        os.environ.pop("FAKE_TAIPO_PLAN", None)
        os.environ.pop("FAKE_TAIPO_LOG", None)

    def plan(self, p):
        self.plan_path.write_text(json.dumps(p, ensure_ascii=False), encoding="utf-8")

    def standard_models(self):
        if (self.models / "key2text-v4.2").exists():  # subtests call expect_fail more than once
            return
        make_model(self.models, "key2text-v4.2", weights=b"v42", special=DUAL)
        make_model(self.models, "key2text-int4.v4.2-backup-2026-12-16", weights=b"v42", special=DUAL)
        make_model(self.models, "key2text-v5", weights=b"v5", special=DUAL)
        make_model(self.models, "key2text-int4", weights=b"v5", special=DUAL)
        make_model(self.models, "key2text-int4.v2.0-backup-2026-12-13", weights=b"v20", soft=False)
        make_model(self.models, "key2text-v4-softkey-pt", weights=b"pt", compiled=False)

    def run_main(self, *extra):
        out_json, out_md = self.tmp / "out.json", self.tmp / "out.md"
        code = kb.main(["--models-dir", str(self.models), "--cases", str(self.cases), "--taipo-bin", str(self.taipo),
                        "--json-out", str(out_json), "--md-out", str(out_md), "--date", "2026-12-16", *extra])
        report = json.loads(out_json.read_text(encoding="utf-8")) if out_json.exists() else None
        md = out_md.read_text(encoding="utf-8") if out_md.exists() else None
        return code, report, md

    def snap(self, report, name):
        return next(s for s in report["snapshots"] if s["name"] == name)


class DiscoveryTests(Fixture):
    def test_same_executable_content_dedupes_and_records_aliases(self):
        self.standard_models()
        snaps, skipped = kb.discover(self.models)
        names = [s["name"] for s in snaps]
        self.assertEqual(names, ["key2text-int4.v2.0-backup-2026-12-13", "key2text-v4.2", "key2text-v5"])
        v42 = next(s for s in snaps if s["name"] == "key2text-v4.2")
        self.assertEqual(v42["aliases"], ["key2text-int4.v4.2-backup-2026-12-16"])
        v5 = next(s for s in snaps if s["name"] == "key2text-v5")
        self.assertEqual(v5["aliases"], ["key2text-int4"])
        self.assertEqual(len(v5["sha256"]), 64)
        self.assertEqual([x["name"] for x in skipped], ["key2text-v4-softkey-pt"])
        self.assertIn("non-CoreML", skipped[0]["reason"])

    def test_one_changed_byte_makes_a_different_snapshot(self):
        a = make_model(self.models, "key2text-a", weights=b"same")
        b = make_model(self.models, "key2text-b", weights=b"same")
        self.assertEqual(kb.snapshot_digest(a), kb.snapshot_digest(b))
        (b / "KeyEncoder.mlmodelc" / "model.mil").write_text("program2")
        self.assertNotEqual(kb.snapshot_digest(a), kb.snapshot_digest(b))

    def test_mlpackage_is_excluded_from_the_digest(self):
        a = make_model(self.models, "key2text-a", weights=b"w")
        b = make_model(self.models, "key2text-b", weights=b"w", mlpackage=True)
        self.assertEqual(kb.snapshot_digest(a), kb.snapshot_digest(b))

    def test_digest_matches_the_documented_recipe(self):
        import hashlib
        d = make_model(self.models, "key2text-a", weights=b"w", b4=False)
        h = hashlib.sha256()
        for rel in sorted(["coreml_config.json", "key_tokenizer.json", "output_tokenizer.json",
                           "KeyEncoder.mlmodelc/model.mil", "KeyEncoder.mlmodelc/weights/weight.bin",
                           "SharedDecoderStep.mlmodelc/model.mil", "SharedDecoderStep.mlmodelc/weights/weight.bin"]):
            h.update(rel.encode())
            h.update((d / rel).read_bytes())
        self.assertEqual(kb.snapshot_digest(d), h.hexdigest())

    def test_capabilities_never_promote_none_to_dual_domain(self):
        dual = make_model(self.models, "key2text-dual", weights=b"1", special=DUAL)
        en_only = make_model(self.models, "key2text-en", weights=b"2", special={"bos": 1, "eos": 2, "en": 99})
        mac_only = make_model(self.models, "key2text-mac", weights=b"3", special={"bos": 1, "eos": 2, "mac": 100})
        old = make_model(self.models, "key2text-old", weights=b"4", soft=False, b4=False)
        self.assertEqual(kb.detect_capabilities(dual)["domains"], ["none", "mac", "ios"])
        self.assertEqual(kb.detect_capabilities(en_only)["domains"], ["none"])
        self.assertEqual(kb.detect_capabilities(mac_only)["domains"], ["none"])
        caps = kb.detect_capabilities(old)
        self.assertEqual(caps, {"domains": ["none"], "domain_tokens": [], "soft_key_input": False, "batch_b4": False})

    def test_none_only_snapshot_reports_na_and_never_runs_mac_or_ios(self):
        self.standard_models()
        code, report, md = self.run_main()
        self.assertEqual(code, 0, report and report["errors"])
        v20 = self.snap(report, "key2text-int4.v2.0-backup-2026-12-13")
        self.assertEqual(v20["tracks"]["mac"], "N/A")
        self.assertEqual(v20["tracks"]["ios"], "N/A")
        self.assertEqual(sorted(v20["tracks"]["none"]), ["fast-enter", "pause"])
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        v20_calls = [c for c in calls if c[0] == "key2text-int4.v2.0-backup-2026-12-13"]
        self.assertEqual(sorted(c[1] for c in v20_calls), ["none", "none"])
        # none runs on the mac profile; mac/ios run their own profile
        self.assertTrue(all(c[2] == ("ios" if c[1] == "ios" else "mac") for c in calls))
        row = next(line for line in md.splitlines() if line.startswith("|key2text-int4.v2.0-backup-2026-12-13|100"))
        self.assertEqual(row.count("N/A"), 4)

    def test_generation_order(self):
        names = ["key2text-v5", "key2text-int4.stage1-backup-2026-12-02", "key2text-v3p1-softkey-int4",
                 "key2text-v4.2", "key2text-v4p1-cpo-int4", "key2text-int4.v1-backup-2026-12-09"]
        ordered = sorted(names, key=lambda n: kb.version_key([n]))
        self.assertEqual(ordered, ["key2text-int4.stage1-backup-2026-12-02", "key2text-int4.v1-backup-2026-12-09",
                                   "key2text-v3p1-softkey-int4", "key2text-v4p1-cpo-int4", "key2text-v4.2",
                                   "key2text-v5"])


class ScoringTests(Fixture):
    def test_pause_and_fast_enter_are_scored_separately_log4j(self):
        self.standard_models()
        self.plan({"key2text-v5": {"mac/fast-enter": {"commits": {"fcr-log4j": "log 物"}}}})
        code, report, md = self.run_main()
        self.assertEqual(code, 0)
        mac = self.snap(report, "key2text-v5")["tracks"]["mac"]
        self.assertNotIn("fcr-log4j", mac["pause"]["wrong_ids"])
        self.assertEqual(mac["pause"]["beam_commit"], 4)
        self.assertIn("fcr-log4j", mac["fast-enter"]["wrong_ids"])
        self.assertEqual(mac["fast-enter"]["beam_commit"], 1)
        cmp_ = mac["fast-enter"]["comparison"]
        self.assertEqual(cmp_["new_wrong_ids"], ["fcr-log4j"])
        self.assertEqual(cmp_["new_wrong_negative_ids"], ["fcr-log4j"])
        self.assertEqual(cmp_["proposed_gate"], "fail")
        self.assertEqual(mac["pause"]["comparison"]["proposed_gate"], "pass")
        self.assertAlmostEqual(mac["fast-enter"]["dimensions"]["5"]["fcr"], 1 / 3)
        self.assertEqual(mac["pause"]["dimensions"]["5"]["fcr"], 0)
        # The other domains of the same snapshot are untouched.
        self.assertEqual(self.snap(report, "key2text-v5")["tracks"]["ios"]["fast-enter"]["wrong_ids"], [])
        self.assertIn("|key2text-v5|mac/fast-enter|", md)
        self.assertRegex(md, r"\|key2text-v5\|mac/fast-enter\|[^\n]*\|fail\|fcr-log4j\|")

    def test_a_fix_never_offsets_a_new_failure(self):
        self.standard_models()
        self.plan({"key2text-v4.2": {"none/pause": {"commits": {"fcr-ci": "從"}}},
                   "key2text-v5": {"none/pause": {"commits": {"fcr-pr": "or"}}}})
        code, report, _ = self.run_main()
        self.assertEqual(code, 0)
        t = self.snap(report, "key2text-v5")["tracks"]["none"]["pause"]
        self.assertEqual(t["wrong_negative"], 1)  # same total as the baseline...
        c = t["comparison"]
        self.assertEqual(c["delta_pp"], 0)  # ...and the same rate...
        self.assertEqual(c["new_wrong_ids"], ["fcr-pr"])  # ...but the new failure is still reported
        self.assertEqual(c["fixed_ids"], ["fcr-ci"])
        self.assertEqual(c["proposed_gate"], "fail")
        self.assertEqual(c["dimensions"]["5"], {"delta_pp": 0, "new_wrong_ids": ["fcr-pr"], "fixed_ids": ["fcr-ci"]})

    def test_positive_only_regression_is_review_not_pass(self):
        self.standard_models()
        self.plan({"key2text-v5": {"ios/pause": {"commits": {"ios-only": "母"}}}})
        _, report, _ = self.run_main()
        c = self.snap(report, "key2text-v5")["tracks"]["ios"]["pause"]["comparison"]
        self.assertEqual(c["proposed_gate"], "review")
        self.assertEqual(c["new_wrong_negative_ids"], [])

    def test_diagnostic_cases_are_recorded_but_not_counted(self):
        self.standard_models()
        self.plan({"key2text-v5": {"none/pause": {"commits": {"thisid": "thisid"}}}})
        _, report, _ = self.run_main()
        t = self.snap(report, "key2text-v5")["tracks"]["none"]["pause"]
        self.assertEqual(t["n_gated"], 5)  # 6 none cases minus 1 diagnostic
        self.assertEqual(t["commit_rate"], 1.0)
        self.assertEqual(t["diagnostic"]["thisid"], {"commit": "thisid", "expect": "this is", "match": False})
        self.assertNotIn("8", t["dimensions"])

    def test_domain_specific_cases_only_run_in_their_domain(self):
        self.standard_models()
        _, report, _ = self.run_main()
        tracks = self.snap(report, "key2text-v5")["tracks"]
        self.assertIn("3", tracks["ios"]["pause"]["dimensions"])
        self.assertNotIn("3", tracks["mac"]["pause"]["dimensions"])
        self.assertEqual(tracks["ios"]["pause"]["n_gated"], 6)

    def test_top4_counts_a_correct_answer_ranked_below_first(self):
        self.standard_models()
        self.plan({"key2text-v5": {"none/pause": {"commits": {"hellp": "hellp world"},
                                                  "down": {"hellp": ["hellp world", "hello world"]}}}})
        _, report, _ = self.run_main()
        t = self.snap(report, "key2text-v5")["tracks"]["none"]["pause"]
        self.assertEqual(t["commit_rate"], 4 / 5)
        self.assertEqual(t["top4_rate"], 1.0)

    def test_top4_rate_counts_only_the_down_list_never_the_commit(self):
        # Every commit is right but no `↓` list holds the answer: commit_rate 100 %, top4_rate 0 %.
        self.standard_models()
        miss = {"down_all": ["wrong"]}
        self.plan({"key2text-v5": {"mac/pause": miss, "mac/fast-enter": miss}})
        code, report, _ = self.run_main()
        self.assertEqual(code, 0, report and report["errors"])
        mac = self.snap(report, "key2text-v5")["tracks"]["mac"]
        for mode in ("pause", "fast-enter"):
            with self.subTest(mode=mode):
                self.assertEqual(mac[mode]["commit_rate"], 1.0)
                self.assertEqual(mac[mode]["top4_rate"], 0.0)

    def test_latency_percentiles_come_from_per_case_elapsed_ms(self):
        self.assertEqual(kb.percentile([10, 20, 30, 40, 50], 0.5), 30)
        self.assertAlmostEqual(kb.percentile([10, 20, 30, 40, 50], 0.95), 48)
        self.assertIsNone(kb.percentile([], 0.5))
        self.standard_models()
        _, report, _ = self.run_main()
        lat = self.snap(report, "key2text-v5")["tracks"]["none"]["pause"]["latency"]
        self.assertEqual(lat["cold_load_ms"], 120.0)
        self.assertEqual(lat["case_ms_p50"], 12.5)  # elapsedMs 10..15 over 6 none cases


class FailClosedTests(Fixture):
    def expect_fail(self, plan, *extra, needle=""):
        self.standard_models()
        self.plan(plan)
        code, report, _ = self.run_main(*extra)
        self.assertEqual(code, 2)
        self.assertTrue(report["errors"], report)
        self.assertIn(needle, report["errors"][0])
        return report

    def test_missing_baseline(self):
        self.expect_fail({}, "--baseline", "key2text-v9", needle="baseline key2text-v9 not found")

    def test_baseline_missing_a_case(self):
        self.expect_fail({"key2text-v4.2": {"mac/pause": {"drop": ["fcr-pr"]}}}, needle="result ids differ")

    def test_challenger_missing_a_case(self):
        self.expect_fail({"key2text-v5": {"ios/fast-enter": {"drop": ["nihao"]}}}, needle="result ids differ")

    def test_timeout(self):
        self.expect_fail({"key2text-v5": {"none/pause": {"sleep": 3}}}, "--timeout", "0.5", needle="timeout")

    def test_bad_output(self):
        self.expect_fail({"key2text-v5": {"none/pause": {"garbage": True}}}, needle="unparseable")

    def test_crash_exit_code(self):
        self.expect_fail({"key2text-v5": {"none/pause": {"exit": 134}}}, needle="exited 134")

    def test_model_errors(self):
        self.expect_fail({"key2text-v5": {"none/pause": {"modelErrors": ["predict failed"]}}}, needle="model errors")

    def test_personal_dictionary_must_be_isolated(self):
        self.expect_fail({"key2text-v5": {"none/pause": {"dict": "temporary copy of user.json"}}},
                         needle="not empty and isolated")

    def test_domain_token_must_be_honoured(self):
        self.expect_fail({"key2text-v5": {"mac/pause": {"notoken": True}}}, needle="no <mac> token")

    def test_personal_dictionary_must_be_exactly_empty_isolated(self):
        self.expect_fail({"key2text-v4.2": {"none/pause": {"dict": "empty (isolated) + 1 seeded"}}},
                         needle="not empty and isolated")

    def test_response_domain_must_match_the_track_and_token(self):
        for domain_text in ("ios (token 101)", "mac (token 101)", "mac", "mac (token 100) extra"):
            with self.subTest(domain_text=domain_text):
                self.expect_fail({"key2text-v4.2": {"mac/pause": {"header": {"domain": domain_text}}}},
                                 needle="domain")
        with self.subTest(domain_text="none (token 100)"):
            self.expect_fail({"key2text-v4.2": {"none/pause": {"header": {"domain": "none (token 100)"}}}},
                             needle="domain")

    def test_response_header_mode_profile_beam_must_match_the_track(self):
        for key, value in (("mode", "fast-enter"), ("profile", "ios"), ("pause beam", "1"), ("model", "/elsewhere")):
            with self.subTest(key=key):
                self.expect_fail({"key2text-v4.2": {"none/pause": {"header": {key: value}}}}, needle=key)

    def test_every_row_must_echo_the_sent_keys_mode_and_profile(self):
        for field, value in (("keys", "stale"), ("mode", "fast-enter"), ("profile", "ios")):
            with self.subTest(field=field):
                self.expect_fail({"key2text-v4.2": {"none/pause": {"rows": {"fcr-pr": {field: value}}}}},
                                 needle=field)
        with self.subTest(field="all"):
            self.expect_fail({"key2text-v4.2": {"none/pause": {"row": {"keys": "stale", "mode": "fast-enter",
                                                                       "profile": "ios"}}}}, needle="case")

    def test_every_row_needs_a_finite_non_negative_elapsed_ms(self):
        for value in ("drop", None, -1.0, float("nan"), float("inf"), "10", True):
            with self.subTest(value=value):
                self.expect_fail({"key2text-v4.2": {"none/pause": {"elapsed": value}}}, needle="elapsedMs")
        with self.subTest(value="one row"):
            self.expect_fail({"key2text-v5": {"ios/fast-enter": {"rows": {"nihao": {"elapsedMs": None}}}}},
                             needle="elapsedMs")

    def test_unknown_models_filter(self):
        self.expect_fail({}, "--models", "key2text-v7", needle="--models not found")

    def test_missing_binary(self):
        self.standard_models()
        code = kb.main(["--models-dir", str(self.models), "--cases", str(self.cases),
                        "--taipo-bin", str(self.tmp / "nope")])
        self.assertEqual(code, 2)

    def test_bad_cases_are_rejected(self):
        for bad in ([CASES[0], CASES[0]], [{**CASES[0], "dimension": 11}], [{**CASES[0], "kind": "maybe"}],
                    [{**CASES[0], "domains": ["watch"]}], [{k: v for k, v in CASES[0].items() if k != "family_id"}]):
            with self.assertRaises(kb.BenchError):
                kb.validate_cases(bad)

    def test_exit_one_from_sim_is_a_score_not_an_error(self):
        self.standard_models()
        self.plan({"key2text-v5": {"none/pause": {"commits": {"nihao": "妳好"}}}})
        code, report, _ = self.run_main()
        self.assertEqual(code, 0)
        self.assertEqual(self.snap(report, "key2text-v5")["tracks"]["none"]["pause"]["wrong_ids"], ["nihao"])


class FilterAndReportTests(Fixture):
    def test_models_filter_accepts_aliases_and_always_runs_the_baseline(self):
        self.standard_models()
        code, report, _ = self.run_main("--models", "key2text-int4", "--baseline", "key2text-int4.v4.2-backup-2026-12-16")
        self.assertEqual(code, 0)
        self.assertEqual([s["name"] for s in report["snapshots"]], ["key2text-v4.2", "key2text-v5"])
        self.assertEqual(report["baseline"], "key2text-v4.2")

    def test_none_only_challenger_compares_with_the_baseline_none_track(self):
        self.standard_models()
        self.plan({"key2text-v4.2": {"none/pause": {"commits": {"fcr-ci": "從"}}},
                   "key2text-int4.v2.0-backup-2026-12-13": {"none/pause": {"commits": {"fcr-pr": "or"}}}})
        _, report, _ = self.run_main()
        c = self.snap(report, "key2text-int4.v2.0-backup-2026-12-13")["tracks"]["none"]["pause"]["comparison"]
        self.assertEqual((c["new_wrong_ids"], c["fixed_ids"]), (["fcr-pr"], ["fcr-ci"]))

    def test_baseline_without_dual_domain_gives_na_comparisons(self):
        self.standard_models()
        code, report, _ = self.run_main("--baseline", "key2text-int4.v2.0-backup-2026-12-13")
        self.assertEqual(code, 0)
        c = self.snap(report, "key2text-v5")["tracks"]["mac"]["pause"]["comparison"]
        self.assertEqual(c["proposed_gate"], "n/a")

    def test_json_schema_and_markdown_agree(self):
        self.standard_models()
        self.plan({"key2text-v5": {"mac/fast-enter": {"commits": {"fcr-log4j": "log 物"}}}})
        code, report, md = self.run_main()
        self.assertEqual(code, 0)
        self.assertEqual(report["schema"], 1)
        self.assertEqual(report["baseline"], "key2text-v4.2")
        for key in ("date", "runtime_git", "runtime_dirty", "cases_sha256", "compute_units", "snapshots", "skipped", "errors"):
            self.assertIn(key, report)
        self.assertEqual(md, kb.render_md(report))  # Markdown is rendered from the JSON alone
        for s in report["snapshots"]:
            self.assertIn(f"|`{s['sha256'][:12]}`|", md)
            for domain, by_mode in s["tracks"].items():
                if by_mode == "N/A":
                    continue
                for mode, t in by_mode.items():
                    self.assertIn(kb.pct(t["commit_rate"]), md)
                    self.assertIn(f"|{s['name']}|{domain}/{mode}|{kb.ms(t['latency']['cold_load_ms'])}|", md)
        v5fast = self.snap(report, "key2text-v5")["tracks"]["mac"]["fast-enter"]
        overview = next(line for line in md.splitlines() if line.startswith("|key2text-v5|") and "%" in line)
        cells = overview.strip("|").split("|")[1:]
        self.assertEqual(cells[3], kb.pct(v5fast["commit_rate"]))  # column order: none p, none f, mac p, mac f
        self.assertIn("|key2text-v4.2（基準）|", md)

    def test_failed_run_still_writes_errors_to_json(self):
        self.standard_models()
        self.plan({"key2text-v5": {"none/pause": {"garbage": True}}})
        code, report, _ = self.run_main()
        self.assertEqual(code, 2)
        self.assertEqual(report["schema"], 1)
        self.assertNotIn("snapshots", report)


class RealCaseFileTests(unittest.TestCase):
    """The committed benchmark file itself."""

    @classmethod
    def setUpClass(cls):
        cls.path = ROOT / "benchmarks/k2t-behavior-profile/cases.json"
        cls.data = json.loads(cls.path.read_text(encoding="utf-8"))
        cls.cases = cls.data["cases"]

    def test_structure_is_valid_and_ids_unique(self):
        self.assertEqual(self.data["schema"], 1)
        kb.validate_cases(self.cases)
        self.assertEqual(len({c["id"] for c in self.cases}), len(self.cases))
        self.assertTrue(100 <= len(self.cases) <= 140, len(self.cases))

    def test_every_dimension_has_ten_to_sixteen_cases(self):
        for dim in range(1, 11):
            n = sum(c["dimension"] == dim for c in self.cases)
            self.assertTrue(10 <= n <= 16, f"dimension {dim}: {n}")

    def test_fixed_negative_identifiers_are_present_verbatim(self):
        fixed = ["thisId", "myId", "sa", "os", "io", "c99", "k8s", "v5", "npm", "log4j", "pr", "ci", "git",
                 "docker", "vue.js", "m3u8"]
        dim5 = {c["keys"]: c for c in self.cases if c["dimension"] == 5}
        for word in fixed:
            self.assertIn(word, dim5)
            self.assertEqual(dim5[word]["expect"], word)
            self.assertEqual(dim5[word]["kind"], "negative_fcr")

    def test_named_pressure_cases(self):
        by_keys = {(c["dimension"], c["keys"]): c for c in self.cases}
        self.assertEqual(by_keys[(2, "vu0gjo4x87")]["expect"], "先睡啦")
        self.assertEqual(by_keys[(7, "hellp world")]["expect"], "hello world")
        self.assertEqual(by_keys[(7, "this is a goid example")]["expect"], "this is a good example")
        self.assertEqual(by_keys[(8, "i sa")]["expect"], "is a")
        self.assertEqual(by_keys[(8, "thisis")]["expect"], "this is")
        self.assertEqual(by_keys[(8, "thisid")]["kind"], "diagnostic")
        self.assertEqual(by_keys[(9, "exmaple")]["expect"], "example")
        self.assertEqual(by_keys[(9, "teh")]["expect"], "the")

    def test_every_dimension_with_a_negative_side_has_both_sides(self):
        for dim in (7, 8, 9):
            kinds = {c["kind"] for c in self.cases if c["dimension"] == dim}
            self.assertTrue({"positive", "negative_fcr"} <= kinds, f"dimension {dim}: {kinds}")

    def test_no_input_and_answer_pair_is_counted_twice(self):
        import collections
        pairs = collections.Counter((c["keys"], c["expect"]) for c in self.cases)
        self.assertEqual([p for p, n in pairs.items() if n > 1], [])
        negatives = [(c["keys"], c["expect"]) for c in self.cases if c["kind"] == "negative_fcr"]
        self.assertEqual(len(set(negatives)), len(negatives))
        positives = {(c["keys"], c["expect"]) for c in self.cases if c["kind"] == "positive"}
        self.assertEqual(positives & set(negatives), set())

    def test_variants_of_one_source_text_share_one_family(self):
        families = {}
        for c in self.cases:
            families.setdefault(c["expect"], set()).add(c["family_id"])
        split = {expect: sorted(f) for expect, f in families.items() if len(f) > 1}
        self.assertEqual(split, {})
        by_id = {c["id"]: c["family_id"] for c in self.cases}
        hello = {by_id[i] for i in ("enadj-hellp-world", "enadj-control-hello-world", "enspace-drop-helloworld")}
        self.assertEqual(len(hello), 1, hello)

    def test_keys_are_ascii_and_case_ids_are_slugs(self):
        import re
        for c in self.cases:
            self.assertTrue(c["keys"].isascii(), c["id"])
            self.assertRegex(c["id"], r"^[A-Za-z0-9][A-Za-z0-9-]*$")
            self.assertTrue(re.match(r"^[A-Za-z0-9-]+$", c["family_id"]), c["id"])


if __name__ == "__main__":
    unittest.main()
