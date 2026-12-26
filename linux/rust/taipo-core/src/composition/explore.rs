//! Spec 078 CC12: breadth-first state explorer.
//!
//! Starts from two empty cores (「分段上字」 on and off), applies every available event to every reachable
//! state up to `TAIPO_EXPLORE_DEPTH` (default 5) and checks, on every transition, the 8 「永遠成立」 rules of
//! Spec 078 第 3 節 and the 5 shells of 第 4 節. `explore` runs with `NoMemory`; `explore_memory` runs the same
//! search with `ReplaceAfterDecode` over an in-memory store (a tombstoned entry `lookup` must skip, an entry
//! the model also gives, an entry it never gives, and one NFC tombstone), checks shell 5 on every `Learn`, and
//! requires that memory reranked a reply, added a `Memory` row and met the tombstone at least once.
//!
//! Events per state: every key (one of them with touch data), every segment, homophone and unlocked grain
//! (`PickCharacter` on a middle grain starts a `Recompute`), the first candidate rows, stale clicks, answers
//! and tokens, the settings, `SetContext` and `FieldLost`.
//!
//! The model is a deterministic fake: each syllable takes the first lexicon homophone (「某」 when the lexicon
//! has none), an English run is its keys in lower case, and a request whose keys end in `0` gets no rows.
//! Rows: the main sentence, the main sentence with the first character swapped for its second homophone, and
//! the main sentence plus 「了」. Whole-sentence rows carry margins.
//!
//! The `explore_number*` runs start from drafts with a long number, or with keys that become one. Their fake model
//! first answers with a `7` behind and before the sentence, as a real one does for `u4` (`74`, `以4`). Two checks do
//! not use the segment rule (`number_ranges`), so they also see a number it misses: `0000` stays as typed, and no
//! digit that was not typed there stands next to it.

use std::collections::HashSet;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::Arc;
use std::time::Instant;

use std::sync::Mutex;

use super::core::{CompositionCore, Probe};
use super::memory::{LearnOutcome, MemoryApplier, MemoryStore, NoMemory, ReplaceAfterDecode, SharedStore};
use crate::personal_memory::same_text;
use super::text::{is_single_syllable, split_text, split_units, Grain, GrainKind, Lexicon, UnitKind};
use super::types::*;
use super::numbers::number_ranges;
use crate::guards::is_protected_digits;

const KEYS: [char; 6] = ['j', '3', 'a', 'A', '0', ' '];
const LEX: &str = "j3\t我\t90\nj3\t握\t50\nj3\t\u{6A02}\t10\na3\t啊\t90\na3\t阿\t30\nj \t這\t90\nj \t者\t10\na \t安\t90\nA3\t阿\t5\n";

/// The in-memory store of `explore_memory`: a tombstoned entry ahead of j3 → 握, an entry the model never gives
/// (a␠ → 鞍, so a `Memory` row appears), and one tombstone in another Unicode spelling.
#[derive(Clone)]
struct MemStore {
    entries: Vec<(String, String)>,
    tombs: Vec<(String, String)>,
}

impl MemStore {
    fn seeded() -> MemStore {
        MemStore {
            entries: vec![("j3".into(), "\u{6A02}".into()), ("j3".into(), "握".into()), ("a ".into(), "鞍".into())],
            // U+F914 is the compatibility form of U+6A02 樂 (a lexicon row of j3).
            tombs: vec![("j3".into(), "\u{F914}".into())],
        }
    }

    fn tombstoned(&self, keys: &str, text: &str) -> bool {
        self.tombs.iter().any(|(k, t)| k == keys && same_text(t, text))
    }
}

impl MemoryStore for MemStore {
    fn lookup(&self, keys: &str, _: &str) -> Option<String> {
        self.entries.iter().find(|(k, t)| k == keys && !self.tombstoned(k, t)).map(|(_, t)| t.clone())
    }
    fn learn(&mut self, keys: &str, text: &str, _: &str) -> LearnOutcome {
        if self.tombstoned(keys, text) {
            return LearnOutcome::Tombstoned;
        }
        self.entries.push((keys.into(), text.into()));
        LearnOutcome::Learned { id: format!("{}", self.entries.len()) }
    }
}

