//! Item #232 Phase 0.5: bounded BFS state-machine explorer for `Composer`.
//!
//! From the empty state it applies every event of a small, high-leverage alphabet (Zhuyin
//! syllables, a bare English token, protected digits, the pause reply, the review keys, `=`, clicks,
//! Secure Input on/off) and keeps exploring every new abstract state up to `DEPTH`. Each transition
//! runs on a fork of its parent (`Composer::fork`), so no path is replayed and nothing touches a
//! disk. The model is a deterministic stub (`Stub`, dependency inversion through `Backend`): no
//! weights, no timing. At every visited state and transition the global invariants below must hold;
//! a violation is reported with its shortest key path (BFS order).
//!
//! Invariants:
//! 1. No panic; focus, cursor and highlight indices are inside `preedit`, the items and the slots.
//! 2. Nothing composing: no window, no focus, no retype slot, an empty preedit.
//!    Empty preedit while composing is allowed only for an empty retype slot (see `TRADE_OFF`).
//! 3. Secure Input (PD-04, Red Line A): every key passes, nothing composes; a transition from, into
//!    or out of Secure Input commits nothing and leaves the dictionary contents unchanged.
//! 4. A click on a hidden window (PD-06) is a strict no-op (state and dictionary contents).
//! 5. Red Line B: an Enter that commits a bare ASCII token leaves the dictionary contents unchanged
//!    (no new entry and no count or recency update of an existing one).
//! 6. PD-23: (a) Enter on an empty retype slot commits what Enter commits with the retype cancelled;
//!    (b) Backspace that opens a retype slot, then Enter, commits the same non-empty text and leaves
//!    the same dictionary as Esc-ing the unconfirmed highlight (before Backspace), then Enter.
//! 7. Totality: every event returns, and the shown state is self-consistent.
//! 8. PD-05: `=` passing through never changes the dictionary contents.
//! 9. Retyped phone numbers (the runs that start from `retyped`): no model request and no dictionary
//!    entry holds four digits in a row of one, and while its keys are all there every commit holds it
//!    verbatim.
//!
//! The dedup key (`abstract_state`) holds the full dictionary contents (entries, counts and
//! recency order), so two paths that learned different entries are never merged.

use super::*;
use std::collections::{HashMap, VecDeque};
use std::panic::{catch_unwind, AssertUnwindSafe};

/// Bounded depth (TAIPO_BFS_DEPTH overrides it for a deeper local run).
fn depth_bound() -> usize {
    std::env::var("TAIPO_BFS_DEPTH").ok().and_then(|v| v.parse().ok()).unwrap_or(DEPTH)
}

const DEPTH: usize = 4;
/// Bound of the compact-alphabet run (TAIPO_BFS_DEEP overrides it); the number runs go one event less.
const DEEP: usize = 6;

/// Bounds of the compact and the number runs for a TAIPO_BFS_DEEP value, each at least 1.
fn deep_bounds(v: Option<&str>) -> (usize, usize) {
    let deep = v.and_then(|v| v.parse().ok()).unwrap_or(DEEP).max(1);
    (deep, (deep - 1).max(1))
}

#[test]
fn deep_bounds_accept_every_value() {
    for (v, want) in [(None, (6, 5)), (Some("x"), (6, 5)), (Some("0"), (1, 1)), (Some("1"), (1, 1)), (Some("2"), (2, 1)), (Some("7"), (7, 6))] {
        assert_eq!(deep_bounds(v), want, "{v:?}");
    }
}

/// Synthetic single-syllable table (keys, characters by rank). Two characters per syllable give
/// every focused character a homophone list.
const LEX: &str = "su3\t你\t9\nsu3\t妳\t5\ncl3\t好\t9\ncl3\t郝\t1\nji3\t我\t9\nji3\t握\t5\n";

/// Deterministic stub model: Beam rows are built syllable by syllable from `LEX`; keys without a
/// tone key read as English and the model "rewrites" them (rex -> re), which the typed-token rule
/// must survive.
struct Stub;

fn syllables(keys: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut start = 0;
    for (i, b) in keys.bytes().enumerate() {
        if TONES.contains(&b) {
            out.push(&keys[start..=i]);
            start = i + 1;
        }
    }
    if start < keys.len() {
        out.push(&keys[start..]);
    }
    out
}

