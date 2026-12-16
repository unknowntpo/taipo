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
commits, state = [], {"pre": "", "table": [], "cursor": 0, "aux": ""}
ic.connect("commit-text", lambda _ic, t: commits.append(t.get_text()))
ic.connect("update-preedit-text", lambda _ic, t, c, v: state.__setitem__("pre", t.get_text() if v else ""))
ic.connect("hide-preedit-text", lambda _ic: state.__setitem__("pre", ""))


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
key("Right")
pump(0.1)
check("page right", state["cursor"] == 9, f"cursor={state['cursor']}")
key("1")
pump(0.2)
check("page-relative digit", commits and commits[-1] == table[9], f"commit={commits[-1:]} want={table[9:10]}")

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