fn touch() -> Option<Touch> {
    Some(Touch { x: 0.25, y: 0.75, key_probs: vec![('j', 0.9), ('a', 0.1)] })
}

struct FakeModel {
    lex: Arc<Lexicon>,
    /// The first rows have a digit at an end that nobody typed.
    digits: bool,
}

impl FakeModel {
    /// The main sentence as one text per unit.
    fn units(&self, keys: &str) -> Vec<String> {
        let chars: Vec<char> = keys.chars().collect();
        split_units(&chars)
            .into_iter()
            .map(|(s, e, kind)| {
                let k: String = chars[s..e].iter().collect();
                match kind {
                    UnitKind::Syllable => {
                        self.lex.homophones(&k).first().cloned().unwrap_or_else(|| "某".to_string())
                    }
                    UnitKind::Word => k.to_lowercase(),
                }
            })
            .collect()
    }

    fn rows(&self, r: &DecodeRequest) -> Vec<ReplyRow> {
        if r.keys.ends_with('0') {
            return Vec::new();
        }
        let mut units = self.units(&r.keys);
        if let Some(p) = &r.forced_prefix {
            let n = split_text(p).len();
            if n >= units.len() {
                return Vec::new();
            }
            units.drain(..n);
        }
        let main: String = units.concat();
        let mut texts = if self.digits { vec![format!("{main}7"), format!("7{main}")] } else { Vec::new() };
        texts.push(main.clone());
        let first_keys: Option<String> = {
            let chars: Vec<char> = r.keys.chars().collect();
            let skip = r.forced_prefix.as_ref().map_or(0, |p| split_text(p).len());
            split_units(&chars).get(skip).map(|&(s, e, _)| chars[s..e].iter().collect())
        };
        if let Some(second) = first_keys.and_then(|k| self.lex.homophones(&k).get(1).cloned()) {
            let mut swapped = units.clone();
            swapped[0] = second;
            texts.push(swapped.concat());
        }
        texts.push(format!("{main}了"));
        texts
            .into_iter()
            .map(|text| {
                let margins = r.forced_prefix.is_none().then(|| {
                    (0..split_text(&text).len()).map(|i| ((i * 7 + text.len()) % 5) as f32 * 0.3 + 0.1).collect()
                });
                ReplyRow { text, margins }
            })
            .collect()
    }
}

struct Node {
    core: CompositionCore,
    /// The request the core waits for, as sent.
    req: Option<DecodeRequest>,
}

fn applier(memory: &Option<SharedStore>) -> Box<dyn MemoryApplier> {
    match memory {
        Some(m) => Box::new(ReplaceAfterDecode(m.clone())),
        None => Box::new(NoMemory),
    }
}

impl Node {
    fn fork(&self, memory: &Option<SharedStore>) -> Node {
        Node { core: self.core.fork(applier(memory)), req: self.req.clone() }
    }
}

/// The dedupe key: the probe without counters and tokens, margins as bits, plus the waiting request.
fn state_key(p: &Probe, req: &Option<DecodeRequest>) -> String {
    let grains: Vec<_> = p
        .grains
        .iter()
        .map(|g| (g.text.as_str(), g.start, g.end, g.kind, g.chosen, g.margin.map(f32::to_bits), g.aligned))
        .collect();
    let req = req.as_ref().map(|r| (r.purpose, r.keys.as_str(), r.forced_prefix.as_deref(), r.beam));
    format!(
        "{:?}|{:?}|{}|{}|{}|{:?}|{}|{:?}|{:?}|{:?}|{}|{}|{:?}|{}|{}|{:?}|{:?}|{:?}",
        p.keys,
        grains,
        p.locked,
        p.caret,
        p.framed,
        p.cands,
        p.cand_base,
        p.stack_full,
        (&p.pending, &p.answers),
        p.send_wait.map(|w| w.kind),
        p.forcing,
        p.redo,
        p.secure,
        p.segment_prefix,
        p.learning,
        p.context,
        p.touches,
        req,
    )
}

