//! Spec 078 CC1: CompositionCore v2 runs every iPhone and shared-core golden case
//! (`contracts/composition-golden/ios/cases.json`, schema in `ios/README.md`) with the mock `mock/ios.json`.
//! It never reads `ios/pending_divergences.json`: no case is exempt.
#![cfg(feature = "composition-v2")]

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde_json::Value;
use taipo_core::composition::*;
use taipo_core::personal_memory::{same_text, PersonalMemory};

fn contracts() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../contracts/composition-golden")
}

fn load(path: &Path) -> Value {
    serde_json::from_str(&std::fs::read_to_string(path).expect("read")).expect("json")
}

struct Mock {
    beam: HashMap<String, Vec<String>>,
    sync: HashMap<String, String>,
    forced: HashMap<String, Vec<String>>,
    scores: HashMap<String, Vec<f32>>,
    lexicon: String,
}

fn str_list(v: &Value) -> Vec<String> {
    v.as_array().expect("array").iter().map(|x| x.as_str().expect("string").to_string()).collect()
}

impl Mock {
    fn load() -> Mock {
        let m = load(&contracts().join("mock/ios.json"));
        let map = |k: &str| -> HashMap<String, Vec<String>> {
            m[k].as_object().expect(k).iter().map(|(k, v)| (k.clone(), str_list(v))).collect()
        };
        Mock {
            beam: map("beam"),
            forced: map("forced"),
            sync: m["sync"].as_object().unwrap().iter().map(|(k, v)| (k.clone(), v.as_str().unwrap().into())).collect(),
            scores: m["scores"]
                .as_object()
                .unwrap()
                .iter()
                .map(|(k, v)| (k.clone(), v.as_array().unwrap().iter().map(|x| x.as_f64().unwrap() as f32).collect()))
                .collect(),
            lexicon: m["lexicon_zh"].as_str().unwrap().to_string(),
        }
    }
}

impl InferenceBackend for Mock {
    fn decode(&self, r: &DecodeRequest) -> Result<Vec<ReplyRow>, DecodeError> {
        let rows: Vec<String> = match (&r.forced_prefix, r.purpose) {
            (Some(p), _) => self.forced.get(&format!("{p}|{}", r.keys)).cloned().unwrap_or_default(),
            (None, Purpose::CommitWait) => self.sync.get(&r.keys).cloned().into_iter().collect(),
            (None, _) => self.beam.get(&r.keys).cloned().unwrap_or_default(),
        };
        let whole = r.forced_prefix.is_none();
        Ok(rows
            .into_iter()
            .map(|text| {
                let margins = if whole { self.scores.get(&format!("{}|{text}", r.keys)).cloned() } else { None };
                ReplyRow { text, margins }
            })
            .collect())
    }
}

#[derive(Clone, Debug, PartialEq)]
struct Snapshot {
    preedit: String,
    committed: Vec<String>,
    candidates: Vec<String>,
    segments: Vec<String>,
    locked_text: String,
    keys: String,
}

struct Run {
    driver: Driver<Mock>,
    store: Arc<Mutex<PersonalMemory>>,
    display: DisplayState,
    committed: Vec<String>,
    cancelled: HashSet<u64>,
    last_consumed: bool,
    last_effects: Vec<Effect>,
    last_token: Option<u64>,
    snapshots: HashMap<String, Snapshot>,
    /// Contract breaks found inside `send`/`user`; `run_case` fails the step that left any.
    errs: Vec<String>,
}

type R<T = ()> = Result<T, String>;

fn locked_text(d: &DisplayState) -> String {
    d.grains[..d.locked].iter().map(|g| g.text.as_str()).collect()
}

impl Run {
    /// Every `CancelDecode` names the decode pending before the event or one this step sent, each at most once.
    fn send(&mut self, ev: InputEvent) -> Step {
        let pending_before = self.driver.core.pending_id();
        let step = self.driver.handle(ev);
        let mut sent = HashSet::new();
        let mut cancelled_now = HashSet::new();
        for fx in &step.effects {
            match fx {
                Effect::Commit(t) => self.committed.push(t.clone()),
                Effect::Decode(req) => {
                    sent.insert(req.id);
                }
                Effect::CancelDecode { id } => {
                    if pending_before != Some(*id) && !sent.contains(id) {
                        self.errs.push(format!("CancelDecode({id}) names no live decode: {:?}", step.effects));
                    }
                    if !cancelled_now.insert(*id) {
                        self.errs.push(format!("CancelDecode({id}) twice: {:?}", step.effects));
                    }
                    self.cancelled.insert(*id);
                }
                _ => {}
            }
        }
        self.display = step.display.clone();
        step
    }

