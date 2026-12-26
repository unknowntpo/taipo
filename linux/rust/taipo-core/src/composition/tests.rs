//! Spec 078 named Rust tests (`cargo test --features composition-v2 <name>`).
//!
//! Every test uses a fake model and an empty temporary `user.json`; none reads the real personal dictionary.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use super::core::{CompositionCore, MAX_DRAFT_BYTES};
use super::memory::{HintBeforeDecode, LearnOutcome, MemoryApplier, MemoryStore, NoMemory, ReplaceAfterDecode, SharedStore};
use super::text::Lexicon;
use super::types::*;
use super::{ends_draft, Driver};
use crate::personal_memory::PersonalMemory;

const NOW: f64 = 1_800_000_000.0;
const DRAFT: &str = "ji3ao6204z83";

fn repo() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

fn mock_json() -> serde_json::Value {
    let p = repo().join("contracts/composition-golden/mock/ios.json");
    serde_json::from_str(&std::fs::read_to_string(p).expect("mock")).expect("json")
}

/// The iPhone golden mock (`mock/ios.json`) plus rows a test adds.
#[derive(Clone, Default)]
struct Fake {
    beam: HashMap<String, Vec<String>>,
    forced: HashMap<String, Vec<String>>,
    sync: HashMap<String, String>,
    /// Rows when the request carries a hint (Spec 078 第 6 節 `HintBeforeDecode`).
    hinted: HashMap<String, Vec<String>>,
    margins: HashMap<String, Vec<f32>>,
}

impl Fake {
    fn ios() -> Fake {
        let m = mock_json();
        let list = |v: &serde_json::Value| -> Vec<String> {
            v.as_array().unwrap().iter().map(|x| x.as_str().unwrap().to_string()).collect()
        };
        let map = |k: &str| m[k].as_object().unwrap().iter().map(|(k, v)| (k.clone(), list(v))).collect();
        Fake {
            beam: map("beam"),
            forced: map("forced"),
            sync: m["sync"].as_object().unwrap().iter().map(|(k, v)| (k.clone(), v.as_str().unwrap().into())).collect(),
            ..Fake::default()
        }
    }

    fn beam(mut self, keys: &str, rows: &[&str]) -> Fake {
        self.beam.insert(keys.into(), rows.iter().map(|s| s.to_string()).collect());
        self
    }

    fn forced(mut self, prefix: &str, keys: &str, rows: &[&str]) -> Fake {
        self.forced.insert(format!("{prefix}|{keys}"), rows.iter().map(|s| s.to_string()).collect());
        self
    }
}

impl InferenceBackend for Fake {
    fn decode(&self, r: &DecodeRequest) -> Result<Vec<ReplyRow>, DecodeError> {
        let rows: Vec<String> = match (&r.forced_prefix, r.purpose) {
            (Some(p), _) => self.forced.get(&format!("{p}|{}", r.keys)).cloned().unwrap_or_default(),
            (None, _) if !r.hints.is_empty() && self.hinted.contains_key(&r.keys) => self.hinted[&r.keys].clone(),
            (None, Purpose::CommitWait) => self.sync.get(&r.keys).cloned().into_iter().collect(),
            (None, _) => self.beam.get(&r.keys).cloned().unwrap_or_default(),
        };
        Ok(rows
            .into_iter()
            .map(|text| {
                let margins = self.margins.get(&format!("{}|{text}", r.keys)).cloned();
                ReplyRow { text, margins }
            })
            .collect())
    }
}

const EXTRA_LEX: &str = "fm06\t權\t900\nxu4\t力\t900\nxu4\t利\t800\n";

fn lexicon() -> Arc<Lexicon> {
    let m = mock_json();
    Arc::new(Lexicon::parse_zh(&(m["lexicon_zh"].as_str().unwrap().to_string() + EXTRA_LEX)))
}

fn settings(segment_prefix: bool, learning: bool) -> Settings {
    Settings { segment_prefix, learning }
}

/// A temporary `user.json` (never the real one). Each call has its own directory: tests on other threads use the
/// same `name`, and one that removes the directory of another makes `create_dir_all` fail.
fn temp_store(name: &str) -> (Arc<Mutex<PersonalMemory>>, PathBuf) {
    static N: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("taipo-v2-unit-{}-{name}-{n}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("user.json");
    (Arc::new(Mutex::new(PersonalMemory::open_with_now(path.clone(), Some(NOW)).unwrap())), dir)
}

fn driver(s: Settings, fake: Fake) -> Driver<Fake> {
    Driver::new(CompositionCore::new(s, lexicon(), Box::new(NoMemory)), fake, None)
}

fn driver_with(s: Settings, fake: Fake, applier: Box<dyn MemoryApplier>, store: Option<SharedStore>) -> Driver<Fake> {
    Driver::new(CompositionCore::new(s, lexicon(), applier), fake, store)
}

fn key(ch: char) -> InputEvent {
    InputEvent::Key { ch, touch: None }
}

fn typ<B: InferenceBackend>(d: &mut Driver<B>, s: &str) -> Vec<Effect> {
    s.chars().flat_map(|c| d.handle(key(c)).effects).collect()
}

fn rev<B: InferenceBackend>(d: &Driver<B>) -> u64 {
    d.core.display().revision
}

fn texts(d: &DisplayState) -> Vec<String> {
    d.candidates.iter().map(|c| c.text.clone()).collect()
}

fn commits(fx: &[Effect]) -> Vec<String> {
    fx.iter()
        .filter_map(|f| match f {
            Effect::Commit(t) => Some(t.clone()),
            _ => None,
        })
        .collect()
}

fn learns(fx: &[Effect]) -> usize {
    fx.iter().filter(|f| matches!(f, Effect::Learn { .. })).count()
}

fn ready(fx: &[Effect]) -> Option<SendWait> {
    fx.iter().find_map(|f| match f {
        Effect::SendReady { token, kind } => Some(SendWait { token: *token, kind: *kind }),
        _ => None,
    })
}

fn decodes(fx: &[Effect]) -> Vec<DecodeRequest> {
    fx.iter()
        .filter_map(|f| match f {
            Effect::Decode(r) => Some(r.clone()),
            _ => None,
        })
        .collect()
}

/// Types `ji3ao6204z83` and pauses: 我沒辦法 with segments 我、我沒、我沒辦.
fn decoded(sp: bool) -> Driver<Fake> {
    decoded_on(driver(settings(sp, false), Fake::ios()))
}

/// First sends `line` through a Confirm wait, so token 1 is a real, spent token; then `decoded`.
fn decoded_after_spent_token() -> (Driver<Fake>, u64) {
    let mut d = driver(settings(true, false), Fake::ios());
    typ(&mut d, "line");
    let w = ready(&d.handle(InputEvent::Confirm).effects).expect("CommitWait answer");
    assert_eq!(commits(&d.handle(InputEvent::SendPicked { token: w.token }).effects), vec!["line".to_string()]);
    (decoded_on(d), w.token)
}

fn decoded_on(mut d: Driver<Fake>) -> Driver<Fake> {
    typ(&mut d, DRAFT);
    d.handle(InputEvent::Pause);
    assert_eq!(d.core.display().preedit, "我沒辦法");
    d
}

fn pick<B: InferenceBackend>(d: &mut Driver<B>, index: usize, text: &str) -> Step {
    let revision = rev(d);
    d.handle(InputEvent::PickCharacter { revision, index, text: text.into() })
}

fn tap_segment<B: InferenceBackend>(d: &mut Driver<B>, text: &str) -> Step {
    let revision = rev(d);
    d.handle(InputEvent::TapSegment { revision, text: text.into() })
}

fn choose<B: InferenceBackend>(d: &mut Driver<B>, text: &str, kind: CandidateKind) -> Step {
    let revision = rev(d);
    d.handle(InputEvent::ChooseCandidate { revision, text: text.into(), kind })
}

fn chosen(d: &DisplayState, text: &str) -> bool {
    d.grains.iter().any(|g| g.text == text && g.chosen)
}

// ---------------------------------------------------------------- CC3

/// CC3: deleting a grain keeps `chosen` on every grain that stays.
#[test]
fn delete_keeps_chosen() {
    for sp in [true, false] {
        let mut d = decoded(sp);
        pick(&mut d, 2, "但");
        pick(&mut d, 0, "握");
        assert_eq!(d.core.display().preedit, "握沒但法", "sp={sp}");
        d.handle(InputEvent::Step(Side::Left));
        d.handle(InputEvent::Step(Side::Left));
        let v = d.core.display();
        assert!(v.framed && v.caret == 3, "frame on 但: {v:?}");
        d.handle(InputEvent::Backspace);
        let v = d.core.display();
        assert_eq!(v.preedit, "握沒法");
        assert!(chosen(&v, "握"), "握 stays chosen after the framed delete (sp={sp})");
        assert!(!v.framed && v.caret == 2);
        d.handle(InputEvent::Backspace);
        let v = d.core.display();
        assert_eq!(v.preedit, "握法", "mid-sentence delete removes 沒");
        assert!(chosen(&v, "握"), "握 stays chosen after the mid-sentence delete (sp={sp})");

        let mut d = decoded(sp);
        pick(&mut d, 2, "但");
        for _ in 0..3 {
            d.handle(InputEvent::Step(Side::Left));
        }
        assert_eq!(d.core.display().caret, 2, "frame on 沒");
        d.handle(InputEvent::Backspace);
        let v = d.core.display();
        assert_eq!(v.preedit, "我但法");
        assert!(chosen(&v, "但"), "但 stays chosen after 沒 is deleted (sp={sp})");
    }
}

// ---------------------------------------------------------------- CC4

/// An end-of-draft wait: 我沒辦法, pick 髮 on the last grain. A held Lock request is pending first.
fn end_wait() -> (Driver<Fake>, SendWait, u64, u64) {
    let (mut d, old_token) = decoded_after_spent_token();
    d.hold = true;
    tap_segment(&mut d, "我");
    let held = d.held.take().expect("Lock held").id;
    assert_eq!(d.core.pending_id(), Some(held));
    let s = pick(&mut d, 3, "髮");
    let w = ready(&s.effects).expect("SendReady");
    assert_eq!(w.kind, SendKind::EndOfDraft);
    assert!(s.effects.contains(&Effect::CancelDecode { id: held }), "SendReady cancels the waiting request");
    assert!(decodes(&s.effects).is_empty() && commits(&s.effects).is_empty());
    assert_eq!(s.display.send_wait, Some(w));
    (d, w, held, old_token)
}

/// A Confirm wait with 我 locked: the CommitWait answer comes, then `SendReady{Confirm}`.
fn confirm_wait() -> (Driver<Fake>, SendWait, u64, u64) {
    let (mut d, old_token) = decoded_after_spent_token();
    tap_segment(&mut d, "我");
    typ(&mut d, "cl3");
    d.hold = true;
    d.handle(InputEvent::Confirm);
    let req = d.held.take().expect("CommitWait held");
    assert_eq!(req.purpose, Purpose::CommitWait);
    assert_eq!(req.forced_prefix.as_deref(), Some("我"));
    let rows = d.backend.decode(&req).unwrap();
    let s = d.handle(InputEvent::DecodeReply { id: req.id, rows });
    let w = ready(&s.effects).expect("SendReady");
    assert_eq!(w.kind, SendKind::Confirm);
    (d, w, req.id, old_token)
}

/// CC4: `ends_draft` and the core's end-of-draft decision are the same rule.
#[test]
fn send_picked_ends_draft_matches_core() {
    let mut states: Vec<Driver<Fake>> = vec![decoded(true), decoded(false)];
    let mut locked = decoded(true);
    tap_segment(&mut locked, "我沒辦");
    states.push(locked);
    let mut unaligned = driver(settings(true, false), Fake::ios().beam("ji3ji3ao6", &["我沒"]));
    typ(&mut unaligned, "ji3ji3ao6");
    unaligned.handle(InputEvent::Pause);
    states.push(unaligned);
    for d in &states {
        let v = d.core.display();
        let mut events: Vec<InputEvent> =
            (0..v.grains.len()).map(|index| InputEvent::PickCharacter { revision: v.revision, index, text: "握".into() }).collect();
        events.extend(v.homophones.iter().map(|t| InputEvent::TapHomophone { revision: v.revision, text: t.clone() }));
        for ev in events {
            let mut core = d.core.fork(Box::new(NoMemory));
            let s = core.handle(ev.clone());
            let end = ready(&s.effects).is_some_and(|w| w.kind == SendKind::EndOfDraft);
            assert_eq!(ends_draft(&v, &ev), end, "{ev:?} on {:?}", v.preedit);
        }
    }
}

/// CC4: `ends_draft` reads `display.segment_prefix`, not the segment list (unaligned draft: no segments either way).
#[test]
fn send_picked_ends_draft_reads_setting() {
    let mut d = driver(settings(true, false), Fake::ios().beam("ji3ji3ao6", &["我沒"]));
    typ(&mut d, "ji3ji3ao6");
    d.handle(InputEvent::Pause);
    let on = d.core.display();
    assert!(on.segments.is_empty() && on.homophones.is_empty(), "unaligned: {on:?}");
    let off = DisplayState { segment_prefix: false, ..on.clone() };
    let ev = InputEvent::PickCharacter { revision: on.revision, index: on.grains.len() - 1, text: "沒".into() };
    assert!(ends_draft(&on, &ev));
    assert!(!ends_draft(&off, &ev));
}

/// CC4: `SendPicked` sends once; the same token again does nothing.
#[test]
fn send_picked_once() {
    let (mut d, w, held, _) = end_wait();
    let s = d.handle(InputEvent::DecodeReply { id: held, rows: vec![ReplyRow::plain("沒辦法")] });
    assert!(s.effects.is_empty(), "the cancelled Lock answer is stale");
    let s = d.handle(InputEvent::SendPicked { token: w.token });
    assert_eq!(commits(&s.effects), vec!["我沒辦髮".to_string()]);
    assert!(d.core.keys().is_empty() && s.display.send_wait.is_none());
    assert!(d.handle(InputEvent::SendPicked { token: w.token }).effects.is_empty(), "spent token");
}

/// CC4: `SendRejected` keeps the draft with the pick and no `Commit`; the token is spent; `Step(Left)` moves.
#[test]
fn send_picked_rejected() {
    let (mut d, w, _, _) = end_wait();
    let s = d.handle(InputEvent::SendRejected { token: w.token });
    assert!(s.effects.is_empty());
    assert_eq!(s.display.preedit, "我沒辦髮");
    assert!(chosen(&s.display, "髮") && s.display.send_wait.is_none());
    assert!(d.handle(InputEvent::SendPicked { token: w.token }).effects.is_empty());
    assert!(d.handle(InputEvent::SendRejected { token: w.token }).effects.is_empty());
    let s = d.handle(InputEvent::Step(Side::Left));
    assert!(s.display.framed && s.display.caret == 4, "the picked last grain is not locked: {:?}", s.display);
}

/// CC4: a valid `Key` or `Step` during a wait ends it; the token is void afterwards.
#[test]
fn send_picked_wait_ended_by_valid_event() {
    for ev in [key('x'), InputEvent::Step(Side::Left)] {
        let (mut d, w, _, _) = end_wait();
        let s = d.handle(ev.clone());
        assert!(s.display.send_wait.is_none(), "{ev:?} ends the wait");
        assert!(d.handle(InputEvent::SendPicked { token: w.token }).effects.is_empty(), "{ev:?}: void token");
    }
    let (mut d, w, _, _) = confirm_wait();
    d.handle(key('x'));
    assert!(d.handle(InputEvent::SendPicked { token: w.token }).effects.is_empty());
}

/// CC4: `SetSegmentPrefix(false)` during a Confirm wait unlocks and keeps the wait.
#[test]
fn send_picked_confirm_wait_unlock() {
    let (mut d, w, _, _) = confirm_wait();
    let shown = d.core.display().preedit;
    assert_eq!(d.core.display().locked, 1);
    let s = d.handle(InputEvent::SetSegmentPrefix(false));
    assert!(s.effects.is_empty());
    assert_eq!(s.display.locked, 0);
    assert_eq!(s.display.preedit, shown);
    assert_eq!(s.display.send_wait, Some(w));
    let s = d.handle(InputEvent::SendPicked { token: w.token });
    assert_eq!(commits(&s.effects), vec![shown]);
}

/// CC4 `send_picked_stale`: stale ids and tokens change nothing in either wait; the current token still sends once.
#[test]
fn send_picked_stale() {
    for confirm in [false, true] {
        let (mut d, w, old_id, old_token) = if confirm { confirm_wait() } else { end_wait() };
        assert!(old_token < w.token, "a real token of an earlier, ended wait");
        let v = d.core.display();
        let stale = [
            InputEvent::DecodeReply { id: old_id, rows: vec![ReplyRow::plain("沒辦法")] },
            InputEvent::DecodeFailed { id: old_id },
            InputEvent::SendRejected { token: old_token },
            InputEvent::SendPicked { token: old_token },
            InputEvent::SendPicked { token: w.token + 1 },
        ];
        for ev in stale {
            let s = d.handle(ev.clone());
            assert!(s.effects.is_empty(), "{ev:?}");
            assert_eq!(s.display, v, "{ev:?} changed the display");
        }
        if confirm {
            let s = d.handle(InputEvent::SendRejected { token: w.token });
            assert!(s.effects.is_empty() && s.display == v, "SendRejected is for EndOfDraft waits only");
        }
        let s = d.handle(InputEvent::SendPicked { token: w.token });
        assert_eq!(commits(&s.effects), vec![v.preedit.clone()], "confirm={confirm}");
    }
    // IOS-31 shape: the cancelled CommitWait's answer arrives inside the Confirm wait.
    let mut d = decoded(true);
    tap_segment(&mut d, "我");
    typ(&mut d, "cl3");
    d.hold = true;
    d.handle(InputEvent::Confirm);
    let r = d.held.take().unwrap();
    let s = d.handle(InputEvent::SetSegmentPrefix(false));
    assert!(s.effects.contains(&Effect::CancelDecode { id: r.id }));
    let w = ready(&s.effects).expect("Confirm wait after the cancel");
    let rows = d.backend.decode(&r).unwrap();
    assert!(d.handle(InputEvent::DecodeReply { id: r.id, rows }).effects.is_empty());
    let s = d.handle(InputEvent::SendPicked { token: w.token });
    assert_eq!(commits(&s.effects).len(), 1);
}

// ---------------------------------------------------------------- CC8

fn seeded(name: &str, keys: &str, text: &str) -> (Arc<Mutex<PersonalMemory>>, PathBuf) {
    let (store, dir) = temp_store(name);
    store.lock().unwrap().record(keys, text, "", None, true).unwrap();
    (store, dir)
}

fn power_fake() -> Fake {
    let mut f = Fake::default().beam("fm06xu4", &["權利", "權力"]);
    f.hinted.insert("fm06xu4".into(), vec!["權力".into(), "權利".into()]);
    f
}

/// CC8: the same memory shows 權力 with both appliers; only `HintBeforeDecode` sends hints; neither learns.
#[test]
fn memory_applier_same_screen() {
    let (store, dir) = seeded("cc8", "fm06xu4", "權力");
    let shared: SharedStore = store.clone();
    let appliers: Vec<(&str, Box<dyn MemoryApplier>, bool)> = vec![
        ("ReplaceAfterDecode", Box::new(ReplaceAfterDecode(shared.clone())), false),
        ("HintBeforeDecode", Box::new(HintBeforeDecode(shared.clone())), true),
    ];
    for (name, applier, hinted) in appliers {
        let mut d = driver_with(settings(false, true), power_fake(), applier, Some(shared.clone()));
        typ(&mut d, "fm06xu4");
        let s = d.handle(InputEvent::Pause);
        let req = &decodes(&s.effects)[0];
        assert_eq!(!req.hints.is_empty(), hinted, "{name} hints {:?}", req.hints);
        if hinted {
            assert_eq!(req.hints, vec![Hint { keys: "fm06xu4".into(), text: "權力".into() }]);
        }
        assert_eq!(s.display.preedit, "權力", "{name}");
        assert_eq!(s.display.candidates[0].text, "權力", "{name}");
        let s2 = d.handle(InputEvent::Confirm);
        assert_eq!(commits(&s2.effects), vec!["權力".to_string()]);
        assert_eq!(learns(&s.effects) + learns(&s2.effects), 0, "{name}: the applier never decides learning");
    }
    let mut d = driver(settings(false, true), power_fake());
    typ(&mut d, "fm06xu4");
    let s = d.handle(InputEvent::Pause);
    assert!(decodes(&s.effects)[0].hints.is_empty());
    assert_eq!(s.display.preedit, "權利", "NoMemory keeps the model order");
    let _ = std::fs::remove_dir_all(dir);
}

/// CC8: `NoMemory` and `HintBeforeDecode.rerank` pass rows through; `ReplaceAfterDecode` moves or inserts.
#[test]
fn memory_applier_rerank_rules() {
    let rows = vec![Candidate::new("權利", CandidateKind::Sentence), Candidate::new("LINE", CandidateKind::CaseVariant)];
    assert_eq!(NoMemory.rerank("k", "", rows.clone()), rows);
    assert!(NoMemory.hints("k", "").is_empty());
    let (store, dir) = seeded("cc8-rerank", "fm06xu4", "權力");
    let shared: SharedStore = store;
    assert_eq!(HintBeforeDecode(shared.clone()).rerank("fm06xu4", "", rows.clone()), rows);
    let r = ReplaceAfterDecode(shared.clone()).rerank("fm06xu4", "", rows.clone());
    assert_eq!(r[0], Candidate::new("權力", CandidateKind::Memory), "an added row is Memory");
    assert_eq!(&r[1..], &rows[..]);
    let mut with = rows.clone();
    with.push(Candidate::new("權力", CandidateKind::Sentence));
    let r = ReplaceAfterDecode(shared.clone()).rerank("fm06xu4", "", with);
    assert_eq!(r[0], Candidate::new("權力", CandidateKind::Sentence), "a moved row keeps its kind");
    assert!(ReplaceAfterDecode(shared).hints("fm06xu4", "").is_empty());
    let _ = std::fs::remove_dir_all(dir);
}

/// CC8 with the real `PersonalMemory`: an NFC tombstone blocks another Unicode spelling, before and after reload.
#[test]
fn memory_applier_nfc_tombstone_and_reload() {
    let (store, dir) = seeded("cc8-nfc", "rm4cl3", "快\u{6A02}");
    let shared: SharedStore = store.clone();
    let applier = ReplaceAfterDecode(shared.clone());
    let row = || vec![Candidate::new("快速", CandidateKind::Sentence)];
    assert_eq!(applier.rerank("rm4cl3", "", row())[0].text, "快\u{6A02}");
    let id = store.lock().unwrap().list_entries()[0].id.clone();
    assert!(store.lock().unwrap().forget(&id, true, None).unwrap());
    assert_eq!(applier.rerank("rm4cl3", "", row()), row(), "a forgotten entry no longer shapes rows");
    assert_eq!(store.lock().unwrap().learn("rm4cl3", "快\u{F914}", ""), LearnOutcome::Tombstoned);
    store.lock().unwrap().reload().unwrap();
    assert_eq!(store.lock().unwrap().learn("rm4cl3", "快\u{F914}", ""), LearnOutcome::Tombstoned);
    assert_eq!(store.lock().unwrap().learn("rm4cl3", "快\u{6A02}", ""), LearnOutcome::Tombstoned);
    let reopened = PersonalMemory::open_with_now(dir.join("user.json"), Some(NOW)).unwrap();
    assert!(reopened.list_entries().is_empty());
    assert_eq!(applier.rerank("rm4cl3", "", row()), row());
    let _ = std::fs::remove_dir_all(dir);
}

// ---------------------------------------------------------------- CC9, CC14

/// CC9: stale answers, old revisions and foreign tokens change nothing; a reply keeps the revision.
#[test]
fn stale_events_change_nothing() {
    let mut d = driver(settings(true, true), Fake::ios());
    typ(&mut d, DRAFT);
    d.hold = true;
    d.handle(InputEvent::Pause);
    let req = d.held.take().unwrap();
    let r0 = rev(&d);
    let v = d.core.display();
    let stale = [
        InputEvent::DecodeReply { id: req.id + 1, rows: vec![ReplyRow::plain("我沒辦法")] },
        InputEvent::DecodeFailed { id: req.id + 1 },
        InputEvent::TapSegment { revision: r0 + 1, text: "我".into() },
        InputEvent::PickCharacter { revision: r0 - 1, index: 0, text: "握".into() },
        InputEvent::ChooseCandidate { revision: r0 - 1, text: "x".into(), kind: CandidateKind::Sentence },
        InputEvent::SendPicked { token: 7 },
        InputEvent::SendRejected { token: 7 },
    ];
    for ev in stale {
        let s = d.handle(ev.clone());
        assert!(s.effects.is_empty() && s.display == v, "{ev:?}");
    }
    let rows = d.backend.decode(&req).unwrap();
    d.handle(InputEvent::DecodeReply { id: req.id, rows });
    assert_eq!(rev(&d), r0, "a DecodeReply keeps the revision");
    let s = d.handle(InputEvent::ChooseCandidate { revision: r0, text: "握沒辦法".into(), kind: CandidateKind::Sentence });
    assert_eq!(commits(&s.effects), vec!["握沒辦法".to_string()]);
}

/// CC14: `SetSecure(true)` and `FieldLost` drop the draft, cancel the request, drop its late answer, never learn.
#[test]
fn secure_and_field_lost_drop_the_draft() {
    for ev in [InputEvent::SetSecure(true), InputEvent::FieldLost] {
        let mut d = driver(settings(true, true), Fake::ios());
        typ(&mut d, DRAFT);
        d.handle(InputEvent::Pause);
        d.handle(InputEvent::Step(Side::Left));
        typ(&mut d, "cl3");
        d.handle(InputEvent::Step(Side::Left));
        assert!(d.core.display().framed);
        d.hold = true;
        d.handle(InputEvent::Pause);
        let req = d.held.take().unwrap();
        let s = d.handle(ev.clone());
        assert!(s.effects.contains(&Effect::CancelDecode { id: req.id }), "{ev:?}");
        assert!(commits(&s.effects).is_empty() && learns(&s.effects) == 0);
        assert!(s.display.preedit.is_empty() && !s.display.framed && s.display.caret == 0);
        let late = d.handle(InputEvent::DecodeReply { id: req.id, rows: vec![ReplyRow::plain("我沒辦法好")] });
        assert!(late.effects.is_empty() && late.display.preedit.is_empty());
    }
}

/// Shell 3 regression found by the CC12 explorer: a `CommitWait` reply decodes `33`, a valid `3` ends the
/// wait and makes `333`, a protected number. `Pause` and `Confirm` then send no `Decode` and the draft is the
/// keys as typed; with a locked grain the lock stays and still no `Decode` is sent.
#[test]
fn protected_digits_after_decoded_grains() {
    for lock in [false, true] {
        let mut core = CompositionCore::new(settings(true, true), lexicon(), Box::new(NoMemory));
        core.handle(key('3'));
        core.handle(key('3'));
        let req = decodes(&core.handle(InputEvent::Confirm).effects);
        assert_eq!(req.len(), 1, "33 is not protected: CommitWait");
        let rows = vec![ReplyRow::plain("某某")];
        let s = core.handle(InputEvent::DecodeReply { id: req[0].id, rows });
        assert!(s.display.send_wait.is_some());
        if lock {
            let seg = s.display.segments.first().cloned().expect("a segment over 某某");
            core.handle(InputEvent::TapSegment { revision: s.display.revision, text: seg });
            let id = core.pending_id().expect("Lock request");
            core.handle(InputEvent::DecodeFailed { id });
            assert_eq!(core.display().locked, 1);
        }
        let s = core.handle(key('3'));
        assert!(decodes(&s.effects).is_empty());
        let s = core.handle(InputEvent::Pause);
        assert!(decodes(&s.effects).is_empty(), "lock={lock}: Pause on 333 sent Decode");
        assert_eq!(s.display.preedit, "333", "lock={lock}: protected digits drop the earlier lock");
        assert_eq!(s.display.locked, 0);
        let s = core.handle(InputEvent::Confirm);
        assert!(decodes(&s.effects).is_empty(), "lock={lock}: Confirm on 333 sent Decode");
        assert_eq!(commits(&s.effects), vec!["333".to_string()]);
        assert!(!s.effects.iter().any(|f| matches!(f, Effect::Learn { .. })));
    }
}

// ---------------------------------------------------------------- CC10

/// What the adapter sees at one send check (Spec 078 A8 第 2 點). Several can hold at once.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Check {
    secure: bool,
    moved: bool,
    /// The identifier was there and is nil now.
    lost: bool,
    /// 0.3 s passed while waiting for the identifier.
    timed_out: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Gate {
    Secure,
    Moved,
    Wait,
    Pass,
}

/// The test adapter's four steps in order; the first that matches wins.
fn gate(c: Check) -> Gate {
    if c.secure {
        Gate::Secure
    } else if c.moved {
        Gate::Moved
    } else if c.lost && !c.timed_out {
        Gate::Wait
    } else {
        Gate::Pass
    }
}

/// The field at the first check and, when the adapter waits, at the check after the wait.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Field {
    Same,
    UnknownNoWait,
    NeverIdentifier,
    Moved,
    /// Neither side has an identifier, but the confirmed text before the caret contradicts.
    MovedBothNil,
    Secure,
    SecureAndMoved,
    SecureAndLost,
    MovedAndLost,
    /// The identifier is nil and does not come back before the 0.3 s timeout.
    LostThenTimeout,
    /// The identifier comes back, the same field, before the timeout.
    LostThenBack,
    /// The identifier comes back as another field before the timeout.
    LostThenMoved,
    /// The field turns into a password field during the wait.
    LostThenSecure,
}

