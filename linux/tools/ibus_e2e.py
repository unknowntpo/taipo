"""E2E through an ibus-daemon on a private InputContext. Run by tools/isolated_ibus_e2e.sh, which
points XDG dirs at a temp dir, so learning writes a throwaway user.json."""
import os
import stat
import sys
import time
from pathlib import Path

import gi

gi.require_version("IBus", "1.0")
from gi.repository import GLib, IBus  # noqa: E402

IBus.init()
bus = IBus.Bus()
assert bus.is_connected(), "no ibus-daemon"
print("taipo listed by daemon:", "taipo" in [e.get_name() for e in bus.list_engines()])
ic = bus.create_input_context("taipo-e2e")
ic.set_capabilities(IBus.Capabilite.PREEDIT_TEXT | IBus.Capabilite.LOOKUP_TABLE | IBus.Capabilite.FOCUS
                    | IBus.Capabilite.AUXILIARY_TEXT)
commits, state = [], {"pre": "", "table": [], "cursor": 0, "aux": "", "focus": None}
ic.connect("commit-text", lambda _ic, t: commits.append(t.get_text()))


def _preedit(_ic, t, _c, v):
    state["pre"] = t.get_text() if v else ""
    state["caret"] = _c
    state["focus"] = None  # review mode: the focused range carries a background attribute
    attrs = t.get_attributes()
    for i in range(64):
        a = attrs.get(i) if attrs else None
        if a is None:
            break
        if a.get_attr_type() == IBus.AttrType.BACKGROUND:
            state["focus"] = (a.get_start_index(), a.get_end_index())


ic.connect("update-preedit-text", _preedit)
ic.connect("hide-preedit-text", lambda _ic: state.update(pre="", focus=None))


def _table(_ic, tb, v):
    state["table"] = [tb.get_candidate(i).get_text() for i in range(tb.get_number_of_candidates())] if v else []
    state["cursor"] = tb.get_cursor_pos()


ic.connect("update-lookup-table", _table)
ic.connect("hide-lookup-table", lambda _ic: state.__setitem__("table", []))
ic.connect("update-auxiliary-text", lambda _ic, t, v: state.__setitem__("aux", t.get_text() if v else ""))
ctx = GLib.MainContext.default()


def pump(sec):
    end = time.time() + sec
    while time.time() < end:
        ctx.iteration(False)
        time.sleep(0.005)


handled = []


def key(name, release_too=True, hold=0.0):
    kv = IBus.unicode_to_keyval(name) if len(name) == 1 else IBus.keyval_from_name(name)
    handled.append(ic.process_key_event(kv, 0, 0))
    if hold:
        pump(hold)
    if release_too:
        ic.process_key_event(kv, 0, IBus.ModifierType.RELEASE_MASK)
    pump(0.01)


def typ(s):
    for ch in s:
        key(ch)


ic.focus_in()
ic.set_engine("taipo")
for _ in range(100):
    pump(0.1)
    e = ic.get_engine()
    if e and e.get_name() == "taipo":
        break
    ic.set_engine("taipo")
print("engine:", ic.get_engine().get_name() if ic.get_engine() else None)
ic.focus_in()
pump(0.3)
typ("su")
pump(0.3)
key("Escape")
fails = 0


def check(label, ok, detail=""):
    global fails
    fails += 0 if ok else 1
    print(f"{'PASS' if ok else 'FAIL'} {label} {detail}")


def case(label, keys, actions, want=None):
    commits.clear()
    typ(keys)
    for a in actions:
        if a == "pause":
            pump(0.6)
        else:
            key(a)
            pump(0.25)
    got = commits[-1] if commits else None
    check(label, (got is not None) if want is None else (got == want),
          f"commit={got!r} want={want!r} table={state['table'][:4]}")
    return got


case("fast-enter su3cl3", "su3cl3", ["Return"], "你好")
case("pause+enter npm", "ji3m/4 npm 5j; wl4ru04", ["pause", "Return"], "我用 npm 裝套件")
got = case("pause+down+down+enter", "su3cl3", ["pause", "Down", "Down", "Return"], None)
case("non-ASCII Enter pick of row 2 learned (macOS parity)", "su3cl3", ["Return"], got)
case("digit select", "184184", ["pause", "Tab", "1"], "爸爸")
case("english word", "youtube", ["Return"], "youtube")
case("phone number verbatim", "0912345678", ["Return"], "0912345678")
case("slash command verbatim", "/catchup", ["pause", "Return"], "/catchup")