    fn commits(step: &Step) -> usize {
        step.effects.iter().filter(|f| matches!(f, Effect::Commit(_))).count()
    }

    /// A user-level event, with the adapter's send checks played as passed unless `end_check` refuses the second.
    /// Only a tap that `ends_draft` may answer `SendReady{EndOfDraft}`, with exactly the pending cancel before it.
    fn user(&mut self, ev: InputEvent, end_check: Option<&str>) -> R {
        let ends = ends_draft(&self.display, &ev);
        let pending_before = self.driver.core.pending_id();
        let step = self.send(ev);
        let end_ready = step.effects.iter().find_map(|f| match f {
            Effect::SendReady { token, kind: SendKind::EndOfDraft } => Some(*token),
            _ => None,
        });
        match (ends, end_ready) {
            (true, Some(token)) => {
                let mut want: Vec<Effect> = pending_before.map(|id| Effect::CancelDecode { id }).into_iter().collect();
                want.push(Effect::SendReady { token, kind: SendKind::EndOfDraft });
                if step.effects != want {
                    self.errs.push(format!("end-of-draft effects {:?} != {want:?}", step.effects));
                }
            }
            (true, None) => self.errs.push(format!("ends_draft tap without SendReady(EndOfDraft): {:?}", step.effects)),
            (false, Some(_)) => self.errs.push(format!("SendReady(EndOfDraft) from a non-ending event: {:?}", step.effects)),
            (false, None) => {}
        }
        self.last_consumed = step.display.consumed;
        self.last_effects = step.effects.clone();
        let readies: Vec<(u64, SendKind)> = step
            .effects
            .iter()
            .filter_map(|f| match f {
                Effect::SendReady { token, kind } => Some((*token, *kind)),
                _ => None,
            })
            .collect();
        if end_check.is_some() && readies.is_empty() {
            return Err("end_check without SendReady".into());
        }
        let Some(&(token, kind)) = readies.first() else { return Ok(()) };
        if readies.len() > 1 {
            return Err(format!("{} SendReady in one step", readies.len()));
        }
        self.last_token = Some(token);
        if step.display.send_wait != Some(SendWait { token, kind }) {
            return Err(format!("send_wait {:?} != {token}/{kind:?}", step.display.send_wait));
        }
        if Self::commits(&step) > 0 {
            return Err("Commit next to SendReady".into());
        }
        if kind == SendKind::EndOfDraft {
            if step.effects.iter().any(|f| !matches!(f, Effect::SendReady { .. } | Effect::CancelDecode { .. })) {
                return Err(format!("end-of-draft step has other effects: {:?}", step.effects));
            }
            if self.driver.core.keys().is_empty() {
                return Err("end-of-draft step dropped the draft".into());
            }
            if end_check == Some("reject_second") {
                let s = self.send(InputEvent::SendRejected { token });
                if !s.effects.is_empty() || self.driver.core.keys().is_empty() {
                    return Err(format!("SendRejected changed the draft or sent {:?}", s.effects));
                }
                return Ok(());
            }
        } else if end_check.is_some() {
            return Err("end_check on a Confirm wait".into());
        }
        let shown = self.display.preedit.clone();
        let s = self.send(InputEvent::SendPicked { token });
        if Self::commits(&s) != 1
            || s.effects.iter().any(|f| matches!(f, Effect::Decode(_)))
            || !self.driver.core.keys().is_empty()
            || self.committed.last() != Some(&shown)
        {
            return Err(format!("SendPicked must commit {shown:?} once and clear: {:?}", s.effects));
        }
        let again = self.send(InputEvent::SendPicked { token });
        if !again.effects.is_empty() {
            return Err(format!("spent token sent {:?}", again.effects));
        }
        Ok(())
    }

    fn snapshot(&self) -> Snapshot {
        Snapshot {
            preedit: self.display.preedit.clone(),
            committed: self.committed.clone(),
            candidates: self.display.candidates.iter().map(|c| c.text.clone()).collect(),
            segments: self.display.segments.clone(),
            locked_text: locked_text(&self.display),
            keys: self.driver.core.keys(),
        }
    }