const FIELDS: [Field; 13] = [
    Field::Same,
    Field::UnknownNoWait,
    Field::NeverIdentifier,
    Field::Moved,
    Field::MovedBothNil,
    Field::Secure,
    Field::SecureAndMoved,
    Field::SecureAndLost,
    Field::MovedAndLost,
    Field::LostThenTimeout,
    Field::LostThenBack,
    Field::LostThenMoved,
    Field::LostThenSecure,
];

fn checks(f: Field) -> (Check, Check) {
    let c = Check::default();
    let lost = Check { lost: true, ..c };
    match f {
        Field::Same | Field::UnknownNoWait | Field::NeverIdentifier => (c, c),
        Field::Moved | Field::MovedBothNil => (Check { moved: true, ..c }, c),
        Field::Secure => (Check { secure: true, ..c }, c),
        Field::SecureAndMoved => (Check { secure: true, moved: true, ..c }, c),
        Field::SecureAndLost => (Check { secure: true, lost: true, ..c }, c),
        Field::MovedAndLost => (Check { moved: true, lost: true, ..c }, Check { moved: true, ..c }),
        Field::LostThenTimeout => (lost, Check { timed_out: true, ..lost }),
        Field::LostThenBack => (lost, c),
        Field::LostThenMoved => (lost, Check { moved: true, ..c }),
        Field::LostThenSecure => (lost, Check { secure: true, ..c }),
    }
}

/// What one send check did: the events the adapter sent into the core, what the host received (`⏎` is a passed
/// Enter), the keys left in the core, and whether the adapter waited.
#[derive(Debug, PartialEq)]
struct Outcome {
    events: Vec<&'static str>,
    host: Vec<String>,
    keys: String,
    waited: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Path3 {
    Reply,
    Failure,
    Cancel,
}

/// Brings the core to `SendReady{Confirm}` by one of the three CommitWait paths; returns the token and the screen.
fn commit_wait(path: Path3) -> (Driver<Fake>, SendWait, String) {
    let mut d = decoded(true);
    if path == Path3::Cancel {
        tap_segment(&mut d, "我");
    }
    typ(&mut d, "cl3");
    d.hold = true;
    d.handle(InputEvent::Confirm);
    let req = d.held.take().expect("CommitWait");
    assert_eq!(req.purpose, Purpose::CommitWait);
    let s = match path {
        Path3::Reply => {
            let rows = d.backend.decode(&req).unwrap();
            d.handle(InputEvent::DecodeReply { id: req.id, rows })
        }
        Path3::Failure => d.handle(InputEvent::DecodeFailed { id: req.id }),
        Path3::Cancel => {
            assert!(req.forced_prefix.is_some());
            d.handle(InputEvent::SetSegmentPrefix(false))
        }
    };
    let w = ready(&s.effects).expect("SendReady{Confirm}");
    assert_eq!(w.kind, SendKind::Confirm);
    assert!(commits(&s.effects).is_empty(), "never a direct Commit");
    (d, w, s.display.preedit)
}

/// The test adapter at `SendReady{Confirm}`: it runs `gate`, holds the key `x` the user types while it waits,
/// and plays the result into the core. An Enter that started the send goes once into a new or secure field.
fn play(d: &mut Driver<Fake>, w: SendWait, field: Field, by_key: bool) -> Outcome {
    let mut out = Outcome { events: Vec::new(), host: Vec::new(), keys: String::new(), waited: false };
    let send = |d: &mut Driver<Fake>, out: &mut Outcome, ev: InputEvent| {
        out.events.push(ev.kind_name());
        for fx in d.handle(ev).effects {
            match fx {
                Effect::Commit(t) => out.host.push(t),
                Effect::PassThrough(PassKey::Confirm) => out.host.push("⏎".into()),
                Effect::PassThrough(PassKey::Char(c)) => out.host.push(c.to_string()),
                Effect::PassThrough(k) => out.host.push(format!("{k:?}")),
                _ => {}
            }
        }
    };
    let (first, later) = checks(field);
    let mut g = gate(first);
    if g == Gate::Wait {
        out.waited = true;
        g = gate(later);
    }
    match g {
        Gate::Secure => send(d, &mut out, InputEvent::SetSecure(true)),
        Gate::Moved => send(d, &mut out, InputEvent::FieldLost),
        Gate::Pass => send(d, &mut out, InputEvent::SendPicked { token: w.token }),
        Gate::Wait => panic!("{field:?}: the check after the wait still waits"),
    }
    if by_key && g != Gate::Pass {
        send(d, &mut out, InputEvent::Confirm);
    }
    if out.waited {
        send(d, &mut out, key('x'));
    }
    out.keys = d.core.keys();
    out
}

/// The expected result of every field state, written out by hand (it never calls `gate`): the four steps'
/// order is secure field, moved field, lost identifier (wait), pass.
fn expected(field: Field, by_key: bool, shown: &str) -> Outcome {
    let enter = |mut ev: Vec<&'static str>, mut host: Vec<String>| {
        if by_key {
            ev.push("Confirm");
            host.push("⏎".into());
        }
        (ev, host)
    };
    let (events, host, keys, waited) = match field {
        Field::Same | Field::UnknownNoWait | Field::NeverIdentifier => {
            (vec!["SendPicked"], vec![shown.to_string()], "", false)
        }
        Field::Secure | Field::SecureAndMoved | Field::SecureAndLost => {
            let (e, h) = enter(vec!["SetSecure"], vec![]);
            (e, h, "", false)
        }
        Field::Moved | Field::MovedBothNil | Field::MovedAndLost => {
            let (e, h) = enter(vec!["FieldLost"], vec![]);
            (e, h, "", false)
        }
        Field::LostThenTimeout | Field::LostThenBack => {
            (vec!["SendPicked", "Key"], vec![shown.to_string()], "x", true)
        }
        Field::LostThenMoved => {
            let (mut e, h) = enter(vec!["FieldLost"], vec![]);
            e.push("Key");
            (e, h, "x", true)
        }
        Field::LostThenSecure => {
            let (mut e, mut h) = enter(vec!["SetSecure"], vec![]);
            e.push("Key");
            h.push("x".into());
            (e, h, "", true)
        }
    };
    Outcome { events, host, keys: keys.to_string(), waited }
}

/// CC10: the send check's four steps, on the answer, failure and cancel paths, for a key and a tap. The test
/// adapter's events into the core, the keys it keeps and what the host receives match a table written apart from
/// `gate`, including inputs where several conditions hold at once.
#[test]
fn confirm_gate_four_steps() {
    // The table itself: the four-step priority.
    assert_eq!(gate(checks(Field::SecureAndMoved).0), Gate::Secure);
    assert_eq!(gate(checks(Field::MovedAndLost).0), Gate::Moved);
    for path in [Path3::Reply, Path3::Failure, Path3::Cancel] {
        for field in FIELDS {
            for by_key in [true, false] {
                let (mut d, w, shown) = commit_wait(path);
                let tag = format!("{path:?} {field:?} key={by_key}");
                let got = play(&mut d, w, field, by_key);
                assert_eq!(got, expected(field, by_key, &shown), "{tag}");
                assert!(d.handle(InputEvent::SendPicked { token: w.token }).effects.is_empty(), "{tag}: spent token");
                assert!(d.core.display().send_wait.is_none(), "{tag}: no second wait");
            }
        }
    }
}

/// CC10: a forced decode that answers empty or fails keeps the locks and screen; the next pause is a plain decode.
#[test]
fn confirm_gate_forced_failure_falls_back() {
    for fail in [true, false] {
        let mut d = decoded(true);
        d.hold = true;
        tap_segment(&mut d, "我");
        let req = d.held.take().unwrap();
        let v = d.core.display();
        let s = if fail {
            d.handle(InputEvent::DecodeFailed { id: req.id })
        } else {
            d.handle(InputEvent::DecodeReply { id: req.id, rows: Vec::new() })
        };
        assert_eq!(s.display.preedit, v.preedit);
        assert_eq!(s.display.locked, 1);
        typ(&mut d, "cl3");
        d.hold = true;
        d.handle(InputEvent::Pause);
        let next = d.held.take().unwrap();
        assert_eq!(next.forced_prefix, None, "fail={fail}: plain decode after a failed forced decode");
        assert_eq!(next.beam, 4);
        assert_eq!(next.keys, format!("{DRAFT}cl3"), "keys are kept");
        // A repeated SetSegmentPrefix(true) does not open forcing again (Spec 062 SP11).
        d.handle(InputEvent::DecodeFailed { id: next.id });
        d.handle(InputEvent::SetSegmentPrefix(true));
        d.hold = true;
        d.handle(key('7'));
        d.handle(InputEvent::Pause);
        assert_eq!(d.held.take().unwrap().forced_prefix, None);
    }
}

/// CC10: a failed Recompute keeps only the pick; the same id arriving late does nothing.
#[test]
fn confirm_gate_recompute_failure() {
    let mut d = decoded(true);
    d.hold = true;
    pick(&mut d, 1, "每");
    let req = d.held.take().expect("Recompute");
    assert_eq!(req.purpose, Purpose::Recompute);
    let s = d.handle(InputEvent::DecodeFailed { id: req.id });
    assert_eq!(s.display.preedit, "我每辦法");
    assert_eq!(d.core.pending_id(), None);
    let late = d.handle(InputEvent::DecodeReply { id: req.id, rows: vec![ReplyRow::plain("但髮")] });
    assert!(late.effects.is_empty() && late.display.preedit == "我每辦法");
}

/// CC10: a CommitWait timeout returns `SendReady{Confirm}`; `SendPicked` writes the raw keys as they are.
#[test]
fn confirm_gate_commit_wait_timeout() {
    let mut d = driver(settings(false, false), Fake::default());
    typ(&mut d, "LINE");
    d.hold = true;
    d.handle(InputEvent::Confirm);
    let req = d.held.take().unwrap();
    let s = d.handle(InputEvent::DecodeFailed { id: req.id });
    let w = ready(&s.effects).unwrap();
    assert_eq!(w.kind, SendKind::Confirm);
    let s = d.handle(InputEvent::SendPicked { token: w.token });
    assert_eq!(commits(&s.effects), vec!["LINE".to_string()]);
}

/// Spec 078 第 3 節 `SetSegmentPrefix`: turning the setting on inside a secure field opens forcing for the next draft.
#[test]
fn confirm_gate_setting_changed_in_secure_field() {
    let mut d = driver(settings(false, false), Fake::ios());
    d.handle(InputEvent::SetSecure(true));
    d.handle(InputEvent::SetSegmentPrefix(true));
    d.handle(InputEvent::SetSecure(false));
    typ(&mut d, DRAFT);
    d.handle(InputEvent::Pause);
    d.hold = true;
    let s = tap_segment(&mut d, "我");
    assert_eq!(s.display.locked, 1);
    let req = d.held.take().expect("the lock sends a forced decode");
    assert_eq!(req.forced_prefix.as_deref(), Some("我"));
}

// ---------------------------------------------------------------- CC11

/// CC11: an exact alignment gives segments, homophones and a recompute.
#[test]
fn alignment_exact() {
    let mut d = decoded(true);
    let v = d.core.display();
    assert_eq!(v.segments, vec!["我", "我沒", "我沒辦"]);
    assert!(!v.homophones.is_empty());
    d.hold = true;
    pick(&mut d, 1, "每");
    assert_eq!(d.held.take().map(|r| r.purpose), Some(Purpose::Recompute));
}

/// CC11: a count mismatch with a unique, 2-ahead edit-distance split is still aligned. 有 has no reading here,
/// so it costs its key count plus 1 and takes no keys.
#[test]
fn alignment_fuzzy_unique() {
    let mut d = driver(settings(true, false), Fake::default().beam("ji3ao6", &["我沒有"]));
    typ(&mut d, "ji3ao6");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!(v.preedit, "我沒有");
    let spans: Vec<(usize, usize)> = v.grains.iter().map(|g| (g.start, g.end)).collect();
    assert_eq!(spans, vec![(0, 3), (3, 6), (6, 6)]);
    assert_eq!(v.segments, vec!["我", "我沒"]);
    assert!(!v.homophones.is_empty());
}

/// CC11: an ambiguous alignment: no segments, no homophones, a pick changes only that grain, no recompute.
#[test]
fn alignment_ambiguous() {
    let mut d = driver(settings(true, false), Fake::default().beam("ji3ji3ao6", &["我沒"]));
    typ(&mut d, "ji3ji3ao6");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!(v.preedit, "我沒");
    assert!(v.segments.is_empty(), "{:?}", v.segments);
    assert!(v.homophones.is_empty());
    let last = v.grains.last().unwrap().end;
    assert_eq!(last, 9, "ranges still cover every key");
    let s = pick(&mut d, 0, "握");
    assert!(decodes(&s.effects).is_empty(), "no recompute: {:?}", s.effects);
    assert_eq!(s.display.preedit, "握沒");
    assert!(chosen(&s.display, "握") && !chosen(&s.display, "沒"));
}

// ---------------------------------------------------------------- CC13

/// CC13 `lock_stack`: 65 locks drop the oldest layer and keep segments; 64 steps back leave the oldest lock;
/// at the edge with no lock layer, `Backspace` is eaten (`consumed`, no `PassThrough`); a secure field passes it.
#[test]
fn lock_stack() {
    let n = 70;
    let keys = "u4".repeat(n);
    let mut d = driver(settings(true, false), Fake::default().beam(&keys, &[&"義".repeat(n)]));
    typ(&mut d, &keys);
    d.handle(InputEvent::Pause);
    for i in 0..65 {
        let s = tap_segment(&mut d, "義");
        assert_eq!(s.display.locked, i + 1);
    }
    let p = d.core.probe();
    assert_eq!(p.stack.len(), 64, "the 65th push drops the oldest");
    assert_eq!(p.locked, 65);
    assert!(!d.core.display().segments.is_empty(), "segments are still offered");
    for _ in 0..64 {
        d.handle(InputEvent::Backspace);
    }
    let p = d.core.probe();
    assert!(p.stack.is_empty());
    assert_eq!(p.locked, 1, "the dropped layer's lock stays");
    assert_eq!(p.keys.len(), 2 * n, "stepping back does not delete keys");
    let s = d.handle(InputEvent::Backspace);
    assert_eq!(d.core.keys().len(), 2 * n - 1, "then Backspace deletes a key");
    assert_eq!(s.display.locked, 1);

    // Edge at the end: delete the editable tail, then Backspace does nothing and is eaten.
    while d.core.keys().len() > 2 {
        d.handle(InputEvent::Backspace);
    }
    let before = d.core.probe();
    let s = d.handle(InputEvent::Backspace);
    assert!(s.display.consumed);
    assert!(!s.effects.contains(&Effect::PassThrough(PassKey::Backspace)), "{:?}", s.effects);
    assert_eq!(d.core.probe(), before, "nothing changes, not even the revision");
    assert_eq!(s.display.preedit, "義");

    // Edge in the middle: caret = locked, no lock layer.
    let mut d = driver(settings(true, false), Fake::default().beam(&keys, &[&"義".repeat(n)]));
    typ(&mut d, &keys);
    d.handle(InputEvent::Pause);
    for _ in 0..65 {
        tap_segment(&mut d, "義");
    }
    for _ in 0..64 {
        d.handle(InputEvent::Backspace);
    }
    while d.core.display().caret != 2 || !d.core.display().framed {
        d.handle(InputEvent::Step(Side::Left));
    }
    d.handle(InputEvent::Backspace);
    let v = d.core.display();
    assert!(v.caret == 1 && v.locked == 1 && !v.framed);
    let before = d.core.probe();
    let s = d.handle(InputEvent::Backspace);
    assert!(s.display.consumed && !s.effects.contains(&Effect::PassThrough(PassKey::Backspace)));
    assert_eq!(d.core.probe(), before);

    // SHELL-01 reverse control: a secure field passes Backspace to the host.
    d.handle(InputEvent::SetSecure(true));
    let s = d.handle(InputEvent::Backspace);
    assert!(!s.display.consumed);
    assert_eq!(s.effects, vec![Effect::PassThrough(PassKey::Backspace)]);
}

// ---------------------------------------------------------------- CC16

/// CC16: the `Driver` log holds the event kind, key count and revision only: no text, keys or context.
#[test]
fn driver_log_has_no_text() {
    let (store, dir) = temp_store("cc16");
    let shared: SharedStore = store;
    let mut d = driver_with(settings(true, true), Fake::ios(), Box::new(ReplaceAfterDecode(shared.clone())), Some(shared));
    d.handle(InputEvent::SetContext("秘密前文".into()));
    typ(&mut d, DRAFT);
    d.handle(InputEvent::Pause);
    tap_segment(&mut d, "我");
    d.handle(InputEvent::Flick(Dir::Left));
    d.handle(InputEvent::Key { ch: ' ', touch: None });
    choose(&mut d, "沒辦法", CandidateKind::Sentence);
    assert!(d.log.len() >= DRAFT.len() + 4);
    let dump = format!("{:?}", d.log);
    for secret in ["秘密", "我", "沒", "辦", "ji3", "ao6", "z83", DRAFT] {
        assert!(!dump.contains(secret), "log contains {secret:?}: {dump}");
    }
    for line in &d.log {
        assert!(line.keys <= DRAFT.len());
    }
    assert_eq!(d.log[1], super::LogLine { event: "Key", keys: 1, revision: 1 });
    // Every event kind maps to a fixed name.
    let all = [
        key('a'),
        InputEvent::Backspace,
        InputEvent::Confirm,
        InputEvent::Cancel,
        InputEvent::Pause,
        InputEvent::DecodeReply { id: 1, rows: vec![ReplyRow::plain("秘")] },
        InputEvent::DecodeFailed { id: 1 },
        InputEvent::TapSegment { revision: 1, text: "秘".into() },
        InputEvent::TapHomophone { revision: 1, text: "秘".into() },
        InputEvent::PickCharacter { revision: 1, index: 0, text: "秘".into() },
        InputEvent::SendPicked { token: 1 },
        InputEvent::SendRejected { token: 1 },
        InputEvent::ChooseCandidate { revision: 1, text: "秘".into(), kind: CandidateKind::Sentence },
        InputEvent::Flick(Dir::Up),
        InputEvent::Step(Side::Left),
        InputEvent::SetSecure(true),
        InputEvent::SetSegmentPrefix(true),
        InputEvent::SetLearning(true),
        InputEvent::SetContext("秘".into()),
        InputEvent::FieldLost,
    ];
    let names: std::collections::HashSet<&str> = all.iter().map(InputEvent::kind_name).collect();
    assert_eq!(names.len(), all.len());
    assert!(names.iter().all(|n| n.is_ascii()));
    let _ = std::fs::remove_dir_all(dir);
}

// ---------------------------------------------------------------- CC17