fn events(n: &Node, model: &FakeModel, rows: usize) -> Vec<InputEvent> {
    let p = n.core.probe();
    let d = n.core.display();
    let rev = d.revision;
    let mut ev: Vec<InputEvent> = KEYS.iter().map(|&ch| InputEvent::Key { ch, touch: None }).collect();
    ev.push(InputEvent::Key { ch: 'j', touch: touch() });
    ev.extend([InputEvent::Backspace, InputEvent::Confirm, InputEvent::Cancel, InputEvent::Pause]);
    if let (Some(id), Some(r)) = (p.pending_id, &n.req) {
        ev.push(InputEvent::DecodeReply { id, rows: model.rows(r) });
        ev.push(InputEvent::DecodeFailed { id });
    }
    let last = p.next_id.saturating_sub(1);
    let stale_id = if p.pending_id == Some(last) { last.saturating_sub(1) } else { last };
    let stale_rows = model.rows(&DecodeRequest {
        id: stale_id,
        purpose: Purpose::Pause,
        keys: n.core.keys(),
        forced_prefix: None,
        beam: 4,
        hints: Vec::new(),
        touches: Vec::new(),
    });
    ev.push(InputEvent::DecodeReply { id: stale_id, rows: stale_rows });
    ev.push(InputEvent::DecodeFailed { id: stale_id });
    for s in &d.segments {
        ev.push(InputEvent::TapSegment { revision: rev, text: s.clone() });
    }
    for h in d.homophones.iter().take(2) {
        ev.push(InputEvent::TapHomophone { revision: rev, text: h.clone() });
    }
    for index in p.locked..p.grains.len() {
        let g = &p.grains[index];
        let keys: String = p.keys[g.start.min(p.keys.len())..g.end.min(p.keys.len())].iter().collect();
        let text = model.lex.homophones(&keys).iter().find(|t| **t != g.text).cloned().unwrap_or_else(|| "某".into());
        ev.push(InputEvent::PickCharacter { revision: rev, index, text });
    }
    if let Some(last) = p.grains.len().checked_sub(1) {
        // A locked index (refused) and a stale revision (dropped).
        ev.push(InputEvent::PickCharacter { revision: rev, index: 0, text: "某".into() });
        ev.push(InputEvent::PickCharacter { revision: rev.wrapping_sub(1), index: last, text: "某".into() });
    }
    for c in d.candidates.iter().take(rows) {
        ev.push(InputEvent::ChooseCandidate { revision: rev, text: c.text.clone(), kind: c.kind });
    }
    if let Some(c) = d.candidates.first() {
        ev.push(InputEvent::ChooseCandidate { revision: rev.wrapping_sub(1), text: c.text.clone(), kind: c.kind });
    }
    ev.extend([Dir::Left, Dir::Right, Dir::Up, Dir::Down].map(InputEvent::Flick));
    ev.extend([Side::Left, Side::Right].map(InputEvent::Step));
    if let Some(w) = p.send_wait {
        ev.push(InputEvent::SendPicked { token: w.token });
        ev.push(InputEvent::SendRejected { token: w.token });
    }
    let last_token = p.next_token.saturating_sub(1);
    let stale_token = if p.send_wait.map(|w| w.token) == Some(last_token) { last_token.saturating_sub(1) } else { last_token };
    ev.push(InputEvent::SendPicked { token: stale_token });
    ev.push(InputEvent::SendRejected { token: stale_token });
    ev.push(InputEvent::SetSecure(!p.secure));
    ev.push(InputEvent::SetSegmentPrefix(!p.segment_prefix));
    ev.push(InputEvent::SetLearning(!p.learning));
    ev.push(InputEvent::SetContext(if p.context.is_empty() { "很好".into() } else { String::new() }));
    ev.push(InputEvent::FieldLost);
    ev
}

fn texts(p: &Probe) -> Vec<&str> {
    p.grains.iter().map(|g| g.text.as_str()).collect()
}

fn is_stale(p: &Probe, d: &DisplayState, e: &InputEvent) -> bool {
    match e {
        InputEvent::DecodeReply { id, .. } | InputEvent::DecodeFailed { id } => p.pending_id != Some(*id),
        InputEvent::TapSegment { revision, .. }
        | InputEvent::TapHomophone { revision, .. }
        | InputEvent::PickCharacter { revision, .. }
        | InputEvent::ChooseCandidate { revision, .. } => *revision != d.revision,
        InputEvent::SendPicked { token } => p.send_wait.map(|w| w.token) != Some(*token),
        InputEvent::SendRejected { token } => {
            p.send_wait != Some(SendWait { token: *token, kind: SendKind::EndOfDraft })
        }
        _ => false,
    }
}

