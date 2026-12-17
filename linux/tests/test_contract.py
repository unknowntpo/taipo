"""Frozen JSON contract (tests/fixtures/*.json) against every implementation.
Python composer always; the Rust core when libtaipo_core is built (TAIPO_CORE_LIB or rust/target/*)."""
import json
import os

import pytest

import contract
from taipo_linux import guards, k2t

CASES = contract.load("composer_cases.json")
IMPLS = ["python", "rust"]


def _no_core():
    # CI sets TAIPO_REQUIRE_CORE=1 so a missing build fails instead of silently skipping the Rust rows.
    if os.environ.get("TAIPO_REQUIRE_CORE") == "1":
        pytest.fail("libtaipo_core not built but TAIPO_REQUIRE_CORE=1")
    pytest.skip("libtaipo_core not built (cargo build --release in linux/rust)")


def _impl(kind, tmp_path):
    if kind == "rust":
        if contract.core_lib() is None:
            _no_core()
        return contract.RustCore(CASES["env"], tmp_path)
    return contract.PyComposer(CASES["env"], tmp_path)


@pytest.mark.parametrize("kind", IMPLS)
@pytest.mark.parametrize("case", CASES["cases"], ids=[c["name"] for c in CASES["cases"]])
def test_composer_contract(kind, case, tmp_path):
    if kind not in case.get("impls", IMPLS):
        pytest.skip(f"{case['name']}: {kind} does not implement this behaviour")
    impl = _impl(kind, tmp_path)
    try:
        contract.run_case(impl, case)
    finally:
        getattr(impl, "close", lambda: None)()


G = contract.load("guards.json")["cases"]
T = contract.load("k2t_text.json")["cases"]


def _rust():
    lib = contract.core_lib()
    if lib is None:
        _no_core()
    return lib


@pytest.mark.parametrize("kind", IMPLS)
def test_guards_contract(kind):
    if kind == "python":
        f = {"protected_digits": guards.is_protected_digits, "verbatim_first": guards.is_verbatim_first,
             "bare_ascii": guards.is_bare_single_token_ascii}
        learn = guards.is_short_auto_learnable
    else:
        lib = _rust()
        f = {"protected_digits": lambda s: bool(lib.taipo_guard_protected_digits(s.encode())),
             "verbatim_first": lambda s: bool(lib.taipo_guard_verbatim_first(s.encode())),
             "bare_ascii": lambda s: bool(lib.taipo_guard_bare_ascii(s.encode()))}
        learn = lambda k, t: bool(lib.taipo_guard_short_learnable(k.encode(), t.encode()))  # noqa: E731
    for name, fn in f.items():
        for s, want in G[name].items():
            assert fn(s) is want, (name, s)
    for k, t, want in G["short_learnable"]:
        assert learn(k, t) is want, (k, t)


@pytest.mark.parametrize("kind", IMPLS)
def test_k2t_text_contract(kind):
    if kind == "python":
        strip, filt, coll, tone1 = (k2t.strip_redundant_tone_spaces, k2t.output_filter,
                                    k2t.collapse_inter_cjk_spaces, k2t._tone1_syllable)
        rerank = lambda c, k: [[t, s] for t, s in k2t.rerank_by_keystroke_coverage([tuple(x) for x in c], k)]  # noqa: E731
    else:
        lib, ts = _rust(), contract.take_str
        strip = lambda s: ts(lib.taipo_text_strip_tone_spaces(s.encode()))  # noqa: E731
        filt = lambda t, k: ts(lib.taipo_text_output_filter(t.encode(), k.encode()))  # noqa: E731
        coll = lambda s: ts(lib.taipo_text_collapse_cjk_spaces(s.encode()))  # noqa: E731
        tone1 = lambda w: bool(lib.taipo_text_tone1_syllable(w.encode()))  # noqa: E731
        rerank = lambda c, k: json.loads(ts(lib.taipo_text_rerank(json.dumps(c, ensure_ascii=False).encode(), k.encode())))  # noqa: E731
    for s, want in T["strip_redundant_tone_spaces"].items():
        assert strip(s) == want, s
    for text, keys, want in T["output_filter"]:
        assert filt(text, keys) == want, (text, keys)
    for s, want in T["collapse_inter_cjk_spaces"].items():
        assert coll(s) == want, s
    for w, want in T["tone1_syllable"].items():
        assert tone1(w) is want, w
    for cands, keys, want in T["rerank"]:
        got = rerank(cands, keys)
        assert [g[0] for g in got] == [w[0] for w in want], (cands, keys)
        assert all(abs(g[1] - w[1]) < 1e-9 for g, w in zip(got, want))