/// Plain SHA-256 (FIPS 180-4), so the test adds no crate.
fn sha256(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98,
        0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
        0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
        0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
        0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
        0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] =
        [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
    let mut msg = data.to_vec();
    let bits = (data.len() as u64).wrapping_mul(8);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bits.to_be_bytes());
    for chunk in msg.chunks(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([chunk[4 * i], chunk[4 * i + 1], chunk[4 * i + 2], chunk[4 * i + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ (!e & g);
            let t1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (x, y) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *x = x.wrapping_add(y);
        }
    }
    h.iter().map(|x| format!("{x:08x}")).collect()
}

#[test]
fn sha256_known_vectors() {
    assert_eq!(sha256(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    assert_eq!(sha256(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    assert_eq!(
        sha256(&[b'a'; 1_000]),
        "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3"
    );
}

const ZH_SHA256: &str = "d51106487d5cc03c4d7cebea7f4776f358890e62299fa53bb4c4af287614db6e";
const JO3: &str = "亹偉儰唯喡壝委娓寪尾峗崣徫斖暐椲洧浘煒猥瑋痏痿硊磈緯腲艉芛萎葦蒍蓶薳蘤蜲諉踓鍡隗韙韡頠骫鮪";

fn is_han(c: char) -> bool {
    matches!(c as u32, 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0x20000..=0x2FFFF)
}

/// CC17: with the shipped `zh.tsv` and a model that never answers, every single-syllable key lists every
/// single-character row of that key after a pause, frequency 0 included.
#[test]
fn exact_homophone_full_table() {
    let bytes = std::fs::read(repo().join("Sources/TaipoCore/Resources/zh.tsv")).expect("zh.tsv");
    assert_eq!(
        sha256(&bytes),
        ZH_SHA256,
        "zh.tsv changed: update the SHA-256 and the baselines in Spec 078 Evidence first, then this test"
    );
    let tsv = String::from_utf8(bytes).unwrap();
    let mut rows = 0usize;
    let mut zero = 0usize;
    let mut want: HashMap<String, Vec<String>> = HashMap::new();
    let mut syllable_rows = 0usize;
    let mut syllable_keys = std::collections::HashSet::new();
    for line in tsv.lines() {
        let mut p = line.split('\t');
        let (Some(k), Some(t), Some(f)) = (p.next(), p.next(), p.next()) else { continue };
        if !super::text::is_single_syllable(k) {
            continue;
        }
        syllable_rows += 1;
        syllable_keys.insert(k.to_string());
        let mut cs = t.chars();
        let (Some(c), None) = (cs.next(), cs.next()) else { continue };
        if !is_han(c) {
            continue;
        }
        rows += 1;
        if f.trim() == "0" {
            zero += 1;
        }
        want.entry(k.to_string()).or_default().push(t.to_string());
    }
    println!(
        "zh.tsv: {syllable_rows} single-syllable rows on {} keys; {rows} single-character rows ({zero} with frequency 0) on {} keys",
        syllable_keys.len(),
        want.len()
    );
    assert_eq!((syllable_rows, syllable_keys.len()), (14_383, 1_361));
    assert!(rows >= 14_345 && want.len() >= 1_344, "below the Spec 078 baseline");
    assert_eq!((rows, zero, want.len()), (14_345, 6_149, 1_344));

    let lex = Arc::new(Lexicon::parse_zh(&tsv));
    let mut checked = 0usize;
    let mut keys: Vec<&String> = want.keys().collect();
    keys.sort();
    for k in keys {
        let mut core = CompositionCore::new(settings(false, false), lex.clone(), Box::new(NoMemory));
        for c in k.chars() {
            core.handle(key(c));
        }
        let s = core.handle(InputEvent::Pause);
        let req = decodes(&s.effects);
        assert_eq!(req.len(), 1, "{k:?}: one decode (protected digits would send none)");
        let v = core.handle(InputEvent::DecodeReply { id: req[0].id, rows: Vec::new() }).display;
        let have: std::collections::HashSet<&str> = v.candidates.iter().map(|c| c.text.as_str()).collect();
        for t in &want[k] {
            assert!(have.contains(t.as_str()), "{k:?} misses {t}");
            checked += 1;
        }
        if k == "jo3" {
            for c in JO3.chars() {
                assert!(have.contains(c.to_string().as_str()), "jo3 misses {c}");
            }
            assert_eq!(JO3.chars().count(), 45);
        }
    }
    println!("CC17: {checked} rows found in the candidates of {} keys", want.len());
    assert_eq!(checked, rows);
}

// ---------------------------------------------------------------- CC18

struct Learner {
    d: Driver<Fake>,
    store: Arc<Mutex<PersonalMemory>>,
    dir: PathBuf,
}

fn learner(name: &str, s: Settings, fake: Fake, replace: bool) -> Learner {
    let (store, dir) = temp_store(name);
    let shared: SharedStore = store.clone();
    let applier: Box<dyn MemoryApplier> =
        if replace { Box::new(ReplaceAfterDecode(shared.clone())) } else { Box::new(NoMemory) };
    Learner { d: driver_with(s, fake, applier, Some(shared)), store, dir }
}

impl Drop for Learner {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn learn_effects(fx: &[Effect]) -> Vec<(String, String, String)> {
    fx.iter()
        .filter_map(|f| match f {
            Effect::Learn { keys, text, context } => Some((keys.clone(), text.clone(), context.clone())),
            _ => None,
        })
        .collect()
}

/// CC18: a secure field never learns and passes every key.
#[test]
fn learn_gate_secure_field() {
    let mut l = learner("cc18-secure", settings(true, true), Fake::ios(), false);
    l.d.handle(InputEvent::SetSecure(true));
    let mut fx = typ(&mut l.d, "line");
    fx.extend(l.d.handle(InputEvent::Pause).effects);
    fx.extend(choose(&mut l.d, "lien", CandidateKind::Sentence).effects);
    fx.extend(l.d.handle(InputEvent::Confirm).effects);
    assert_eq!(learns(&fx), 0);
    let passed = fx.iter().filter(|f| matches!(f, Effect::PassThrough(_))).count();
    assert_eq!(passed, 5, "{fx:?}");
    assert!(l.d.learned.is_empty());
}

/// CC18: Enter on a plain English word does not learn; a hand-picked other row does.
#[test]
fn learn_gate_english_enter_and_manual_pick() {
    let mut l = learner("cc18-en", settings(false, true), Fake::ios(), false);
    typ(&mut l.d, "line");
    l.d.handle(InputEvent::Pause);
    let s = l.d.handle(InputEvent::Confirm);
    assert_eq!(commits(&s.effects), vec!["line".to_string()]);
    assert_eq!(learns(&s.effects), 0);

    l.d.handle(InputEvent::SetContext("我們說".into()));
    typ(&mut l.d, DRAFT);
    l.d.handle(InputEvent::Pause);
    let s = choose(&mut l.d, "握沒辦法", CandidateKind::Sentence);
    assert_eq!(learn_effects(&s.effects), vec![(DRAFT.into(), "握沒辦法".into(), "我們說".into())]);
    assert!(matches!(l.d.learned.as_slice(), [LearnOutcome::Learned { .. }]));
    let m = l.store.lock().unwrap();
    assert_eq!(m.best_match(DRAFT, "我們說").map(|e| e.text).as_deref(), Some("握沒辦法"));
    assert_eq!(m.best_match(DRAFT, "").map(|e| e.text).as_deref(), Some("握沒辦法"), "a multi-character word");
}

/// CC18: protected digits, a `CaseVariant`, a lock and `learning = false` never learn; the real other row does.
#[test]
fn learn_gate_refusals() {
    let mut l = learner("cc18-refuse", settings(true, true), Fake::ios(), false);
    typ(&mut l.d, "0912345678");
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v), vec!["0912345678"], "protected digits: no decode");
    let s = choose(&mut l.d, "零九一二", CandidateKind::Sentence);
    assert!(s.effects.is_empty(), "a synthetic tap never sends protected digits as text: {:?}", s.effects);
    let s = choose(&mut l.d, "0912345678", CandidateKind::Raw);
    assert_eq!(commits(&s.effects), vec!["0912345678".to_string()]);
    assert_eq!(learns(&s.effects), 0, "protected digits never learn");

    typ(&mut l.d, "line");
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v), vec!["line", "lien", "LINE", "Line"]);
    let s = choose(&mut l.d, "LINE", CandidateKind::CaseVariant);
    assert_eq!(commits(&s.effects), vec!["LINE".to_string()]);
    assert_eq!(learns(&s.effects), 0, "CaseVariant");
    typ(&mut l.d, "line");
    l.d.handle(InputEvent::Pause);
    assert_eq!(learns(&choose(&mut l.d, "lien", CandidateKind::Sentence).effects), 1, "the real other row learns");

    typ(&mut l.d, DRAFT);
    l.d.handle(InputEvent::Pause);
    tap_segment(&mut l.d, "我");
    let s = choose(&mut l.d, "沒但法", CandidateKind::Sentence);
    assert_eq!(commits(&s.effects), vec!["我沒但法".to_string()]);
    assert_eq!(learns(&s.effects), 0, "locked > 0");

    l.d.handle(InputEvent::SetLearning(false));
    typ(&mut l.d, DRAFT);
    l.d.handle(InputEvent::Pause);
    assert_eq!(learns(&choose(&mut l.d, "握沒辦法", CandidateKind::Sentence).effects), 0, "learning = false");
    // Confirm, Pick, TapSegment, TapHomophone never learn.
    l.d.handle(InputEvent::SetLearning(true));
    typ(&mut l.d, DRAFT);
    let mut fx = l.d.handle(InputEvent::Pause).effects;
    fx.extend(pick(&mut l.d, 1, "每").effects);
    fx.extend(tap_segment(&mut l.d, "我").effects);
    fx.extend(l.d.handle(InputEvent::Confirm).effects);
    assert_eq!(learns(&fx), 0);
}

/// Types `keys`, pauses, clicks the second row and checks that it is sent whole.
fn learn_second_row(name: &str, keys: &str, rows: [&str; 2]) -> (Learner, Step) {
    learn_second_row_of(name, keys, Fake::default().beam(keys, &rows), rows)
}

fn learn_second_row_of(name: &str, keys: &str, fake: Fake, rows: [&str; 2]) -> (Learner, Step) {
    let mut l = learner(name, settings(false, true), fake, false);
    typ(&mut l.d, keys);
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v)[..2], rows, "{keys}");
    let s = choose(&mut l.d, rows[1], CandidateKind::Sentence);
    assert_eq!(commits(&s.effects), vec![rows[1].to_string()], "{keys}: the text is sent whole");
    (l, s)
}

fn assert_not_learned(l: &Learner, s: &Step, why: &str) {
    assert_eq!(learn_effects(&s.effects), vec![], "{why}");
    assert!(l.d.learned.is_empty(), "{why}: the driver never called the store");
    assert!(l.store.lock().unwrap().list_entries().is_empty(), "{why}: no entry");
    let file = std::fs::read_to_string(l.dir.join("user.json")).unwrap_or_default();
    assert!(!file.contains("345"), "{why}: no digit of the number on disk");
}

/// Item 392: a phone number after Zhuyin (`u4` + number) is sent and never learned.
#[test]
fn learn_gate_mixed_phone_number() {
    let fake = Fake::default().beam("u4", &["一", "意"]);
    let (l, s) = learn_second_row_of("phone-mixed", "u40912345678", fake, ["一0912345678", "意0912345678"]);
    assert_not_learned(&l, &s, "keys and text hold the number");
}

/// Spaces split the number, in the keys and in the text (`internal_learn_ok_phone_number_on_one_side` in `core.rs`
/// has a number in only one of them); or a picked prefix completes it.
#[test]
fn learn_gate_phone_number_only_in_text() {
    let keys = "u40912 345 678";
    assert!(!crate::guards::has_phone_number(keys));
    let fake = Fake::default().beam("u4", &["一", "意"]);
    let (l, s) = learn_second_row_of("phone-text", keys, fake, ["一0912 345 678", "意0912 345 678"]);
    assert_not_learned(&l, &s, "a number with spaces");

    // The clicked tail row is `345678`; only prefix + tail is a number.
    assert!(!crate::guards::has_phone_number(DRAFT));
    let fake = Fake::ios().forced("0912", DRAFT, &["沒辦法", "345678"]);
    let mut l = learner("phone-prefix", settings(true, true), fake, false);
    typ(&mut l.d, DRAFT);
    l.d.handle(InputEvent::Pause);
    let v = pick(&mut l.d, 0, "0912").display;
    assert_eq!((v.locked, &texts(&v)[..2]), (0, &["沒辦法".to_string(), "345678".to_string()][..]));
    let s = choose(&mut l.d, "345678", CandidateKind::Sentence);
    assert_eq!(commits(&s.effects), vec!["0912345678".to_string()]);
    assert_not_learned(&l, &s, "prefix + tail");
}

/// The same click without a phone number still learns, also with digit keys that are Zhuyin (`184184`).
#[test]
fn learn_gate_without_phone_number_still_learns() {
    let cases = [
        ("u4su3cl3", ["一你好", "意你好"]),
        ("u4hello", ["一hello", "意hello"]),
        ("184184", ["爸爸", "把爸"]),
        ("u4184184", ["一爸爸", "意爸爸"]),
    ];
    for (i, (keys, rows)) in cases.into_iter().enumerate() {
        let (l, s) = learn_second_row(&format!("phone-none-{i}"), keys, rows);
        assert_eq!(learn_effects(&s.effects), vec![(keys.into(), rows[1].into(), String::new())]);
        assert!(matches!(l.d.learned.as_slice(), [LearnOutcome::Learned { .. }]), "{keys}: {:?}", l.d.learned);
        let m = l.store.lock().unwrap();
        assert_eq!(m.best_match(keys, "").map(|e| e.text).as_deref(), Some(rows[1]), "{keys}");
    }
}

/// CC18: the conditions read the reranked list and the clicked kind.
#[test]
fn learn_gate_after_rerank() {
    let mut l = learner("cc18-rerank", settings(false, true), Fake::ios(), true);
    l.store.lock().unwrap().record(DRAFT, "握沒辦法", "", None, true).unwrap();
    typ(&mut l.d, DRAFT);
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v)[..2], ["握沒辦法", "我沒辦法"], "memory moved to row 1");
    assert_eq!(learns(&choose(&mut l.d, "握沒辦法", CandidateKind::Sentence).effects), 0, "row 1 after rerank");
    typ(&mut l.d, DRAFT);
    l.d.handle(InputEvent::Pause);
    assert_eq!(learns(&choose(&mut l.d, "我沒辦法", CandidateKind::Sentence).effects), 1, "the model's row 1 is row 2 now");

    l.store.lock().unwrap().record("line", "LINE", "", None, true).unwrap();
    typ(&mut l.d, "line");
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(v.candidates[0], Candidate::new("LINE", CandidateKind::CaseVariant), "a moved row keeps its kind");
    assert_eq!(learns(&choose(&mut l.d, "LINE", CandidateKind::CaseVariant).effects), 0);
    typ(&mut l.d, "line");
    l.d.handle(InputEvent::Pause);
    assert_eq!(learns(&choose(&mut l.d, "line", CandidateKind::Sentence).effects), 1, "line is not row 1 now");
}

/// CC18: a single character learns at once with a context hit; without one it waits for 3 uses on 2 days.
#[test]
fn learn_gate_single_character_thresholds() {
    let mut l = learner("cc18-single", settings(false, true), Fake::ios(), false);
    l.d.handle(InputEvent::SetContext("很好".into()));
    typ(&mut l.d, "ji3");
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v)[..2], ["我", "握"]);
    let s = choose(&mut l.d, "握", CandidateKind::Sentence);
    assert_eq!(learn_effects(&s.effects), vec![("ji3".into(), "握".into(), "很好".into())]);
    let m = l.store.lock().unwrap();
    assert_eq!(m.best_match("ji3", "很好").map(|e| e.text).as_deref(), Some("握"), "context hit");
    assert_eq!(m.best_match("ji3", "").map(|e| e.text), None, "no context: below 3 uses and 2 days");
}

/// CC18 / SHELL-05: after `forget` every click sends exactly one `Learn`; the store says `Tombstoned`, before and
/// after reload; entries stay the same.
#[test]
fn learn_gate_tombstone() {
    let mut l = learner("cc18-tomb", settings(false, true), Fake::ios(), false);
    let id = match l.store.lock().unwrap().record(DRAFT, "握沒辦法", "", None, true).unwrap() {
        crate::personal_memory::RecordResult::Recorded { id } => id,
        _ => panic!("not recorded"),
    };
    assert!(l.store.lock().unwrap().forget(&id, true, None).unwrap());
    for reload in [false, true] {
        if reload {
            l.store.lock().unwrap().reload().unwrap();
        }
        l.d.learned.clear();
        typ(&mut l.d, DRAFT);
        l.d.handle(InputEvent::Pause);
        let s = choose(&mut l.d, "握沒辦法", CandidateKind::Sentence);
        assert_eq!(learns(&s.effects), 1, "reload={reload}: one Learn, no retry");
        assert_eq!(l.d.learned, vec![LearnOutcome::Tombstoned]);
        assert!(l.store.lock().unwrap().list_entries().is_empty());
        assert_eq!(l.store.lock().unwrap().best_match(DRAFT, "").map(|e| e.text), None);
    }
}

// ---------------------------------------------------------------- Gate 3 R1 regressions

/// Shell 3 (Spec 078 第 4 節): once the keys are protected digits, every send writes them as typed. A pick made
/// before the third `3` goes; on `0912345678` no click of any other text sends or changes anything.
#[test]
fn protected_digits_send_verbatim() {
    for sp in [true, false] {
        let mut core = CompositionCore::new(settings(sp, false), lexicon(), Box::new(NoMemory));
        core.handle(key('3'));
        core.handle(key('3'));
        let r = core.display().revision;
        let s = core.handle(InputEvent::PickCharacter { revision: r, index: 0, text: "甲".into() });
        assert_eq!(s.display.preedit, "甲3", "sp={sp}: 33 is not protected, the pick applies");
        let s = core.handle(key('3'));
        assert_eq!(s.display.preedit, "333", "sp={sp}: protected digits drop the earlier pick");
        assert!(s.display.send_wait.is_none());
        let r = s.display.revision;
        // The explorer's shortest counterexample: a pick on the verbatim grain is not a valid click.
        let s = core.handle(InputEvent::PickCharacter { revision: r, index: 0, text: "某".into() });
        assert!(s.effects.is_empty() && s.display.preedit == "333", "sp={sp}: {:?}", s.effects);
        let s = core.handle(InputEvent::Confirm);
        assert_eq!(commits(&s.effects), vec!["333".to_string()], "sp={sp}");
        assert!(decodes(&s.effects).is_empty() && learns(&s.effects) == 0);
    }
    let mut d = driver(settings(true, true), Fake::ios());
    typ(&mut d, "0912345678");
    d.handle(InputEvent::Pause);
    let v = d.core.display();
    let r = v.revision;
    let clicks = [
        InputEvent::ChooseCandidate { revision: r, text: "零九一二".into(), kind: CandidateKind::Sentence },
        InputEvent::ChooseCandidate { revision: r, text: "零九一二".into(), kind: CandidateKind::Raw },
        InputEvent::PickCharacter { revision: r, index: 0, text: "零九一二".into() },
        InputEvent::TapHomophone { revision: r, text: "零九一二".into() },
        InputEvent::TapSegment { revision: r, text: "零九一二".into() },
    ];
    for ev in clicks {
        let s = d.handle(ev.clone());
        assert!(s.effects.is_empty() && s.display == v, "{ev:?} sent {:?}", s.effects);
    }
    let s = d.handle(InputEvent::Confirm);
    assert_eq!(commits(&s.effects), vec!["0912345678".to_string()]);
    assert_eq!(learns(&s.effects), 0);
}

/// CC2, CC10: after a failed Lock, the next `Pause` sends a plain decode with or without a new key. A plain answer
/// whose front conflicts with the lock (握…) never reaches the screen, a candidate row or a `Commit`.
#[test]
fn confirm_gate_lock_failure_keeps_prefix() {
    for new_keys in [true, false] {
        let mut d = decoded(true);
        d.hold = true;
        tap_segment(&mut d, "我");
        let lock = d.held.take().expect("Lock");
        d.handle(InputEvent::DecodeFailed { id: lock.id });
        assert_eq!(d.core.display().locked, 1);
        let want = if new_keys {
            typ(&mut d, "cl3");
            "我沒辦法好"
        } else {
            d.backend.beam.insert(DRAFT.into(), vec!["握沒辦法".into(), "握每辦法".into()]);
            "我沒辦法"
        };
        d.hold = true;
        d.handle(InputEvent::Pause);
        let req = d.held.take().unwrap_or_else(|| panic!("new_keys={new_keys}: Pause sent no plain decode"));
        assert_eq!((req.purpose, req.forced_prefix.as_deref(), req.beam), (Purpose::Pause, None, 4), "new_keys={new_keys}");
        let rows = d.backend.decode(&req).unwrap();
        assert!(rows[0].text.starts_with('握'), "the answer conflicts with the lock: {rows:?}");
        let v = d.handle(InputEvent::DecodeReply { id: req.id, rows }).display;
        assert_eq!(v.preedit, want, "new_keys={new_keys}");
        assert_eq!((v.locked, v.grains[0].text.as_str()), (1, "我"));
        assert!(!v.candidates.is_empty(), "new_keys={new_keys}: the screen's tail is a row");
        for c in &v.candidates {
            let mut core = d.core.fork(Box::new(NoMemory));
            let s = core.handle(InputEvent::ChooseCandidate { revision: v.revision, text: c.text.clone(), kind: c.kind });
            let sent = commits(&s.effects);
            assert_eq!(sent.len(), 1, "{c:?}");
            assert!(sent[0].starts_with('我') && !sent[0].contains('握'), "new_keys={new_keys}: row {c:?} sent {sent:?}");
        }
        let mut core = d.core.fork(Box::new(NoMemory));
        assert_eq!(commits(&core.handle(InputEvent::Confirm).effects), vec![want.to_string()]);
    }
}

/// CC6, CC11: an English word in the middle of mixed typing keeps its own key range at any length, so the typed
/// letter case survives (8, 9 and 13 letters).
#[test]
fn alignment_long_english_word() {
    for (word, spans) in [
        ("Abcdefgh", [(0, 3), (3, 11), (11, 14)]),
        ("Abcdefghi", [(0, 3), (3, 12), (12, 15)]),
        ("GitHubDesktop", [(0, 3), (3, 16), (16, 19)]),
    ] {
        let keys = format!("ji3{word}ao6");
        let answer = format!("我{}沒", word.to_lowercase());
        let mut d = driver(settings(true, false), Fake::default().beam(&keys, &[&answer]));
        typ(&mut d, &keys);
        let v = d.handle(InputEvent::Pause).display;
        let want = format!("我{word}沒");
        assert_eq!(v.preedit, want);
        assert_eq!(v.grains.iter().map(|g| (g.start, g.end)).collect::<Vec<_>>(), spans, "{word}");
        assert_eq!(v.candidates[0].text, want);
        assert_eq!(commits(&d.handle(InputEvent::Confirm).effects), vec![want]);
    }
}

/// CC6 (CA1, CA3): tail rows after a lock get the same letter-case handling as whole sentences: `line` offers
/// `LINE` and `Line`; typed `LINE` stays `LINE` on the screen and in row 1.
#[test]
fn case_variants_after_prefix() {
    let fake = Fake::default()
        .beam("ji3line", &["我line"])
        .forced("我", "ji3line", &["line"])
        .beam("ji3LINE", &["我line"])
        .forced("我", "ji3LINE", &["line"]);
    let mut d = driver(settings(true, false), fake.clone());
    typ(&mut d, "ji3line");
    d.handle(InputEvent::Pause);
    let v = tap_segment(&mut d, "我").display;
    assert_eq!(v.preedit, "我line");
    assert_eq!(texts(&v), vec!["line", "LINE", "Line"]);
    assert_eq!(commits(&choose(&mut d, "LINE", CandidateKind::CaseVariant).effects), vec!["我LINE".to_string()]);

    let mut d = driver(settings(true, false), fake);
    typ(&mut d, "ji3LINE");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!((v.preedit.as_str(), v.candidates[0].text.as_str()), ("我LINE", "我LINE"));
    let v = tap_segment(&mut d, "我").display;
    assert_eq!(v.preedit, "我LINE");
    assert_eq!(v.candidates[0].text, "LINE", "{:?}", texts(&v));
    assert!(!texts(&v).contains(&"line".to_string()));
    let c = v.candidates[0].clone();
    assert_eq!(commits(&choose(&mut d, &c.text, c.kind).effects), vec!["我LINE".to_string()]);
}

/// CC4, CC9 (Spec 078 第 3 節 送出等待 第 1、4 點): in both waits, a click the screen does not offer (a locked
/// grain, a homophone or segment not shown) and a click with an old `revision` change nothing and keep the wait.
#[test]
fn send_picked_invalid_click_keeps_wait() {
    for confirm in [false, true] {
        let (mut d, w, _, _) = if confirm { confirm_wait() } else { end_wait() };
        let v = d.core.display();
        assert!(v.locked >= 1 && v.send_wait == Some(w), "confirm={confirm}: {v:?}");
        let (r, last) = (v.revision, v.grains.len() - 1);
        let clicks = [
            InputEvent::PickCharacter { revision: r, index: 0, text: "握".into() },
            InputEvent::PickCharacter { revision: r - 1, index: last, text: "髮".into() },
            InputEvent::PickCharacter { revision: r - 1, index: 0, text: "握".into() },
            InputEvent::TapHomophone { revision: r, text: "不在".into() },
            InputEvent::TapHomophone { revision: r - 1, text: "不在".into() },
            InputEvent::TapSegment { revision: r, text: "不在".into() },
            InputEvent::ChooseCandidate { revision: r - 1, text: v.preedit.clone(), kind: CandidateKind::Sentence },
        ];
        for ev in clicks {
            let s = d.handle(ev.clone());
            assert!(s.effects.is_empty(), "confirm={confirm} {ev:?}: {:?}", s.effects);
            assert_eq!(s.display, v, "confirm={confirm} {ev:?} changed the display or the wait");
        }
        let s = d.handle(InputEvent::SendPicked { token: w.token });
        assert_eq!(commits(&s.effects), vec![v.preedit.clone()], "confirm={confirm}");
    }
}

/// CC4 reverse controls: `ends_draft` is false, and the core returns no `SendReady`, with the setting off, an old
/// `revision`, a homophone the screen does not offer, and the protected verbatim draft.
#[test]
fn send_picked_ends_draft_reverse() {
    let mut cases: Vec<(&str, Driver<Fake>, Box<dyn Fn(&DisplayState) -> InputEvent>)> = Vec::new();
    let pick_last = |dv: &DisplayState| InputEvent::PickCharacter {
        revision: dv.revision,
        index: dv.grains.len() - 1,
        text: "髮".into(),
    };
    cases.push(("segment prefix off", decoded(false), Box::new(pick_last)));
    cases.push((
        "old revision",
        decoded(true),
        Box::new(|dv: &DisplayState| InputEvent::PickCharacter {
            revision: dv.revision - 1,
            index: dv.grains.len() - 1,
            text: "髮".into(),
        }),
    ));
    let mut one_left = decoded(true);
    tap_segment(&mut one_left, "我沒辦");
    cases.push((
        "homophone not offered",
        one_left,
        Box::new(|dv: &DisplayState| InputEvent::TapHomophone { revision: dv.revision, text: "握".into() }),
    ));
    let mut single_off = driver(settings(false, false), Fake::ios());
    typ(&mut single_off, "ji3");
    single_off.handle(InputEvent::Pause);
    cases.push((
        "single grain, setting off",
        single_off,
        Box::new(|dv: &DisplayState| InputEvent::TapHomophone { revision: dv.revision, text: "握".into() }),
    ));
    let mut single_on = driver(settings(true, false), Fake::ios());
    typ(&mut single_on, "ji3");
    single_on.handle(InputEvent::Pause);
    cases.push((
        "single grain, old revision",
        single_on,
        Box::new(|dv: &DisplayState| InputEvent::TapHomophone { revision: dv.revision - 1, text: "握".into() }),
    ));
    let mut digits = driver(settings(true, false), Fake::ios());
    typ(&mut digits, "0912345678");
    digits.handle(InputEvent::Pause);
    cases.push((
        "protected digits",
        digits,
        Box::new(|dv: &DisplayState| InputEvent::PickCharacter { revision: dv.revision, index: 0, text: "零".into() }),
    ));
    for (name, d, make) in &cases {
        let v = d.core.display();
        let ev = make(&v);
        assert!(!ends_draft(&v, &ev), "{name}: ends_draft is true for {ev:?}");
        let mut core = d.core.fork(Box::new(NoMemory));
        let s = core.handle(ev.clone());
        assert!(ready(&s.effects).is_none() && commits(&s.effects).is_empty(), "{name}: {:?}", s.effects);
    }
}