/// Checks one transition; returns the broken rules.
fn check(lex: &Lexicon, store: Option<&MemStore>, p: &Probe, d: &DisplayState, e: &InputEvent, s: &Step, q: &Probe) -> Vec<String> {
    let mut bad = Vec::new();
    let mut fail = |rule: &str| bad.push(rule.to_string());
    let fx = &s.effects;
    let commits: Vec<&String> = fx.iter().filter_map(|f| if let Effect::Commit(t) = f { Some(t) } else { None }).collect();
    let learns: Vec<&String> =
        fx.iter().filter_map(|f| if let Effect::Learn { keys, .. } = f { Some(keys) } else { None }).collect();
    let readies: Vec<u64> =
        fx.iter().filter_map(|f| if let Effect::SendReady { token, .. } = f { Some(*token) } else { None }).collect();
    let decodes = fx.iter().filter(|f| matches!(f, Effect::Decode(_))).count();
    let draft_left = !q.keys.is_empty();
    let moving = matches!(e, InputEvent::Flick(Dir::Left | Dir::Right) | InputEvent::Step(_));
    let all_locked = !p.grains.is_empty() && p.locked == p.grains.len();
    let stale = is_stale(p, d, e);

    // 1. Locked characters stay; only Backspace, SetSegmentPrefix(false), dropping the draft and keys that
    // become protected digits (shell 3, checked below) unlock.
    let verbatim_now = is_protected_digits(&q.keys.iter().collect::<String>());
    let numbers = number_ranges(&q.keys);
    let apart = |g: &Grain| numbers.contains(&(g.start, g.end)) || !numbers.iter().any(|n| g.start < n.1 && n.0 < g.end);
    // Locked grains that became part of a long number unlock too (shell 3).
    let keep = p.grains[..p.locked].iter().position(|g| !apart(g)).unwrap_or(p.locked);
    if draft_left && !verbatim_now && !matches!(e, InputEvent::Backspace | InputEvent::SetSegmentPrefix(false)) {
        if q.locked < keep || texts(q).get(..keep) != texts(p).get(..keep) {
            fail("1 locked characters changed");
        }
    }
    // 1 (sending): a Commit of an unprotected draft starts with the characters locked before the event, on every
    // send path (Confirm, SendPicked, ChooseCandidate); Cancel, a password field and a lost field send nothing.
    let pk: String = p.keys.iter().collect();
    if !p.secure && !is_protected_digits(&pk) {
        let prefix: String = texts(p)[..p.locked.min(p.grains.len())].concat();
        if commits.iter().any(|c| !c.starts_with(&prefix)) {
            fail("1 Commit drops the locked prefix");
        }
    }
    // 2. Moves and TapSegment change no character and send none; TapHomophone changes one character.
    if !stale && !p.secure {
        if moving || matches!(e, InputEvent::TapSegment { .. }) {
            if texts(q) != texts(p) || !commits.is_empty() {
                fail("2 move or TapSegment changed or sent text");
            }
            if moving && p.framed && !q.framed {
                fail("2 move removed the frame");
            }
        }
        if let InputEvent::TapHomophone { .. } = e {
            let (a, b) = (texts(p), texts(q));
            if a.len() != b.len() || a.iter().zip(&b).enumerate().any(|(i, (x, y))| i != p.locked && x != y) {
                fail("2 TapHomophone changed another grain");
            }
            if !commits.is_empty() {
                fail("2 TapHomophone sent text");
            }
            if p.locked + 1 == p.grains.len() && (readies.len() != 1 || decodes != 0) {
                fail("2 last-grain TapHomophone must only return SendReady");
            }
        }
    }
    // 3. One Commit at most; Confirm and SendPicked send the preedit before the event.
    if commits.len() > 1 {
        fail("3 more than one Commit");
    }
    if matches!(e, InputEvent::Confirm | InputEvent::SendPicked { .. }) && !p.secure {
        if let Some(c) = commits.first() {
            if **c != d.preedit {
                fail("3 Commit differs from the preedit");
            }
        }
    }
    if let InputEvent::SendPicked { token } = e {
        if !commits.is_empty() && p.send_wait.map(|w| w.token) != Some(*token) {
            fail("3 Commit for a token that is not waiting");
        }
        if !commits.is_empty() && q.send_wait.is_some() {
            fail("3 wait survives its Commit");
        }
    }
    // 4. Keys change only by Key, Backspace, sending and dropping the draft.
    // Only these events may change the keys; any other event (SetContext and every later event too) keeps them,
    // unless it sends the draft (one Commit that clears the keys).
    let keys_may_change = matches!(
        e,
        InputEvent::Key { .. } | InputEvent::Backspace | InputEvent::Cancel | InputEvent::SetSecure(true) | InputEvent::FieldLost
    );
    let keys_frozen = !keys_may_change;
    if keys_frozen && q.keys != p.keys && !(commits.len() == 1 && q.keys.is_empty()) {
        fail("4 keys changed without Key, Backspace, sending or dropping");
    }
    // 5. Caret and frame stay out of 0..locked.
    if q.caret < q.locked || q.caret > q.grains.len() || (q.framed && q.caret <= q.locked) {
        fail("5 caret or frame inside the locked range");
    }
    // 6. Stale events change nothing and send nothing.
    if stale && (q != p || !fx.is_empty()) {
        fail("6 stale event changed state or sent effects");
    }
    // 7. SetSecure(true), FieldLost and Cancel leave no draft and no waiting request.
    if matches!(e, InputEvent::SetSecure(true) | InputEvent::FieldLost | InputEvent::Cancel)
        && (draft_left || !q.grains.is_empty() || q.pending.is_some() || q.send_wait.is_some())
    {
        fail("7 draft or request left after SetSecure(true)/FieldLost/Cancel");
    }
    // 8. No model request while waiting to send; tokens are fresh; all locked: Flick and Step change nothing.
    if q.send_wait.is_some() && q.pending.is_some() {
        fail("8 model request pending while waiting to send");
    }
    if readies.len() > 1 || readies.first().is_some_and(|t| *t != p.next_token || q.next_token <= *t) {
        fail("8 SendReady token reused or not fresh");
    }
    if let Some(w) = q.send_wait {
        if readies.first().is_some_and(|t| *t != w.token) {
            fail("8 send_wait token differs from SendReady");
        }
    }
    if all_locked && !p.secure && matches!(e, InputEvent::Flick(_) | InputEvent::Step(_)) && (q != p || !fx.is_empty()) {
        fail("8 Flick or Step changed an all-locked draft (or its send wait)");
    }
    // 第 3 節 送出等待 第 4 點: a click or move that changes nothing is not a valid event and keeps the wait.
    let click_or_move = matches!(
        e,
        InputEvent::TapSegment { .. }
            | InputEvent::TapHomophone { .. }
            | InputEvent::PickCharacter { .. }
            | InputEvent::ChooseCandidate { .. }
            | InputEvent::Flick(_)
            | InputEvent::Step(_)
    );
    let unchanged = q.keys == p.keys && q.grains == p.grains && q.locked == p.locked && q.caret == p.caret && q.framed == p.framed;
    if click_or_move && !p.secure && fx.is_empty() && unchanged && q.send_wait != p.send_wait {
        fail("8 a click or move that changed nothing ended the send wait");
    }
    // 第 1 節: every request carries the per-key touches as they are.
    for f in fx {
        if let Effect::Decode(r) = f {
            let sent: Vec<char> = r.keys.chars().collect();
            let mut at = (0..=q.keys.len() - sent.len()).filter(|&i| q.keys[i..].starts_with(&sent));
            if !at.any(|i| r.touches == q.touches[i..i + sent.len()]) || numbers.is_empty() && sent != q.keys {
                fail("1 Decode touches differ from the keys' touches");
            }
            if !number_ranges(&sent).is_empty() {
                fail("shell 3 Decode holds a long number");
            }
        }
    }
    // Shell 1: in a password field every key passes through, nothing is composed or learned.
    if p.secure && !matches!(e, InputEvent::SetSecure(false)) {
        let pass = match e {
            InputEvent::Key { ch, .. } => Some(PassKey::Char(*ch)),
            InputEvent::Backspace => Some(PassKey::Backspace),
            InputEvent::Confirm => Some(PassKey::Confirm),
            InputEvent::Cancel => Some(PassKey::Cancel),
            InputEvent::Flick(d) => Some(PassKey::Flick(*d)),
            InputEvent::Step(s) => Some(PassKey::Step(*s)),
            _ => None,
        };
        if let Some(k) = pass {
            if *fx != [Effect::PassThrough(k)] || s.display.consumed {
                fail("shell 1 key in a password field did not pass through");
            }
        } else if !fx.is_empty() {
            fail("shell 1 password field event sent an effect");
        }
        if draft_left || !learns.is_empty() || !commits.is_empty() || decodes != 0 {
            fail("shell 1 password field composed, sent or learned");
        }
    }
    if p.secure && matches!(e, InputEvent::SetSecure(false)) && draft_left {
        fail("shell 1 leaving the password field kept a draft");
    }
    // Shell 2: Confirm of one ASCII word learns nothing.
    if matches!(e, InputEvent::Confirm | InputEvent::SendPicked { .. })
        && commits.first().is_some_and(|c| !c.is_empty() && c.chars().all(|ch| ch.is_ascii_alphanumeric()))
        && !learns.is_empty()
    {
        fail("shell 2 Confirm of an ASCII word learned");
    }
    // Shell 3: protected digits send no Decode and never learn.
    if matches!(e, InputEvent::Pause) && is_protected_digits(&pk) && decodes != 0 {
        fail("shell 3 Pause on protected digits sent Decode");
    }
    if learns.iter().any(|k| is_protected_digits(k)) {
        fail("shell 3 protected digits learned");
    }
    if is_protected_digits(&pk) && commits.iter().any(|c| **c != pk) {
        fail("shell 3 protected digits sent as something else");
    }
    let qk: String = q.keys.iter().collect();
    if is_protected_digits(&qk)
        && (q.grains.len() != 1
            || q.grains[0].text != qk
            || q.grains[0].chosen
            || q.grains[0].kind != GrainKind::Verbatim
            || q.framed
            || q.locked != 0
            || !q.stack.is_empty())
    {
        fail("shell 3 protected digits are not one verbatim grain");
    }
    // Shell 3: a long number in the draft is one verbatim grain, and is sent as typed, on every path.
    if !is_protected_digits(&qk) {
        let verbatim: Vec<_> = q.grains.iter().filter(|g| g.kind == GrainKind::Verbatim).map(|g| (g.start, g.end)).collect();
        if verbatim != numbers || q.grains.iter().any(|g| g.kind == GrainKind::Verbatim && !q.keys[g.start..g.end].iter().copied().eq(g.text.chars())) {
            fail("shell 3 a long number is not one verbatim grain");
        }
    }
    let sent_numbers: Vec<String> = number_ranges(&p.keys).iter().map(|n| p.keys[n.0..n.1].iter().collect()).collect();
    if !p.secure && commits.iter().any(|c| sent_numbers.iter().any(|n| !c.contains(n.as_str()))) {
        fail("shell 3 a long number sent as something else");
    }
    if learns.iter().any(|k| !number_ranges(&k.chars().collect::<Vec<_>>()).is_empty()) {
        fail("shell 3 a long number learned");
    }
    // The same without the segment rule: four or more `0` keys stay as typed, next to no digit that was not typed there.
    if let Some(from) = qk.find("0000") {
        let to = from + qk[from..].bytes().take_while(|&c| c == b'0').count();
        let next = |s: &str| s.chars().find(|c| c.is_alphanumeric()).filter(|c| c.is_numeric());
        let last = |s: &str| next(&s.chars().rev().collect::<String>());
        let shown: String = texts(q).concat();
        let sound = shown.match_indices(&qk[from..to]).any(|(i, n)| {
            let (before, after) = (last(&shown[..i]), next(&shown[i + n.len()..]));
            (before.is_none() || before == last(&qk[..from])) && (after.is_none() || after == next(&qk[to..]))
        });
        if !sound {
            fail("shell 3 a digit was added to the zeros, or they changed");
        }
    }
    // An answer never moves the frame to other keys. If it takes the frame away, clicks on the old rows are stale.
    if let (InputEvent::DecodeReply { .. } | InputEvent::DecodeFailed { .. }, true) = (e, p.framed && draft_left && commits.is_empty()) {
        let framed = |s: &Probe| (s.grains[s.caret - 1].start, s.grains[s.caret - 1].end);
        if q.framed && framed(q) != framed(p) {
            fail("5 an answer moved the frame to other keys");
        }
        if !q.framed && s.display.revision == d.revision {
            fail("5 an answer took the frame away under the same revision");
        }
    }
    // Shell 4: a whole-sentence reply to one syllable lists every homophone of the lexicon.
    if let (InputEvent::DecodeReply { .. } | InputEvent::DecodeFailed { .. }, false) = (e, stale) {
        let whole = matches!(&p.pending, Some((Purpose::Pause, 0, _, None)));
        let qk: String = q.keys.iter().collect();
        if whole && !p.secure && q.keys == p.keys && is_single_syllable(&qk) {
            let have: HashSet<&str> = q.cands.iter().map(|c| c.text.as_str()).collect();
            if lex.homophones(&qk).iter().any(|t| !have.contains(t.as_str())) {
                fail("shell 4 homophone missing from the candidates");
            }
        }
    }
    // Shell 5: one Learn per event at most (no retry); a tombstoned text in any Unicode spelling stays out.
    if learns.len() > 1 {
        fail("shell 5 more than one Learn");
    }
    if let Some(store) = store {
        for f in fx {
            if let Effect::Learn { keys, text, context } = f {
                let mut copy = store.clone();
                let outcome = copy.learn(keys, text, context);
                if store.tombstoned(keys, text) != (outcome == LearnOutcome::Tombstoned) {
                    fail("shell 5 a tombstoned text was learned, or a free one refused");
                }
                if copy.lookup(keys, "").is_some_and(|t| copy.tombstoned(keys, &t)) {
                    fail("shell 5 a tombstoned text came back from the store");
                }
            }
        }
        if q.cands.iter().any(|c| c.kind == CandidateKind::Memory && store.tombstoned(&qk, &c.text)) {
            fail("shell 5 a tombstoned memory row is offered");
        }
    }
    bad
}