fn beam(keys: &str) -> Vec<String> {
    let parts = syllables(keys);
    if parts.len() == 1 && !keys.bytes().any(|b| TONES.contains(&b)) {
        return if keys.len() >= 2 { vec![keys[..keys.len() - 1].to_string(), keys.to_string()] } else { vec![keys.to_string()] };
    }
    thread_local!(static LEXT: Homophones = Homophones::parse(LEX));
    let pick = |p: &str, alt: bool| -> String {
        LEXT.with(|lex| {
            let h = lex.lookup(p);
            match (h.first(), h.get(1)) {
                (Some(_), Some(b)) if alt => b.clone(),
                (Some(a), _) => a.clone(),
                _ => p.to_string(),
            }
        })
    };
    let n = parts.len();
    let top: String = parts.iter().map(|p| pick(p, false)).collect();
    let last_alt: String = parts.iter().enumerate().map(|(i, p)| pick(p, i + 1 == n)).collect();
    let all_alt: String = parts.iter().map(|p| pick(p, true)).collect();
    let mut out = vec![top];
    for s in [last_alt, all_alt] {
        if !out.contains(&s) {
            out.push(s);
        }
    }
    out
}

thread_local!(static ASKED: std::cell::RefCell<Vec<String>> = const { std::cell::RefCell::new(Vec::new()) });