/// A test applier that records the keys and context of every `hints` and `rerank` call.
struct Recorder(Arc<Mutex<Vec<(&'static str, String, String)>>>);

impl MemoryApplier for Recorder {
    fn hints(&self, keys: &str, context: &str) -> Vec<Hint> {
        self.0.lock().unwrap().push(("hints", keys.into(), context.into()));
        Vec::new()
    }
    fn rerank(&self, keys: &str, context: &str, rows: Vec<Candidate>) -> Vec<Candidate> {
        self.0.lock().unwrap().push(("rerank", keys.into(), context.into()));
        rows
    }
}

/// CC18 (Spec 078 第 6 節 `context`): sending or dropping a draft clears the context. The next draft, with no new
/// `SetContext`, gives `hints`, `rerank` and `Learn` an empty context.
#[test]
fn learn_gate_context_cleared_between_drafts() {
    for end in ["Confirm", "Cancel", "FieldLost", "SetSecure"] {
        let log = Arc::new(Mutex::new(Vec::new()));
        let mut d = driver_with(settings(false, true), Fake::ios(), Box::new(Recorder(log.clone())), None);
        d.handle(InputEvent::SetContext("很好".into()));
        typ(&mut d, DRAFT);
        d.handle(InputEvent::Pause);
        assert!(log.lock().unwrap().iter().all(|(_, _, c)| c == "很好"), "{end}: the first draft reads the context");
        assert!(log.lock().unwrap().iter().any(|(k, _, _)| *k == "rerank"));
        match end {
            "Confirm" => assert_eq!(commits(&d.handle(InputEvent::Confirm).effects).len(), 1),
            "Cancel" => assert!(commits(&d.handle(InputEvent::Cancel).effects).is_empty()),
            "FieldLost" => assert!(commits(&d.handle(InputEvent::FieldLost).effects).is_empty()),
            _ => {
                d.handle(InputEvent::SetSecure(true));
                d.handle(InputEvent::SetSecure(false));
            }
        }
        assert_eq!(d.core.probe().context, "", "{end}");
        log.lock().unwrap().clear();
        typ(&mut d, DRAFT);
        d.handle(InputEvent::Pause);
        let calls = log.lock().unwrap().clone();
        assert!(calls.iter().any(|(k, _, _)| *k == "hints") && calls.iter().any(|(k, _, _)| *k == "rerank"));
        assert!(calls.iter().all(|(_, _, c)| c.is_empty()), "{end}: the next draft read an old context: {calls:?}");
        let s = choose(&mut d, "握沒辦法", CandidateKind::Sentence);
        assert_eq!(learn_effects(&s.effects), vec![(DRAFT.into(), "握沒辦法".into(), String::new())], "{end}");
    }
}

/// CC18: a `TapHomophone` that is not on the last grain never learns, with learning on; nor does a last one.
#[test]
fn learn_gate_homophone_tap() {
    let mut l = learner("cc18-homophone", settings(true, true), Fake::ios(), false);
    typ(&mut l.d, DRAFT);
    let v = l.d.handle(InputEvent::Pause).display;
    assert!(v.homophones.contains(&"握".to_string()));
    let s = l.d.handle(InputEvent::TapHomophone { revision: v.revision, text: "握".into() });
    assert!(ready(&s.effects).is_none(), "not the last grain");
    assert_eq!(s.display.preedit, "握沒辦法");
    assert_eq!(learns(&s.effects), 0, "{:?}", s.effects);
    assert!(l.d.learned.is_empty());
    tap_segment(&mut l.d, "沒辦");
    let v = l.d.core.display();
    assert_eq!(v.locked + 1, v.grains.len());
    let s = l.d.handle(InputEvent::TapHomophone { revision: v.revision, text: "髮".into() });
    let w = ready(&s.effects).expect("last grain: SendReady");
    let s2 = l.d.handle(InputEvent::SendPicked { token: w.token });
    assert_eq!(commits(&s2.effects), vec!["握沒辦髮".to_string()]);
    assert_eq!(learns(&s.effects) + learns(&s2.effects), 0);
    assert!(l.d.learned.is_empty());
}

/// Spec 078 第 1 節 `DecodeRequest.beam`: plain `Pause` 4; `Lock`, `Recompute` and a forced `Pause` 2; `CommitWait` 1.
#[test]
fn decode_request_beam() {
    let held = |d: &mut Driver<Fake>, ev: InputEvent| {
        d.hold = true;
        d.handle(ev);
        let r = d.held.take().expect("a request");
        d.hold = false;
        let rows = d.backend.decode(&r).unwrap();
        d.handle(InputEvent::DecodeReply { id: r.id, rows });
        (r.purpose, r.forced_prefix.is_some(), r.beam)
    };
    let mut d = driver(settings(true, false), Fake::ios());
    typ(&mut d, DRAFT);
    assert_eq!(held(&mut d, InputEvent::Pause), (Purpose::Pause, false, 4));
    let r = rev(&d);
    assert_eq!(held(&mut d, InputEvent::PickCharacter { revision: r, index: 1, text: "每".into() }), (Purpose::Recompute, true, 2));
    let mut d = decoded(true);
    let r = rev(&d);
    assert_eq!(held(&mut d, InputEvent::TapHomophone { revision: r, text: "握".into() }), (Purpose::Lock, true, 2));
    let mut d = decoded(true);
    let r = rev(&d);
    assert_eq!(held(&mut d, InputEvent::TapSegment { revision: r, text: "我".into() }), (Purpose::Lock, true, 2));
    typ(&mut d, "cl3");
    assert_eq!(held(&mut d, InputEvent::Pause), (Purpose::Pause, true, 2));
    typ(&mut d, "cl3");
    d.hold = true;
    d.handle(InputEvent::Confirm);
    let r = d.held.take().unwrap();
    assert_eq!((r.purpose, r.forced_prefix.is_some(), r.beam), (Purpose::CommitWait, true, 1));
}

/// Spec 078 第 1 節 `DecodeRequest.touches`: every request carries each key's touch data as typed, in key order,
/// `None` where a key has none; deleting a key or a grain drops its touches.
#[test]
fn decode_request_touches() {
    let touch = |i: usize, ch: char| {
        (i % 3 != 2).then(|| Touch { x: i as f32 + 0.5, y: 1.0 - i as f32 / 20.0, key_probs: vec![(ch, 0.8), ('q', 0.2)] })
    };
    let mut d = driver(settings(true, false), Fake::ios());
    let want: Vec<Option<Touch>> = DRAFT.chars().enumerate().map(|(i, ch)| touch(i, ch)).collect();
    for (i, ch) in DRAFT.chars().enumerate() {
        d.handle(InputEvent::Key { ch, touch: touch(i, ch) });
    }
    assert!(want.iter().filter(|t| t.is_some()).count() >= 8);
    let s = d.handle(InputEvent::Pause);
    let req = decodes(&s.effects);
    assert_eq!(req.len(), 1);
    assert_eq!(req[0].touches, want, "Pause");
    let req = decodes(&tap_segment(&mut d, "我").effects);
    assert_eq!(req[0].touches, want, "Lock");
    d.handle(InputEvent::Key { ch: 'c', touch: touch(12, 'c') });
    assert_eq!(d.core.probe().touches.len(), 13);
    d.handle(InputEvent::Backspace);
    assert_eq!(d.core.probe().touches, want, "Backspace drops the last key's touch");
    // Delete the framed grain 沒 (keys 3..6): its three touches go; new keys add theirs.
    for _ in 0..3 {
        d.handle(InputEvent::Step(Side::Left));
    }
    assert_eq!(d.core.display().caret, 2);
    d.handle(InputEvent::Backspace);
    let mut cut = want.clone();
    cut.drain(3..6);
    assert_eq!(d.core.probe().touches, cut, "a deleted grain drops its touches");
    for (i, ch) in "cl3".chars().enumerate() {
        d.handle(InputEvent::Key { ch, touch: touch(20 + i, ch) });
        cut.push(touch(20 + i, ch));
    }
    let req = decodes(&d.handle(InputEvent::Pause).effects);
    assert_eq!(req.len(), 1);
    assert_eq!(req[0].touches, cut, "Pause after the deletion");
}

/// Spec 078 第 3 節 選字: a pick starts a `Recompute` up to 157 keys; at 158 it only changes the grain.
#[test]
fn recompute_key_limit() {
    for (n, first, pick_to) in [(156usize, "u4", "意"), (157, "cl3", "郝"), (158, "u4", "意")] {
        let rest = (n - first.len()) / 2;
        assert_eq!(first.len() + 2 * rest, n);
        let keys = format!("{first}{}", "u4".repeat(rest));
        let head = if first == "cl3" { "好" } else { "義" };
        let text = format!("{head}{}", "義".repeat(rest));
        let mut d = driver(settings(true, false), Fake::default().beam(&keys, &[&text]));
        typ(&mut d, &keys);
        let v = d.handle(InputEvent::Pause).display;
        assert_eq!((d.core.keys().len(), v.preedit.as_str()), (n, text.as_str()));
        let s = pick(&mut d, 0, pick_to);
        let req = decodes(&s.effects);
        if n <= 157 {
            assert_eq!(req.len(), 1, "{n} keys: Recompute");
            assert_eq!((req[0].purpose, req[0].forced_prefix.as_deref()), (Purpose::Recompute, Some(pick_to)));
        } else {
            assert!(req.is_empty(), "{n} keys: no Recompute");
        }
        assert!(chosen(&s.display, pick_to), "{n} keys");
    }
}

/// Spec 078 末格自動送出 第 2 點: a last-grain `TapHomophone` while a Lock request waits cancels that request and
/// returns one `SendReady{EndOfDraft}`, nothing else.
#[test]
fn send_picked_homophone_cancels_lock() {
    let mut d = decoded(true);
    d.hold = true;
    tap_segment(&mut d, "我沒辦");
    let lock = d.held.take().expect("Lock").id;
    assert_eq!(d.core.pending_id(), Some(lock));
    let v = d.core.display();
    assert_eq!(v.locked + 1, v.grains.len());
    let s = d.handle(InputEvent::TapHomophone { revision: v.revision, text: "髮".into() });
    let w = ready(&s.effects).expect("SendReady");
    assert_eq!(w.kind, SendKind::EndOfDraft);
    assert_eq!(
        s.effects,
        vec![Effect::CancelDecode { id: lock }, Effect::SendReady { token: w.token, kind: SendKind::EndOfDraft }]
    );
    assert_eq!(d.core.pending_id(), None);
    assert!(d.handle(InputEvent::DecodeReply { id: lock, rows: vec![ReplyRow::plain("法")] }).effects.is_empty());
    assert_eq!(commits(&d.handle(InputEvent::SendPicked { token: w.token }).effects), vec!["我沒辦髮".to_string()]);
}

// ---------------------------------------------------------------- Gate 3 R2 regressions

/// CC4, Shell 3: `DisplayState.protected_digits` comes from the keys, not the screen. The same screen `333` is an
/// ordinary draft for keys `ji3` (the last-grain pick sends 我) and the protected draft for keys `333`.
#[test]
fn send_picked_protected_by_keys() {
    let mut d = driver(settings(true, false), Fake::default().beam("ji3", &["333"]));
    typ(&mut d, "ji3");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!((v.preedit.as_str(), v.grains.len()), ("333", 1));
    assert!(!v.protected_digits);
    let ev = InputEvent::PickCharacter { revision: v.revision, index: 0, text: "我".into() };
    assert!(ends_draft(&v, &ev), "keys ji3 are not protected digits");
    let s = d.handle(ev);
    let w = ready(&s.effects).expect("SendReady");
    assert_eq!(w.kind, SendKind::EndOfDraft);
    assert_eq!(commits(&d.handle(InputEvent::SendPicked { token: w.token }).effects), vec!["我".to_string()]);

    let mut d = driver(settings(true, false), Fake::default());
    typ(&mut d, "333");
    let u = d.handle(InputEvent::Pause).display;
    assert_eq!(u.grains.iter().map(|g| g.text.as_str()).collect::<Vec<_>>(), vec!["333"]);
    assert!(u.protected_digits);
    let ev = InputEvent::PickCharacter { revision: u.revision, index: 0, text: "我".into() };
    assert!(!ends_draft(&u, &ev), "keys 333 are protected digits");
    let s = d.handle(ev);
    assert!(s.effects.is_empty() && s.display == u, "{:?}", s.effects);
    assert_eq!(commits(&d.handle(InputEvent::Confirm).effects), vec!["333".to_string()]);
}

/// CC3 (Spec 078 第 3 節 選字): a pick on an undecoded grain is allowed and stays when an unprotected key follows.
#[test]
fn delete_keeps_chosen_raw_pick() {
    for sp in [true, false] {
        let mut core = CompositionCore::new(settings(sp, false), lexicon(), Box::new(NoMemory));
        core.handle(key('3'));
        core.handle(key('3'));
        let r = core.display().revision;
        let s = core.handle(InputEvent::PickCharacter { revision: r, index: 0, text: "甲".into() });
        assert_eq!(s.display.preedit, "甲3", "sp={sp}");
        let v = core.handle(key('a')).display;
        assert_eq!(v.preedit, "甲3a", "sp={sp}");
        assert!(v.grains[0].chosen && v.grains[0].text == "甲", "sp={sp}: {:?}", v.grains);
        assert_eq!(core.keys(), "33a");
    }
}

/// CC6 (CA3): a Lock answer that does not fit keeps the screen tail as row 1, and the case rows come from it.
#[test]
fn case_variants_lock_mismatch() {
    let fake = Fake::default().beam("ji3line", &["我line"]).forced("我", "ji3line", &["foo你"]);
    let mut d = driver(settings(true, false), fake);
    typ(&mut d, "ji3line");
    d.handle(InputEvent::Pause);
    let v = tap_segment(&mut d, "我").display;
    assert_eq!(v.preedit, "我line");
    let t = texts(&v);
    assert_eq!(t[0], "line", "{t:?}");
    assert!(t.contains(&"LINE".to_string()) && t.contains(&"Line".to_string()), "{t:?}");
    assert!(!t.iter().any(|x| x == "FOO你" || x == "Foo你"), "{t:?}");
    assert_eq!(commits(&choose(&mut d, "Line", CandidateKind::CaseVariant).effects), vec!["我Line".to_string()]);
}

/// CC4, CC6 (CA3): after a pick, a Recompute answer gets the case rows of its row 1.
#[test]
fn case_variants_recompute() {
    let fake = Fake::default().beam("ji3line", &["我line"]).forced("握", "ji3line", &["line"]);
    let mut d = driver(settings(true, false), fake);
    typ(&mut d, "ji3line");
    d.handle(InputEvent::Pause);
    let s = pick(&mut d, 0, "握");
    assert_eq!(decodes(&s.effects).iter().map(|r| r.purpose).collect::<Vec<_>>(), vec![Purpose::Recompute]);
    let v = s.display;
    assert_eq!(v.preedit, "握line");
    assert_eq!(texts(&v), vec!["line", "LINE", "Line"]);
    for (row, sent) in [("LINE", "握LINE"), ("Line", "握Line")] {
        let mut core = d.core.fork(Box::new(NoMemory));
        let s = core.handle(InputEvent::ChooseCandidate { revision: v.revision, text: row.into(), kind: CandidateKind::CaseVariant });
        assert_eq!(commits(&s.effects), vec![sent.to_string()]);
    }
}

/// Sends each `(row, kind)` click and a `Confirm` on its own fork of `core`; returns the sends and `Learn` counts.
fn sends(core: &CompositionCore, clicks: &[(&str, CandidateKind)]) -> Vec<(Vec<String>, usize)> {
    let revision = core.display().revision;
    let mut out: Vec<(Vec<String>, usize)> = clicks
        .iter()
        .map(|(text, kind)| {
            let s = core.fork(Box::new(NoMemory)).handle(InputEvent::ChooseCandidate { revision, text: (*text).into(), kind: *kind });
            (commits(&s.effects), learns(&s.effects))
        })
        .collect();
    let s = core.fork(Box::new(NoMemory)).handle(InputEvent::Confirm);
    out.push((commits(&s.effects), learns(&s.effects)));
    out
}

/// CC6 (CA3): a fitting Lock answer `word` becomes row 1; the case rows come from it, not from the old tail `line`.
#[test]
fn case_variants_lock_new_tail() {
    let fake = Fake::default().beam("ji3line", &["我line"]).forced("我", "ji3line", &["word"]);
    let mut d = driver(settings(true, false), fake);
    typ(&mut d, "ji3line");
    d.handle(InputEvent::Pause);
    let v = tap_segment(&mut d, "我").display;
    assert_eq!(v.preedit, "我word");
    assert_eq!(texts(&v), vec!["word", "line", "WORD", "Word"]);
    let got = sends(&d.core, &[("word", CandidateKind::Sentence), ("line", CandidateKind::Sentence), ("Word", CandidateKind::CaseVariant)]);
    let want = [("我word", 0), ("我line", 0), ("我Word", 0), ("我word", 0)];
    assert_eq!(got, want.map(|(t, n)| (vec![t.to_string()], n)).to_vec());
}

/// CC4, CC6 (CA3): a fitting Recompute answer `word` replaces the right side; the case rows come from it.
#[test]
fn case_variants_recompute_new_tail() {
    let fake = Fake::default().beam("ji3line", &["我line"]).forced("握", "ji3line", &["word"]);
    let mut d = driver(settings(true, false), fake);
    typ(&mut d, "ji3line");
    d.handle(InputEvent::Pause);
    let v = pick(&mut d, 0, "握").display;
    assert_eq!(v.preedit, "握word");
    assert_eq!(texts(&v), vec!["word", "line", "WORD", "Word"]);
    let got = sends(&d.core, &[("word", CandidateKind::Sentence), ("line", CandidateKind::Sentence), ("WORD", CandidateKind::CaseVariant)]);
    let want = [("握word", 0), ("握line", 0), ("握WORD", 0), ("握word", 0)];
    assert_eq!(got, want.map(|(t, n)| (vec![t.to_string()], n)).to_vec());
}

/// CC4, CC6 (CA3): a Recompute answer that does not fit (`foo你`) is only offered; the case rows come from the
/// right side that stays (`line`), never from the answer.
#[test]
fn case_variants_recompute_mismatch() {
    let fake = Fake::default().beam("ji3line", &["我line"]).forced("握", "ji3line", &["foo你"]);
    let mut d = driver(settings(true, false), fake);
    typ(&mut d, "ji3line");
    d.handle(InputEvent::Pause);
    let v = pick(&mut d, 0, "握").display;
    assert_eq!(v.preedit, "握line");
    assert_eq!(texts(&v), vec!["line", "foo你", "LINE", "Line"]);
    let got = sends(&d.core, &[("foo你", CandidateKind::Sentence), ("Line", CandidateKind::CaseVariant)]);
    let want = [("握foo你", 0), ("握Line", 0), ("握line", 0)];
    assert_eq!(got, want.map(|(t, n)| (vec![t.to_string()], n)).to_vec());
}

/// CC6, CC18 (CA1, CA3, CA4): keys `line`, model rows `reply`, one memory row `memory` (`ReplaceAfterDecode`).
/// Row 1 after the rerank is the screen and the `Confirm` send in its own spelling; a case row moved to row 1 keeps
/// its kind and does not learn; the case rows come only from that final row 1. A single Chinese character needs a
/// context hit to be found at once (Spec 078 第 6 節), so `詞` is remembered after 很好.
fn memory_case(name: &str, reply: &[&str], memory: &str, want: &[&str], kind: CandidateKind) {
    let context = if memory == "詞" { "很好" } else { "" };
    let mut l = learner(name, settings(false, true), Fake::default().beam("line", reply), true);
    l.store.lock().unwrap().record("line", memory, context, None, true).unwrap();
    l.d.handle(InputEvent::SetContext(context.into()));
    typ(&mut l.d, "line");
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v), want, "memory {memory}");
    assert_eq!(v.preedit, want[0], "memory {memory}");
    assert_eq!(v.candidates[0].kind, kind, "memory {memory}");
    let got = sends(&l.d.core, &[(want[0], kind), (want[1], CandidateKind::Sentence)]);
    let expect = vec![(vec![want[0].to_string()], 0), (vec![want[1].to_string()], 1), (vec![want[0].to_string()], 0)];
    assert_eq!(got, expect, "memory {memory}: row 1 and Confirm do not learn; row 2 does");
}

#[test]
fn learn_gate_memory_sentence_row() {
    memory_case("mc-lien", &["line", "lien"], "lien", &["lien", "line", "LIEN", "Lien"], CandidateKind::Sentence);
}

#[test]
fn learn_gate_memory_new_english_row() {
    memory_case("mc-word", &["line", "lien"], "word", &["word", "line", "lien", "WORD", "Word"], CandidateKind::Memory);
}

#[test]
fn learn_gate_memory_new_chinese_row() {
    memory_case("mc-ci", &["line", "lien"], "詞", &["詞", "line", "lien"], CandidateKind::Memory);
}

#[test]
fn learn_gate_memory_upper_variant_row() {
    memory_case("mc-LINE", &["line", "lien"], "LINE", &["LINE", "line", "lien"], CandidateKind::CaseVariant);
}

#[test]
fn learn_gate_memory_upper_variant_of_other_order() {
    memory_case("mc-LIEN", &["lien", "line"], "LIEN", &["LIEN", "lien", "line"], CandidateKind::CaseVariant);
}

/// `Line` is not all lowercase, so CA3 gives it no case rows (`case_variants`).
#[test]
fn learn_gate_memory_capital_variant_row() {
    memory_case("mc-Line", &["line", "lien"], "Line", &["Line", "line", "lien"], CandidateKind::CaseVariant);
}

/// CC2, CC10: after a failed Lock, a plain answer with no grain boundary at the lock (`abc` over `ji3ao6`) leaves
/// the screen; the tail 沒 is the one row and clicking it sends the locked 我 too.
#[test]
fn confirm_gate_lock_failure_uncuttable() {
    let mut d = driver(settings(true, false), Fake::default().beam("ji3ao6", &["我沒"]));
    typ(&mut d, "ji3ao6");
    d.handle(InputEvent::Pause);
    assert_eq!(d.core.display().preedit, "我沒");
    d.hold = true;
    tap_segment(&mut d, "我");
    let lock = d.held.take().expect("Lock");
    d.handle(InputEvent::DecodeFailed { id: lock.id });
    d.backend.beam.insert("ji3ao6".into(), vec!["abc".into()]);
    let s = d.handle(InputEvent::Pause);
    let req = decodes(&s.effects);
    assert_eq!(req.iter().map(|r| (r.purpose, r.forced_prefix.clone())).collect::<Vec<_>>(), vec![(Purpose::Pause, None)]);
    let v = s.display;
    assert_eq!((v.preedit.as_str(), v.locked), ("我沒", 1));
    assert_eq!(texts(&v), vec!["沒"]);
    assert_eq!(commits(&choose(&mut d, "沒", CandidateKind::Sentence).effects), vec!["我沒".to_string()]);
}

/// CC2, CC6, CC10, CC18 (CA1, CA3): after a failed Lock, a whole-sentence Pause reply reranked by personal memory
/// keeps the memory row's own letter case (no `keep_typed_case` on memory rows), preserves the locked prefix, builds
/// `CaseVariant` rows only from the final tail, and commits the locked prefix plus the chosen tail.
#[test]
fn confirm_gate_lock_failure_whole_sentence_memory() {
    let mut l = learner(
        "cc10-lock-fail-memory-upper",
        settings(true, true),
        Fake::default().beam("ji3line", &["我line"]),
        true,
    );
    l.store.lock().unwrap().record("ji3line", "我LINE", "", None, true).unwrap();
    typ(&mut l.d, "ji3line");
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(v.preedit, "我LINE");
    assert_eq!(v.candidates[0], Candidate::new("我LINE", CandidateKind::CaseVariant));

    l.d.hold = true;
    tap_segment(&mut l.d, "我");
    let lock = l.d.held.take().expect("Lock");
    assert_eq!(lock.purpose, Purpose::Lock);
    l.d.handle(InputEvent::DecodeFailed { id: lock.id });

    let s = l.d.handle(InputEvent::Pause);
    let req = decodes(&s.effects);
    assert_eq!(
        req.iter().map(|r| (r.purpose, r.forced_prefix.clone())).collect::<Vec<_>>(),
        vec![(Purpose::Pause, None)]
    );
    let v = s.display;
    assert_eq!(v.locked, 1);
    assert_eq!(v.grains[0].text, "我");
    assert_eq!(v.preedit, "我LINE");
    assert_eq!(
        v.candidates,
        vec![
            Candidate::new("LINE", CandidateKind::Memory),
            Candidate::new("line", CandidateKind::Sentence),
        ]
    );
    let got = sends(&l.d.core, &[("LINE", CandidateKind::Memory), ("line", CandidateKind::Sentence)]);
    let expect = vec![
        (vec!["我LINE".to_string()], 0),
        (vec!["我line".to_string()], 0),
        (vec!["我LINE".to_string()], 0),
    ];
    assert_eq!(got, expect);
    let c = l.d.handle(InputEvent::Confirm);
    assert_eq!(commits(&c.effects), vec!["我LINE".to_string()]);
    assert_eq!(learns(&c.effects), 0);
    assert!(l.d.learned.is_empty());

    // When a memory row replaces a lowercase screen tail (`line` -> `word`), `tail_variants` must run after
    // `replace_tail` so case rows come from the new tail (`WORD`, `Word`), never the old tail (`LINE`, `Line`).
    let mut l = learner(
        "cc10-lock-fail-memory-lower",
        settings(true, true),
        Fake::default().beam("ji3line", &["我line"]),
        true,
    );
    typ(&mut l.d, "ji3line");
    let v = l.d.handle(InputEvent::Pause).display;
    assert_eq!(v.preedit, "我line");

    l.d.hold = true;
    tap_segment(&mut l.d, "我");
    let lock = l.d.held.take().expect("Lock");
    assert_eq!(lock.purpose, Purpose::Lock);
    l.d.handle(InputEvent::DecodeFailed { id: lock.id });

    l.store.lock().unwrap().record("ji3line", "我word", "", None, true).unwrap();
    let s = l.d.handle(InputEvent::Pause);
    let req = decodes(&s.effects);
    assert_eq!(
        req.iter().map(|r| (r.purpose, r.forced_prefix.clone())).collect::<Vec<_>>(),
        vec![(Purpose::Pause, None)]
    );
    let v = s.display;
    assert_eq!(v.locked, 1);
    assert_eq!(v.grains[0].text, "我");
    assert_eq!(v.preedit, "我word");
    assert_eq!(
        v.candidates,
        vec![
            Candidate::new("word", CandidateKind::Memory),
            Candidate::new("line", CandidateKind::Sentence),
            Candidate::new("WORD", CandidateKind::CaseVariant),
            Candidate::new("Word", CandidateKind::CaseVariant),
        ]
    );
    let got = sends(
        &l.d.core,
        &[
            ("word", CandidateKind::Memory),
            ("line", CandidateKind::Sentence),
            ("WORD", CandidateKind::CaseVariant),
        ],
    );
    let expect = vec![
        (vec!["我word".to_string()], 0),
        (vec!["我line".to_string()], 0),
        (vec!["我WORD".to_string()], 0),
        (vec!["我word".to_string()], 0),
    ];
    assert_eq!(got, expect);
    let c = l.d.handle(InputEvent::Confirm);
    assert_eq!(commits(&c.effects), vec!["我word".to_string()]);
    assert_eq!(learns(&c.effects), 0);
}

