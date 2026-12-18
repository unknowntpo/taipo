#!/usr/bin/env python3
"""Item #232 differential diff: compare Swift and Rust per-step traces of one corpus.

Compared fields are the language-neutral observable state of the golden contract. Full candidate
lists are not compared (the Swift rule engine adds rows the Rust core never has); `candidates_first` is.
Each diverging sequence is cut at its first diverging step, clustered by a signature (field, trigger
key, both previous modes) and attributed to a family of contracts/composition-golden/
pending_divergences.json by the predicates in `FAMILIES` (first match wins; "unclassified" otherwise).

Tolerated at every step (not a first divergence):
  PD-01  the Rust core has no model reply yet (no candidates) while composing without a focus: it
         shows the raw keys and opens no list; the Swift rule engine already shows a conversion.
  A-01   harness artifact: keys outside the mock table get no model answer, so the Rust list is only
         the raw keys (the real model always answers). Treated like PD-01.
  With a Rust focus and a closed list (no candidates shown) only `candidates_first` is skipped.
Usage: diff.py <corpus.json> <swift.jsonl> <rust.jsonl>  (JSON report on stdout)
"""
import json, re, sys
from collections import Counter, OrderedDict

FIELDS = ["committed", "preedit", "focus_text", "candidate_window_visible", "user_dict_entries", "handled", "candidates_first"]
PREVIEW = ("preedit", "candidates_first", "focus_text", "candidate_window_visible")
CJK = re.compile(r"[\u3400-\u9fff]")

def load(path):
    out = {}
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()
    for line in lines:
        if line.strip():
            r = json.loads(line)
            st = r["state"]
            st["candidates_first"] = st["candidates"][0] if st["candidates"] else None
            out.setdefault(r["id"], []).append(st)
    return out

def step_label(s):
    (op, arg), = s.items()
    return {"type": arg, "key": "{%s}" % arg, "flush": "{pause}", "select": "{click %s}" % arg,
            "secure": "{secure %s}" % arg, "seed": "{seed}", "expect": ""}.get(op, op)

def norm(s):
    (op, arg), = s.items()
    if op == "type":
        return "typing"
    if op == "key" and len(arg) == 1 and arg in "123456789":
        return "{digit}"
    return step_label(s)

def mode(st):
    if st is None:
        return "new"
    if st["preedit"] == "":
        return "idle"
    if st["focus_text"] is not None:
        return "focus+list" if st["candidate_window_visible"] else "focus"
    return "list" if st["candidate_window_visible"] else "composing"

def raw_only(st):
    return st["preedit"] != "" and (not st["candidates"] or st["candidates"] == [st["preedit"]])

def new_commit(st, prev):
    n = len(prev["committed"]) if prev else 0
    return st["committed"][n:]

def key(e):
    (op, arg), = e["step"].items()
    return arg if op == "key" else None

# Family predicates over one first divergence: e = {step, prev_steps, x, y, px, py, cfg}.
def f_secure(e): return any("secure" in s and s["secure"] for s in e["prev_steps"]) and e["y"]["handled"] is False
def f_ascii_rank(e):
    return "flush" in e["step"] and e["x"]["candidates_first"] != e["y"]["candidates_first"] \
        and not CJK.search(e["x"]["preedit"] + e["y"]["preedit"])
def f_ascii_fast_enter(e):
    # PD-03 is an Enter while plainly composing (no focus, no open list) on both engines.
    a, b = new_commit(e["x"], e["px"]), new_commit(e["y"], e["py"])
    return key(e) == "Enter" and a != b and a and b and not CJK.search(a[0] + b[0]) \
        and mode(e["px"]) == "composing" and mode(e["py"]) == "composing"
def f_mock_gap(e):
    # A-01: the Rust side commits or shows its raw keys because the mock had no answer.
    b = new_commit(e["y"], e["py"]) or [e["y"]["preedit"]]
    return e["py"] is not None and raw_only(e["py"]) and b and b[0] and not CJK.search(b[0]) \
        and CJK.search("".join(new_commit(e["x"], e["px"])) + e["x"]["preedit"]) is not None