#[test]
fn explore() {
    run("CC12", None, 3, "", 5);
}

/// CC12 from a decoded draft with a long number in the middle (`j3` + `0000` + `j3`): locks, picks, frames, deletions.
#[test]
fn explore_number() {
    run("CC12 number", None, 3, "j30000j3|", 3);
}

/// CC12 from a draft that ends with a long number: it grows, shrinks and joins other keys, before and after a decode.
#[test]
fn explore_number_at_the_end() {
    run("CC12 number at the end", None, 3, "j30000", 3);
}

/// CC12 from a decoded draft that turns into a number and its neighbour: the answer (`我7`) came before the zeros.
#[test]
fn explore_number_after_a_decode() {
    run("CC12 number after a decode", None, 3, "j3|000", 3);
}

/// CC12 with personal memory: `ReplaceAfterDecode` over `MemStore::seeded` (NFC tombstone j3 → U+F914, the
/// compatibility form of the lexicon row 樂). Every candidate row can be chosen.
#[test]
fn explore_memory() {
    let stats = run("CC12 memory", Some(MemStore::seeded()), usize::MAX, "", 5);
    assert!(stats.rerank_hits > 0, "memory never changed a reply's candidates");
    assert!(stats.tombstone_blocks > 0, "no Learn met the tombstone");
    assert!(stats.memory_rows > 0, "no Memory row was offered");
}