/// Shell 3: deleting a grain (framed) that leaves protected digits turns the draft into the verbatim grain.
#[test]
fn protected_digits_after_grain_delete() {
    use super::text::GrainKind;
    let check = |d: &mut Driver<Fake>, want: &str| {
        let p = d.core.probe();
        assert_eq!(p.keys.iter().collect::<String>(), want);
        assert_eq!(p.grains.len(), 1, "{:?}", p.grains);
        assert_eq!((p.grains[0].text.as_str(), p.grains[0].kind, p.grains[0].chosen), (want, GrainKind::Verbatim, false));
        assert_eq!((p.locked, p.framed), (0, false));
        assert!(p.stack.is_empty() && p.pending.is_none());
        assert_eq!(commits(&d.handle(InputEvent::Confirm).effects), vec![want.to_string()]);
    };
    // 33a33 → 某某啊某, lock 某, frame 啊 and delete it.
    let mut d = driver(settings(true, false), Fake::default().beam("33a33", &["某某啊某"]));
    typ(&mut d, "33a33");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!(v.preedit, "某某啊某");
    tap_segment(&mut d, "某");
    assert_eq!(d.core.display().locked, 1);
    d.handle(InputEvent::Step(Side::Left));
    d.handle(InputEvent::Step(Side::Left));
    let v = d.core.display();
    assert!(v.framed && v.grains[v.caret - 1].text == "啊", "{v:?}");
    d.handle(InputEvent::Backspace);
    let want: String = d.core.keys();
    assert!(crate::guards::is_protected_digits(&want), "{want}");
    check(&mut d, &want);
    // 333j: frame j and delete it.
    let mut d = driver(settings(true, false), Fake::default());
    typ(&mut d, "333j");
    d.handle(InputEvent::Flick(Dir::Left));
    assert!(d.core.display().framed);
    d.handle(InputEvent::Backspace);
    check(&mut d, "333");
}

// ---------------------------------------------------------------- latency (not part of `cargo test`)

/// Per-event latency of the pure state machine (no inference): `cargo test --release key_latency -- --ignored`.
#[test]
#[ignore]
fn key_latency_bench() {
    struct Clock {
        all: Vec<u128>,
        keys: Vec<u128>,
    }
    fn timed(core: &mut CompositionCore, ev: InputEvent, is_key: bool, c: &mut Clock) -> Step {
        let t = std::time::Instant::now();
        let s = core.handle(ev);
        let dt = t.elapsed().as_nanos();
        c.all.push(dt);
        if is_key {
            c.keys.push(dt);
        }
        s
    }
    fn answer(core: &mut CompositionCore, s: &Step, fake: &Fake, c: &mut Clock) {
        for r in decodes(&s.effects) {
            let rows = fake.decode(&r).unwrap();
            timed(core, InputEvent::DecodeReply { id: r.id, rows }, false, c);
        }
    }
    fn pct(v: &mut [u128], p: f64) -> f64 {
        v.sort_unstable();
        v[((v.len() as f64 - 1.0) * p).round() as usize] as f64 / 1_000.0
    }
    let rounds: usize = std::env::var("TAIPO_LATENCY_ROUNDS").ok().and_then(|v| v.parse().ok()).unwrap_or(2_000);
    let fake = Fake::ios();
    let lex = lexicon();
    let mut c = Clock { all: Vec::new(), keys: Vec::new() };
    for _ in 0..rounds {
        let mut core = CompositionCore::new(settings(true, false), lex.clone(), Box::new(NoMemory));
        for ch in DRAFT.chars() {
            timed(&mut core, key(ch), true, &mut c);
        }
        let s = timed(&mut core, InputEvent::Pause, false, &mut c);
        answer(&mut core, &s, &fake, &mut c);
        let r = core.display().revision;
        let s = timed(&mut core, InputEvent::TapSegment { revision: r, text: "我".into() }, false, &mut c);
        answer(&mut core, &s, &fake, &mut c);
        for ch in "cl3".chars() {
            timed(&mut core, key(ch), true, &mut c);
        }
        let s = timed(&mut core, InputEvent::Pause, false, &mut c);
        answer(&mut core, &s, &fake, &mut c);
        for ev in [InputEvent::Flick(Dir::Left), InputEvent::Step(Side::Left), InputEvent::Flick(Dir::Up)] {
            timed(&mut core, ev, false, &mut c);
        }
        for ev in [key(' '), InputEvent::Backspace, InputEvent::Backspace] {
            timed(&mut core, ev, true, &mut c);
        }
        let s = timed(&mut core, InputEvent::Confirm, true, &mut c);
        answer(&mut core, &s, &fake, &mut c);
        if let Some(w) = core.display().send_wait {
            timed(&mut core, InputEvent::SendPicked { token: w.token }, false, &mut c);
        }
        assert!(core.keys().is_empty(), "each round ends with a send");
    }
    let (n, kn) = (c.all.len(), c.keys.len());
    let (p50, p99, max) = (pct(&mut c.all, 0.50), pct(&mut c.all, 0.99), pct(&mut c.all, 1.0));
    let (k50, k99) = (pct(&mut c.keys, 0.50), pct(&mut c.keys, 0.99));
    println!("latency: {rounds} rounds, {n} events: p50 {p50:.2} us, p99 {p99:.2} us, max {max:.2} us");
    println!("latency (key events only): {kn} events: p50 {k50:.2} us, p99 {k99:.2} us");
    assert!(p99 <= 1_000.0, "p99 above 1 ms");
}

// ---------------------------------------------------------------- Phase 2A CP3 & CP4 tests

fn assert_core_invariants(core: &CompositionCore) {
    let p = core.probe();
    assert_eq!(p.keys.len(), p.touches.len(), "keys/touches length mismatch");
    let total_bytes: usize = p.grains.iter().map(|g| g.text.len()).sum();
    assert!(total_bytes <= super::core::MAX_DRAFT_BYTES, "draft exceeded 4096B: {total_bytes}");
    assert!(p.locked <= p.grains.len(), "locked out of bounds");
    for g in &p.grains {
        assert!(g.start <= g.end && g.end <= p.keys.len(), "grain range {g:?} out of keys len {}", p.keys.len());
    }
}

#[test]
fn cp3_bundled_full_table_and_jo3() {
    let bytes = std::fs::read(repo().join("Sources/TaipoCore/Resources/zh.tsv")).expect("zh.tsv");
    let tsv = String::from_utf8(bytes).unwrap();
    let mut keys_set = std::collections::BTreeSet::new();
    for line in tsv.lines() {
        let mut p = line.split('\t');
        let (Some(k), Some(t), Some(_)) = (p.next(), p.next(), p.next()) else { continue };
        let mut cs = t.chars();
        if cs.next().is_some() && cs.next().is_none() && super::text::is_single_syllable(k) {
            keys_set.insert(k.to_string());
        }
    }
    assert_eq!(keys_set.len(), 1_361);
    let mut total_homophones = 0usize;
    let mut jo3_cands = Vec::new();
    for k in &keys_set {
        let mut core = CompositionCore::with_lexicon(
            settings(false, false),
            super::text::LexiconSource::Bundled,
            Box::new(NoMemory),
        );
        for c in k.chars() {
            core.handle(key(c));
        }
        let s = core.handle(InputEvent::Pause);
        let req = decodes(&s.effects);
        assert_eq!(req.len(), 1, "bundled key {k:?} must emit one decode");
        let v = core.handle(InputEvent::DecodeReply { id: req[0].id, rows: Vec::new() }).display;
        let homs: Vec<String> = v
            .candidates
            .iter()
            .filter(|c| c.kind == CandidateKind::Homophone)
            .map(|c| c.text.clone())
            .collect();
        let expected: Vec<String> = crate::zhuyin_lexicon::homophones(k).map(|(c, _)| c.to_string()).collect();
        assert_eq!(homs, expected, "bundled homophone order mismatch for {k:?}");
        total_homophones += homs.len();
        if k == "jo3" {
            jo3_cands = homs;
        }
    }
    assert_eq!(total_homophones, 14_381);
    assert_eq!(jo3_cands.len(), 45);
    for c in JO3.chars() {
        assert!(jo3_cands.contains(&c.to_string()), "bundled jo3 misses {c}");
    }
}

#[test]
fn cp3_bundled_nfc_two_way_memory_rerank_and_fixed_prefix() {
    use super::memory::ReplaceAfterDecodeWithPolicy;
    use super::text::LexiconSource;

    // 1. Two-way without matching model row, with non-matching top-1 ("誤" for j4, "和" for cji4):
    for (keys_str, top1, mem_char, other_char) in [
        ("j4", "誤", "\u{FA0C}", "\u{5140}"),
        ("j4", "誤", "\u{5140}", "\u{FA0C}"),
        ("cji4", "和", "\u{FA0D}", "\u{55C0}"),
        ("cji4", "和", "\u{55C0}", "\u{FA0D}"),
    ] {
        let (store, dir) = temp_store("cp3-two-way");
        store.lock().unwrap().add_manual_entry(keys_str, "", mem_char, crate::personal_memory::Language::Zh, false).unwrap();
        let shared: SharedStore = store.clone();
        let mut core = CompositionCore::with_lexicon(
            settings(false, false),
            LexiconSource::Bundled,
            Box::new(ReplaceAfterDecodeWithPolicy::new(shared, true)),
        );
        for c in keys_str.chars() {
            core.handle(key(c));
        }
        let req = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
        let v = core
            .handle(InputEvent::DecodeReply { id: req.id, rows: vec![ReplyRow::plain(top1)] })
            .display;
        assert_eq!(v.candidates[0], Candidate::new(mem_char, CandidateKind::Memory));
        assert_eq!(v.candidates[0].text.chars().collect::<Vec<_>>(), mem_char.chars().collect::<Vec<_>>());
        assert_eq!(v.candidates[1], Candidate::new(top1, CandidateKind::Sentence));
        // Bundled dedupe removes the NFC-equivalent Homophone below.
        assert!(
            !v.candidates[1..].iter().any(|c| c.text == other_char || c.text == mem_char),
            "NFC-equivalent homophone must be deduped below Memory row"
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    // 2. ReplaceAfterDecodeWithPolicy stage 2 matches CaseVariant ONLY, strictly excluding Homophone and Raw.
    {
        let (store, dir) = temp_store("cp3-stage2");
        store.lock().unwrap().add_manual_entry("line", "", "LINE", crate::personal_memory::Language::En, false).unwrap();
        let shared: SharedStore = store.clone();
        let applier = ReplaceAfterDecodeWithPolicy::new(shared, true);
        let rows = vec![
            Candidate::new("line", CandidateKind::Sentence),
            Candidate::new("LINE", CandidateKind::CaseVariant),
        ];
        let reranked = applier.rerank("line", "", rows);
        assert_eq!(reranked[0], Candidate::new("LINE", CandidateKind::CaseVariant));

        let rows_raw_hom = vec![
            Candidate::new("other", CandidateKind::Sentence),
            Candidate::new("LINE", CandidateKind::Homophone),
            Candidate::new("LINE", CandidateKind::Raw),
        ];
        let reranked2 = applier.rerank("line", "", rows_raw_hom);
        assert_eq!(reranked2[0], Candidate::new("LINE", CandidateKind::Memory));
        let _ = std::fs::remove_dir_all(dir);
    }

    // 3. Fixed-prefix rerank-then-cut (C/core.rs:731-743) after failed Lock, with non-matching top-1 "我誤":
    for (model_tail, mem_tail) in [("\u{5140}", "\u{FA0C}"), ("\u{FA0C}", "\u{5140}")] {
        let (store, dir) = temp_store("cp3-fixed-prefix");
        let mem_full = format!("我{mem_tail}");
        store.lock().unwrap().add_manual_entry("ji3j4", "", &mem_full, crate::personal_memory::Language::Zh, false).unwrap();
        let shared: SharedStore = store.clone();
        let mut core = CompositionCore::with_lexicon(
            settings(true, false),
            LexiconSource::Bundled,
            Box::new(ReplaceAfterDecodeWithPolicy::new(shared, true)),
        );
        for c in "ji3j4".chars() {
            core.handle(key(c));
        }
        let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
        let v0 = core
            .handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain("我誤")] })
            .display;
        let lock_step = core.handle(InputEvent::TapSegment { revision: v0.revision, text: "我".into() });
        let lock_req = decodes(&lock_step.effects)[0].clone();
        assert_eq!(lock_req.purpose, Purpose::Lock);
        core.handle(InputEvent::DecodeFailed { id: lock_req.id });

        let pause_step = core.handle(InputEvent::Pause);
        let pause_req = decodes(&pause_step.effects)[0].clone();
        assert_eq!(pause_req.purpose, Purpose::Pause);
        assert_eq!(pause_req.forced_prefix, None);

        let v = core
            .handle(InputEvent::DecodeReply {
                id: pause_req.id,
                rows: vec![
                    ReplyRow { text: "我誤".into(), margins: Some(vec![0.9, 0.8]) },
                    ReplyRow { text: format!("我{model_tail}"), margins: Some(vec![0.7, 0.42]) },
                ],
            })
            .display;
        assert_eq!(v.locked, 1);
        assert_eq!(v.grains[0].text, "我");
        assert_eq!(v.grains[1].text, model_tail);
        assert_eq!(v.grains[1].margin, Some(0.42));
        assert_eq!(v.candidates[0], Candidate::new(model_tail, CandidateKind::Sentence));
        let _ = std::fs::remove_dir_all(dir);
    }
}

#[test]
fn cp3_source_comparison_sites_and_recompute_non_overwrite() {
    use super::text::LexiconSource;

    // :415 self-exclude, :422-426 grain_list order & count, :1027 non-zero index cycle, boxed equivalent ChooseCandidate
    {
        let mut core = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
        core.handle(key('j'));
        core.handle(key('4'));
        let req = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
        let v = core
            .handle(InputEvent::DecodeReply {
                id: req.id,
                rows: vec![ReplyRow { text: "\u{FA0C}".into(), margins: Some(vec![0.12]) }], // 兀
            })
            .display;
        // :415 self-exclude: "兀" must NOT appear in homophones when grain holds "兀"
        assert!(!v.homophones.iter().any(|h| h == "\u{5140}" || h == "\u{FA0C}"));

        // :422-426 grain_list: framing grain 0 puts "兀" at "兀"'s exact original slot, same total length
        let bundled_j4: Vec<String> = crate::zhuyin_lexicon::homophones("j4").map(|(c, _)| c.to_string()).collect();
        let wu_idx = bundled_j4.iter().position(|s| s == "\u{5140}").expect("j4 has 兀");
        assert!(wu_idx > 0, "兀 must be at non-zero index in bundled j4");
        let framed = core.handle(InputEvent::Step(Side::Left)).display;
        let cand_texts: Vec<String> = framed.candidates.iter().map(|c| c.text.clone()).collect();
        assert_eq!(cand_texts.len(), bundled_j4.len());
        assert_eq!(cand_texts[wu_idx], "\u{FA0C}");
        assert!(!cand_texts.contains(&"\u{5140}".to_string()));
        for (idx, (got, exp)) in cand_texts.iter().zip(&bundled_j4).enumerate() {
            if idx != wu_idx {
                assert_eq!(got, exp, "grain_list order mismatch at {idx}");
            }
        }

        // :1027 non-zero index cycle: Flick(Up) moves to wu_idx + 1, NOT index 1!
        let up = core.handle(InputEvent::Flick(Dir::Up)).display;
        assert_eq!(up.grains[0].text, bundled_j4[wu_idx + 1]);
        // Pick back to 兀 and Flick(Down) moves to wu_idx - 1
        let back = core.handle(InputEvent::Flick(Dir::Down)).display;
        assert_eq!(back.grains[0].text, "\u{5140}");
        let rev = back.revision;
        // Re-set to 兀 via Pause + Reply with pending check for boxed ChooseCandidate
        let mut core2 = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
        core2.handle(key('j'));
        core2.handle(key('4'));
        let r1 = decodes(&core2.handle(InputEvent::Pause).effects)[0].clone();
        core2.handle(InputEvent::DecodeReply {
            id: r1.id,
            rows: vec![ReplyRow { text: "\u{FA0C}".into(), margins: Some(vec![0.25]) }],
        });
        let f2 = core2.handle(InputEvent::Step(Side::Left)).display;
        let ch_step = core2.handle(InputEvent::ChooseCandidate {
            revision: f2.revision,
            text: "\u{5140}".into(),
            kind: CandidateKind::Homophone,
        });
        assert_eq!(ch_step.display.grains[0].text, "\u{FA0C}", "equivalent boxed ChooseCandidate keeps original spelling");
        assert!(ch_step.display.grains[0].chosen);
        assert_eq!(ch_step.display.grains[0].margin, None);
        let _ = rev;
    }

    // :1245 dual NFC-equivalent input candidate rows dedupe & :987 learn_ok
    {
        let mut bundled = CompositionCore::with_lexicon(settings(false, true), LexiconSource::Bundled, Box::new(NoMemory));
        bundled.handle(key('j'));
        bundled.handle(key('4'));
        let req = decodes(&bundled.handle(InputEvent::Pause).effects)[0].clone();
        let v = bundled
            .handle(InputEvent::DecodeReply {
                id: req.id,
                rows: vec![ReplyRow::plain("\u{5140}"), ReplyRow::plain("\u{FA0C}")],
            })
            .display;
        assert_eq!(v.candidates.iter().filter(|c| c.text == "\u{5140}" || c.text == "\u{FA0C}").count(), 1);
        let learn_step = bundled.handle(InputEvent::ChooseCandidate {
            revision: v.revision,
            text: "\u{FA0C}".into(),
            kind: CandidateKind::Homophone,
        });
        assert_eq!(learns(&learn_step.effects), 0, "Bundled :987 skips Learn for NFC-equivalent top-1");

        let lex = Arc::new(Lexicon::parse_zh("j4\t\u{5140}\t10\nj4\t\u{FA0C}\t5\n"));
        let mut parsed = CompositionCore::new(settings(false, true), lex, Box::new(NoMemory));
        parsed.handle(key('j'));
        parsed.handle(key('4'));
        let req_p = decodes(&parsed.handle(InputEvent::Pause).effects)[0].clone();
        let vp = parsed
            .handle(InputEvent::DecodeReply {
                id: req_p.id,
                rows: vec![ReplyRow::plain("\u{5140}"), ReplyRow::plain("\u{FA0C}")],
            })
            .display;
        assert_eq!(vp.candidates.iter().filter(|c| c.text == "\u{5140}" || c.text == "\u{FA0C}").count(), 2);
        let learn_p = parsed.handle(InputEvent::ChooseCandidate {
            revision: vp.revision,
            text: "\u{FA0C}".into(),
            kind: CandidateKind::Sentence,
        });
        assert_eq!(learns(&learn_p.effects), 1, "Parsed :987 learns exact-unequal non-top-1");
    }

    // :876 Recompute equivalent tail non-overwrite
    {
        let mut core = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
        for c in "ji3j4".chars() {
            core.handle(key(c));
        }
        let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
        let v0 = core
            .handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain("我\u{FA0C}")] })
            .display;
        assert_eq!(v0.grains[1].text, "\u{FA0C}");
        let pick_step = core.handle(InputEvent::PickCharacter { revision: v0.revision, index: 0, text: "握".into() });
        let recomp = decodes(&pick_step.effects)[0].clone();
        assert_eq!(recomp.purpose, Purpose::Recompute);
        let v1 = core
            .handle(InputEvent::DecodeReply { id: recomp.id, rows: vec![ReplyRow::plain("\u{5140}")] })
            .display;
        assert_eq!(v1.grains[1].text, "\u{FA0C}", "Recompute :876 must not overwrite NFC-equivalent tail grain");
    }

    // :845 strip_ws in Lock
    {
        let mut core = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
        for c in "ji3ab".chars() {
            core.handle(key(c));
        }
        let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
        let v0 = core
            .handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain("我ab")] })
            .display;
        let lock_step = core.handle(InputEvent::TapSegment { revision: v0.revision, text: "我".into() });
        let lock_req = decodes(&lock_step.effects)[0].clone();
        let v1 = core
            .handle(InputEvent::DecodeReply { id: lock_req.id, rows: vec![ReplyRow::plain("a b")] })
            .display;
        assert_eq!(v1.grains[1].text, "ab", ":845 strip_ws treats whitespace-only difference as equal");
    }
}

#[test]
fn cp4_grain_scalars_self_select_and_64b_accept() {
    use super::text::LexiconSource;

    // 1. 17-letter Raw self-select
    let mut raw_core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    let w17 = "a".repeat(17);
    for c in w17.chars() {
        raw_core.handle(key(c));
    }
    let framed = raw_core.handle(InputEvent::Step(Side::Left)).display;
    assert_eq!(framed.candidates[0].text, w17);
    let picked = raw_core
        .handle(InputEvent::ChooseCandidate {
            revision: framed.revision,
            text: w17.clone(),
            kind: CandidateKind::Homophone,
        })
        .display;
    assert_eq!(picked.grains[0].text, w17);
    assert!(picked.grains[0].chosen);
    assert_eq!(picked.grains[0].margin, None);

    // 2. 17-letter model En self-select
    let mut en_core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    for c in w17.chars() {
        en_core.handle(key(c));
    }
    let req = decodes(&en_core.handle(InputEvent::Pause).effects)[0].clone();
    en_core.handle(InputEvent::DecodeReply {
        id: req.id,
        rows: vec![ReplyRow { text: w17.clone(), margins: Some(vec![0.11]) }],
    });
    let f_en = en_core.handle(InputEvent::Step(Side::Left)).display;
    let p_en = en_core
        .handle(InputEvent::ChooseCandidate {
            revision: f_en.revision,
            text: w17.clone(),
            kind: CandidateKind::Homophone,
        })
        .display;
    assert_eq!(p_en.grains[0].text, w17);
    assert!(p_en.grains[0].chosen);
    assert_eq!(p_en.grains[0].margin, None);

    // 3. External 17-scalar rejected; 64B (16 x 4B scalars) accepted
    let mut c = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    c.handle(key('j'));
    c.handle(key('4'));
    let r = decodes(&c.handle(InputEvent::Pause).effects)[0].clone();
    let v = c.handle(InputEvent::DecodeReply { id: r.id, rows: vec![ReplyRow::plain("誤")] }).display;
    let rej_pick = c
        .handle(InputEvent::PickCharacter { revision: v.revision, index: 0, text: "b".repeat(17) })
        .display;
    assert_eq!(rej_pick.grains[0].text, "誤");
    assert_eq!(rej_pick.revision, v.revision);

    let f = c.handle(InputEvent::Step(Side::Left)).display;
    let rej_choose = c
        .handle(InputEvent::ChooseCandidate {
            revision: f.revision,
            text: "b".repeat(17),
            kind: CandidateKind::Homophone,
        })
        .display;
    assert_eq!(rej_choose.grains[0].text, "誤");
    assert_eq!(rej_choose.revision, f.revision);

    let ok64 = "😀".repeat(16);
    assert_eq!(ok64.len(), 64);
    assert_eq!(ok64.chars().count(), 16);
    let acc_choose = c
        .handle(InputEvent::ChooseCandidate {
            revision: f.revision,
            text: ok64.clone(),
            kind: CandidateKind::Homophone,
        })
        .display;
    assert_eq!(acc_choose.grains[0].text, ok64);
    assert!(acc_choose.grains[0].chosen);
}

#[test]
fn cp4_nfd_over_nfc_at_4096b_and_ends_draft_parity() {
    use super::text::LexiconSource;

    let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    for _ in 0..65 {
        core.handle(key('j'));
        core.handle(key('4'));
    }
    let req = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    let mut v = core
        .handle(InputEvent::DecodeReply { id: req.id, rows: vec![ReplyRow::plain("誤".repeat(65))] })
        .display;
    // Shrink last grain to NFC "é" (2B) first, then expand 0..64 to 63*64 + 62 = 4094B -> total 4096B.
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 64, text: "\u{00E9}".into() }).display;
    let b64 = "😀".repeat(16);
    for i in 0..63 {
        v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: i, text: b64.clone() }).display;
    }
    let b62 = format!("{}{}", "😀".repeat(14), "誤誤"); // 56 + 6 = 62B
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 63, text: b62 }).display;
    assert_eq!(v.preedit.len(), 4096);

    // Enable segment_prefix and create an active send_wait via legal last-grain PickCharacter of same "é".
    v = core.handle(InputEvent::SetSegmentPrefix(true)).display;
    let legal_ev = InputEvent::PickCharacter { revision: v.revision, index: 64, text: "\u{00E9}".into() };
    assert!(ends_draft(&v, &legal_ev));
    let s_wait = core.handle(legal_ev);
    let wait = s_wait.display.send_wait.expect("EndOfDraft send_wait");
    v = s_wait.display;

    // Now send NFD "e\u{0301}" (3B -> 4097B) over NFC "é" (2B) at 4096B.
    let nfd_ev = InputEvent::PickCharacter { revision: v.revision, index: 64, text: "e\u{0301}".into() };
    assert!(!ends_draft(&v, &nfd_ev), "NFD expansion over 4096B must report ends_draft == false");
    let s_nfd = core.handle(nfd_ev);
    assert_eq!(s_nfd.display.preedit.len(), 4096);
    assert_eq!(s_nfd.display.grains[64].text, "\u{00E9}");
    assert_eq!(s_nfd.display.revision, v.revision);
    assert_eq!(s_nfd.display.send_wait, Some(wait), "inert over-limit PickCharacter must keep send_wait");
    assert!(s_nfd.effects.is_empty());

    // Same for 17-scalar last-grain PickCharacter
    let over17 = InputEvent::PickCharacter { revision: v.revision, index: 64, text: "a".repeat(17) };
    assert!(!ends_draft(&v, &over17));
    let s17 = core.handle(over17);
    assert_eq!(s17.display.send_wait, Some(wait));
    assert!(s17.effects.is_empty());

    // ends_draft toggles on SetSegmentPrefix at the same revision
    let mut core2 = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    core2.handle(key('j'));
    core2.handle(key('4'));
    let r2 = decodes(&core2.handle(InputEvent::Pause).effects)[0].clone();
    let d_off = core2.handle(InputEvent::DecodeReply { id: r2.id, rows: vec![ReplyRow::plain("誤")] }).display;
    let pick_ok = InputEvent::PickCharacter { revision: d_off.revision, index: 0, text: "兀".into() };
    assert!(!ends_draft(&d_off, &pick_ok));
    let d_on = core2.handle(InputEvent::SetSegmentPrefix(true)).display;
    assert_eq!(d_on.revision, d_off.revision);
    assert!(ends_draft(&d_on, &pick_ok));
    let step_end = core2.handle(pick_ok);
    assert!(step_end.effects.iter().any(|e| matches!(e, Effect::SendReady { kind: SendKind::EndOfDraft, .. })));
}