# single-syllable homophones + paging
commits.clear()
typ("su3")
pump(0.6)
key("Down")
pump(0.2)
table = list(state["table"])
check("homophones su3", len(table) > 9 and "妳" in table and table[0] == "你", f"n={len(table)} first={table[:5]}")
key("=")
pump(0.1)
check("page with = (macOS parity)", state["cursor"] == 9, f"cursor={state['cursor']}")
key("-")
pump(0.1)
check("page back with -", state["cursor"] == 0, f"cursor={state['cursor']}")
key("=")
pump(0.1)
key("1")
pump(0.2)
check("page-relative digit", commits and commits[-1] == table[9], f"commit={commits[-1:]} want={table[9:10]}")

# ---- review / selection mode (macOS desktop parity, native core)
commits.clear()
typ("su3cl3")
pump(0.6)
top = state["pre"]
key("Left")
pump(0.1)
check("review: Left focuses the last character", state["focus"] == (1, 2) and state["table"] == [],
      f"pre={state['pre']!r} focus={state['focus']}")
key("Down")
pump(0.1)
cl3 = list(state["table"])
check("review: Down lists exact homophones of the focused character", "郝" in cl3 and cl3[0] == top[1:], f"{cl3[:6]}")
if "郝" in cl3 and cl3.index("郝") < 9:
    key(str(cl3.index("郝") + 1))
pump(0.1)
check("review: digit replaces only the focused character", state["pre"] == top[:1] + "郝" and not commits,
      f"pre={state['pre']!r} commits={commits}")
key("Left")
pump(0.1)
check("review: Left moves to the previous segment", state["focus"] == (0, 1), f"focus={state['focus']}")
key("Return")
pump(0.2)
check("review: Enter commits the edited sentence", commits[-1:] == [top[:1] + "郝"], f"{commits[-1:]}")

commits.clear()
typ("su3cl3")
pump(0.6)
key("Down")
pump(0.1)
key("Right")  # list open: walk characters (drill), the list follows the character
pump(0.1)
check("review: Right with the list open drills to a character", state["focus"] == (1, 2) and "郝" in state["table"],
      f"focus={state['focus']} table={state['table'][:4]}")
key("Left")
pump(0.1)
check("review: Left walks to the first character, its homophones listed",
      state["focus"] == (0, 1) and "妳" in state["table"], f"focus={state['focus']} table={state['table'][:4]}")
key("Escape")
key("Escape")
key("Escape")
pump(0.1)
check("review: Esc steps out (list, focus, composition)", state["pre"] == "" and not commits, f"pre={state['pre']!r}")

# The edit above was learned (妳郝), so 你好 and 妳郝 now differ in both characters: su3cl3 may be one
# word segment. Use the focus the core reports instead of assuming single characters.
commits.clear()
typ("su3cl3")
pump(0.6)
top3 = state["pre"]
key("Left")
pump(0.1)
fa, fb = state["focus"] or (0, 0)
key("BackSpace")
pump(0.1)
# A retype slot has zero width, so it carries no background attribute; the caret marks it.
check("review: Backspace retypes the focused segment in place", fb > fa and state["pre"] == top3[:fa] + top3[fb:]
      and state["focus"] is None and (state.get("caret") == fa or not state["pre"]), f"pre={state['pre']!r} focus={state['focus']} was={top3!r}[{fa}:{fb}]")
typ("ji3")
key("space")
pump(0.3)
want = top3[:fa] + "我" + top3[fb:]
check("review: retyped keys re-embed", state["pre"] == want and state["focus"] == (fa, fa + 1),
      f"pre={state['pre']!r} want={want!r} focus={state['focus']}")
key("Return")
pump(0.2)
check("review: commit after retype", commits[-1:] == [want], f"{commits[-1:]}")

# Retype a slot that is not the whole sentence: the rest of the preedit must stay in place.
commits.clear()
typ("ji3m/4 npm 5j; wl4ru04")
pump(0.6)
mixed = state["pre"]
key("Left")
pump(0.1)
ma, mb = state["focus"] or (0, 0)
key("BackSpace")
pump(0.1)
check("review: Backspace on the last segment keeps the rest of the sentence", 0 < ma < mb
      and state["pre"] == mixed[:ma] + mixed[mb:] and state["focus"] is None and state.get("caret") == ma,
      f"pre={state['pre']!r} focus={state['focus']} caret={state.get('caret')} was={mixed!r}[{ma}:{mb}]")
typ("ji3")
key("space")
pump(0.3)
want = mixed[:ma] + "我" + mixed[mb:]
check("review: retyped slot re-embeds mid-sentence", state["pre"] == want and state["focus"] == (ma, ma + 1),
      f"pre={state['pre']!r} want={want!r} focus={state['focus']}")
key("Escape")
key("Escape")
key("Escape")
pump(0.2)
state.update(pre="", focus=None)