/// How often memory took part in a run: a fresh reply whose candidates differ from the same reply under
/// `NoMemory`, a `Learn` of a tombstoned text, and a transition that offers a `Memory` row.
#[derive(Default)]
struct MemoryStats {
    rerank_hits: usize,
    tombstone_blocks: usize,
    memory_rows: usize,
}

/// `typed`: the keys of the draft the search starts from; `|` is a pause with its answers.
fn run(name: &str, store: Option<MemStore>, rows: usize, typed: &str, depth: usize) -> MemoryStats {
    let mut stats = MemoryStats::default();
    let depth: usize = std::env::var("TAIPO_EXPLORE_DEPTH").ok().and_then(|v| v.parse().ok()).unwrap_or(depth);
    let lex = Arc::new(Lexicon::parse_zh(LEX));
    let model = FakeModel { lex: lex.clone(), digits: typed.contains('0') };
    let started = Instant::now();
    let mut seen: HashSet<String> = HashSet::new();
    let memory: Option<SharedStore> = store.clone().map(|m| -> SharedStore { Arc::new(Mutex::new(m)) });
    let mut frontier: Vec<(Node, Vec<String>)> = Vec::new();
    for sp in [true, false] {
        let settings = Settings { segment_prefix: sp, learning: true };
        let mut core = CompositionCore::new(settings, lex.clone(), applier(&memory));
        for ch in typed.chars() {
            let mut s = core.handle(if ch == '|' { InputEvent::Pause } else { InputEvent::Key { ch, touch: None } });
            while let Some(Effect::Decode(r)) = s.effects.pop() {
                s = core.handle(InputEvent::DecodeReply { id: r.id, rows: model.rows(&r) });
            }
        }
        let node = Node { core, req: None };
        if seen.insert(state_key(&node.core.probe(), &node.req)) {
            frontier.push((node, vec![format!("root segment_prefix={sp}")]));
        }
    }
    let mut transitions = 0usize;
    let mut violations: Vec<String> = Vec::new();
    for level in 0..depth {
        let mut next = Vec::new();
        let mut found = 0usize;
        for (node, path) in &frontier {
            let p = node.core.probe();
            let d = node.core.display();
            for e in events(node, &model, rows) {
                transitions += 1;
                let mut child = node.fork(&memory);
                let ev = e.clone();
                let result = catch_unwind(AssertUnwindSafe(|| {
                    let s = child.core.handle(ev);
                    (child, s)
                }));
                let (mut child, s) = match result {
                    Ok(v) => v,
                    Err(_) => {
                        violations.push(format!("panic on {e:?} after {path:?}"));
                        continue;
                    }
                };
                let q = child.core.probe();
                if let Some(store) = &store {
                    if let InputEvent::DecodeReply { id, .. } = &e {
                        if p.pending_id == Some(*id) {
                            let mut plain = node.fork(&None);
                            plain.core.handle(e.clone());
                            if plain.core.probe().cands != q.cands {
                                stats.rerank_hits += 1;
                            }
                        }
                    }
                    stats.tombstone_blocks += s
                        .effects
                        .iter()
                        .filter(|f| matches!(f, Effect::Learn { keys, text, .. } if store.tombstoned(keys, text)))
                        .count();
                    if q.cands.iter().any(|c| c.kind == CandidateKind::Memory) {
                        stats.memory_rows += 1;
                    }
                }
                for rule in check(&lex, store.as_ref(), &p, &d, &e, &s, &q) {
                    violations.push(format!("{rule}: {e:?} after {path:?}"));
                }
                if let Some(r) = s.effects.iter().rev().find_map(|f| if let Effect::Decode(r) = f { Some(r) } else { None }) {
                    child.req = Some(r.clone());
                }
                if q.pending.is_none() {
                    child.req = None;
                }
                if !seen.insert(state_key(&q, &child.req)) {
                    continue;
                }
                found += 1;
                if level + 1 < depth {
                    let mut path = path.clone();
                    path.push(format!("{e:?}"));
                    next.push((child, path));
                }
            }
        }
        println!("{name} level {}: {found} new states", level + 1);
        frontier = next;
    }
    println!(
        "{name}: depth {depth}, {} distinct states, {transitions} transitions, {} violations, {:.2?}",
        seen.len(),
        violations.len(),
        started.elapsed()
    );
    if store.is_some() {
        println!(
            "{name}: rerank_hits {}, tombstone_blocks {}, memory_rows {}",
            stats.rerank_hits, stats.tombstone_blocks, stats.memory_rows
        );
    }
    for v in violations.iter().take(20) {
        println!("  {v}");
    }
    assert!(violations.is_empty(), "{} invariant violations", violations.len());
    stats
}