    fn held(&self) -> R<DecodeRequest> {
        self.driver.held.clone().ok_or_else(|| "nothing held".to_string())
    }

    fn with_hold(&mut self, ev: InputEvent, purpose: Purpose) -> R {
        self.driver.held = None;
        self.driver.hold = true;
        let r = self.user(ev, None);
        self.driver.hold = false;
        r?;
        match &self.driver.held {
            Some(h) if h.purpose == purpose => Ok(()),
            other => Err(format!("expected a held {purpose:?}, got {other:?}")),
        }
    }

    fn step(&mut self, op: &str, v: &Value) -> R {
        let rev = self.display.revision;
        match op {
            "type" => {
                for ch in v.as_str().unwrap().chars() {
                    self.user(InputEvent::Key { ch, touch: None }, None)?;
                }
            }
            "key" => {
                let ev = match v.as_str().unwrap() {
                    "Backspace" => InputEvent::Backspace,
                    "Space" => InputEvent::Key { ch: ' ', touch: None },
                    "Esc" => InputEvent::Cancel,
                    "Enter" => InputEvent::Confirm,
                    k if k.chars().count() == 1 => InputEvent::Key { ch: k.chars().next().unwrap(), touch: None },
                    k => return Err(format!("unknown key {k}")),
                };
                self.user(ev, None)?;
            }
            "flush" => self.user(InputEvent::Pause, None)?,
            "pause" => {
                self.driver.held = None;
                self.driver.hold = true;
                let r = self.user(InputEvent::Pause, None);
                self.driver.hold = false;
                r?;
            }
            "deliver" => {
                let req = self.driver.held.take().ok_or("deliver: nothing held")?;
                let ev = match self.driver.backend.decode(&req) {
                    Ok(rows) => InputEvent::DecodeReply { id: req.id, rows },
                    Err(_) => InputEvent::DecodeFailed { id: req.id },
                };
                self.user(ev, None)?;
            }
            "fail" => {
                let req = self.held()?;
                self.user(InputEvent::DecodeFailed { id: req.id }, None)?;
            }
            "lock" => {
                let text = v.as_str().unwrap().to_string();
                if !self.display.segments.contains(&text) {
                    return Err(format!("segment {text} not shown: {:?}", self.display.segments));
                }
                self.user(InputEvent::TapSegment { revision: rev, text }, None)?;
            }
            "homophone" => {
                let (text, check) = match v {
                    Value::String(s) => (s.clone(), None),
                    o => (o["text"].as_str().unwrap().to_string(), o["end_check"].as_str().map(String::from)),
                };
                if !self.display.homophones.contains(&text) {
                    return Err(format!("homophone {text} not shown: {:?}", self.display.homophones));
                }
                let ev = InputEvent::TapHomophone { revision: rev, text };
                self.tap(ev, check.as_deref())?;
            }
            "pick" => {
                let at = v["at"].as_u64().unwrap() as usize;
                let text = v["text"].as_str().unwrap().to_string();
                let ev = InputEvent::PickCharacter { revision: rev, index: at - 1, text };
                if v.get("hold").and_then(Value::as_bool) == Some(true) {
                    self.with_hold(ev, Purpose::Recompute)?;
                } else {
                    self.tap(ev, v["end_check"].as_str())?;
                }
            }
            "confirm" => self.user(InputEvent::Confirm, None)?,
            "confirm_hold" => self.with_hold(InputEvent::Confirm, Purpose::CommitWait)?,
            "choose" => {
                let text = v.as_str().unwrap();
                let row = self.display.candidates.iter().find(|c| c.text == text).cloned();
                let row = row.ok_or_else(|| format!("candidate {text} not shown: {:?}", self.display.candidates))?;
                self.user(InputEvent::ChooseCandidate { revision: rev, text: row.text, kind: row.kind }, None)?;
            }
            "flick" => {
                let d = match v.as_str().unwrap() {
                    "left" => Dir::Left,
                    "right" => Dir::Right,
                    "up" => Dir::Up,
                    "down" => Dir::Down,
                    d => return Err(format!("flick {d}")),
                };
                self.user(InputEvent::Flick(d), None)?;
            }
            "step" => {
                let s = match v.as_str().unwrap() {
                    "left" => Side::Left,
                    "right" => Side::Right,
                    s => return Err(format!("step {s}")),
                };
                self.user(InputEvent::Step(s), None)?;
            }
            "segment_prefix" => self.user(InputEvent::SetSegmentPrefix(v.as_bool().unwrap()), None)?,
            "secure" => self.user(InputEvent::SetSecure(v.as_bool().unwrap()), None)?,
            "field_lost" => self.user(InputEvent::FieldLost, None)?,
            "send_picked" => {
                let token = self.last_token.ok_or("send_picked: no SendReady yet")?;
                let s = self.send(InputEvent::SendPicked { token });
                if !s.effects.is_empty() {
                    return Err(format!("stale SendPicked sent {:?}", s.effects));
                }
            }
            "seed" => {
                let (k, t) = (v["keys"].as_str().unwrap(), v["text"].as_str().unwrap());
                self.store.lock().unwrap().record(k, t, "", None, true).map_err(|e| format!("seed: {e:?}"))?;
            }
            "forget" => {
                let (k, t) = (v["keys"].as_str().unwrap(), v["text"].as_str().unwrap());
                let mut store = self.store.lock().unwrap();
                let ids: Vec<String> =
                    store.list_entries().into_iter().filter(|e| e.keys == k && same_text(&e.text, t)).map(|e| e.id).collect();
                if ids.len() != 1 {
                    return Err(format!("forget matched {} entries", ids.len()));
                }
                store.forget(&ids[0], true, None).map_err(|e| format!("forget: {e:?}"))?;
            }
            "reload" => self.store.lock().unwrap().reload().map_err(|e| format!("reload: {e:?}"))?,
            "snapshot" => {
                let snap = self.snapshot();
                self.snapshots.insert(v.as_str().unwrap().to_string(), snap);
            }
            "expect" => self.expect(v)?,
            other => return Err(format!("unknown step op {other}")),
        }
        Ok(())
    }