#[test]
fn cp4_astra_5step_snapshot_backspace() {
    use super::text::LexiconSource;

    let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    for _ in 0..64 {
        core.handle(key('j'));
        core.handle(key('4'));
    }
    for c in "abc".chars() {
        core.handle(key(c));
    }
    assert_eq!(core.keys().len(), 131);
    let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    let mut v = core
        .handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain(format!("{}x", "誤".repeat(64)))] })
        .display;
    assert_eq!((v.grains[64].start, v.grains[64].end), (128, 131));

    let b64 = "😀".repeat(16);
    for i in 0..63 {
        v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: i, text: b64.clone() }).display;
    }
    v = core.handle(InputEvent::SetSegmentPrefix(true)).display;
    let b62 = format!("{}{}", "😀".repeat(14), "誤誤"); // 62B
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 63, text: b62 }).display;
    assert_eq!(v.preedit.len(), 4095);
    assert_core_invariants(&core);

    // Append 'd' -> 4096B (64 decoded grains + raw "d")
    v = core.handle(key('d')).display;
    assert_eq!(core.keys().len(), 132);
    assert_eq!(v.preedit.len(), 4096);
    assert_core_invariants(&core);

    // Pause forced decode back to "x" (132 keys, grain 64 = 128..132, 4095B)
    let r1 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    assert!(r1.forced_prefix.is_some());
    v = core.handle(InputEvent::DecodeReply { id: r1.id, rows: vec![ReplyRow::plain("x")] }).display;
    assert_eq!(core.keys().len(), 132);
    assert_eq!((v.grains[64].start, v.grains[64].end), (128, 132));
    assert_eq!(v.preedit.len(), 4095);
    assert_core_invariants(&core);

    // Backspace 1: hits top.after directly -> restores 131 keys (128..131)
    v = core.handle(InputEvent::Backspace).display;
    assert_eq!(core.keys().len(), 131);
    assert_eq!((v.grains[64].start, v.grains[64].end), (128, 131));
    assert_eq!(v.preedit.len(), 4095);
    assert_core_invariants(&core);

    // Backspace 2: restores top.before (grain 63 back to "誤")
    v = core.handle(InputEvent::Backspace).display;
    assert_eq!(core.keys().len(), 131);
    assert_eq!(v.grains[63].text, "誤");
    assert_eq!((v.grains[64].start, v.grains[64].end), (128, 131));
    assert_core_invariants(&core);

    // Step(Left) frames grain 64 (128..131), Backspace safely deletes 128..131
    core.handle(InputEvent::Step(Side::Left));
    v = core.handle(InputEvent::Backspace).display;
    assert_eq!(core.keys().len(), 128);
    assert_eq!(v.grains.len(), 64);
    assert_core_invariants(&core);
}

#[test]
fn cp4_astra_5step_segment_lock_truncation_and_unlock() {
    use super::text::LexiconSource;

    let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    for _ in 0..65 {
        core.handle(key('j'));
        core.handle(key('4'));
    }
    for c in "abcd".chars() {
        core.handle(key(c));
    }
    assert_eq!(core.keys().len(), 134);
    let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    let mut v = core
        .handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain(format!("{}!x", "誤".repeat(64)))] })
        .display;
    assert_eq!(v.grains.len(), 66);

    let b64 = "😀".repeat(16);
    for i in 0..63 {
        v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: i, text: b64.clone() }).display;
    }
    let b62 = format!("{}{}", "😀".repeat(14), "誤誤"); // 62B -> 63*64 + 62 = 4094B
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 63, text: b62 }).display;
    assert_eq!(v.preedit.len(), 4096); // 4094 + "!" + "x"
    assert_core_invariants(&core);

    v = core.handle(InputEvent::SetSegmentPrefix(true)).display;
    let seg64: String = v.grains[..64].iter().map(|g| g.text.as_str()).collect();
    assert_eq!(seg64.len(), 4094);
    v = core.handle(InputEvent::TapSegment { revision: v.revision, text: seg64.clone() }).display;
    assert_eq!(v.locked, 64);

    // Step(Left) twice -> frames "!" (grain 64), Backspace deletes "!"
    core.handle(InputEvent::Step(Side::Left));
    core.handle(InputEvent::Step(Side::Left));
    v = core.handle(InputEvent::Backspace).display;
    assert_eq!(core.keys().len(), 132);
    assert_eq!(v.grains.len(), 65);
    assert_core_invariants(&core);

    // Space to end
    v = core.handle(key(' ')).display;
    assert_eq!(v.caret, 65);
    assert!(!v.framed);

    // Backspace deletes 'd' -> raw expansion would exceed 4096 -> truncates to 128 keys
    v = core.handle(InputEvent::Backspace).display;
    assert_eq!(core.keys().len(), 128);
    assert_eq!(v.locked, 64);
    assert_eq!(v.preedit, seg64);
    assert_core_invariants(&core);

    // Next Backspace unlocks locked == 0 while keeping 128 keys/touches and 4094B text!
    v = core.handle(InputEvent::Backspace).display;
    assert_eq!(v.locked, 0);
    assert_eq!(core.keys().len(), 128);
    assert_eq!(core.probe().touches.len(), 128);
    assert_eq!(v.preedit, seg64);
    assert_core_invariants(&core);

    // Step(Left) now works on grain 63
    let framed = core.handle(InputEvent::Step(Side::Left)).display;
    assert!(framed.framed);
    assert_eq!(framed.caret, 64);

    // Contrast with IOS-45: STACK_LIMIT = 64 eviction still prevents reopening an evicted lock layer.
    let mut evict = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
    for _ in 0..2 {
        evict.handle(key('j'));
        evict.handle(key('4'));
    }
    let re = decodes(&evict.handle(InputEvent::Pause).effects)[0].clone();
    let mut ve = evict.handle(InputEvent::DecodeReply { id: re.id, rows: vec![ReplyRow::plain("誤誤")] }).display;
    ve = evict.handle(InputEvent::TapSegment { revision: ve.revision, text: "誤".into() }).display;
    assert_eq!(ve.locked, 1);
    // Push 64 Pick layers on grain 1 (not last -> wait, make 3 grains so Pick on middle doesn't end draft)
    let mut evict3 = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
    for _ in 0..3 {
        evict3.handle(key('j'));
        evict3.handle(key('4'));
    }
    let re3 = decodes(&evict3.handle(InputEvent::Pause).effects)[0].clone();
    let mut ve3 = evict3.handle(InputEvent::DecodeReply { id: re3.id, rows: vec![ReplyRow::plain("誤誤誤")] }).display;
    ve3 = evict3.handle(InputEvent::TapSegment { revision: ve3.revision, text: "誤".into() }).display;
    for i in 0..64 {
        let ch = if i % 2 == 0 { "兀" } else { "務" };
        ve3 = evict3.handle(InputEvent::PickCharacter { revision: ve3.revision, index: 1, text: ch.into() }).display;
    }
    // Delete unlocked grains 2 and 1 so only locked grain 0 remains
    evict3.handle(InputEvent::Step(Side::Left));
    evict3.handle(InputEvent::Backspace);
    evict3.handle(InputEvent::Step(Side::Left));
    evict3.handle(InputEvent::Backspace);
    // Backspace at locked grain 0 cannot reopen evicted Segment layer
    let after_evict = evict3.handle(InputEvent::Backspace).display;
    assert_eq!(after_evict.locked, 1, "IOS-45: lock evicted by STACK_LIMIT=64 stays locked");
}

#[test]
fn cp4_reopen_lock_64layer_safe_headroom_less_than_delta() {
    // orig "𠀀" (4B) -> homophone "x" (1B): delta = 3B. Post-frame-delete headroom = 1B < 3B.
    let lex = Arc::new(Lexicon::parse_zh("j4\t\u{20000}\t100\nj4\tx\t50\n"));
    let mut core = CompositionCore::new(settings(false, false), lex, Box::new(NoMemory));
    for _ in 0..66 {
        core.handle(key('j'));
        core.handle(key('4'));
    }
    let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    let mut v = core
        .handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain("\u{20000}".repeat(66))] })
        .display;
    // Under segment_prefix = false (0 stack layers): shrink grain 1 to "a" (1B), expand grains 2..65 (63 grains) to 64B (4032B).
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 1, text: "a".into() }).display;
    let b64 = "😀".repeat(16);
    for i in 2..65 {
        v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: i, text: b64.clone() }).display;
    }
    // Enable segment_prefix (stack = 0 layers), TapHomophone("x") on grain 0 -> locked = 1, stack = 1 layer.
    v = core.handle(InputEvent::SetSegmentPrefix(true)).display;
    v = core.handle(InputEvent::TapHomophone { revision: v.revision, text: "x".into() }).display;
    assert_eq!(v.locked, 1);
    assert_eq!(v.grains[0].text, "x");
    // Expand grain 65 to 62B (15*4 + 2 = 62B): total = 1 ("x") + 1 ("a") + 63*64 (4032) + 62 = 4096B.
    let b62 = format!("{}\u{00E9}", "😀".repeat(15));
    assert_eq!(b62.len(), 62);
    // Pick grain 65 (last grain -> emits EndOfDraft send_wait, stack = 2 layers, well under 64).
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 65, text: b62 }).display;
    assert_eq!(v.preedit.len(), 4096);
    assert_eq!(core.probe().stack.len(), 2);

    // Frame grain 1 ("a", 1B) by stepping left 65 times (or directly deleting grain 1)
    for _ in 0..65 {
        core.handle(InputEvent::Step(Side::Left));
    }
    assert_eq!(core.display().caret, 2); // framed grain 1
    assert!(core.display().framed);
    v = core.handle(InputEvent::Backspace).display; // delete_grain(1): caret = 1 == locked, framed = false, 4095B!
    assert_eq!(v.preedit.len(), 4095);
    assert_eq!(v.caret, 1);
    assert!(!v.framed);
    assert_eq!(v.locked, 1);

    // Next Backspace triggers reopen_lock with headroom 1B < delta 3B: unlocks locked == 0, keeps "x"!
    v = core.handle(InputEvent::Backspace).display;
    assert_eq!(v.locked, 0);
    assert_eq!(v.grains[0].text, "x");
    assert_eq!(v.preedit.len(), 4095);
    assert_core_invariants(&core);
}

#[test]
fn cp4_astra_66grain_j4_counterexample() {
    use super::text::LexiconSource;

    let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    for _ in 0..66 {
        core.handle(key('j'));
        core.handle(key('4'));
    }
    let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    let mut v = core
        .handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain("誤".repeat(66))] })
        .display;
    // Shrink grains 64 & 65 (65th & 66th) to "x" FIRST
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 64, text: "x".into() }).display;
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 65, text: "x".into() }).display;
    // Expand grains 0..63 to 64B and grain 63 to 62B -> 63*64 + 62 + 1 + 1 = 4096B
    let b64 = "😀".repeat(16);
    for i in 0..63 {
        v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: i, text: b64.clone() }).display;
    }
    let b62 = format!("{}{}", "😀".repeat(14), "誤誤");
    v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 63, text: b62 }).display;
    assert_eq!(v.preedit.len(), 4096);

    core.handle(InputEvent::SetSegmentPrefix(true));
    core.handle(InputEvent::Step(Side::Left));
    let framed = core.handle(InputEvent::Step(Side::Left)).display; // grain 64 (65th)
    assert!(framed.framed);
    assert_eq!(framed.caret, 65);
    // "兀" must be absent from surfaced candidates
    assert!(!framed.candidates.iter().any(|c| c.text == "兀"), "over-limit '兀' leaked into display.candidates");

    // Direct boxed ChooseCandidate("兀") rejected
    let after_choose = core
        .handle(InputEvent::ChooseCandidate {
            revision: framed.revision,
            text: "兀".into(),
            kind: CandidateKind::Homophone,
        })
        .display;
    assert_eq!(after_choose.preedit.len(), 4096);
    assert_eq!(after_choose.grains[64].text, "x");

    // Flick(Up) cycle stays 4096B
    let after_flick = core.handle(InputEvent::Flick(Dir::Up)).display;
    assert_eq!(after_flick.preedit.len(), 4096);
    assert_eq!(after_flick.grains[64].text, "x");

    // Space to end -> longest TapSegment is 4095B and succeeds
    let end = core.handle(key(' ')).display;
    assert!(!end.framed);
    assert_eq!(end.caret, 66);
    let longest_seg = end.segments.last().expect("segments").clone();
    assert_eq!(longest_seg.len(), 4095);
    let tapped = core.handle(InputEvent::TapSegment { revision: end.revision, text: longest_seg }).display;
    assert_eq!(tapped.locked, 65);
    assert_core_invariants(&core);
}

#[test]
fn cp4_space_to_end_and_non_space_key_at_4096b_and_max_keys() {
    use super::text::LexiconSource;

    let mut core = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
    for _ in 0..64 {
        core.handle(key('j'));
        core.handle(key('4'));
    }
    let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    let mut v = core
        .handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain("誤".repeat(64))] })
        .display;
    let b64 = "😀".repeat(16);
    for i in 0..63 {
        v = core.handle(InputEvent::PickCharacter { revision: v.revision, index: i, text: b64.clone() }).display;
    }
    // Last grain pick sets EndOfDraft send_wait and brings draft to exact 4096B.
    let s_wait = core.handle(InputEvent::PickCharacter { revision: v.revision, index: 63, text: b64 });
    let wait = s_wait.display.send_wait.expect("send_wait");
    assert_eq!(s_wait.display.preedit.len(), 4096);

    // Non-space Key at 4096B rejected while preserving send_wait
    let s_rej = core.handle(key('a'));
    assert_eq!(s_rej.display.preedit.len(), 4096);
    assert_eq!(s_rej.display.send_wait, Some(wait));
    assert!(s_rej.effects.is_empty());

    // Frame + Space at 4096B moves caret to end
    core.handle(InputEvent::Step(Side::Left));
    let s_space = core.handle(key(' '));
    assert!(!s_space.display.framed);
    assert_eq!(s_space.display.caret, 64);

    // MAX_KEYS (256): 257th non-space key rejected while preserving pending
    let mut kcore = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
    for _ in 0..super::core::MAX_KEYS {
        kcore.handle(key('a'));
    }
    assert_eq!(kcore.keys().len(), 256);
    let p_step = kcore.handle(InputEvent::Pause);
    let pid = decodes(&p_step.effects)[0].id;
    let over = kcore.handle(key('b'));
    assert_eq!(kcore.keys().len(), 256);
    assert_eq!(kcore.pending_id(), Some(pid));
    assert!(over.effects.is_empty());
}

#[test]
fn cp4_align_budget_independent_exhaustion_and_atomic_fail_pending() {
    use super::text::{align_with_budget, AlignBudget, AlignBudgetExceeded, LexiconSource};

    // 1. Direct dual-counter independent exhaustion
    let keys_155: Vec<char> = vec!['a'; 155];
    // Transitions exhaust first (many 1-char Punct pieces -> small edit cells, many transitions)
    let mut b_trans = AlignBudget::default();
    let res_t = align_with_budget(&LexiconSource::Bundled, &"!".repeat(300), &keys_155, 0, &mut b_trans);
    assert_eq!(res_t, Err(AlignBudgetExceeded));
    assert_eq!(b_trans.transitions, 0);
    assert!(b_trans.edit_cells > 0, "transitions must exhaust independently before edit_cells");

    // Edit cells exhaust first (one Punct + one 140-letter En -> few transitions, millions of edit cells)
    let mut b_cells = AlignBudget::default();
    let res_c = align_with_budget(
        &LexiconSource::Bundled,
        &format!("!{}", "a".repeat(140)),
        &keys_155,
        0,
        &mut b_cells,
    );
    assert_eq!(res_c, Err(AlignBudgetExceeded));
    assert_eq!(b_cells.edit_cells, 0);
    assert!(b_cells.transitions > 0, "edit_cells must exhaust independently before transitions");

    let heavy_edit_row = ReplyRow::plain(format!("!{}", "a".repeat(140)));
    let heavy_trans_row = ReplyRow::plain("!".repeat(300));

    // 2. Recompute: row 1 mutates unselected tail grain ("aaa..." -> "bbb..."), row 2 exhausts budget -> 0 partial apply!
    for heavy in [heavy_edit_row.clone(), heavy_trans_row.clone()] {
        let mut core = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
        core.handle(key('j'));
        core.handle(key('4'));
        for _ in 0..155 {
            core.handle(key('a'));
        }
        assert_eq!(core.keys().len(), 157);
        let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
        let orig_tail = "a".repeat(155);
        let v0 = core
            .handle(InputEvent::DecodeReply {
                id: r0.id,
                rows: vec![ReplyRow::plain(format!("誤{orig_tail}"))],
            })
            .display;
        let pick_step = core.handle(InputEvent::PickCharacter { revision: v0.revision, index: 0, text: "兀".into() });
        let recomp = decodes(&pick_step.effects)[0].clone();
        assert_eq!(recomp.purpose, Purpose::Recompute);
        let before_cands = pick_step.display.candidates.clone();

        let step = core.handle(InputEvent::DecodeReply {
            id: recomp.id,
            rows: vec![ReplyRow::plain("b".repeat(155)), heavy],
        });
        assert_eq!(core.pending_id(), None);
        assert_eq!(step.display.grains[0].text, "兀");
        assert!(step.display.grains[0].chosen);
        assert_eq!(step.display.grains[1].text, orig_tail, "0 partial apply: unselected tail unchanged");
        assert_eq!(step.display.candidates, before_cands, "0 partial apply: candidates unchanged");
    }

    // 3. Lock: row 1 mutates tail, row 2 exhausts -> 0 partial apply, forcing=false, redo=true
    {
        let mut core = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
        core.handle(key('j'));
        core.handle(key('4'));
        for _ in 0..155 {
            core.handle(key('a'));
        }
        let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
        let orig_tail = "a".repeat(155);
        let v0 = core
            .handle(InputEvent::DecodeReply {
                id: r0.id,
                rows: vec![ReplyRow::plain(format!("誤{orig_tail}"))],
            })
            .display;
        let lock_step = core.handle(InputEvent::TapSegment { revision: v0.revision, text: "誤".into() });
        let lock_req = decodes(&lock_step.effects)[0].clone();
        assert_eq!(lock_req.purpose, Purpose::Lock);
        let after = core.handle(InputEvent::DecodeReply {
            id: lock_req.id,
            rows: vec![ReplyRow::plain("b".repeat(155)), heavy_edit_row.clone()],
        });
        assert_eq!(after.display.grains[1].text, orig_tail);
        assert!(!core.probe().forcing);
        assert!(core.probe().redo);
    }

    // 4. CommitWait: row 2 exhausts -> 0 partial apply, pending cleared, single SendReady(Confirm)
    {
        let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
        for _ in 0..155 {
            core.handle(key('a'));
        }
        let c_step = core.handle(InputEvent::Confirm);
        let cw = decodes(&c_step.effects)[0].clone();
        assert_eq!(cw.purpose, Purpose::CommitWait);
        let after = core.handle(InputEvent::DecodeReply {
            id: cw.id,
            rows: vec![ReplyRow::plain("b".repeat(155)), heavy_edit_row],
        });
        assert_eq!(core.pending_id(), None);
        assert_eq!(after.display.preedit, "a".repeat(155));
        let confirms: Vec<_> = after
            .effects
            .iter()
            .filter(|e| matches!(e, Effect::SendReady { kind: SendKind::Confirm, .. }))
            .collect();
        assert_eq!(confirms.len(), 1);
    }
}

#[test]
fn cp4_parse_zh_checked_limits_and_shipping_single_syllable() {
    use super::text::{
        LexiconParseError, MAX_HOMOPHONES_PER_KEY, MAX_READINGS_PER_CHAR, MAX_TSV_BYTES, MAX_TSV_KEY_SCALARS,
    };

    // Malformed / negative / i64::MIN / missing cols / extra cols
    let secret = "SECRET_PII_TOKEN_999";
    for bad in [
        format!("{secret}\t誤"),
        format!("{secret}\t誤\t10\textra"),
        format!("\t誤\t10"),
        format!("j4\t\t10"),
        format!("j4\t{secret}\tnotanint"),
        format!("j4\t誤\t-1"),
        format!("j4\t誤\t{}", i64::MIN),
    ] {
        let err = Lexicon::parse_zh_checked(&bad).unwrap_err();
        assert_eq!(err, LexiconParseError::MalformedRow);
        assert!(!err.to_string().contains(secret));
    }

    // KeyTooLong (> 16 scalars)
    let long_key = format!("{}\t誤\t10\n", "a".repeat(MAX_TSV_KEY_SCALARS + 1));
    assert_eq!(Lexicon::parse_zh_checked(&long_key).unwrap_err(), LexiconParseError::KeyTooLong);

    // TooManyHomophones (> 256)
    let mut many_h = String::new();
    for i in 0..=MAX_HOMOPHONES_PER_KEY {
        let ch = char::from_u32(0x4E00 + i as u32).unwrap();
        many_h.push_str(&format!("j4\t{ch}\t{i}\n"));
    }
    assert_eq!(Lexicon::parse_zh_checked(&many_h).unwrap_err(), LexiconParseError::TooManyHomophones);

    // TooManyReadings (> 32)
    let mut many_r = String::new();
    for i in 0..=MAX_READINGS_PER_CHAR {
        let a = (b'a' + (i / 26) as u8) as char;
        let b = (b'a' + (i % 26) as u8) as char;
        many_r.push_str(&format!("{a}{b}4\t誤\t10\n"));
    }
    assert_eq!(Lexicon::parse_zh_checked(&many_r).unwrap_err(), LexiconParseError::TooManyReadings);

    // TooLarge (> 8 MiB)
    let huge = "a".repeat(MAX_TSV_BYTES + 1);
    assert_eq!(Lexicon::parse_zh_checked(&huge).unwrap_err(), LexiconParseError::TooLarge);

    // Shipping zh.tsv: verify 1,209 long keys > 16 scalars rejected in raw file, and single-syllable extraction succeeds.
    let tsv = std::fs::read_to_string(repo().join("Sources/TaipoCore/Resources/zh.tsv")).expect("zh.tsv");
    let long_rows = tsv
        .lines()
        .filter(|l| l.split('\t').next().is_some_and(|k| k.chars().count() > MAX_TSV_KEY_SCALARS))
        .count();
    assert_eq!(long_rows, 1_209);
    assert_eq!(Lexicon::parse_zh_checked(&tsv).unwrap_err(), LexiconParseError::KeyTooLong);

    let single_syl: String = tsv
        .lines()
        .filter(|l| {
            let mut p = l.split('\t');
            let (Some(k), Some(t), Some(_)) = (p.next(), p.next(), p.next()) else { return false };
            let mut cs = t.chars();
            cs.next().is_some() && cs.next().is_none() && super::text::is_single_syllable(k)
        })
        .map(|l| format!("{l}\n"))
        .collect();
    let lex = Lexicon::parse_zh_checked(&single_syl).expect("single-syllable zh.tsv checked parse");
    assert_eq!(lex.key_count(), 1_361);
    assert_eq!(lex.row_count(), 14_383);
    assert!(lex.homophones("j4").contains(&"\u{5140}".to_string()));
    assert!(lex.homophones("j4").contains(&"\u{FA0C}".to_string()));
    assert!(lex.homophones("cji4").contains(&"\u{55C0}".to_string()));
    assert!(lex.homophones("cji4").contains(&"\u{FA0D}".to_string()));
}