impl Backend for Stub {
    fn request(&mut self, _gen: u64, keys: &str, _beam: usize) -> Option<Vec<String>> {
        ASKED.with(|a| a.borrow_mut().push(keys.to_string()));
        Some(beam(keys))
    }
    fn convert_sync(&mut self, _gen: u64, keys: &str, _timeout_ms: u64) -> Option<String> {
        ASKED.with(|a| a.borrow_mut().push(keys.to_string()));
        beam(keys).into_iter().next()
    }
    fn schedule(&mut self, _ms: u64, _kind: TimerKind) -> u64 {
        1
    }
    fn cancel(&mut self, _id: u64) {}
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Ev {
    Type(&'static str),
    Key(&'static str, Option<char>),
    Pause,
    Click(usize),
    Secure(bool),
}

fn alphabet() -> Vec<Ev> {
    use Ev::*;
    vec![
        Type("su3"),
        Type("cl3"),
        Type("ji3"),
        Type("rex"),
        Type("0912345678"),
        Pause,
        Key("Left", None),
        Key("Right", None),
        Key("Down", None),
        Key("Up", None),
        Key("Tab", None),
        Key("space", Some(' ')),
        Key("Return", None),
        Key("BackSpace", None),
        Key("Escape", None),
        Key("equal", Some('=')),
        Key("2", Some('2')),
        Key("h", Some('h')),
        Key("j", Some('j')),
        Click(0),
        Click(1),
        Secure(true),
        Secure(false),
    ]
}

/// The deep run: one syllable, the English token, and the keys that open, walk, retype, commit and
/// cancel; `j` is Down in Vim review and a typed letter otherwise (the full alphabet stays at a
/// shallower bound).
fn compact() -> Vec<Ev> {
    use Ev::*;
    vec![
        Type("su3"),
        Type("rex"),
        Pause,
        Key("Left", None),
        Key("Down", None),
        Key("BackSpace", None),
        Key("Return", None),
        Key("Escape", None),
        Key("equal", Some('=')),
        Key("j", Some('j')),
        Click(1),
        Secure(true),
    ]
}

const MOBILE: &str = "0912345678";
const LANDLINE: &str = "02-2345-6789";

/// 你好 with 好 retyped as `keys`: the start state of the number runs.
fn retyped(keys: &'static str) -> Vec<Ev> {
    vec![Ev::Type("su3cl3"), Ev::Pause, Ev::Key("Left", None), Ev::Key("BackSpace", None), Ev::Type(keys)]
}

fn after_number() -> Vec<Ev> {
    use Ev::*;
    vec![
        Type("ji3"),
        Type("184"),
        Pause,
        Key("Left", None),
        Key("Right", None),
        Key("Down", None),
        Key("space", Some(' ')),
        Key("Return", None),
        Key("BackSpace", None),
        Key("Escape", None),
        Key("equal", Some('=')),
        Key("2", Some('2')),
        Key("j", Some('j')),
        Click(1),
    ]
}

/// `t` holds four digits in a row of `number`, hyphens aside. The alphabet types no such digits itself.
fn holds_part(t: &str, number: &str) -> bool {
    let digits = |s: &str| s.chars().filter(|&c| c != '-').collect::<String>();
    let (t, n) = (digits(t), digits(number));
    (0..=n.len() - 4).any(|i| t.contains(&n[i..i + 4]))
}

/// Invariant 9 on one transition from `p` to `q` (`asked`: its model requests).
fn check_number(p: &Composer, q: &Composer, asked: &[String]) -> Result<(), String> {
    for number in [MOBILE, LANDLINE] {
        if let Some(k) = asked.iter().find(|k| holds_part(k, number)) {
            return Err(format!("I9 the model was asked for {k:?}"));
        }
        if let Some(e) = dict(q).iter().find(|e| holds_part(&e.0, number) || holds_part(&e.1, number)) {
            return Err(format!("I9 the dictionary holds {e:?}"));
        }
        let typed = p.keys.contains(number) || p.retype.as_deref().is_some_and(|r| r.contains(number));
        if let Some(t) = q.ui.commits.iter().skip(p.ui.commits.len()).find(|t| typed && !t.contains(number)) {
            return Err(format!("I9 the commit {t:?} lost {number}"));
        }
    }
    Ok(())
}

fn label(e: &Ev) -> String {
    match e {
        Ev::Type(s) => s.to_string(),
        Ev::Key(n, _) => format!("{{{n}}}"),
        Ev::Pause => "{pause}".into(),
        Ev::Click(i) => format!("{{click {i}}}"),
        Ev::Secure(b) => format!("{{secure {b}}}"),
    }
}

/// Applies one event; returns the handled flag of the last key (None for non-key events).
fn apply(c: &mut Composer, e: &Ev) -> Option<bool> {
    let be = &mut Stub;
    match *e {
        Ev::Type(s) => {
            let mut last = None;
            for ch in s.chars() {
                last = Some(c.key(be, if ch == ' ' { "space" } else { "x" }, Some(ch), 0, false));
            }
            last
        }
        Ev::Key(name, ch) => Some(c.key(be, name, ch, 0, false)),
        Ev::Pause => {
            if let Some(id) = c.timer {
                c.on_timer(be, TimerKind::Pause, id);
            }
            None
        }
        Ev::Click(i) => Some(c.select(be, i)),
        Ev::Secure(on) => {
            c.set_secure(be, on);
            None
        }
    }
}

/// Sorted dictionary contents: (keys, text, count, recency rank).
fn dict(c: &Composer) -> Vec<(String, String, i64, usize)> {
    c.userdict.as_ref().map_or_else(Vec::new, |d| d.lock().unwrap().snapshot())
}

/// Everything that can change later behavior (not `gen`, timestamps or the commit history).
fn abstract_state(c: &Composer) -> String {
    format!(
        "{:?}|{}|{}|{:?}|{:?}|{}|{}|{}|{:?}|{:?}|{:?}|{}|{:?}|{}|{:?}|{}|{}|{:?}|{:?}|{}|{}|{}|{:?}|{}|{}|{}|{}",
        c.keys,
        c.english,
        c.secure,
        c.cands,
        c.cands_for,
        c.cursor,
        c.list_open,
        c.sel,
        c.locks,
        c.focus,
        c.choices,
        c.choice,
        c.retype,
        c.want_list,
        c.pending_nav,
        c.personal,
        c.timer.is_some(),
        c.ui.preedit,
        c.ui.focus,
        c.ui.items.join("\u{1f}"),
        c.ui.cursor,
        c.ui.visible,
        c.head,
        c.number_open,
        c.rolled_over,
        c.model_ready,
        c.carried_number,
    ) + &format!("|{:?}", dict(c))
}

fn composing(c: &Composer) -> bool {
    !c.keys.is_empty() || c.retype.is_some()
}

/// Invariants 1, 2 and 7 on one state. `Err` holds the broken rule.
fn check_state(c: &Composer, trade_offs: &mut usize) -> Result<(), String> {
    let n = c.ui.preedit.chars().count();
    if let Some((a, b)) = c.ui.focus {
        if a > b || b > n {
            return Err(format!("I1 ui.focus {a}..{b} outside preedit of {n} chars"));
        }
    }
    if c.ui.visible && c.ui.cursor >= c.ui.items.len() {
        return Err(format!("I1 highlight {} outside {} shown items", c.ui.cursor, c.ui.items.len()));
    }
    if c.ui.visible && c.ui.items.is_empty() {
        return Err("I7 window shown with no items".into());
    }
    if let Some((a, b)) = c.focus {
        let slots = c.slots().ok_or("I1 focus without aligned slots")?;
        if !(a < b && b <= slots.len()) {
            return Err(format!("I1 focus {a}..{b} outside {} slots", slots.len()));
        }
        if c.keys.is_empty() {
            return Err("I7 focus with empty keys".into());
        }
    }
    if c.list_open && c.focus.is_some() && !c.choices.is_empty() && c.choice >= c.choices.len() {
        return Err(format!("I1 choice {} outside {} choices", c.choice, c.choices.len()));
    }
    if c.list_shown() && c.focus.is_none() && c.cursor >= c.rows().len() {
        return Err(format!("I1 cursor {} outside {} rows", c.cursor, c.rows().len()));
    }
    if c.secure && composing(c) {
        return Err("I3 composing under Secure Input".into());
    }
    if !composing(c) {
        if !c.ui.preedit.is_empty() || c.ui.visible || c.ui.focus.is_some() || c.focus.is_some() {
            return Err(format!("I2 nothing composing but preedit {:?}, visible {}, focus {:?}", c.ui.preedit, c.ui.visible, c.ui.focus));
        }
    } else if c.ui.preedit.is_empty() {
        // TRADE_OFF: an empty retype slot on a one-character composition shows no inline text
        // while the slot is open (both engines; golden RET-11). Esc and Enter restore it (I6).
        if c.retype.as_deref() == Some("") && !c.ui.visible {
            *trade_offs += 1;
        } else {
            return Err(format!("I2 composing (keys {:?}, retype {:?}) with an empty preedit", c.keys, c.retype));
        }
    }
    Ok(())
}

/// Invariants 3-6 on one transition `p --e--> q` (`handled`: the key result).
fn check_transition(p: &Composer, e: &Ev, q: &Composer, handled: Option<bool>) -> Result<(), String> {
    let commits: Vec<&String> = q.ui.commits.iter().skip(p.ui.commits.len()).collect();
    let changed = dict(q) != dict(p);
    if p.secure || q.secure {
        if handled == Some(true) || !commits.is_empty() || changed {
            return Err(format!("I3 Secure Input transition: handled {handled:?}, commits {commits:?}, dict changed {changed}"));
        }
    }
    if let Ev::Click(_) = e {
        if !p.ui.visible && (!commits.is_empty() || changed || abstract_state(p) != abstract_state(q) || handled == Some(true)) {
            return Err(format!("I4 click on a hidden window changed the state (commits {commits:?}, dict changed {changed})"));
        }
    }
    if matches!(e, Ev::Key("Return", _)) && changed && commits.iter().any(|t| guards::is_bare_single_token_ascii(t)) {
        return Err(format!("I5 Enter on the bare ASCII commit {commits:?} changed the dictionary"));
    }
    if matches!(e, Ev::Key("equal", _)) && changed {
        return Err(format!("I8 = changed the dictionary (commits {commits:?})"));
    }
    if matches!(e, Ev::Key("BackSpace", _)) && p.retype.is_none() && q.retype.as_deref() == Some("") && !p.secure {
        // Baseline before Backspace: Esc discards an unconfirmed highlight (closes the list).
        let enter = Ev::Key("Return", None);
        let mut want = p.fork();
        if want.list_open {
            apply(&mut want, &Ev::Key("Escape", None));
        }
        let wb = want.ui.commits.len();
        apply(&mut want, &enter);
        let mut got = q.fork();
        let gb = got.ui.commits.len();
        apply(&mut got, &enter);
        let (w, g): (Vec<&String>, Vec<&String>) = (want.ui.commits.iter().skip(wb).collect(), got.ui.commits.iter().skip(gb).collect());
        if g != w || g.is_empty() || g.iter().any(|t| t.is_empty()) || dict(&got) != dict(&want) {
            return Err(format!("I6b Backspace then Enter on the empty slot committed {g:?}, Esc then Enter commits {w:?} (dict equal {})", dict(&got) == dict(&want)));
        }
    }
    if matches!(e, Ev::Key("Return", _)) && p.retype.as_deref() == Some("") && !p.secure {
        let mut r = p.fork();
        r.retype = None;
        r.show();
        let base = r.ui.commits.len();
        apply(&mut r, e);
        let want: Vec<&String> = r.ui.commits.iter().skip(base).collect();
        if commits != want || commits.iter().any(|t| t.is_empty()) {
            return Err(format!("I6a Enter on an empty retype slot committed {commits:?}, cancelling first commits {want:?}"));
        }
    }
    Ok(())
}

struct Stats {
    states: usize,
    transitions: usize,
    max_depth: usize,
    trade_offs: usize,
    violations: Vec<String>,
}

fn explore(vim: bool, start: &[Ev], events: Vec<Ev>, bound: usize) -> Stats {
    let mut cfg = Config::default();
    cfg.vim_mode = vim;
    let dict = UserDict::open(PathBuf::from("/dev/null/taipo-explore/user.json")).fork_in_memory();
    let mut root = Composer::new(cfg, Some(Arc::new(Mutex::new(dict))), Arc::new(Homophones::parse(LEX)), None);
    for e in start {
        apply(&mut root, e);
    }
    let mut seen: HashMap<String, usize> = HashMap::new();
    // Node: (composer, depth, parent index, event index).
    let mut nodes: Vec<(usize, Option<(usize, usize)>)> = Vec::new();
    let mut queue: VecDeque<(Composer, usize)> = VecDeque::new();
    seen.insert(abstract_state(&root), 0);
    nodes.push((0, None));
    queue.push_back((root, 0));
    let mut st = Stats { states: 1, transitions: 0, max_depth: 0, trade_offs: 0, violations: Vec::new() };
    let path = |nodes: &Vec<(usize, Option<(usize, usize)>)>, mut i: usize, last: &Ev| -> String {
        let mut out = vec![label(last)];
        while let Some((parent, ev)) = nodes[i].1 {
            out.push(label(&events[ev]));
            i = parent;
        }
        out.reverse();
        out.join("")
    };
    while let Some((c, id)) = queue.pop_front() {
        let depth = nodes[id].0;
        if depth >= bound {
            continue;
        }
        for (k, e) in events.iter().enumerate() {
            st.transitions += 1;
            let mut q = c.fork();
            ASKED.with(|a| a.borrow_mut().clear());
            let r = catch_unwind(AssertUnwindSafe(|| apply(&mut q, e)));
            let asked = ASKED.with(|a| a.take());
            let verdict = match r {
                Err(_) => Err("I1 panic".to_string()),
                Ok(handled) => check_transition(&c, e, &q, handled)
                    .and_then(|_| check_state(&q, &mut st.trade_offs))
                    .and_then(|_| if start.is_empty() { Ok(()) } else { check_number(&c, &q, &asked) }),
            };
            if let Err(v) = verdict {
                if st.violations.len() < 20 {
                    st.violations.push(format!("{v}: {}", path(&nodes, id, e)));
                }
                continue;
            }
            let key = abstract_state(&q);
            if seen.contains_key(&key) {
                continue;
            }
            let nid = nodes.len();
            seen.insert(key, nid);
            nodes.push((depth + 1, Some((id, k))));
            st.states += 1;
            st.max_depth = st.max_depth.max(depth + 1);
            queue.push_back((q, nid));
        }
    }
    st
}

#[test]
fn bfs_explorer_holds_every_invariant() {
    let t0 = Instant::now();
    let full = depth_bound();
    let (deep, number) = deep_bounds(std::env::var("TAIPO_BFS_DEEP").ok().as_deref());
    // A run asked to stay shallower than usual has fewer states.
    let shallow = full < DEPTH || deep < DEEP;
    let mut runs = vec![
        ("full", false, vec![], alphabet(), full),
        ("full", true, vec![], alphabet(), full),
        ("compact", false, vec![], compact(), deep),
        ("compact", true, vec![], compact(), deep),
    ];
    for (name, vim, keys) in [
        ("mobile", false, MOBILE),
        ("mobile", true, MOBILE),
        ("landline", false, LANDLINE),
        ("landline", true, LANDLINE),
        ("word+landline", false, "tel02-2345-6789"),
        ("mobile+landline", false, "091234567802-2345-6789"),
    ] {
        runs.push((name, vim, retyped(keys), after_number(), number));
    }
    for (name, vim, start, events, bound) in runs {
        let st = explore(vim, &start, events, bound);
        eprintln!(
            "bfs {name} vim={vim}: {} states, {} transitions, depth {}, {} empty-retype-slot states (trade-off), {:.2} s",
            st.states,
            st.transitions,
            st.max_depth,
            st.trade_offs,
            t0.elapsed().as_secs_f64()
        );
        assert!(st.violations.is_empty(), "{name} vim={vim}: {} violations, first ones:\n{}", st.violations.len(), st.violations.join("\n"));
        assert!(shallow || st.states >= 2000, "{name} vim={vim}: the explorer shrank to {} states", st.states);
        assert_eq!(st.max_depth, bound);
    }
}

/// The Gate-2 audit dedup counterexample (175c62f): two paths that learn different entries, or the
/// same entries in a different order, must not collapse into one explored state.
#[test]
fn abstract_state_tells_dictionary_histories_apart() {
    let run = |evs: &[Ev]| {
        let dict = UserDict::open(PathBuf::from("/dev/null/taipo-explore/user.json")).fork_in_memory();
        let mut c = Composer::new(Config::default(), Some(Arc::new(Mutex::new(dict))), Arc::new(Homophones::parse(LEX)), None);
        for e in evs {
            apply(&mut c, e);
        }
        c
    };
    use Ev::*;
    let learn = |k: &'static str| [Type(k), Pause, Key("Down", None), Click(1)];
    let a = run(&learn("su3"));
    let b = run(&learn("cl3"));
    assert_eq!(dict(&a).len(), 1);
    assert_eq!(dict(&b).len(), 1);
    assert_ne!(abstract_state(&a), abstract_state(&b), "different learned entries");
    let ab = run(&[learn("su3"), learn("cl3")].concat());
    let ba = run(&[learn("cl3"), learn("su3")].concat());
    assert_eq!(dict(&ab).len(), 2);
    assert_ne!(abstract_state(&ab), abstract_state(&ba), "same entries, different recency order");
    let aa = a.fork();
    let (k, t) = (dict(&a)[0].0.clone(), dict(&a)[0].1.clone());
    aa.userdict.as_ref().unwrap().lock().unwrap().record(&k, &t).unwrap();
    assert_eq!(dict(&aa)[0].2, 2, "the in-memory dictionary records a second use");
    assert_ne!(abstract_state(&a), abstract_state(&aa), "same entry, different count");
}

#[test]
fn pd35_review_pick_and_sentence_pick_learn_different_ranges() {
    use Ev::*;
    let dict_memory = UserDict::open(PathBuf::from("/dev/null/taipo-explore/user.json")).fork_in_memory();
    let mut c = Composer::new(Config::default(), Some(Arc::new(Mutex::new(dict_memory))), Arc::new(Homophones::parse(LEX)), None);
    for event in [Type("su3cl3"), Pause] {
        apply(&mut c, &event);
    }

    let mut sentence = c.fork();
    for event in [Key("Down", None), Click(1)] {
        apply(&mut sentence, &event);
    }
    assert_eq!(dict(&sentence), [("su3cl3".into(), "你郝".into(), 1, 0)]);

    for event in [Key("Left", None), Key("Down", None), Click(1), Type("ji3"), Key("Return", None)] {
        apply(&mut c, &event);
    }
    assert_eq!(c.ui.commits.back().map(String::as_str), Some("你郝我"));
    assert_eq!(dict(&c), [("cl3".into(), "郝".into(), 1, 0)]);
}

#[test]
fn stub_model_is_deterministic_and_syllable_wise() {
    assert_eq!(beam("su3cl3"), ["你好", "你郝", "妳郝"]);
    assert_eq!(beam("rex"), ["re", "rex"]);
    assert_eq!(beam("ji3"), ["我", "握"]);
}