    /// A pick or homophone tap; `reject_first` plays the adapter's refused first check (the event is not sent).
    fn tap(&mut self, ev: InputEvent, check: Option<&str>) -> R {
        let ends = ends_draft(&self.display, &ev);
        match check {
            Some("reject_first") => {
                if !ends {
                    return Err("reject_first on a tap that is not an end-of-draft send".into());
                }
                Ok(())
            }
            Some("reject_second") | None => {
                if check.is_some() && !ends {
                    return Err("reject_second on a tap that is not an end-of-draft send".into());
                }
                let before = self.committed.len();
                self.user(ev, check)?;
                if ends && check.is_none() && self.committed.len() != before + 1 {
                    return Err("end-of-draft send did not commit once".into());
                }
                Ok(())
            }
            Some(c) => Err(format!("unknown end_check {c}")),
        }
    }

    fn expect(&self, e: &Value) -> R {
        let d = &self.display;
        let cands: Vec<String> = d.candidates.iter().map(|c| c.text.clone()).collect();
        let mut errs = Vec::new();
        let mut check = |ok: bool, what: String| {
            if !ok {
                errs.push(what);
            }
        };
        for (k, v) in e.as_object().unwrap() {
            match k.as_str() {
                "preedit" => check(d.preedit == v.as_str().unwrap(), format!("preedit {:?} != {v}", d.preedit)),
                "committed" => check(self.committed == str_list(v), format!("committed {:?} != {v}", self.committed)),
                "locked_text" => {
                    let l = locked_text(d);
                    check(l == v.as_str().unwrap(), format!("locked_text {l:?} != {v}"))
                }
                "keys" => {
                    let keys = self.driver.core.keys();
                    check(keys == v.as_str().unwrap(), format!("keys {keys:?} != {v}"))
                }
                "segments_contain" => {
                    let want = str_list(v);
                    let ok = if want.is_empty() { d.segments.is_empty() } else { want.iter().all(|s| d.segments.contains(s)) };
                    check(ok, format!("segments {:?} vs {v}", d.segments))
                }
                "framed_text" => {
                    let framed = d.framed.then(|| d.grains[d.caret - 1].text.clone());
                    check(framed.as_deref() == v.as_str(), format!("framed {framed:?} != {v}"))
                }
                "caret" => check(d.caret as u64 == v.as_u64().unwrap(), format!("caret {} != {v}", d.caret)),
                "candidates_first" => {
                    check(cands.first().map(String::as_str) == v.as_str(), format!("candidates {cands:?} first != {v}"))
                }
                "candidates_prefix" => {
                    let want = str_list(v);
                    check(cands.starts_with(&want), format!("candidates {cands:?} prefix != {v}"))
                }
                "candidates_contain" => {
                    check(str_list(v).iter().all(|t| cands.contains(t)), format!("candidates {cands:?} lack {v}"))
                }
                "candidates_not_contain" => {
                    check(str_list(v).iter().all(|t| !cands.contains(t)), format!("candidates {cands:?} hold {v}"))
                }
                "preedit_starts_with" => {
                    check(d.preedit.starts_with(v.as_str().unwrap()), format!("preedit {:?} !starts {v}", d.preedit))
                }
                "preedit_not_contain" => check(
                    str_list(v).iter().all(|t| !d.preedit.contains(t.as_str())),
                    format!("preedit {:?} holds one of {v}", d.preedit),
                ),
                "handled" => {
                    let want = v.as_bool().unwrap();
                    let passed = self.last_effects.iter().any(|f| matches!(f, Effect::PassThrough(_)));
                    check(self.last_consumed == want, format!("handled {} != {want}", self.last_consumed));
                    if want {
                        check(!passed, format!("handled but PassThrough in {:?}", self.last_effects));
                    }
                }
                "user_dict_entries" => {
                    let n = self.store.lock().unwrap().list_entries().len() as u64;
                    check(n == v.as_u64().unwrap(), format!("user_dict_entries {n} != {v}"))
                }
                "entries" => {
                    let mut got: Vec<(String, String)> =
                        self.store.lock().unwrap().list_entries().into_iter().map(|e| (e.keys, e.text)).collect();
                    let mut want: Vec<(String, String)> = v
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|p| (p[0].as_str().unwrap().to_string(), p[1].as_str().unwrap().to_string()))
                        .collect();
                    got.sort();
                    want.sort();
                    check(got == want, format!("entries {got:?} != {want:?}"))
                }
                "learned" => {
                    for (keys, text) in v.as_object().unwrap() {
                        let got = self.store.lock().unwrap().best_match(keys, "").map(|e| e.text);
                        check(got.as_deref() == text.as_str(), format!("learned[{keys}] {got:?} != {text}"))
                    }
                }
                "held" => {
                    let got = self.driver.held.as_ref().map(|h| (h.purpose, h.forced_prefix.clone()));
                    let want = (!v.is_null()).then(|| {
                        let p = match v["purpose"].as_str().unwrap() {
                            "Pause" => Purpose::Pause,
                            "Recompute" => Purpose::Recompute,
                            "CommitWait" => Purpose::CommitWait,
                            _ => Purpose::Lock,
                        };
                        (p, v["forced_prefix"].as_str().map(String::from))
                    });
                    check(got == want, format!("held {got:?} != {want:?}"))
                }
                "held_stale" => {
                    let stale = self.driver.held.as_ref().is_some_and(|h| self.driver.core.pending_id() != Some(h.id));
                    check(stale == v.as_bool().unwrap(), format!("held_stale {stale} != {v}"))
                }
                "held_cancelled" => {
                    let c = self.driver.held.as_ref().is_some_and(|h| {
                        self.cancelled.contains(&h.id) && self.driver.core.pending_id() != Some(h.id)
                    });
                    check(c == v.as_bool().unwrap(), format!("held_cancelled {c} != {v}"))
                }
                "same_as" => {
                    let name = v.as_str().unwrap();
                    let now = self.snapshot();
                    match self.snapshots.get(name) {
                        Some(s) => check(*s == now, format!("same_as {name}: {s:?} != {now:?}")),
                        None => check(false, format!("no snapshot {name}")),
                    }
                }
                other => check(false, format!("unknown expectation {other}")),
            }
        }
        if errs.is_empty() {
            Ok(())
        } else {
            Err(errs.join("; "))
        }
    }
}