# Vim keys (config vim_mode, off by default): only in review, never while typing.
cfg_file = Path(os.environ["XDG_CONFIG_HOME"]) / "taipo" / "config.json"
cfg_file.parent.mkdir(parents=True, exist_ok=True)
cfg_file.write_text('{"vim_mode": true}\n', encoding="utf-8")
ic.focus_out()
ic.focus_in()
pump(0.3)
commits.clear()
handled.clear()
typ("hk4g4")
pump(0.6)
check("vim: h/k still type Zhuyin while composing", all(handled) and state["focus"] is None and state["pre"] != "",
      f"pre={state['pre']!r}")
key("Return")
pump(0.2)
check("vim: Enter outside review commits as usual", len(commits) == 1 and len(commits[0]) == 2, f"{commits}")
commits.clear()
typ("ji3m/4 npm 5j; wl4ru04")  # at least two Chinese segments around the English run
pump(0.6)
key("Tab")  # not in review yet: opens the sentence list as usual
key("Tab")  # in review: jump to the next ambiguous segment (else the first), list closed
pump(0.1)
f0 = state["focus"]
key("h")  # back to the previous segment (or stays on the first)
key("l")
pump(0.1)
f1 = state["focus"]
key("h")
pump(0.1)
f2 = state["focus"]
check("vim: Tab focuses a segment, h/l move it", f0 is not None and f1 is not None and f2 is not None
      and f2[0] < f1[0] and not state["table"], f"tab={f0} l={f1} h={f2}")
key("j")
pump(0.1)
check("vim: j opens the focused list", len(state["table"]) >= 1, f"table={state['table'][:4]}")
key("j")
key("k")
key("j")
pump(0.1)
shown = state["pre"]
key("space")
pump(0.2)
check("vim: Space commits the shown sentence", commits == [shown] and "npm" in shown, f"{commits} shown={shown!r}")
cfg_file.write_text("{}\n", encoding="utf-8")
ic.focus_out()
ic.focus_in()
pump(0.3)

want_model = os.environ.get("TAIPO_E2E_EXPECT_MODEL")
if want_model:
    log_txt = (Path(os.environ["XDG_STATE_HOME"]) / "taipo" / "engine.log").read_text(encoding="utf-8", errors="replace")
    check("bundled typing model auto-loaded", f"taipo: typing model {want_model}" in log_txt,
          [x for x in log_txt.splitlines() if "typing model" in x or "pack" in x][-2:])

# personal learning: explicit pick of row 2, then fast Enter returns it
row2 = case("pick row 2", "hk4g4", ["pause", "Tab", "2"], None)
case("learned ranks #1 on fast Enter", "hk4g4", ["Return"], row2)
ud = Path(os.environ["XDG_DATA_HOME"]) / "taipo" / "user.json"
check("user.json 0600 in temp XDG", ud.is_file() and stat.S_IMODE(ud.stat().st_mode) == 0o600)

# Red Line B: Enter on a bare ASCII row never learns
before = ud.read_text(encoding="utf-8")
case("bare ascii enter", "rex", ["pause", "Down", "Down", "Return"], None)
check("red line B: no learn on Enter", ud.read_text(encoding="utf-8") == before)

# Red Line A: password purpose passes keys through untouched
commits.clear()
ic.set_content_type(int(IBus.InputPurpose.PASSWORD), 0)
pump(0.2)
handled.clear()
typ("su3cl3")
key("Return")
pump(0.4)
check("red line A: password keys not handled", not any(handled) and not commits and state["pre"] == "",
      f"handled={handled} commits={commits} pre={state['pre']!r}")
ic.set_content_type(int(IBus.InputPurpose.PIN), 0)
pump(0.1)
handled.clear()
typ("1234")
check("red line A: PIN keys not handled", not any(handled), f"handled={handled}")
check("red line A: user.json unchanged", ud.read_text(encoding="utf-8") == before)
ic.set_content_type(int(IBus.InputPurpose.FREE_FORM), 0)
pump(0.2)
case("typing works after password field", "184184", ["Return"], "爸爸")

# voice is OFF by default: holding Right Shift is only a Shift tap (English toggle)
commits.clear()
key("Shift_R", hold=0.6)
pump(0.2)
check("voice off by default (no recording)", "錄音" not in state["aux"], f"aux={state['aux']!r}")
handled.clear()
key("a")
check("right shift tap toggled English", handled[-1] is False)
key("Shift_R")
pump(0.1)

commits.clear()
typ("su3")
key("Escape")
pump(0.2)
check("escape clears", not commits and state["pre"] == "")
ic.focus_out()
print("FAILS", fails)
sys.exit(1 if fails else 0)