#[test]
fn cp4_memory_poison_and_513_scalar_skip() {
    use super::memory::ReplaceAfterDecodeWithPolicy;

    struct StaticStore(String);
    impl MemoryStore for StaticStore {
        fn lookup(&self, _: &str, _: &str) -> Option<String> {
            Some(self.0.clone())
        }
        fn learn(&mut self, _: &str, _: &str, _: &str) -> LearnOutcome {
            LearnOutcome::Refused
        }
    }

    // 1. Poisoned mutex returns None cleanly (no panic) across all appliers
    let store: SharedStore = Arc::new(Mutex::new(StaticStore("權力".into())));
    let poison_clone = store.clone();
    let _ = std::thread::spawn(move || {
        let _g = poison_clone.lock().unwrap();
        panic!("intentional poison");
    })
    .join();
    assert!(store.is_poisoned());
    let base = vec![Candidate::new("權利", CandidateKind::Sentence)];
    assert_eq!(ReplaceAfterDecode(store.clone()).rerank("k", "", base.clone()), base);
    assert_eq!(ReplaceAfterDecodeWithPolicy::new(store.clone(), true).rerank("k", "", base.clone()), base);
    assert!(HintBeforeDecode(store).hints("k", "").is_empty());

    // 2. 513-scalar memory entry skipped (not truncated) in both modes & normal/fixed-prefix; 512 accepted
    let ok512 = "字".repeat(512);
    let over513 = "字".repeat(513);
    let s512: SharedStore = Arc::new(Mutex::new(StaticStore(ok512.clone())));
    let s513: SharedStore = Arc::new(Mutex::new(StaticStore(over513)));

    assert_eq!(HintBeforeDecode(s512.clone()).hints("k", "").len(), 1);
    assert!(HintBeforeDecode(s513.clone()).hints("k", "").is_empty());
    assert_eq!(ReplaceAfterDecodeWithPolicy::new(s512, true).rerank("k", "", base.clone())[0].text, ok512);
    assert_eq!(ReplaceAfterDecodeWithPolicy::new(s513.clone(), true).rerank("k", "", base.clone()), base);

    // Fixed-prefix Pause reply with 513-scalar memory is skipped cleanly
    let mut core = CompositionCore::with_lexicon(
        settings(true, false),
        super::text::LexiconSource::Bundled,
        Box::new(ReplaceAfterDecodeWithPolicy::new(s513, true)),
    );
    for c in "ji3j4".chars() {
        core.handle(key(c));
    }
    let r0 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    let v0 = core.handle(InputEvent::DecodeReply { id: r0.id, rows: vec![ReplyRow::plain("我誤")] }).display;
    let lock_req = decodes(&core.handle(InputEvent::TapSegment { revision: v0.revision, text: "我".into() }).effects)[0].clone();
    core.handle(InputEvent::DecodeFailed { id: lock_req.id });
    let r1 = decodes(&core.handle(InputEvent::Pause).effects)[0].clone();
    let v1 = core.handle(InputEvent::DecodeReply { id: r1.id, rows: vec![ReplyRow::plain("我兀")] }).display;
    assert_eq!(v1.grains[1].text, "兀");
    assert_eq!(v1.candidates[0], Candidate::new("兀", CandidateKind::Sentence));
}

// ---------------------------------------------------------------- Item 232: long numbers in a mixed draft

/// A backend that answers by the keys of the request and keeps every request. Unknown keys get `other`: what a CoreML
/// or `k2t` model could say, whatever it was asked.
#[derive(Default)]
struct Parts {
    rows: HashMap<String, Vec<String>>,
    other: Vec<String>,
    fail: Option<String>,
    asked: std::cell::RefCell<Vec<DecodeRequest>>,
}

impl Parts {
    fn new(rows: &[(&str, &[&str])], other: &[&str]) -> Parts {
        let list = |v: &[&str]| v.iter().map(|t| t.to_string()).collect::<Vec<_>>();
        Parts { rows: rows.iter().map(|(k, v)| (k.to_string(), list(v))).collect(), other: list(other), ..Parts::default() }
    }

    fn keys(&self) -> Vec<String> {
        self.asked.borrow().iter().map(|r| r.keys.clone()).collect()
    }
}

impl InferenceBackend for Parts {
    fn decode(&self, r: &DecodeRequest) -> Result<Vec<ReplyRow>, DecodeError> {
        assert_eq!(r.touches.len(), r.keys.chars().count());
        self.asked.borrow_mut().push(r.clone());
        if self.fail.as_ref() == Some(&r.keys) {
            return Err(DecodeError::Failed("test".into()));
        }
        let rows = self.rows.get(&r.keys).unwrap_or(&self.other);
        Ok(rows.iter().take(usize::from(r.beam)).map(ReplyRow::plain).collect())
    }
}

const PART_ROWS: &[(&str, &[&str])] = &[
    ("u4", &["意", "易"]),
    ("ji3", &["我", "握"]),
    ("2u04cj84", &["電話", "變化"]),
    ("cl3", &["好", "郝"]),
    ("184184", &["爸爸", "把爸"]),
    ("tel", &["tel", "ter"]),
    ("2k7", &["的"]),
    ("184184ji3", &["爸爸我"]),
];
/// What a whole-sentence decode of `u40912345678` really says (`k2t-v42-int8.tpk`, 2026-12-24), and worse.
const BAD_ROWS: &[&str] = &["740912345678", "以40912345678", "74", "以4"];

/// Types `keys` and sends them, after a pause or at once. Returns the driver, what was sent and all effects.
fn send_draft(sp: bool, keys: &str, model: Parts, pause: bool) -> (Driver<Parts>, Vec<String>, Vec<Effect>) {
    let core = CompositionCore::new(settings(sp, true), lexicon(), Box::new(NoMemory));
    let mut d = Driver::new(core, model, None);
    let mut fx = typ(&mut d, keys);
    if pause {
        fx.extend(d.handle(InputEvent::Pause).effects);
    }
    let s = d.handle(InputEvent::Confirm);
    fx.extend(s.effects.clone());
    if let Some(w) = ready(&s.effects) {
        fx.extend(d.handle(InputEvent::SendPicked { token: w.token }).effects);
    }
    let sent = commits(&fx);
    (d, sent, fx)
}

/// The number is sent as typed and never reaches the backend; the keys on both sides convert; nothing is learned.
#[test]
fn long_number_mixed_draft_is_sent_as_typed() {
    let cases: &[(&str, &str, &[&str])] = &[
        ("u40912345678", "意0912345678", &["u4"]),
        ("ji30912345678", "我0912345678", &["ji3"]),
        ("2u04cj840912345678", "電話0912345678", &["2u04cj84"]),
        ("0912345678cl3", "0912345678好", &["cl3"]),
        ("09123456782k7", "0912345678的", &["2k7"]),
        ("ji30912345678cl3", "我0912345678好", &["ji3", "cl3"]),
        ("ji3 0912345678 cl3", "我 0912345678 好", &["ji3", "cl3"]),
        ("ji302-2345-6789cl3", "我02-2345-6789好", &["ji3", "cl3"]),
        ("ji30912 345 678cl3", "我0912 345 678好", &["ji3", "cl3"]),
        ("ji30912345678cl302-2345-6789u4", "我0912345678好02-2345-6789意", &["ji3", "cl3", "u4"]),
        ("ji30912345678 0223456789", "我0912345678 0223456789", &["ji3"]),
        ("1841840912345678", "1841840912345678", &[]), // only digits with a phone number: as in `composer.rs`
        ("ji30912345678184184", "我0912345678爸爸", &["ji3", "184184"]),
        ("184184ji30912345678", "爸爸我0912345678", &["184184ji3"]),
        ("tel0912345678cl3", "tel0912345678好", &["tel", "cl3"]),
        ("u40912", "意0912", &["u4"]), // still being typed
        ("0912345678", "0912345678", &[]),
        ("0912345678 ", "0912345678 ", &[]),
    ];
    for &(keys, want, asked) in cases {
        for (sp, pause) in [(false, false), (false, true), (true, false), (true, true)] {
            let (d, sent, fx) = send_draft(sp, keys, Parts::new(PART_ROWS, BAD_ROWS), pause);
            assert_eq!(sent, [want], "{keys} pause={pause}");
            assert_eq!(d.backend.keys(), asked, "{keys} pause={pause}");
            assert_eq!(learns(&fx), 0, "{keys}");
            let beam = if pause { 4 } else { 1 };
            assert!(d.backend.asked.borrow().iter().all(|r| r.beam == beam && r.forced_prefix.is_none()));
            assert!(d.core.pending_id().is_none() && d.core.keys().is_empty());
        }
    }
}

/// Tone and initial keys that are digits stay Zhuyin; short numbers go to the model with the keys around them.
#[test]
fn long_number_rule_leaves_zhuyin_digits_and_short_numbers_to_the_model() {
    let cases = [
        ("184184", "爸爸"),
        ("284", "大"),
        ("5k4", "這"),
        ("u4184184", "意爸爸"),
        ("28604", "答案"),
        ("300dj94", "300塊"),
        ("5k42024su06", "這2024年"),
        ("h264cl3", "h264好"),
    ];
    for (keys, text) in cases {
        for pause in [false, true] {
            let (d, sent, _) = send_draft(false, keys, Parts::new(&[(keys, &[text])], &[]), pause);
            assert_eq!((sent, d.backend.keys()), (vec![text.to_string()], vec![keys.to_string()]), "{keys}");
        }
    }
}

/// Whatever a backend answers for the keys before or after a number, no digit joins the number. The next good row
/// wins; with none, those keys are sent as typed.
#[test]
fn long_number_answer_with_extra_digits_is_refused() {
    for pause in [false, true] {
        for bad in ["740912345678", "以40912345678", "意0912345678", "74", "以4", "意７", "意-", "u4", "0912345678意"] {
            let (_, sent, _) = send_draft(false, "u40912345678", Parts::new(&[], &[bad]), pause);
            assert_eq!(sent, ["u40912345678"], "{bad}");
        }
        let (_, sent, _) = send_draft(false, "0912345678cl3", Parts::new(&[], &["9好"]), pause);
        assert_eq!(sent, ["0912345678cl3"]);
    }
    let (mut d, _, _) = send_draft(false, "", Parts::new(&[("u4", &["74", "以4", "意", "易"])], &[]), false);
    typ(&mut d, "u40912345678");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v), ["意0912345678", "易0912345678"]);
    assert_eq!(v.preedit, "意0912345678");
}

/// Two parts: the best row of both, then one part at a time. A click sends the whole draft and learns nothing.
#[test]
fn long_number_rows_join_the_parts() {
    let (mut d, _, _) = send_draft(false, "", Parts::new(PART_ROWS, &[]), false);
    typ(&mut d, "ji30912345678cl3");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v), ["我0912345678好", "握0912345678好", "我0912345678郝"]);
    let kinds: Vec<_> = v.grains.iter().map(|g| (g.text.as_str(), g.start, g.end, g.verbatim)).collect();
    assert_eq!(kinds, [("我", 0, 3, false), ("0912345678", 3, 13, true), ("好", 13, 16, false)]);
    for wrong in ["我好", "我091234567好", "我0912-345-678好", "740912345678好", "我0912345678 9好"] {
        let s = choose(&mut d, wrong, CandidateKind::Sentence);
        assert!(s.effects.is_empty() && s.display == v, "{wrong}: a row without the number is no row");
    }
    let s = choose(&mut d, "握0912345678好", CandidateKind::Sentence);
    assert_eq!((commits(&s.effects), learns(&s.effects)), (vec!["握0912345678好".to_string()], 0));
}

/// A part without an answer keeps its keys; the others still convert. After a failure no other part is asked.
#[test]
fn long_number_part_without_an_answer_keeps_its_keys() {
    for pause in [false, true] {
        let rows = &[("ji3", &["我"][..]), ("cl3", &[][..]), ("u4", &["意"][..])];
        let keys = "ji30912345678cl302-2345-6789u4";
        let (d, sent, _) = send_draft(false, keys, Parts::new(rows, &[]), pause);
        assert_eq!(sent, ["我0912345678cl302-2345-6789意"]);
        assert_eq!(d.backend.keys()[..3], ["ji3", "cl3", "u4"]);

        let mut model = Parts::new(PART_ROWS, &[]);
        model.fail = Some("cl3".into());
        let (d, sent, _) = send_draft(false, keys, model, false);
        assert_eq!(sent, ["我0912345678cl302-2345-6789u4"]);
        assert_eq!(d.backend.keys(), ["ji3", "cl3"]);
    }
    // No answer at all: the same screen and rows as for any other draft.
    let (mut d, _, _) = send_draft(false, "", Parts::new(&[], &[]), false);
    typ(&mut d, "ji30912345678cl3");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!((v.preedit.as_str(), texts(&v)), ("ji30912345678cl3", vec!["ji30912345678cl3".to_string()]));
    // Keys without an answer can be clicked as typed, also Zhuyin digits that touch the number.
    for (rows, want) in [(&[][..], "ji30912345678184184"), (&[("ji3", &["我"][..])][..], "我0912345678184184")] {
        let (mut d, _, _) = send_draft(false, "", Parts::new(rows, &[]), false);
        typ(&mut d, "ji30912345678184184");
        let row = d.handle(InputEvent::Pause).display.candidates[0].clone();
        assert_eq!(row.text, want);
        assert_eq!(commits(&choose(&mut d, want, row.kind).effects), [want]);
    }
}

/// The number is found again after every key: a wrong decode of its first digits does not stay, and a deleted digit
/// gives the keys back.
#[test]
fn long_number_is_found_again_after_every_key() {
    let rows = &[("u409", &["740 9"][..]), ("u4", &["意"][..]), ("184", &["爸"][..])];
    let (mut d, _, _) = send_draft(false, "", Parts::new(rows, &[]), false);
    let numbers = |d: &Driver<Parts>| -> Vec<String> {
        d.core.display().grains.iter().filter(|g| g.verbatim).map(|g| g.text.clone()).collect()
    };
    typ(&mut d, "u409");
    assert_eq!(d.handle(InputEvent::Pause).display.preedit, "740 9");
    typ(&mut d, "12");
    assert_eq!((d.core.display().preedit.as_str(), numbers(&d)), ("u40912", vec!["0912".to_string()]));
    typ(&mut d, "345678");
    assert_eq!(d.handle(InputEvent::Pause).display.preedit, "意0912345678");
    // One digit more is another number; Zhuyin digits after it are not part of it.
    typ(&mut d, "1");
    assert_eq!((d.core.display().preedit.as_str(), numbers(&d)), ("意09123456781", vec!["09123456781".to_string()]));
    typ(&mut d, "84");
    assert_eq!(numbers(&d), ["0912345678"]);
    assert_eq!(d.handle(InputEvent::Pause).display.preedit, "意0912345678爸");
    for _ in 0..3 {
        d.handle(InputEvent::Backspace);
    }
    assert_eq!((d.core.display().preedit.as_str(), numbers(&d)), ("意0912345678", vec!["0912345678".to_string()]));
    for _ in 0..7 {
        d.handle(InputEvent::Backspace);
    }
    assert_eq!((d.core.keys().as_str(), numbers(&d).len()), ("u4091", 0));
}

/// Deleting the character between digits joins them into one number.
#[test]
fn long_number_from_a_deleted_character() {
    let rows = &[("ji30912", &["我0912"][..]), ("ji309cl312", &["我09好12"][..])];
    let (mut d, _, _) = send_draft(false, "", Parts::new(rows, &[]), false);
    typ(&mut d, "ji309cl312");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!((v.preedit.as_str(), v.grains.len()), ("我09好12", 4));
    d.handle(InputEvent::Step(Side::Left));
    d.handle(InputEvent::Step(Side::Left));
    let v = d.handle(InputEvent::Backspace).display;
    assert_eq!((d.core.keys().as_str(), v.preedit.as_str()), ("ji30912", "我0912"));
    assert!(v.grains[1].verbatim && v.grains[1].text == "0912" && !v.framed && v.caret <= v.grains.len());
}

/// iPhone 「分段上字」: a lock may end before or behind the number, and a forced prefix never holds it.
#[test]
fn long_number_with_locks_and_picks() {
    let start = || {
        let (mut d, _, _) = send_draft(true, "", Parts::new(PART_ROWS, &[]), false);
        typ(&mut d, "ji30912345678cl3");
        assert_eq!(d.handle(InputEvent::Pause).display.segments, ["我", "我0912345678"]);
        d.backend.asked.borrow_mut().clear();
        d
    };
    let asked = |d: &Driver<Parts>| -> Vec<(Purpose, String, Option<String>)> {
        d.backend.asked.borrow().iter().map(|r| (r.purpose, r.keys.clone(), r.forced_prefix.clone())).collect()
    };
    for (segment, locked) in [("我", 1), ("我0912345678", 2)] {
        let mut d = start();
        let v = tap_segment(&mut d, segment).display;
        assert_eq!((v.locked, v.preedit.as_str()), (locked, "我0912345678好"));
        assert_eq!(asked(&d), [(Purpose::Lock, "cl3".into(), None)], "{segment}");
        // New keys after the lock: only they are asked for, and the lock and the number stay.
        d.backend.rows.insert("cl3u4".into(), vec!["好意".into()]);
        typ(&mut d, "u4");
        let v = d.handle(InputEvent::Pause).display;
        assert_eq!((v.locked, v.preedit.as_str()), (locked, "我0912345678好意"));
        assert_eq!(asked(&d).last().unwrap(), &(Purpose::Pause, "cl3u4".into(), None));
        assert_eq!(commits(&d.handle(InputEvent::Confirm).effects), ["我0912345678好意"]);
    }
    // A pick behind the number: the forced prefix is the fixed text of that part only.
    let mut d = start();
    d.backend.rows.insert("cl3u4".into(), vec!["好意".into()]);
    typ(&mut d, "u4");
    d.handle(InputEvent::Pause);
    d.backend.asked.borrow_mut().clear();
    d.backend.rows.insert("cl3u4".into(), vec!["易".into()]);
    let v = pick(&mut d, 2, "郝").display;
    assert_eq!(asked(&d), [(Purpose::Recompute, "cl3u4".into(), Some("郝".into()))]);
    assert_eq!(v.preedit, "我0912345678郝易");
    // Only the number is right of the pick or the lock: nothing to ask, nothing to send.
    let (mut d, _, _) = send_draft(true, "", Parts::new(PART_ROWS, &[]), false);
    typ(&mut d, "u40912345678");
    let v = d.handle(InputEvent::Pause).display;
    d.backend.asked.borrow_mut().clear();
    // The number itself takes no other text; `ends_draft` says the same.
    let ev = InputEvent::PickCharacter { revision: v.revision, index: 1, text: "零九".into() };
    assert!(!ends_draft(&v, &ev));
    let s = d.handle(ev);
    assert!(s.effects.is_empty() && s.display == v);
    let s = pick(&mut d, 0, "易");
    assert!(s.effects.is_empty() && s.display.preedit == "易0912345678", "{:?}", s.effects);
    let s = tap_segment(&mut d, "易");
    assert!(s.effects.is_empty() && s.display.locked == 1 && asked(&d).is_empty());
    let s = d.handle(InputEvent::Confirm);
    assert_eq!((commits(&s.effects), learns(&s.effects)), (vec!["易0912345678".to_string()], 0));
}

/// A frame on the number offers the number only.
#[test]
fn long_number_in_a_frame_has_no_other_row() {
    let (mut d, _, _) = send_draft(false, "", Parts::new(PART_ROWS, &[]), false);
    typ(&mut d, "u40912345678");
    d.handle(InputEvent::Pause);
    let v = d.handle(InputEvent::Step(Side::Left)).display;
    assert!(v.framed && texts(&v) == ["0912345678"]);
    for text in ["零九", "0912345679"] {
        assert_eq!(choose(&mut d, text, CandidateKind::Homophone).display, v);
    }
    d.handle(InputEvent::Flick(Dir::Up));
    assert_eq!(d.core.display().preedit, "意0912345678");
}

/// More digits after a lock: the locked keys that are now part of the number unlock, the ones before stay locked.
/// Deleting those digits brings the lock back.
#[test]
fn long_number_unlocks_only_its_own_keys() {
    let lex = Arc::new(Lexicon::parse_zh("ji3\t我\t9\n04\t暗\t9\n"));
    let core = CompositionCore::new(settings(true, true), lex, Box::new(NoMemory));
    let mut d = Driver::new(core, Parts::new(&[("ji30404", &["我暗暗"])], &[]), None);
    typ(&mut d, "ji30404");
    d.handle(InputEvent::Pause);
    let v = tap_segment(&mut d, "我暗").display;
    assert_eq!((v.locked, v.preedit.as_str()), (2, "我暗暗"));
    typ(&mut d, "1");
    let v = d.core.display();
    assert_eq!((v.locked, v.preedit.as_str()), (1, "我04041"));
    let v = d.handle(InputEvent::Backspace).display;
    assert_eq!((v.locked, v.preedit.as_str()), (2, "我暗暗"));
    assert_eq!(d.handle(InputEvent::Backspace).display.locked, 0);
}