fn run_case(case: &Value, mock_lex: &Arc<Lexicon>, base: &Path) -> R {
    let id = case["id"].as_str().unwrap();
    for k in case.as_object().unwrap().keys() {
        if !["id", "group", "description", "force", "config", "mock_model", "steps", "expect", "source", "control"]
            .contains(&k.as_str())
        {
            return Err(format!("unknown case key {k}"));
        }
    }
    let cfg = &case["config"];
    for k in cfg.as_object().unwrap().keys() {
        if !["profile", "segment_prefix", "learning"].contains(&k.as_str()) {
            return Err(format!("unknown config key {k}"));
        }
    }
    let profile = cfg["profile"].as_str().unwrap_or("ios");
    let settings = Settings {
        segment_prefix: cfg["segment_prefix"].as_bool().unwrap_or(false),
        learning: cfg["learning"].as_bool().unwrap_or(profile == "mac"),
    };
    let dir = base.join(id);
    std::fs::create_dir_all(&dir).unwrap();
    let store = Arc::new(Mutex::new(
        PersonalMemory::open_with_now(dir.join("user.json"), Some(1_800_000_000.0)).map_err(|e| format!("{e:?}"))?,
    ));
    let shared: SharedStore = store.clone();
    let core = CompositionCore::new(settings, mock_lex.clone(), Box::new(ReplaceAfterDecode(shared.clone())));
    let mut run = Run {
        driver: Driver::new(core, Mock::load(), Some(shared)),
        store,
        display: DisplayState::default(),
        committed: Vec::new(),
        cancelled: HashSet::new(),
        last_consumed: true,
        last_effects: Vec::new(),
        last_token: None,
        snapshots: HashMap::new(),
        errs: Vec::new(),
    };
    run.display = run.driver.core.display();
    for (i, step) in case["steps"].as_array().unwrap().iter().enumerate() {
        let obj = step.as_object().unwrap();
        if obj.len() != 1 {
            return Err(format!("step {i}: one op per step"));
        }
        let (op, v) = obj.iter().next().unwrap();
        run.step(op, v).map_err(|e| format!("step {} ({op}): {e}", i + 1))?;
        if !run.errs.is_empty() {
            return Err(format!("step {} ({op}): {}", i + 1, run.errs.join("; ")));
        }
        // Spec 078 CC13: IOS-45's two Backspaces at the fixed-prefix edge are eaten, never passed through.
        if id == "IOS-45" && (i == 74 || i == 81) {
            let passed = run.last_effects.contains(&Effect::PassThrough(PassKey::Backspace));
            if op != "key" || !run.display.consumed || passed {
                return Err(format!("step index {i}: IOS-45 edge Backspace must be consumed without PassThrough"));
            }
        }
    }
    run.expect(&case["expect"]).map_err(|e| format!("final expect: {e}"))?;
    // Spec 078 CC3: after IOS-40/41 the undecoded tail stays visible right of 我沒, and 辦 does not come back.
    let p = &run.display.preedit;
    if (id == "IOS-40" || id == "IOS-41") && !(p.starts_with("我沒") && !p.contains('辦') && p != "我沒") {
        return Err(format!("{id}: preedit {p:?} must be 我沒 plus a non-empty tail without 辦"));
    }
    Ok(())
}

