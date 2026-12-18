#!/usr/bin/env python3
"""Unit tests for scripts/golden-contracts/prop_diff.py. No engine build is needed.

Run: python3 -I scripts/test_prop_diff.py
"""
import importlib.util
import json
import random
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONTRACTS = ROOT / "contracts/composition-golden"

def load():
    spec = importlib.util.spec_from_file_location("prop_diff", ROOT / "scripts/golden-contracts/prop_diff.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules["prop_diff"] = module
    spec.loader.exec_module(module)
    return module

pd = load()
K, T, click, secure, PAUSE = pd.K, pd.T, pd.click, pd.secure, pd.PAUSE

def st(**kw):
    s = {**pd.EMPTY, "handled": True, **kw}
    s["candidates_first"] = s["candidates"][0] if s["candidates"] else None
    return s

def case(*steps, **config):
    return {"id": "X", "steps": list(steps), **({"config": config} if config else {})}

def kinds(engine, c, states):
    return [(f["inv"], f["kind"]) for f in pd.check_engine(engine, c, states)]

ROWS = ["我", "握"]
SHOWN = st(preedit="我", candidates=ROWS)
LIST = st(preedit="握", candidates=ROWS, candidate_window_visible=True)
DONE = st(committed=["握"])
LEARNED = st(committed=["握"], user_dict_entries=1, user_dict_uses=1)


class Personas(unittest.TestCase):
    def test_same_seed_same_corpus_and_other_seed_differs(self):
        a = pd.corpus(pd.PERSONAS, 272, 40)
        self.assertEqual(a, pd.corpus(pd.PERSONAS, 272, 40))
        self.assertNotEqual(a, pd.corpus(pd.PERSONAS, 273, 40))
        self.assertEqual(len({c["id"] for c in a}), 200)

    def test_every_step_is_in_the_golden_schema(self):
        named = {"Enter", "Esc", "Backspace", "Up", "Down", "Left", "Right", "Tab", "Space"}
        types = {"type": str, "key": str, "flush": bool, "select": int, "secure": bool, "seed": dict}
        for c in pd.corpus(pd.PERSONAS, 1, 200):
            self.assertLessEqual(set(c), {"id", "mock_model", "steps", "config"})
            self.assertLessEqual(set(c.get("config", {})), {"learning", "vim_mode"})
            for s in c["steps"]:
                (op, arg), = s.items()
                self.assertIs(type(arg), types[op], s)
                self.assertTrue(op != "key" or arg in named or len(arg) == 1, s)
                self.assertTrue(op != "select" or arg >= 1, s)
                self.assertTrue(op != "type" or arg, s)

    def test_each_persona_does_what_it_is_for(self):
        def share(p, pred):
            cs = pd.corpus([p], 272, 100)
            return sum(any(pred(s) for s in c["steps"]) for c in cs)
        self.assertGreater(share("P1", lambda s: s == K("Backspace")), 50)
        self.assertGreater(share("P2", lambda s: s.get("type") in ("cat", "rex", "hello", "the")), 40)
        self.assertGreater(share("P2", lambda s: s.get("type") in ("0912345678", "02-2345-6789", "2026")), 25)
        self.assertGreater(share("P3", lambda s: s == K("Left")), 50)
        self.assertGreater(share("P4", lambda s: "select" in s), 40)
        self.assertGreater(share("P5", lambda s: s == secure(True)), 50)
        self.assertTrue(any(c.get("config", {}).get("vim_mode") for c in pd.corpus(["P5"], 272, 100)))

    def test_mock_file_matches_its_generator(self):
        default = json.loads((CONTRACTS / "mock/default.json").read_text(encoding="utf-8"))
        mock = pd.load_mock()
        self.assertEqual(mock, pd.persona_mock(default))
        for keys, top in default["sync"].items():
            self.assertEqual(mock["sync"][keys], top)


class Shrinker(unittest.TestCase):
    BUG = [secure(True), click(2), secure(False), K("Enter")]

    @staticmethod
    def has_subsequence(steps, want):
        it = iter(steps)
        return all(any(s == w for s in it) for w in want)

    def noisy(self, seed):
        rng = random.Random(seed)
        noise = [T("ji3"), PAUSE, K("Down"), K("Left"), K("Esc"), K("Backspace")]
        steps = [rng.choice(noise) for _ in range(21)]
        for pos, s in zip(sorted(rng.sample(range(22), 4)), self.BUG):
            steps.insert(pos + self.BUG.index(s), s)
        return steps

    def test_25_noisy_steps_shrink_to_the_4_step_bug(self):
        for seed in range(50):
            steps = self.noisy(seed)
            self.assertEqual(len(steps), 25)
            got = pd.shrink_sequence(steps, lambda b: [self.has_subsequence(s, self.BUG) for s in b])
            self.assertEqual(got, self.BUG)

    def test_result_is_one_minimal_for_a_non_monotone_failure(self):
        # Fails only with an even number of Down and at least one Enter: some subsets stop failing.
        def fails(s):
            return s.count(K("Down")) % 2 == 0 and s.count(K("Down")) > 0 and K("Enter") in s
        steps = [K("Down"), T("ji3"), K("Down"), PAUSE, K("Down"), K("Enter"), K("Down"), K("Esc")]
        got = pd.shrink_sequence(steps, lambda b: [fails(s) for s in b])
        self.assertTrue(fails(got))
        self.assertFalse(any(fails(got[:i] + got[i + 1:]) for i in range(len(got))))

    def test_one_step_and_not_failing_inputs(self):
        self.assertEqual(pd.shrink_sequence([K("Enter")], lambda b: [True] * len(b)), [K("Enter")])
        with self.assertRaises(ValueError):
            pd.shrink_sequence([K("Enter")], lambda b: [False] * len(b))

    def test_shrink_case_keeps_the_same_failure_and_drops_unneeded_config(self):
        # A fake engine that learns on Enter after a click under Secure Input.
        def trace(cases):
            out = {}
            for c in cases:
                states, s, on, touched = [], st(), False, False
                for step in c["steps"]:
                    (op, arg), = step.items()
                    s = {**s, "committed": list(s["committed"])}
                    if op == "type":
                        s.update(preedit="我")
                    elif op == "secure":
                        on = arg
                    elif op == "select":
                        touched |= on and s["preedit"] != ""
                    elif step == K("Enter") and s["preedit"] and not on:
                        s.update(preedit="", committed=s["committed"] + ["我"])
                        if touched:
                            s.update(user_dict_entries=1, user_dict_uses=1)
                    states.append(s)
                out[c["id"]] = (states, states)
            return out
        steps = [T("ji3"), PAUSE, K("Down"), K("Down"), secure(True), PAUSE, click(1), click(2), secure(False), PAUSE, K("Enter")]
        small = pd.shrink_case(case(*steps, vim_mode=True), ("INV-1", "write", "swift"), trace, set())
        self.assertEqual(len(small["steps"]), 5)
        self.assertNotIn("config", small)
        self.assertEqual(small["steps"][0], T("ji3"))
        self.assertEqual(small["steps"][-2:], [secure(False), K("Enter")])

    @staticmethod
    def esc_bug(fails):
        """A fake Swift engine whose Esc commits when `fails(keys before Esc, config)`; Rust is correct."""
        def trace(cases):
            out = {}
            for c in cases:
                sw, ru = [], []
                for i, step in enumerate(c["steps"]):
                    typed = [s for s in c["steps"][:i + 1] if "type" in s]
                    shown = st(preedit="我" if typed and step != K("Esc") else "")
                    bad = step == K("Esc") and fails(typed, c.get("config", {}))
                    sw.append({**shown, "committed": ["我"]} if bad else shown)
                    ru.append(shown)
                out[c["id"]] = (sw, ru)
            return out
        return trace

    def assert_one_minimal(self, small, sig, trace):
        def still_fails(c):
            return any(pd.signature(f) == sig for f in pd.evaluate(c, *trace([c])["X"], set())[0])
        self.assertTrue(still_fails(small))
        for i in range(len(small["steps"])):
            rest = small["steps"][:i] + small["steps"][i + 1:]
            self.assertFalse(rest and still_fails({**small, "steps": rest}), rest)
        for k in small.get("config", {}):
            self.assertFalse(still_fails({**small, "config": {a: b for a, b in small["config"].items() if a != k}}), k)

    def test_steps_shrink_again_after_the_config_is_removed(self):
        # Vim mode needs `ji3 Esc`; the default mode already fails on `Esc` alone.
        trace = self.esc_bug(lambda typed, cfg: bool(typed) or not cfg.get("vim_mode"))
        sig = ("INV-4", "esc-commit", "swift")
        small = pd.shrink_case(case(T("ji3"), PAUSE, K("Esc"), vim_mode=True), sig, trace, set())
        self.assertEqual(small["steps"], [K("Esc")])
        self.assertNotIn("config", small)
        self.assert_one_minimal(small, sig, trace)

    def test_each_config_field_is_removed_on_its_own(self):
        # Fails only in Vim mode, so `learning` goes and `vim_mode` stays.
        trace = self.esc_bug(lambda typed, cfg: bool(cfg.get("vim_mode")) and (bool(typed) or "learning" not in cfg))
        sig = ("INV-4", "esc-commit", "swift")
        small = pd.shrink_case(case(T("ji3"), K("Esc"), vim_mode=True, learning=False), sig, trace, set())
        self.assertEqual((small["steps"], small["config"]), ([K("Esc")], {"vim_mode": True}))
        self.assert_one_minimal(small, sig, trace)


class Invariants(unittest.TestCase):
    PD04 = (T("ji3"), PAUSE, K("Down"), K("Down"), secure(True), click(2), secure(False), K("Enter"))

    def test_inv1_tainted_composition_that_learns(self):
        c = case(*self.PD04)
        before = [SHOWN, SHOWN, SHOWN, LIST, LIST, LIST, LIST]
        self.assertEqual(kinds("swift", c, before + [LEARNED]), [("INV-1", "write")])
        self.assertEqual(kinds("swift", c, before + [DONE]), [])

    def test_inv1_sees_a_repeated_write_of_an_existing_entry(self):
        c = case({"seed": {"keys": "ji3", "text": "握"}}, *self.PD04)
        old = {"user_dict_entries": 1, "user_dict_uses": 3}
        before = [st(**old)] + [{**s, **old} for s in (SHOWN, SHOWN, SHOWN, LIST, LIST, LIST, LIST)]
        self.assertEqual(kinds("swift", c, before + [{**DONE, "user_dict_entries": 1, "user_dict_uses": 4}]), [("INV-1", "write")])

    def test_inv1_write_or_commit_while_secure(self):
        c = case(T("ji3"), secure(True), K("Enter"))
        self.assertEqual(kinds("swift", c, [SHOWN, SHOWN, LEARNED]), [("INV-1", "write"), ("INV-1", "commit")])

    def test_inv1_toggle_without_a_touch_is_pd30_not_a_violation(self):
        c = case(T("ji3"), K("Down"), secure(True), secure(False), K("Enter"))
        self.assertEqual(kinds("swift", c, [SHOWN, LIST, LIST, LIST, LEARNED]), [])

    def test_inv1_taint_ends_with_the_composition(self):
        c = case(T("ji3"), secure(True), click(2), secure(False), K("Esc"), T("ji3"), K("Down"), K("2"))
        self.assertEqual(kinds("swift", c, [SHOWN, SHOWN, SHOWN, SHOWN, st(), SHOWN, LIST, LEARNED]), [])

    def test_inv2_bare_english_enter(self):
        shown = st(preedit="cart", candidates=["cat", "cart"], candidate_window_visible=True)
        learned = st(committed=["cart"], user_dict_entries=1, user_dict_uses=1)
        self.assertEqual(kinds("rust", case(T("cat"), K("Enter")), [shown, learned]), [("INV-2", "write")])
        self.assertEqual(kinds("rust", case(T("cat"), K("2")), [shown, learned]), [])
        self.assertEqual(kinds("rust", case(T("ji3"), K("Enter")), [LIST, LEARNED]), [])

    def test_inv3_click_on_a_hidden_window(self):
        c = case(T("ji3"), click(2))
        self.assertEqual(kinds("swift", c, [SHOWN, LEARNED]), [("INV-3", "write"), ("INV-3", "commit"), ("INV-3", "state")])
        self.assertEqual(kinds("swift", c, [SHOWN, SHOWN]), [])
        self.assertEqual(kinds("swift", c, [LIST, LEARNED]), [])

    def test_inv4_empty_retype_slot(self):
        c = case(T("su3cl3"), PAUSE, K("Left"), K("Backspace"), K("Enter"))
        full, focus, slot = st(preedit="你好"), st(preedit="你好", focus_text="好"), st(preedit="你")
        def end(**kw):
            return kinds("swift", c, [full, full, focus, slot, st(**kw)])
        self.assertEqual(end(committed=["你好"]), [])
        self.assertEqual(end(committed=["你"]), [("INV-4", "restore-drop")])
        self.assertEqual(end(), [("INV-4", "restore-drop")])
        self.assertEqual(end(committed=["你好"], user_dict_entries=1, user_dict_uses=1), [("INV-4", "restore-write")])

    def test_inv4_one_character_slot_and_esc(self):
        steps = (T("ji3"), PAUSE, K("Left"), K("Backspace"))
        before = [SHOWN, SHOWN, st(preedit="我", focus_text="我"), st()]
        self.assertEqual(kinds("rust", case(*steps, K("Enter")), before + [st(committed=["我"])]), [])
        self.assertEqual(kinds("rust", case(*steps, K("Enter")), before + [st()]), [("INV-4", "restore-drop")])
        self.assertEqual(kinds("rust", case(*steps, K("Esc")), before + [SHOWN]), [])
        self.assertEqual(kinds("rust", case(*steps, K("Esc")), before + [st()]), [("INV-4", "esc-drop")])
        self.assertEqual(kinds("rust", case(T("ji3"), K("Esc")), [SHOWN, st(committed=["我"])]), [("INV-4", "esc-commit")])


class Allowlist(unittest.TestCase):
    def setUp(self):
        self.pending = json.loads((CONTRACTS / "pending_divergences.json").read_text(encoding="utf-8"))

    def diff(self, c, sw, ru):
        return pd.compare(c, sw, ru, {"ji3"})[0]

    def test_allowed_ids_are_open_and_never_ruled(self):
        is_open = {d["id"] for d in self.pending["divergences"]}
        ruled = {d["id"] for d in self.pending["resolved"]}
        ids = set(pd.ALLOWED) - {"A-01"}
        self.assertLessEqual(ids, is_open)
        self.assertFalse(ids & ruled)
        self.assertEqual(ruled - {"PD-09"}, pd.gd.RESOLVED)

    def test_text_and_dictionary_may_differ_only_where_the_repro_shows_it(self):
        for d in self.pending["divergences"]:
            fields = pd.ALLOWED.get(d["id"], (set(), None))[0]
            a, b = d["swift_v0.1.3"], d["rust_0.2.1"]
            for f in ("committed", "user_dict_entries"):
                if f in fields and (d["id"], f) != ("PD-29", "committed"):  # a fast Enter commits the patched text
                    self.assertNotEqual(a.get(f), b.get(f), "%s %s" % (d["id"], f))

    def test_pd24_matches_only_its_recorded_outcome(self):
        c = case(T("ji3"), K("Down"), K("Esc"))
        kept = {**LIST, "candidate_window_visible": False}
        def end(x, y):
            d = self.diff(c, [LIST, LIST, x], [LIST, LIST, y])
            return d["kind"], d["family"]
        self.assertEqual(end(kept, st()), ("allowed", "PD-24"))
        self.assertEqual(end(kept, st(committed=["握"]))[0], "unclassified")
        self.assertEqual(end(st(), kept)[0], "unclassified")  # the engines swapped roles
        self.assertEqual(end({**kept, "preedit": "錯誤"}, st())[0], "unclassified")
        self.assertEqual(end(LIST, st())[0], "unclassified")  # the list stays open
        self.assertEqual(end({**kept, "focus_text": "握"}, st())[0], "unclassified")
        self.assertEqual(end(SHOWN, st())[0], "unclassified")  # back to row 1: not recorded in PD-24

    def test_pd24_on_the_recorded_trace_of_p3_0033(self):
        # `184184 ji3 {pause} {Down} {Esc}`, the real preedit, rows and window of both engines (seed 272).
        rows = ["爸爸我", "爸爸握", "八八我", "試爸爸我", "ㄅㄚˋㄅㄚˋㄨㄛˇ", "184184ji3"]
        c = case(T("184184"), T("ji3"), PAUSE, K("Down"), K("Esc"))
        closed = st(preedit="爸爸我", candidates=rows)
        opened = {**closed, "candidate_window_visible": True}
        r_closed = st(preedit="爸爸我", candidates=rows[:3] + rows[-1:])
        sw = [st(preedit="爸爸", candidates=["爸爸"]), closed, closed, opened]
        ru = [st(preedit="184184"), st(preedit="184184ji3"), r_closed, {**r_closed, "candidate_window_visible": True}]
        keys = {"184184", "ji3", "184184ji3"}
        real = pd.compare(c, sw + [closed], ru + [st()], keys)[0]
        self.assertEqual((real["kind"], real["family"], real["step"]), ("allowed", "PD-24", 4))
        failures, allowed, _, _ = pd.evaluate(c, sw + [{**closed, "preedit": "錯誤"}], ru + [st()], keys)
        self.assertIsNone(allowed)
        self.assertEqual([(f["inv"], f["step"]) for f in failures], [("INV-5", 4)])

    def retype(self, number, x, y, *more, before="你好", after="你"):
        """Retype the focused character with `number`; x and y are the states after the last step."""
        full, slot = st(preedit=before, candidates=[before]), st(preedit=after)
        focus = st(preedit=before, candidates=["好"], focus_text="好")
        c = case(T("su3cl3"), K("Left"), K("Backspace"), T(number), *more)
        same = [full, focus, slot] + [st(preedit=after + number)] * len(more)
        return pd.evaluate(c, same + [x], same + [y], {"su3cl3"})

    def test_pd17_allows_only_the_space_at_the_retyped_number(self):
        def end(number, a, b, **kw):
            failures, allowed, _, _ = self.retype(number, st(committed=[a]), st(committed=[b]), K("Enter"), **kw)
            return allowed["family"] if allowed else [f["inv"] for f in failures]
        # The real outcomes of both engines.
        self.assertEqual(end("0912345678", "你 0912345678", "你0912345678"), "PD-17")
        self.assertEqual(end("02-2345-6789", "你 02-2345-6789", "你02-2345-6789"), "PD-17")
        self.assertEqual(end("2026", "你 2026 我", "你2026我", before="你好我", after="你我"), "PD-17")
        self.assertEqual(end("2026", "2026 好我", "2026好我", before="好好我", after="好我"), "PD-17")
        for a in ("你  2026", "你 2026 ", "你 20 26", "你2 026", " 你2026", "你 2027", "妳 2026"):
            self.assertEqual(end("2026", a, "你2026"), ["INV-5"], a)
        self.assertEqual(end("2026", "你 我2026", "你我2026"), ["INV-5"])
        self.assertEqual(end("2026", "你2026", "你 2026"), ["INV-5"])  # the engines swapped roles
        self.assertEqual(end("ji3", "你 2026", "你2026"), ["INV-5"])  # another text was retyped

    def test_pd17_never_hides_a_missing_or_extra_commit(self):
        done, open_ = st(committed=["你好 2026"]), st(preedit="你好2026")
        for x, y in ((done, open_), (done, st()), (st(preedit="你好 2026"), st(committed=["你好2026"])),
                     (done, st(committed=["你好", "2026"])), (done, st(committed=["你好2026"], preedit="你好2026"))):
            failures, allowed, _, _ = self.retype("2026", x, y, K("Enter"), before="你好好", after="你好")
            self.assertIsNone(allowed, y)
            self.assertEqual([f["inv"] for f in failures], ["INV-5"], y)

    def test_pd17_needs_an_active_numeric_retype(self):
        s = st(preedit="你好2026", candidates=["你好2026"])
        c = case(T("su3cl32026"), K("Enter"))
        for wrong in (st(committed=["你好2026"]), s):
            d = self.diff(c, [s, st(committed=["你好 2026"])], [s, wrong])
            self.assertEqual(d["kind"], "unclassified")

    def test_pd07_needs_each_engine_to_take_its_own_row(self):
        a = st(preedit="爸爸", candidates=["爸爸", "爸爸試"], candidate_window_visible=True)
        b = st(preedit="爸爸", candidates=["爸爸", "八八"], candidate_window_visible=True)
        c = case(T("ji3"), K("Down"))
        self.assertEqual(self.diff(c, [a, {**a, "preedit": "爸爸試"}], [b, {**b, "preedit": "八八"}])["family"], "PD-07")
        self.assertNotEqual(self.diff(c, [a, {**a, "preedit": "爸"}], [b, {**b, "preedit": "八八"}])["kind"], "allowed")
        c = case(T("ji3"), click(2))
        self.assertEqual(self.diff(c, [a, st(committed=["爸爸試"])], [b, st(committed=["八八"])])["family"], "PD-07")
        self.assertNotEqual(self.diff(c, [a, st(committed=["爸爸試"])], [b, st(committed=["爸爸"])])["kind"], "allowed")
        self.assertNotEqual(self.diff(c, [a, st(committed=["爸爸試"])], [b, b])["kind"], "allowed")

    def test_pd29_allows_only_the_learned_phrase(self):
        c = case({"seed": {"keys": "su3cl3", "text": "妳好"}}, T("su3cl3ji3"), K("Enter"))
        def end(text):
            s = st(preedit="你好我")
            return self.diff(c, [st(), s, st(committed=[text])], [st(), s, st(committed=["你好我"])])["kind"]
        self.assertEqual(end("妳好我"), "allowed")
        self.assertNotEqual(end("妳好"), "allowed")
        self.assertNotEqual(end("妳好握"), "allowed")

    def test_a_review_key_is_never_hidden_by_the_pre_reply_tolerance(self):
        c = case(T("ji3"), K("Up"))
        raw = st(preedit="ji3")
        d = self.diff(c, [SHOWN, {**SHOWN, "candidate_window_visible": True}], [raw, raw])
        self.assertEqual(d["family"], "PD-13")

    def test_pd30_matches_only_the_toggle_step(self):
        c = case(T("ji3"), secure(True))
        self.assertEqual(self.diff(c, [SHOWN, SHOWN], [SHOWN, st()])["family"], "PD-30")
        self.assertEqual(self.diff(c, [SHOWN, st(committed=["我"])], [SHOWN, st()])["kind"], "unclassified")

    def test_ruled_behaviour_is_a_regression(self):
        d = self.diff(case(T("ji3"), click(2)), [SHOWN, DONE], [SHOWN, SHOWN])
        self.assertEqual((d["kind"], d["family"]), ("regression", "PD-06"))

    def test_pd02_regression_needs_a_typed_english_token(self):
        def end(keys, top):
            raw = st(preedit=keys)
            c = case(T(keys), PAUSE)
            got = pd.compare(c, [raw, st(preedit=keys, candidates=[top])], [raw, st(preedit=keys, candidates=["re"])], {keys})[0]
            return got["kind"], got["family"]
        self.assertEqual(end("rex", "rex"), ("regression", "PD-02"))
        self.assertEqual(end("https://taipo.dev", "//taipo.dev"), ("unclassified", "near PD-02"))

    def test_a_backspace_alone_does_not_make_a_pd23_regression(self):
        c = case(T("ji3"), K("Backspace"), T("3"), K("Enter"))
        d = self.diff(c, [SHOWN, SHOWN, SHOWN, st(committed=["我"])], [SHOWN, SHOWN, SHOWN, st()])
        self.assertEqual(d["kind"], "unclassified")
        slot = st(preedit="")
        c = case(T("ji3"), K("Left"), K("Backspace"), K("Enter"))
        focus = st(preedit="我", candidates=ROWS, focus_text="我")
        d = self.diff(c, [SHOWN, focus, slot, st()], [SHOWN, focus, slot, st(committed=["我"])])
        self.assertEqual((d["kind"], d["family"]), ("regression", "PD-23"))

    def test_dropped_and_duplicated_commit_are_not_allowed(self):
        c = case(T("ji3"), PAUSE, K("Enter"))
        for wrong in ([], ["我", "我"], ["我我"]):
            d = self.diff(c, [SHOWN, SHOWN, st(committed=["我"])], [SHOWN, SHOWN, st(committed=wrong)])
            self.assertNotEqual(d["kind"], "allowed", wrong)

    def test_pre_reply_tolerance_hides_only_the_preview(self):
        raw = st(preedit="ji3")
        got = pd.compare(case(T("ji3")), [SHOWN], [raw], {"ji3"})
        self.assertEqual((got[0], got[2]), (None, True))
        self.assertIsNotNone(self.diff(case(T("ji3")), [SHOWN], [{**raw, "handled": False}]))

    def test_a_wrong_or_late_preview_is_not_tolerated(self):
        c = case(T("ji3"), PAUSE)
        raw = st(preedit="ji3")
        def end(*ru, steps=c):
            return pd.compare(steps, [SHOWN] * len(ru), list(ru), {"ji3"})[0]
        self.assertIsNone(end(raw, SHOWN))
        for wrong in (st(preedit="xyz"), st(preedit="xyz", candidates=["xyz"]), raw, st(preedit="ji3", candidates=["ji3"])):
            d = end(raw, wrong)  # the model answered `ji3`, so the keys may not stay either
            self.assertEqual((d["inv"], d["kind"], d["step"]), ("INV-5", "unclassified", 1), wrong["preedit"])
        self.assertEqual(end(st(preedit="xyz"))["step"], 0)  # not the typed keys, before any reply
        self.assertEqual(end(raw, st(preedit="ji3"), steps=case(T("ji3"), K("Backspace")))["step"], 1)
        self.assertIsNone(end(raw, st(preedit="ji"), steps=case(T("ji3"), K("Backspace"))))
        self.assertEqual(end(raw, SHOWN, raw, steps=case(T("ji3"), PAUSE, PAUSE))["step"], 2)

    def test_typed_keys_are_followed_through_an_open_list(self):
        # A digit picks a row and, in Vim mode, h/j/k/l move: those keys never reach the composition.
        cat = st(preedit="cat", candidates=["cat", "cart"], candidate_window_visible=True)
        def end(keys, y, vim=False):
            x = st(preedit="我", candidates=ROWS, committed=y["committed"])
            c = case(T("cat"), T(keys), **({"vim_mode": True} if vim else {}))
            return pd.compare(c, [cat, x], [cat, y], {"cat"})[0]
        self.assertIsNone(end("2026", st(preedit="026", committed=["cart"])))
        self.assertIsNotNone(end("2026", st(preedit="2026", committed=["cart"])))
        self.assertIsNone(end("ji3", st(preedit="cati3"), vim=True))
        self.assertIsNotNone(end("ji3", st(preedit="cati3")))
        self.assertIsNone(end("ji3", st(preedit="catji3")))

    def test_protected_digits_get_no_reply_and_may_differ_only_in_the_row(self):
        number = "0912345678"
        c = case(T(number), PAUSE)
        x, y = st(preedit=number, candidates=[number]), st(preedit=number)
        self.assertIsNone(pd.compare(c, [x, x], [y, y], {number})[0])
        self.assertIsNotNone(pd.compare(c, [x, {**x, "preedit": "零九一二"}], [y, y], {number})[0])
        self.assertIsNotNone(pd.compare(c, [x, x], [y, st(preedit="091234567")], {number})[0])

    def test_repeated_write_on_one_engine_fails(self):
        c = case(T("ji3"), K("Down"), K("2"))
        twice = {**LEARNED, "user_dict_uses": 2}
        for a, b in ((LEARNED, twice), (twice, LEARNED)):
            d = self.diff(c, [SHOWN, LIST, a], [SHOWN, LIST, b])
            self.assertEqual((d["kind"], d["fields"]), ("unclassified", ["user_dict_uses"]))
        # Also when each engine took its own row (PD-07).
        other = {**LIST, "candidates": ["我", "捰"], "preedit": "我"}
        mine = {**LIST, "preedit": "我"}
        def end(uses):
            return self.diff(c, [SHOWN, mine, LEARNED], [SHOWN, other, st(committed=["捰"], user_dict_entries=1, user_dict_uses=uses)])
        self.assertEqual(end(1)["family"], "PD-07")
        self.assertEqual(end(2)["kind"], "unclassified")

    def test_a01_needs_keys_outside_the_mock(self):
        def end(keys):
            return self.diff(case(T(keys), K("Enter")), [SHOWN, st(committed=["我"])], [st(preedit=keys), st(committed=[keys])])
        self.assertEqual(end("ji4")["family"], "A-01")
        self.assertNotEqual(end("ji3")["kind"], "allowed")


class Runner(unittest.TestCase):
    def test_a_short_or_missing_trace_fails_loudly(self):
        with tempfile.TemporaryDirectory() as tmp:
            e = pd.Engines(work=tmp)
            row = json.dumps({"id": "X", "step": 0, "state": {k: v for k, v in st().items() if k != "candidates_first"}})
            e._cmd = lambda engine: ([sys.executable, "-c", "import os; open(os.environ['TAIPO_GOLDEN_TRACE'],'w').write(%r)" % (row + "\n")], tmp)
            with self.assertRaisesRegex(pd.RunnerError, "1 trace rows for 1 steps"):
                e.trace([case(T("ji3"))])
            e._cmd = lambda engine: ([sys.executable, "-c", "pass"], tmp)
            with self.assertRaisesRegex(pd.RunnerError, "wrote no trace"):
                e.trace([case(T("ji3"))])

    def test_export_is_a_golden_case_with_the_required_value(self):
        c = {**case(*Invariants.PD04), "mock_model": "persona"}
        states = [SHOWN, SHOWN, SHOWN, LIST, LIST, LIST, LIST, LEARNED]
        f = pd.check_engine("swift", c, states)[0]
        got = pd.export(c, f, "P5-0001", states, states)
        self.assertEqual(got["cases"][0]["expect"], {"user_dict_entries": 0})
        self.assertLessEqual(set(got["cases"][0]), {"id", "group", "description", "config", "mock_model", "steps", "expect"})


if __name__ == "__main__":
    unittest.main()