def f_equals_composing(e):
    # PD-05: one engine passes `=` to the app and the other keeps it (a commit text that differs
    # for an earlier reason while both pass `=` is not PD-05).
    return key(e) == "=" and e["px"]["preedit"] != "" and not e["px"]["candidate_window_visible"] \
        and e["x"]["handled"] is False and e["y"]["handled"] is not False
def f_equals_idle(e): return key(e) == "=" and e["px"]["preedit"] == "" and e["x"]["handled"] != e["y"]["handled"]
def f_click_hidden(e): return "select" in e["step"] and not e["px"]["candidate_window_visible"] and e["x"]["committed"] != e["y"]["committed"]
def f_rows(e):
    return ("select" in e["step"] or (key(e) or "x") in "123456789") and e["px"]["candidate_window_visible"] \
        and e["py"]["candidate_window_visible"] and e["px"]["focus_text"] is None and e["x"]["committed"] != e["y"]["committed"]
def f_left_closed(e): return key(e) == "Left" and mode(e["px"]) == "composing" and mode(e["x"]) != mode(e["y"])
def f_opaque_stop(e):
    return key(e) in ("Left", "Right", "h", "l") and e["x"]["focus_text"] and not CJK.search(e["x"]["focus_text"]) and e["y"]["focus_text"] is None
def f_down_focus(e): return key(e) in ("Down", "j") and mode(e["px"]) == "focus" and mode(e["py"]) == "focus"
def f_tab_compose(e): return key(e) == "Tab" and mode(e["px"]) == "composing" and e["x"]["handled"] is not False
def f_tab_list(e): return key(e) == "Tab" and mode(e["px"]) == "list" and e["x"]["handled"] is not False
def f_tab_ascii(e): return key(e) == "Tab" and e["x"]["handled"] is False
def f_tab_vim_focus(e): return key(e) == "Tab" and e["px"]["focus_text"] is not None
def f_up_closed(e): return key(e) in ("Up", "k") and mode(e["px"]) == "composing" and mode(e["x"]) != mode(e["y"])
def f_up_first_row(e): return key(e) in ("Up", "k") and mode(e["px"]) == "list" and e["x"]["preedit"] != e["y"]["preedit"]
def f_space_focus_list(e): return key(e) == "Space" and mode(e["px"]) == "focus+list" and mode(e["py"]) == "focus+list"
def f_esc_list(e): return key(e) == "Esc" and mode(e["px"]) == "list"
def f_esc_focus(e): return key(e) == "Esc" and e["px"]["focus_text"] is not None
def f_retype(e):
    labels = [norm(s) for s in e["prev_steps"]]
    return "{Backspace}" in labels and e["px"]["focus_text"] is None and e["px"]["preedit"] != "" and not e["px"]["candidate_window_visible"] \
        and key(e) in ("Space", None) and "type" not in e["step"]
def f_digit_space(e):
    return any(re.search(r"\d [\u3400-\u9fff]|[\u3400-\u9fff] \d", t) for t in new_commit(e["x"], e["px"]) + [e["x"]["preedit"]])
def f_char_order(e): return key(e) in ("Down", "j") and mode(e["px"]) == "focus+list" and e["x"]["preedit"] != e["y"]["preedit"]
def f_page(e): return key(e) in ("=", "-") and (e["px"]["candidate_window_visible"] or e["px"]["focus_text"] is not None)
def f_seed_patch(e): return any("seed" in s for s in e["prev_steps"]) and e["x"]["preedit"] != e["y"]["preedit"] and "flush" in e["step"]
def f_vim_enter(e): return e["cfg"].get("vim_mode") and key(e) == "Enter" and e["px"]["focus_text"] is not None and e["x"]["committed"] == e["px"]["committed"]
def f_vim_digit(e): return e["cfg"].get("vim_mode") and (key(e) or "x") in "123456789" and e["x"]["committed"] != e["y"]["committed"]
def f_empty_retype_enter(e): return key(e) == "Enter" and "{Backspace}" in [norm(s) for s in e["prev_steps"][-3:]] and e["x"]["committed"] != e["y"]["committed"]