#[test]
fn composition_v2_golden() {
    let cases = load(&contracts().join("ios/cases.json"));
    let mock = Mock::load();
    let lex = Arc::new(Lexicon::parse_zh(&mock.lexicon));
    let base = std::env::temp_dir().join(format!("taipo-v2-golden-{}", std::process::id()));
    let list = cases["cases"].as_array().unwrap();
    let mut failures = Vec::new();
    for case in list {
        if case["mock_model"].as_str() != Some("ios") {
            failures.push(format!("{}: mock_model must be ios", case["id"]));
            continue;
        }
        if let Err(e) = run_case(case, &lex, &base) {
            failures.push(format!("{}: {e}", case["id"].as_str().unwrap()));
        }
    }
    let _ = std::fs::remove_dir_all(&base);
    let ids: HashSet<&str> = list.iter().map(|c| c["id"].as_str().unwrap()).collect();
    let mut expected: Vec<String> = (1..=45).map(|i| format!("IOS-{i:02}")).collect();
    expected.extend((1..=10).map(|i| format!("CASE-{i:02}")));
    expected.extend((1..=9).map(|i| format!("SHELL-{i:02}")));
    for id in &expected {
        assert!(ids.contains(id.as_str()), "missing case {id}");
    }
    println!("composition v2 golden: {}/{} passed", list.len() - failures.len(), list.len());
    for f in &failures {
        println!("FAIL {f}");
    }
    assert_eq!(list.len(), 64, "case count");
    assert!(failures.is_empty(), "{} of {} cases failed", failures.len(), list.len());
}