/// A remembered row that changes the number is no row; one that keeps it may be row 1.
#[test]
fn long_number_memory_row_keeps_the_number() {
    for (memory, want) in [
        ("易0912345678", "易0912345678"),
        ("易0912345679", "意0912345678"),
        ("740912345678", "意0912345678"),
        ("0912345678", "意0912345678"),
        ("易", "意0912345678"),
    ] {
        let (store, dir) = seeded("long-number", "u40912345678", memory);
        let shared: SharedStore = store;
        let core = CompositionCore::new(settings(false, true), lexicon(), Box::new(ReplaceAfterDecode(shared)));
        let mut d = Driver::new(core, Parts::new(PART_ROWS, &[]), None);
        typ(&mut d, "u40912345678");
        let v = d.handle(InputEvent::Pause).display;
        assert_eq!((v.preedit.as_str(), texts(&v)[0].as_str()), (want, want), "{memory}");
        assert_eq!(commits(&d.handle(InputEvent::Confirm).effects), [want]);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

// ---------------------------------------------------------------- Item 232: the review of 17b4c76d

/// A driver with a temporary `user.json`, `learning` on, and the answers `rows`.
fn stored(name: &str, sp: bool, model: Parts, replace: bool) -> (Driver<Parts>, Arc<Mutex<PersonalMemory>>, PathBuf) {
    let (store, dir) = temp_store(name);
    let shared: SharedStore = store.clone();
    let applier: Box<dyn MemoryApplier> =
        if replace { Box::new(ReplaceAfterDecode(shared.clone())) } else { Box::new(NoMemory) };
    let core = CompositionCore::new(settings(sp, true), lexicon(), applier);
    (Driver::new(core, model, Some(shared)), store, dir)
}

/// Nothing was learned: no call of the store, no entry in it, and none after it is opened again.
fn assert_store_is_empty(d: &Driver<Parts>, store: &Arc<Mutex<PersonalMemory>>, dir: &std::path::Path, why: &str) {
    assert!(d.learned.is_empty(), "{why}: {:?}", d.learned);
    assert!(store.lock().unwrap().list_entries().is_empty(), "{why}");
    let again = PersonalMemory::open_with_now(dir.join("user.json"), Some(NOW)).unwrap();
    assert!(again.list_entries().is_empty(), "{why}: after reopening");
    let file = std::fs::read_to_string(dir.join("user.json")).unwrap_or_default();
    assert!(!file.contains("34"), "{why}: digits on disk");
}

/// Every way to write a phone number in groups: the model never sees it, the draft is sent with it as typed (also the
/// `+` and the brackets), and nothing about the draft is stored.
#[test]
fn long_number_in_groups_stays_whole_private_and_unlearned() {
    let numbers = [
        "09 12 34 56 78",
        "09.12.34.56.78",
        "(02) 23 45 67 89",
        "(02)2345-6789",
        "+886 912 345 678",
        "09 1234 5678",
        "0912 34 56 78",
        "0912 345 184",
    ];
    let (mut d, store, dir) = stored("groups", false, Parts::new(PART_ROWS, &["甲方", "乙方"]), false);
    for number in numbers {
        for (before, after, asked, first, second) in [
            ("u4", "", &["u4"][..], ("意", ""), ("易", "")),
            ("ji3", "cl3", &["ji3", "cl3"], ("我", "好"), ("握", "好")),
            ("", "cl3", &["cl3"], ("", "好"), ("", "郝")),
        ] {
            let keys = format!("{before}{number}{after}");
            let whole = |(a, b): (&str, &str)| format!("{a}{number}{b}");
            for sp in [false, true] {
                d.handle(InputEvent::SetSegmentPrefix(sp));
                // Pause, then the second row; Pause, then Confirm; Confirm at once.
                for way in 0..3 {
                    d.backend.asked.borrow_mut().clear();
                    let mut fx = typ(&mut d, &keys);
                    if way < 2 {
                        let s = d.handle(InputEvent::Pause);
                        assert_eq!(texts(&s.display)[..2], [whole(first), whole(second)], "{keys}");
                        assert!(s.display.grains.iter().any(|g| g.verbatim && g.text == number), "{keys}");
                        fx.extend(s.effects);
                    }
                    let last = match way {
                        0 => choose(&mut d, &whole(second), CandidateKind::Sentence),
                        _ => d.handle(InputEvent::Confirm),
                    };
                    fx.extend(last.effects.clone());
                    if let Some(w) = ready(&last.effects) {
                        fx.extend(d.handle(InputEvent::SendPicked { token: w.token }).effects);
                    }
                    assert_eq!(commits(&fx), [whole(if way == 0 { second } else { first })], "{keys} way {way}");
                    assert_eq!(d.backend.keys(), asked, "{keys} way {way}");
                    assert_eq!(learns(&fx), 0, "{keys} way {way}");
                }
            }
        }
        assert_store_is_empty(&d, &store, &dir, number);
    }
    // Digits that are Zhuyin or a short number are no phone number: the model reads the whole draft, and it learns.
    for keys in ["184184", "284", "5k4", "5k4ek7300dj94", "300dj94"] {
        d.backend.asked.borrow_mut().clear();
        typ(&mut d, keys);
        d.handle(InputEvent::Pause);
        let s = choose(&mut d, "乙方", CandidateKind::Sentence);
        if keys != "184184" {
            assert_eq!((learns(&s.effects), d.backend.keys()), (1, vec![keys.to_string()]), "{keys}");
            assert_eq!(store.lock().unwrap().best_match(keys, "").map(|e| e.text).as_deref(), Some("乙方"), "{keys}");
        } else {
            assert_eq!(d.backend.keys(), [keys]); // 爸爸, 把爸: 乙方 is no row
            d.handle(InputEvent::Cancel);
        }
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// `u403186186186`: `has_phone_number` sees a phone number, the segment rule sees Zhuyin (`186` ㄅㄛˊ). The model reads
/// it, but nothing is learned: only `has_phone_number(&keys)` in `learn_ok` stops it.
#[test]
fn learn_gate_phone_number_only_in_keys() {
    for keys in ["u403186186186", "u403286286286", "u403183183183"] {
        assert!(crate::guards::has_phone_number(keys));
        assert!(super::numbers::number_ranges(&keys.chars().collect::<Vec<_>>()).is_empty());
        assert!(!super::numbers::may_hold_grouped_number(keys));
        let (mut d, store, dir) = stored("phone-keys", false, Parts::new(&[(keys, &["甲方", "乙方"])], &[]), false);
        typ(&mut d, keys);
        assert_eq!(texts(&d.handle(InputEvent::Pause).display)[..2], ["甲方", "乙方"]);
        let s = choose(&mut d, "乙方", CandidateKind::Sentence);
        assert_eq!((commits(&s.effects), learns(&s.effects)), (vec!["乙方".to_string()], 0), "{keys}");
        assert_eq!(d.backend.keys(), [keys]);
        assert_store_is_empty(&d, &store, &dir, keys);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// A decode before the number was typed can end in digits. They go back to their keys when the number comes.
#[test]
fn long_number_typed_after_a_decode_gets_no_extra_digits() {
    let bad = ["74", "以4", "0912345678", "74.", "以4)", "以4\u{200B}", "意-", "7"];
    for first in bad {
        for (second, want) in [(first, "u4"), ("意", "意")] {
            for pause in [false, true] {
                for sp in [false, true] {
                    let (mut d, _, _) = send_draft(sp, "", Parts::new(&[("u4", &[first])], &[]), false);
                    typ(&mut d, "u4");
                    assert_eq!(d.handle(InputEvent::Pause).display.preedit, first);
                    typ(&mut d, "0912345678");
                    assert_eq!(d.core.display().preedit, "u40912345678", "{first:?}: back to the keys");
                    d.backend.rows.insert("u4".into(), vec![second.into()]);
                    if pause {
                        d.handle(InputEvent::Pause);
                    }
                    let mut fx = d.handle(InputEvent::Confirm).effects;
                    if let Some(w) = ready(&fx) {
                        fx.extend(d.handle(InputEvent::SendPicked { token: w.token }).effects);
                    }
                    assert_eq!(commits(&fx), [format!("{want}0912345678")], "{first:?} then {second:?}");
                    assert!(d.backend.keys().iter().all(|k| k == "u4"), "{:?}", d.backend.keys());
                    assert_eq!(learns(&fx), 0);
                }
            }
        }
    }
    // A good decode stays, and nothing is asked again.
    let (mut d, _, _) = send_draft(false, "", Parts::new(PART_ROWS, &[]), false);
    typ(&mut d, "u4");
    d.handle(InputEvent::Pause);
    typ(&mut d, "0912345678");
    assert_eq!(commits(&d.handle(InputEvent::Confirm).effects), ["意0912345678"]);
    assert_eq!(d.backend.keys(), ["u4"]);
}

/// Only the part next to the new number goes back to its keys: another part, its pick and its lock stay.
#[test]
fn long_number_recheck_leaves_the_other_parts() {
    let rows = &[("ji3", &["我"][..]), ("u4", &["以4"][..])];
    let (mut d, _, _) = send_draft(true, "", Parts::new(rows, &[]), false);
    typ(&mut d, "ji30912345678u4");
    assert_eq!(d.handle(InputEvent::Pause).display.preedit, "我0912345678以4");
    pick(&mut d, 0, "握");
    assert_eq!(tap_segment(&mut d, "握").display.locked, 1);
    typ(&mut d, "02-2345-6789");
    let v = d.core.display();
    assert_eq!((v.preedit.as_str(), v.locked), ("握0912345678u402-2345-6789", 1));
    assert!(chosen(&v, "握"));
    d.backend.asked.borrow_mut().clear();
    d.backend.rows.insert("u4".into(), vec!["意".into()]);
    assert_eq!(d.handle(InputEvent::Pause).display.preedit, "握0912345678意02-2345-6789");
    assert_eq!(d.backend.keys(), ["u4"]);

    // A locked text that ends in a digit unlocks when a number comes next to it.
    let (mut d, _, _) = send_draft(true, "", Parts::new(&[("ji3su3cl3", &["我你好"])], &[]), false);
    typ(&mut d, "ji3su3cl3");
    d.handle(InputEvent::Pause);
    pick(&mut d, 1, "以4");
    assert_eq!(tap_segment(&mut d, "我以4").display.locked, 2);
    typ(&mut d, "0912345678");
    let v = d.core.display();
    assert_eq!((v.preedit.as_str(), v.locked), ("我以4好0912345678", 2), "好 is between them");
    d.handle(InputEvent::Step(Side::Left));
    d.handle(InputEvent::Step(Side::Left));
    let v = d.handle(InputEvent::Backspace).display;
    assert_eq!((v.preedit.as_str(), v.locked), ("ji3su30912345678", 0));
}

/// Both parts have a bad first row: the first good row of each part makes the sentence.
#[test]
fn long_number_bad_first_rows_of_two_parts() {
    let rows = &[("ji3", &["74", "我", "握"][..]), ("cl3", &["7好", "好"][..])];
    let (mut d, _, _) = send_draft(false, "", Parts::new(rows, &[]), false);
    typ(&mut d, "ji30912345678cl3");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!(texts(&v), ["我0912345678好", "握0912345678好"]);
}

/// Backspace on a homophone lock brings the first text back; next to a number it is checked again.
#[test]
fn long_number_recheck_after_a_lock_is_opened() {
    let lex = Arc::new(Lexicon::parse_zh("u4\t意\t9\nu4\t易\t8\nji3\t我\t9\n"));
    let core = CompositionCore::new(settings(true, true), lex, Box::new(NoMemory));
    let mut d = Driver::new(core, Parts::new(&[("u4", &["意"]), ("u4ji3", &["我"])], &[]), None);
    typ(&mut d, "u4");
    d.handle(InputEvent::Pause);
    let v = pick(&mut d, 0, "以4").display; // no number yet: the pick stands
    assert_eq!(v.preedit, "以4");
    let v = d.handle(InputEvent::TapHomophone { revision: v.revision, text: "易".into() }).display;
    assert_eq!((v.preedit.as_str(), v.locked), ("易", 1));
    typ(&mut d, "ji30912345678");
    let v = d.handle(InputEvent::Pause).display;
    assert_eq!((v.preedit.as_str(), v.locked), ("易我0912345678", 1));
    d.handle(InputEvent::Step(Side::Left));
    d.handle(InputEvent::Step(Side::Left));
    let v = d.handle(InputEvent::Backspace).display;
    assert_eq!((v.preedit.as_str(), v.locked, v.caret), ("易0912345678", 1, 1));
    let v = d.handle(InputEvent::Backspace).display;
    assert_eq!((v.preedit.as_str(), v.locked), ("u40912345678", 0));
}

/// A pick and a homophone tap follow the rule for answers: no digit joins the number, whichever side it is on.
/// `ends_draft` says the same as the core.
#[test]
fn long_number_pick_adds_no_digit() {
    let (mut d, _, _) = send_draft(true, "", Parts::new(PART_ROWS, &[]), false);
    typ(&mut d, "ji30912345678cl3");
    let v = d.handle(InputEvent::Pause).display;
    let refused = [
        (0, "以4"), (0, "74"), (0, "74."), (0, "以4)"), (0, "以4\u{200B}"), (0, "以４"), (0, "意-"),
        (2, "7好"), (2, "7"), (2, ".7好"), (2, "\u{200B}7好"), (2, "-好"), (0, "我0912345678"), (2, "好02-2345-6789"),
    ];
    for (index, text) in refused {
        let ev = InputEvent::PickCharacter { revision: v.revision, index, text: text.into() };
        assert!(!ends_draft(&v, &ev), "{text:?}");
        let s = d.handle(ev);
        assert!(s.effects.is_empty() && s.display == v, "{index} {text:?}: {:?}", s.display.preedit);
    }
    for (index, text) in [(0, "4我"), (2, "郝"), (2, "好7")] {
        let mut copy = Driver::new(d.core.fork(Box::new(NoMemory)), Parts::new(PART_ROWS, &[]), None);
        let ev = InputEvent::PickCharacter { revision: v.revision, index, text: text.into() };
        let ends = ends_draft(&v, &ev);
        let s = copy.handle(ev);
        assert_eq!((ends, ready(&s.effects).is_some()), (index == 2, index == 2), "{text:?}");
        assert_eq!(s.display.grains[index].text, text);
    }
    // A framed character takes no such row either.
    let v = d.handle(InputEvent::Step(Side::Left)).display;
    assert!(v.framed && v.grains[v.caret - 1].text == "好");
    for text in ["7好", "-好"] {
        assert_eq!(choose(&mut d, text, CandidateKind::Homophone).display, v);
    }
}

/// Answers and remembered rows with a digit, then a mark or an invisible character, before the number.
#[test]
fn long_number_rows_with_hidden_digits_are_refused() {
    let digits = ["74.", "以4)", "以4\u{200B}", "以4\u{2060}", "以4 ", "以4。", "以４", "意+", "09\u{200B}12345678"];
    for bad in digits {
        for pause in [false, true] {
            let (_, sent, _) = send_draft(false, "u40912345678", Parts::new(&[], &[bad]), pause);
            assert_eq!(sent, ["u40912345678"], "{bad:?}");
        }
        let (store, dir) = seeded("hidden-digits", "u40912345678", &format!("{bad}0912345678"));
        let shared: SharedStore = store;
        let core = CompositionCore::new(settings(false, true), lexicon(), Box::new(ReplaceAfterDecode(shared)));
        let mut d = Driver::new(core, Parts::new(PART_ROWS, &[]), None);
        typ(&mut d, "u40912345678");
        let v = d.handle(InputEvent::Pause).display;
        assert_eq!(texts(&v), ["意0912345678", "易0912345678"], "{bad:?} from memory");
        assert_eq!(commits(&d.handle(InputEvent::Confirm).effects), ["意0912345678"]);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// An answer that changes the number of characters before the frame: the frame stays on its keys, so Backspace deletes
/// them and never the number.
#[test]
fn long_number_frame_stays_on_its_keys() {
    let moves = [InputEvent::Step(Side::Left), InputEvent::Flick(Dir::Left)];
    let framed = |v: &DisplayState| v.framed.then(|| (v.grains[v.caret - 1].start, v.grains[v.caret - 1].end));
    let answer = |d: &mut Driver<Parts>, rows: &[&str]| -> DisplayState {
        let r = d.held.take().expect("a request");
        d.hold = true;
        let rows = rows.iter().map(|t| ReplyRow::plain(*t)).collect();
        d.handle(InputEvent::DecodeReply { id: r.id, rows }).display
    };
    for step in &moves {
        for (first, second) in [("我們", "好"), ("我", "好"), ("我們大家", "好")] {
            let (mut d, _, _) = send_draft(false, "", Parts::new(&[], &[]), false);
            d.hold = true;
            typ(&mut d, "ji30912345678cl3");
            d.handle(InputEvent::Pause);
            answer(&mut d, &[first]);
            let v = d.handle(step.clone()).display;
            assert_eq!(framed(&v), Some((13, 16)));
            let v = answer(&mut d, &[second]);
            assert_eq!(v.preedit, format!("{first}0912345678{second}"));
            assert_eq!(framed(&v), Some((13, 16)), "{first} {step:?}");
            let v = d.handle(InputEvent::Backspace).display;
            assert_eq!((d.core.keys().as_str(), v.preedit), ("ji30912345678", format!("{first}0912345678")));
        }
        // The first part gets shorter: `ao6`, or `ji3`, has no grain of its own any more, so the frame goes away.
        for (steps, keys) in [(3, (3, 6)), (4, (0, 3))] {
            let (mut d, _, _) = send_draft(false, "", Parts::new(&[], &[]), false);
            d.hold = true;
            typ(&mut d, "ji3ao60912345678cl3");
            d.handle(InputEvent::Pause);
            for _ in 1..steps {
                d.handle(step.clone());
            }
            let before = d.handle(step.clone()).display;
            assert_eq!(framed(&before), Some(keys));
            answer(&mut d, &["我"]);
            assert_eq!(rev(&d), before.revision, "only the last answer changes the screen");
            let v = answer(&mut d, &["好"]);
            assert_eq!(v.preedit, "我0912345678好");
            assert_eq!((v.framed, v.caret), (false, v.grains.len()));
            // The rows on the screen are other rows now: a click on an old one is stale.
            assert_eq!(v.revision, before.revision + 1);
            let text = v.candidates[0].text.clone();
            let old = InputEvent::ChooseCandidate { revision: before.revision, text, kind: CandidateKind::Homophone };
            assert!(d.handle(old).effects.is_empty());
            d.handle(InputEvent::Backspace);
            assert_eq!(d.core.keys(), "ji3ao60912345678cl", "the last key, not the number");
        }
    }
}

/// Every row on the screen can be clicked: with its fixed prefix it has at most `MAX_DRAFT_BYTES` bytes, the most an
/// adapter takes back.
#[test]
fn long_number_rows_fit_the_draft_limit() {
    let long = |n: usize| "𠮷".repeat(n);
    let keys = "ji30912345678cl302-2345-6789u4";
    // 我 + 10 + 2048 + 12 + 4 × 505 = 4093 bytes; 506 make 4097, but only 4094 without the 我.
    let (full, fits, over) = (long(512), long(505), long(506));
    let tail = |last: &str| format!("0912345678{full}02-2345-6789{last}");
    assert_eq!(("我".to_string() + &tail(&over)).len(), MAX_DRAFT_BYTES + 1);
    let rows = [("ji3", &["我"][..]), ("cl3", &[&full]), ("u4", &["意", &over, &fits])];
    for sp in [false, true] {
        let (mut d, _, _) = send_draft(sp, "", Parts::new(&rows, &[]), false);
        typ(&mut d, keys);
        let v = d.handle(InputEvent::Pause).display;
        let row = |last: &str| "我".to_string() + &tail(last);
        assert_eq!(texts(&v), [row("意"), row(&fits)]);
        if !sp {
            assert_eq!(commits(&choose(&mut d, &row(&fits), CandidateKind::Sentence).effects), [row(&fits)]);
            continue;
        }
        // After a lock the rows are only the rest, but a click sends the locked text too.
        let v = tap_segment(&mut d, "我").display;
        assert_eq!((v.locked, texts(&v)), (1, vec![tail("意"), tail(&fits)]));
        assert_eq!(commits(&choose(&mut d, &tail(&fits), CandidateKind::Sentence).effects), [row(&fits)]);
    }
    // After a pick the rows are the text behind it, and a click sends the picked text too.
    let rows = [("ji3", &["我"][..]), ("cl3", &["好"]), ("u4", &["意"])];
    let (mut d, _, _) = send_draft(true, "", Parts::new(&rows, &[]), false);
    typ(&mut d, keys);
    d.handle(InputEvent::Pause);
    d.backend.rows.insert("cl3".into(), vec![full.clone()]);
    d.backend.rows.insert("u4".into(), vec!["易".into(), over.clone(), fits.clone()]);
    let v = pick(&mut d, 0, "握").display;
    let bytes: Vec<usize> = texts(&v).iter().map(|t| "握".len() + t.len()).collect();
    assert_eq!(bytes, [31, 2076, 4093], "4097 is too long");
}

// ---------------------------------------------------------------- Item 232: the review of c772f22a

/// Sends `keys` in every way (pause and the second row, pause and `Confirm`, `Confirm` at once) with 「分段上字」 on and
/// off. `parts`: what the model is asked for. Its rows for unknown keys would change a number.
fn assert_number_is_kept(keys: &str, number: &str, parts: &[&str], first: &str, second: &str) {
    let (mut d, store, dir) = stored("kept", false, Parts::new(PART_ROWS, &["替換", "更換"]), false);
    for sp in [false, true] {
        d.handle(InputEvent::SetSegmentPrefix(sp));
        for way in 0..3 {
            d.backend.asked.borrow_mut().clear();
            let mut fx = typ(&mut d, keys);
            if way < 2 {
                let v = d.handle(InputEvent::Pause).display;
                assert_eq!(v.preedit, first, "{keys}");
                assert!(v.grains.iter().any(|g| g.verbatim && g.text.trim() == number), "{keys}: {:?}", v.grains);
                assert!(texts(&v).iter().all(|t| t.contains(number)), "{keys}");
            }
            let last = if way == 0 && first != second { choose(&mut d, second, CandidateKind::Sentence) } else { d.handle(InputEvent::Confirm) };
            fx.extend(last.effects.clone());
            if let Some(w) = ready(&last.effects) {
                fx.extend(d.handle(InputEvent::SendPicked { token: w.token }).effects);
            }
            assert_eq!(commits(&fx), [if way == 0 { second } else { first }], "{keys} way {way}");
            assert_eq!(d.backend.keys(), parts, "{keys} way {way}");
            assert_eq!(learns(&fx), 0, "{keys}");
        }
    }
    assert_store_is_empty(&d, &store, &dir, keys);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Two numbers typed without a gap, the second one with keys that can be Zhuyin (`03` ㄢˇ).
#[test]
fn long_number_two_numbers_without_a_gap() {
    for number in ["09 1234 567803 123 4567", "09 1234 567804 2345 678", "09 1234 567806 123 4567"] {
        assert_number_is_kept(number, number, &[], number, number);
        assert_number_is_kept(&format!("u4{number}"), number, &["u4"], &format!("意{number}"), &format!("易{number}"));
        assert_number_is_kept(&format!("ji3{number}cl3"), number, &["ji3", "cl3"], &format!("我{number}好"), &format!("握{number}好"));

        // Pause after every key, delete back to the first number and type the rest again.
        let keys = format!("u4{number}");
        let (mut d, _, _) = send_draft(false, "", Parts::new(PART_ROWS, &["替換"]), false);
        let pause_and_check = |d: &mut Driver<Parts>| {
            let v = d.handle(InputEvent::Pause).display;
            let mut at = 0;
            for g in &v.grains {
                assert_eq!(g.start, at, "{:?}", v.grains);
                at = g.end;
            }
            assert_eq!(at, d.core.keys().chars().count());
        };
        for ch in keys.chars() {
            d.handle(key(ch));
            pause_and_check(&mut d);
        }
        assert_eq!(d.core.display().preedit, format!("意{number}"));
        for _ in 0..keys.len() - 14 {
            d.handle(InputEvent::Backspace);
            pause_and_check(&mut d);
        }
        assert_eq!((d.core.keys().as_str(), d.core.display().preedit), (&keys[..14], format!("意{}", &number[..12])));
        for ch in keys[14..].chars() {
            d.handle(key(ch));
        }
        d.handle(InputEvent::Pause);
        assert_eq!(commits(&d.handle(InputEvent::Confirm).effects), [format!("意{number}")]);
    }
}

/// The code that starts a call abroad (`002`) is not cut in two when a number from abroad stands before it.
#[test]
fn long_number_two_numbers_from_abroad() {
    let check = |number: String| {
        assert_number_is_kept(&format!("ji3{number}cl3"), &number, &["ji3", "cl3"], &format!("我{number}好"), &format!("握{number}好"));
    };
    for gap in ["", " ", "-", "/"] {
        for first in ["+81 90 1234 5678", "+44 20 7946 0304"] {
            check(format!("{first}{gap}002 81 90 1234 0304"));
        }
        // The area code (`06`) in the second number starts no number of its own.
        for second in ["002 39 06 123 4567", "002 39 06 1234 567", "002 39 02 1234 5678"] {
            for tail in ["84", "8", "0304"] {
                if (second, tail) != ("002 39 02 1234 5678", "0304") { // 16 digits: more than a phone number has
                    check(format!("+65 9123 4567{gap}{second} {tail}"));
                }
            }
        }
    }
}

/// The last group of a number from abroad, and an extension, stay with the number also when they can be Zhuyin.
#[test]
fn long_number_last_group_and_extension_that_read_as_zhuyin() {
    for number in ["+81 90 1234 0304", "+81 90 1234 9394", "+81 90 1234 0305", "02 2345 6789-4", "02 2345 6789-3", "02 2345 6789-6", "02 2345 6789-5", "02-2345-6789-4"] {
        assert_number_is_kept(&format!("ji3{number}cl3"), number, &["ji3", "cl3"], &format!("我{number}好"), &format!("握{number}好"));
        assert_number_is_kept(&format!("ji3{number}"), number, &["ji3"], &format!("我{number}"), &format!("握{number}"));
    }
    for keys in ["ji3+cl3", "1+1", "184184", "5k4ek7300dj94", "ji3-4cl3"] {
        let (d, sent, _) = send_draft(false, keys, Parts::new(&[(keys, &["整串"])], &[]), true);
        assert_eq!((sent, d.backend.keys()), (vec!["整串".to_string()], vec![keys.to_string()]), "{keys}");
    }
}

/// A phone number with any marks between its groups is never learned, in the text and in the keys. Other text is.
#[test]
fn learn_gate_phone_number_with_any_marks() {
    let second_row = |keys: &str, text: &str| {
        let (mut d, store, dir) = stored("marks", false, Parts::new(&[(keys, &["第一", text])], &[]), false);
        typ(&mut d, keys);
        assert_eq!(texts(&d.handle(InputEvent::Pause).display)[..2], ["第一", text], "{keys}");
        let s = choose(&mut d, text, CandidateKind::Sentence);
        assert_eq!(commits(&s.effects), [text], "{keys}");
        assert_eq!(d.backend.keys(), [keys]);
        (d, store, dir, learns(&s.effects))
    };
    for (keys, text) in [
        ("ji3", "09·12·34·56·78"),
        ("ji3", "09。12。34。56。78"),
        ("ji3", "09‧12‧34‧56‧78"),
        ("ji3", "09•12•34•56•78"),
        ("ji3", "09\t12\t34\t56\t78"),
        ("ji3", "09\u{0345}12\u{0345}34\u{0345}56\u{0345}78意"),
        ("ji3", "我0304"),
        ("ji3", "0304意"),
        ("ji3", "０３０４意"),
        ("ji3", "03184意"),
        ("ji3", "030403意"),
        ("ji3", "٠٣٠٤意"),
        ("ji3", "\u{11066}\u{11069}\u{11066}\u{1106a}"),
        ("ji3", "\u{11066}\u{11069}\u{11066}\u{1106a}意"),
        ("ji3", "\u{116da}\u{116dd}\u{116da}\u{116de}"),
        ("ji3", "\u{116da}\u{116dd}\u{116da}\u{116de}意"),
        ("ji309:12:34:56:78cl3", "乙方"),
        ("ji309_12_34_56_78cl3", "乙方"),
    ] {
        let (d, store, dir, learned) = second_row(keys, text);
        assert_eq!(learned, 0, "{keys} {text:?}");
        assert_store_is_empty(&d, &store, &dir, text);
        let _ = std::fs::remove_dir_all(&dir);
    }
    for (keys, text) in [("ji3", "我。"), ("5k42024su06", "這2024年"), ("ji3!cl3", "我！好"), ("5k408:30u4", "這08:30意"), ("184184!184184", "爸爸！爸爸"), ("184184", "爸爸"),
        ("ji3", "意١٢٣٤年"), ("ji3", "意123٤年"), ("ji3", "意२०२४年")] {
        let (_, store, dir, learned) = second_row(keys, text);
        assert_eq!(learned, 1, "{keys} {text}");
        drop(store);
        let again = PersonalMemory::open_with_now(dir.join("user.json"), Some(NOW)).unwrap();
        assert_eq!(again.best_match(keys, "").map(|e| e.text).as_deref(), Some(text));
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// An answer for the keys next to a number brings no phone number of its own, whatever marks it has.
#[test]
fn long_number_answer_with_another_number_is_refused() {
    for bad in ["09·12·34·56·78意", "09。12。34。56。78意", "09:12:34:56:78意", "09_12_34_56_78意", "09\t12\t34\t56\t78意",
        "09\u{0345}12\u{0345}34\u{0345}56\u{0345}78意", "0304意", "０３０４意", "03184意", "030403意", "意4\u{0345}",
        "\u{11066}\u{11069}\u{11066}\u{1106a}", "\u{11066}\u{11069}\u{11066}\u{1106a}意", "\u{116da}\u{116dd}\u{116da}\u{116de}", "\u{116da}\u{116dd}\u{116da}\u{116de}意"] {
        for pause in [false, true] {
            let (_, sent, _) = send_draft(false, "u40912345678", Parts::new(&[], &[bad]), pause);
            assert_eq!(sent, ["u40912345678"], "{bad:?}");
        }
        let (mut d, _, _) = send_draft(false, "", Parts::new(&[("u4", &[bad, "意"])], &[]), false);
        typ(&mut d, "u40912345678");
        assert_eq!(texts(&d.handle(InputEvent::Pause).display), ["意0912345678"], "{bad:?}");
    }
}

/// With a fixed prefix the parts are one request: when one of them has no answer, the screen stays as it is.
#[test]
fn long_number_part_failure_behind_a_fixed_prefix_changes_nothing() {
    for pause in [true, false] {
        for fails in [true, false] {
            let rows = &[("ji3su3", &["我你"][..]), ("cl3", &["好"])];
            let (mut d, _, _) = send_draft(true, "", Parts::new(rows, &[]), false);
            typ(&mut d, "ji3su3");
            d.handle(InputEvent::Pause);
            d.backend.rows.insert("ji3su3".into(), vec!["你".into()]);
            assert_eq!(tap_segment(&mut d, "我").display.preedit, "我你");
            typ(&mut d, "0912345678cl3");
            d.backend.asked.borrow_mut().clear();
            d.backend.rows.insert("ji3su3".into(), vec!["妳".into()]);
            if fails {
                d.backend.fail = Some("cl3".into()); // no answer
            } else {
                d.backend.rows.insert("cl3".into(), vec!["7好".into()]); // no answer that may stand there
            }
            let s = d.handle(if pause { InputEvent::Pause } else { InputEvent::Confirm });
            let asked: Vec<_> = d.backend.asked.borrow().iter().map(|r| (r.keys.clone(), r.forced_prefix.clone())).collect();
            assert_eq!(asked, [("ji3su3".to_string(), Some("我".to_string())), ("cl3".to_string(), None)]);
            assert_eq!((s.display.preedit.as_str(), s.display.locked), ("我你0912345678cl3", 1), "pause {pause} fails {fails}");
            if pause {
                // The next pause has no fixed prefix, so the parts are on their own again.
                d.backend.fail = None;
                d.backend.rows.insert("cl3".into(), vec!["好".into()]);
                d.backend.rows.insert("ji3su3".into(), vec!["我妳".into()]);
                assert_eq!(d.handle(InputEvent::Pause).display.preedit, "我妳0912345678好");
            } else {
                let w = ready(&s.effects).expect("SendReady");
                assert_eq!(commits(&d.handle(InputEvent::SendPicked { token: w.token }).effects), ["我你0912345678cl3"]);
            }
        }
    }
}