FAMILIES = [
    ("PD-04", f_secure), ("PD-29", f_seed_patch), ("PD-02", f_ascii_rank), ("PD-03", f_ascii_fast_enter),
    ("PD-05", f_equals_composing), ("PD-27", f_equals_idle), ("PD-06", f_click_hidden), ("PD-07", f_rows),
    ("PD-22", f_opaque_stop), ("PD-08", f_left_closed), ("PD-09", f_down_focus), ("PD-12", f_tab_ascii),
    ("PD-28", f_tab_vim_focus), ("PD-10", f_tab_compose), ("PD-11", f_tab_list), ("PD-13", f_up_closed),
    ("PD-25", f_up_first_row), ("PD-14", f_space_focus_list), ("PD-24", f_esc_list), ("PD-15", f_esc_focus),
    ("PD-17", f_digit_space), ("PD-23", f_empty_retype_enter), ("PD-16", f_retype), ("PD-21", f_char_order),
    ("PD-26", f_page), ("PD-19", f_vim_enter), ("PD-20", f_vim_digit), ("A-01", f_mock_gap),
]

# Families the owner ruled on (Item #232 Phase 0.5): both engines now behave the same, so their
# predicates can match only by coincidence. A sequence that matches one of them and also diverges
# only because the mock has no answer for its keys (A-01) is counted as A-01.
RESOLVED = {"PD-02", "PD-03", "PD-04", "PD-05", "PD-06", "PD-08", "PD-23", "PD-27"}

def classify(e):
    for name, pred in FAMILIES:
        try:
            if pred(e):
                return "A-01" if name in RESOLVED and f_mock_gap(e) else name
        except (TypeError, KeyError):
            continue
    return "unclassified"

def main():
    corpus = json.load(open(sys.argv[1], encoding="utf-8"))["cases"]
    sw, ru = load(sys.argv[2]), load(sys.argv[3])
    clusters, families = OrderedDict(), OrderedDict()
    tolerated = []
    diverged = 0
    for case in corpus:
        cid = case["id"]
        steps = case["steps"] + [{"expect": {}}]
        a, b = sw.get(cid, []), ru.get(cid, [])
        if len(a) != len(steps) or len(b) != len(steps):
            clusters.setdefault("runner-error", []).append({"id": cid})
            diverged += 1
            continue
        px = py = None
        seen = False
        for i, (x, y) in enumerate(zip(a, b)):
            diff = [f for f in FIELDS if x[f] != y[f]]
            if y["focus_text"] is None and raw_only(y):
                skip = [f for f in diff if f in PREVIEW]
            elif y["focus_text"] is not None and not y["candidate_window_visible"]:
                skip = [f for f in diff if f == "candidates_first"]
            else:
                skip = []
            if skip:
                if not seen:
                    seen = True
                    tolerated.append(cid)
                diff = [f for f in diff if f not in skip]
            if diff:
                diverged += 1
                e = {"step": steps[i], "prev_steps": steps[:i], "x": x, "y": y, "px": px, "py": py, "cfg": case.get("config", {})}
                fam = classify(e)
                sig = "%s after %s [swift was %s, rust was %s]" % (diff[0], norm(steps[i]), mode(px), mode(py))
                ex = {"id": cid, "step": i, "family": fam, "fields": diff,
                      "repro": "".join(step_label(s) for s in steps[:i + 1]), "config": case.get("config", {}),
                      "swift": {k: x[k] for k in diff}, "rust": {k: y[k] for k in diff}}
                clusters.setdefault(sig, []).append(ex)
                families.setdefault(fam, []).append(ex)
                break
            px, py = x, y
    short = lambda v: sorted(v, key=lambda e: len(e.get("repro", "")))[:3]
    report = {
        "summary": "%d sequences, %d diverge (first divergence after the tolerated pre-reply preview), %d clusters, %d families; %d sequences show the tolerated pre-reply preview difference (PD-01 / A-01)"
                   % (len(corpus), diverged, len(clusters), len(families), len(tolerated)),
        "family_counts": dict(Counter({k: len(v) for k, v in families.items()}).most_common()),
        "families": [{"family": k, "count": len(v), "examples": short(v)} for k, v in sorted(families.items(), key=lambda kv: -len(kv[1]))],
        "clusters": [{"signature": k, "count": len(v), "examples": short(v)} for k, v in sorted(clusters.items(), key=lambda kv: -len(kv[1]))],
    }
    json.dump(report, sys.stdout, ensure_ascii=False, indent=1)

if __name__ == "__main__":
    main()
