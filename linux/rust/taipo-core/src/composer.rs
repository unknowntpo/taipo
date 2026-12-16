//! Composition state machine: line-by-line port of `linux/src/taipo_linux/composer.py`.
//! Contract: `tests/fixtures/composer_cases.json` (run by `cargo test` and by the Python ctypes harness).
//!
//! The composer never blocks on inference except the bounded 200 ms Enter commit-wait. Results and
//! timers come back through `on_result` / `on_timer` / `on_voice_text`, called by the driver
//! (`service.rs` in production, `TestDriver` in tests).

use crate::config::Config;
use crate::guards;
use crate::lexicon::Homophones;
use crate::userdict::UserDict;
use std::sync::{Arc, Mutex};

pub type SharedDict = Arc<Mutex<UserDict>>;
use std::collections::VecDeque;
use std::io::Write;
use std::path::PathBuf;
use std::time::Instant;

pub const PAUSE_MS: u64 = 150;
pub const COMMIT_WAIT_MS: u64 = 200;

pub const MOD_SHIFT: u32 = 1;
pub const MOD_CTRL: u32 = 4;
pub const MOD_ALT: u32 = 8;
pub const MOD_SUPER: u32 = 64;

pub const CHANGED_PREEDIT: u32 = 1;
pub const CHANGED_CANDIDATES: u32 = 2;
pub const CHANGED_AUX: u32 = 4;
pub const CHANGED_COMMIT: u32 = 8;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TimerKind {
    Pause,
    Hold,
}

pub trait Backend {
    /// Ask for Beam=`beam` candidates. Returns `Some` when the answer is available at once (test driver).
    fn request(&mut self, gen: u64, keys: &str, beam: usize) -> Option<Vec<String>>;
    /// Greedy within `timeout_ms`, else None (fail-open).
    fn convert_sync(&mut self, gen: u64, keys: &str, timeout_ms: u64) -> Option<String>;
    fn schedule(&mut self, ms: u64, kind: TimerKind) -> u64;
    fn cancel(&mut self, id: u64);
}

/// Result of asking the voice backend to start recording.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoiceStart {
    /// Recording; every later stop/cancel/reply names this request id.
    Started(u64),
    /// Another request (a recording, or a stop still waiting for its text) is in flight.
    Busy,
    Unavailable,
    /// Voice is off in config.json (re-read right before start): do nothing, show nothing.
    Disabled,
}

/// Voice backend. Every request has its own id: a reply is applied only by the composer that holds
/// that id as its pending stop, so a late transcript can never land in another session or after reset.
pub trait Voice {
    fn available(&mut self) -> bool;
    fn start(&mut self) -> VoiceStart;
    /// Stop request `id` and transcribe. `Some(text)` when the result is available at once, else it
    /// arrives via `on_voice_text(id, …)`.
    fn stop(&mut self, id: u64) -> Option<String>;
    fn cancel(&mut self, id: u64);
}

#[derive(Default, Debug, Clone)]
pub struct Ui {
    pub preedit: String,
    pub items: Vec<String>,
    pub cursor: usize,
    pub visible: bool,
    pub aux: String,
    pub commits: VecDeque<String>,
    pub changes: u32,
}

pub struct Composer {
    pub ui: Ui,
    pub cfg: Config,
    pub userdict: Option<SharedDict>,
    pub homophones: Arc<Homophones>,
    pub voice: Option<Box<dyn Voice + Send>>,
    pub log_path: Option<PathBuf>,
    pub keys: String,
    pub english: bool,
    pub secure: bool,
    pub gen: u64,
    pub cands: Vec<String>,
    cands_for: Option<String>,
    pub cursor: usize,
    pub list_open: bool,
    pub recording: bool,
    timer: Option<u64>,
    hold_timer: Option<u64>,
    hold_key: Option<String>,
    shift_alone: bool,
    t_last_key: Option<Instant>,
    /// Request id of the recording in progress.
    voice_req: Option<u64>,
    /// (request id, generation) of a stop waiting for its transcript.
    voice_wait: Option<(u64, u64)>,
}

const SHIFTS: [&str; 2] = ["Shift_L", "Shift_R"];

impl Composer {
    pub fn new(cfg: Config, userdict: Option<SharedDict>, homophones: Arc<Homophones>, log_path: Option<PathBuf>) -> Self {
        Composer {
            ui: Ui::default(),
            cfg,
            userdict,
            homophones,
            voice: None,
            log_path,
            keys: String::new(),
            english: false,
            secure: false,
            gen: 0,
            cands: Vec::new(),
            cands_for: None,
            cursor: 0,
            list_open: false,
            recording: false,
            timer: None,
            hold_timer: None,
            hold_key: None,
            shift_alone: false,
            t_last_key: None,
            voice_req: None,
            voice_wait: None,
        }
    }

    // ------------------------------------------------------------ UI protocol
    fn ui_preedit(&mut self, t: &str) {
        self.ui.preedit = t.to_string();
        self.ui.changes |= CHANGED_PREEDIT;
    }
    fn ui_candidates(&mut self, items: Vec<String>, cursor: usize, visible: bool) {
        self.ui.items = items;
        self.ui.cursor = cursor;
        self.ui.visible = visible;
        self.ui.changes |= CHANGED_CANDIDATES;
    }
    fn ui_commit(&mut self, t: &str) {
        self.ui.commits.push_back(t.to_string());
        self.ui.changes |= CHANGED_COMMIT;
    }
    fn ui_status(&mut self, t: &str) {
        self.ui.aux = t.to_string();
        self.ui.changes |= CHANGED_AUX;
    }

    // ------------------------------------------------------------ public entry
    /// `name` is an X keysym name ("Return", "a"); `ch` the printable char (0 if none).
    pub fn key(&mut self, be: &mut dyn Backend, name: &str, ch: Option<char>, mods: u32, release: bool) -> bool {
        if self.secure {
            return false; // Red Line A
        }
        if self.voice_hotkey_event(be, name, release) {
            return false;
        }
        if SHIFTS.contains(&name) {
            if !release {
                self.shift_alone = true;
                return false;
            }
            if self.shift_alone {
                self.shift_alone = false;
                if self.cfg.shift_toggles_english {
                    self.toggle_english(be);
                }
            }
            return false;
        }
        if release {
            return false;
        }
        self.shift_alone = false;
        if mods & (MOD_CTRL | MOD_ALT | MOD_SUPER) != 0 {
            return false;
        }
        if self.english {
            return false;
        }

        if self.list_open && !self.cands.is_empty() {
            let n = self.cands.len();
            let ps = self.cfg.page_size;
            match name {
                "Down" | "Tab" => {
                    self.cursor = (self.cursor + 1) % n;
                    self.show();
                    return true;
                }
                "Up" | "ISO_Left_Tab" => {
                    self.cursor = (self.cursor + n - 1) % n;
                    self.show();
                    return true;
                }
                "Right" | "Page_Down" | "Next" => {
                    let start = (self.cursor / ps + 1) * ps;
                    self.cursor = if start < n { start } else { 0 };
                    self.show();
                    return true;
                }
                "Left" | "Page_Up" | "Prior" => {
                    let page = self.cursor / ps;
                    self.cursor = if page >= 1 { (page - 1) * ps } else { ((n - 1) / ps) * ps };
                    self.show();
                    return true;
                }
                "space" => {
                    let t = self.cands[self.cursor].clone();
                    let i = self.cursor;
                    self.commit(be, &t, "list", None, i, true);
                    return true;
                }
                _ => {}
            }
            if let Some(c) = ch {
                if ('1'..='9').contains(&c) {
                    let d = c as usize - '0' as usize;
                    let i = (self.cursor / ps) * ps + d - 1;
                    if d <= ps && i < n {
                        let t = self.cands[i].clone();
                        self.commit(be, &t, "digit", None, i, true);
                        return true;
                    }
                }
            }
        }

        match name {
            "Return" | "KP_Enter" => {
                if self.keys.is_empty() {
                    return false;
                }
                self.enter(be);
                return true;
            }
            "Escape" => {
                if self.keys.is_empty() {
                    return false;
                }
                self.reset_state(be);
                return true;
            }
            "BackSpace" => {
                if self.keys.is_empty() {
                    return false;
                }
                let mut k = self.keys.clone();
                k.pop();
                self.edit(be, k);
                return true;
            }
            "Down" | "Tab" if !self.keys.is_empty() => {
                if self.cands_for.as_deref() == Some(self.keys.as_str()) && !self.cands.is_empty() {
                    self.list_open = true;
                    self.cursor = 0;
                    self.show();
                } else {
                    self.list_open = true;
                    self.request_now(be);
                }
                return true;
            }
            _ => {}
        }
        if let Some(c) = ch {
            if (' '..='~').contains(&c) {
                if c == ' ' && self.keys.is_empty() {
                    return false;
                }
                let mut k = self.keys.clone();
                k.push(c);
                self.edit(be, k);
                return true;
            }
        }
        !self.keys.is_empty()
    }

    /// A candidate row clicked in the panel. Same as picking it with 1-9 (an explicit choice).
    pub fn select(&mut self, be: &mut dyn Backend, i: usize) -> bool {
        if self.secure || i >= self.cands.len() {
            return false;
        }
        let t = self.cands[i].clone();
        self.commit(be, &t, "click", None, i, true);
        true
    }

    pub fn toggle_english(&mut self, be: &mut dyn Backend) {
        if !self.keys.is_empty() {
            let k = self.keys.clone();
            self.commit(be, &k, "toggle-raw", None, 0, false);
        }
        self.english = !self.english;
    }

    pub fn set_secure(&mut self, be: &mut dyn Backend, on: bool) {
        if on && !self.secure {
            self.cancel_voice(be);
            self.reset_state(be);
        }
        self.secure = on;
    }

    pub fn reset(&mut self, be: &mut dyn Backend) {
        self.cancel_voice(be);
        self.reset_state(be);
    }

    // ------------------------------------------------------------ driver callbacks
    pub fn on_timer(&mut self, be: &mut dyn Backend, kind: TimerKind, id: u64) {
        match kind {
            TimerKind::Pause if self.timer == Some(id) => {
                self.timer = None;
                self.request_now(be);
            }
            TimerKind::Hold if self.hold_timer == Some(id) => {
                self.hold_timer = None;
                self.voice_begin();
            }
            _ => {}
        }
    }

    pub fn on_result(&mut self, gen: u64, keys: &str, cands: Vec<String>) {
        if gen != self.gen || keys != self.keys || self.secure {
            return; // stale
        }
        let model: Vec<String> = cands.into_iter().filter(|c| !c.is_empty()).collect();
        self.cands = self.build(keys, &model);
        self.cands_for = Some(keys.to_string());
        let first = self.cands[0].clone();
        self.ui_preedit(&first);
        self.show();
    }

    /// Transcript for request `id`. Applied only when `id` is this composer's pending stop and nothing
    /// was typed since; reset, secure entry, focus change and disabling voice drop the pending stop.
    pub fn on_voice_text(&mut self, id: u64, text: &str) {
        let Some((want, gen)) = self.voice_wait else { return };
        if want != id {
            return;
        }
        self.voice_wait = None;
        self.ui_status("");
        if !text.is_empty() && !self.secure && self.keys.is_empty() && gen == self.gen && self.cfg.voice_enabled {
            self.ui_commit(text);
        }
    }

    /// The helper refused or lost request `id` (busy, unavailable, or it exited while recording).
    pub fn on_voice_failed(&mut self, id: u64, busy: bool) {
        if self.voice_req == Some(id) {
            self.voice_req = None;
            self.recording = false;
            self.ui_status(if busy { "語音忙碌中，請稍候再試" } else { "" });
        } else if self.voice_wait.map(|w| w.0) == Some(id) {
            self.voice_wait = None;
            self.ui_status("");
        }
    }

    /// Focus moved to another input field (or away): an armed hold, a recording or a pending
    /// transcript belongs to the old field, so drop it.
    pub fn focus_changed(&mut self, be: &mut dyn Backend) {
        self.cancel_voice(be);
    }

    /// New settings (focus-in reload). Turning voice off cancels an armed hold at once, so a timer
    /// that fires later cannot start recording.
    pub fn apply_config(&mut self, be: &mut dyn Backend, cfg: Config) {
        self.cfg = cfg;
        if !self.cfg.voice_enabled {
            self.cancel_voice(be);
        }
    }

    /// Session teardown: stop any recording and forget the pending transcript.
    pub fn release_voice(&mut self, be: &mut dyn Backend) {
        self.cancel_voice(be);
    }

    pub fn learned(&self, keys: &str) -> Option<String> {
        if !self.cfg.learning {
            return None;
        }
        self.userdict.as_ref().and_then(|u| u.lock().unwrap_or_else(|e| e.into_inner()).best(keys).map(String::from))
    }

    // ------------------------------------------------------------ voice hotkey
    fn voice_on(&mut self) -> bool {
        self.cfg.voice_enabled && self.voice.as_mut().map_or(false, |v| v.available())
    }

    fn voice_hotkey_event(&mut self, be: &mut dyn Backend, name: &str, release: bool) -> bool {
        let hk = self.cfg.voice_hotkey.clone();
        match self.hold_key.clone() {
            None => {
                if release || name != hk || !self.voice_on() || !self.keys.is_empty() {
                    return false;
                }
                self.hold_key = Some(name.to_string());
                self.hold_timer = Some(be.schedule(self.cfg.voice_hold_ms, TimerKind::Hold));
                false
            }
            Some(h) if h == name => {
                if !release {
                    return true; // key repeat
                }
                self.hold_key = None;
                if self.recording {
                    self.voice_end();
                    self.shift_alone = false;
                    return true;
                }
                if let Some(t) = self.hold_timer.take() {
                    be.cancel(t);
                }
                false
            }
            Some(_) => {
                if !release {
                    self.cancel_voice(be);
                }
                false
            }
        }
    }

    fn voice_begin(&mut self) {
        // Re-check everything at fire time: settings may have turned voice off since the hold was armed.
        if self.secure || !self.keys.is_empty() || self.hold_key.is_none() || !self.cfg.voice_enabled {
            return;
        }
        // Held past the threshold: whatever start returns, the release is not a Shift tap.
        self.shift_alone = false;
        let r = self.voice.as_mut().map_or(VoiceStart::Unavailable, |v| v.start());
        match r {
            VoiceStart::Started(id) => {
                self.voice_req = Some(id);
                self.recording = true;
                self.ui_status("🎙 錄音中…放開以辨識");
            }
            VoiceStart::Busy => self.ui_status("語音忙碌中，請稍候再試"),
            VoiceStart::Unavailable => self.ui_status("語音無法使用（請在 taipo-settings 下載模型）"),
            VoiceStart::Disabled => {}
        }
    }

    fn voice_end(&mut self) {
        self.recording = false;
        let Some(id) = self.voice_req.take() else { return };
        self.ui_status("辨識中…");
        self.voice_wait = Some((id, self.gen));
        let r = self.voice.as_mut().and_then(|v| v.stop(id));
        if let Some(text) = r {
            self.on_voice_text(id, &text);
        }
    }

    fn cancel_voice(&mut self, be: &mut dyn Backend) {
        if let Some(t) = self.hold_timer.take() {
            be.cancel(t);
        }
        self.hold_key = None;
        let wait = self.voice_wait.take().map(|w| w.0);
        let waiting = wait.is_some();
        // Cancel both the recording and a stop still waiting for its text, so the service drops
        // the route and a late transcript is never delivered.
        for id in [self.voice_req.take(), wait].into_iter().flatten() {
            if let Some(v) = self.voice.as_mut() {
                v.cancel(id);
            }
        }
        if self.recording || waiting {
            self.recording = false;
            self.ui_status("");
        }
    }

    // ------------------------------------------------------------ internals
    fn edit(&mut self, be: &mut dyn Backend, new: String) {
        self.keys = new;
        self.gen += 1;
        self.list_open = false;
        self.cursor = 0;
        if self.keys.is_empty() {
            self.reset_state(be);
            return;
        }
        if let Some(t) = self.timer.take() {
            be.cancel(t);
        }
        self.t_last_key = Some(Instant::now());
        if guards::is_protected_digits(&self.keys) {
            self.cands = vec![self.keys.clone()];
            self.cands_for = Some(self.keys.clone());
            let k = self.keys.clone();
            self.ui_preedit(&k);
            self.ui_candidates(Vec::new(), 0, false);
            return;
        }
        let d = self.display();
        self.ui_preedit(&d);
        self.ui_candidates(Vec::new(), 0, false);
        self.timer = Some(be.schedule(PAUSE_MS, TimerKind::Pause));
    }

    fn display(&self) -> String {
        if self.cands_for.as_deref() == Some(self.keys.as_str()) && !self.cands.is_empty() {
            self.cands[0].clone()
        } else {
            self.keys.clone()
        }
    }

    fn request_now(&mut self, be: &mut dyn Backend) {
        self.timer = None;
        if self.keys.is_empty() {
            return;
        }
        if self.cands_for.as_deref() == Some(self.keys.as_str()) && !self.cands.is_empty() {
            self.show();
            return;
        }
        let (gen, keys) = (self.gen, self.keys.clone());
        if let Some(c) = be.request(gen, &keys, 4) {
            self.on_result(gen, &keys, c);
        }
    }

    pub fn build(&self, keys: &str, model: &[String]) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        let mut add = |t: &str| {
            if !t.is_empty() && !out.iter().any(|x| x == t) {
                out.push(t.to_string());
            }
        };
        if let Some(l) = self.learned(keys) {
            add(&l);
        }
        if guards::is_verbatim_first(keys) {
            add(keys);
        }
        for c in model {
            add(c);
        }
        for h in self.homophones.lookup(keys) {
            add(h);
        }
        add(keys);
        out
    }

    fn show(&mut self) {
        let (items, cur, vis) = (self.cands.clone(), self.cursor, self.list_open);
        self.ui_candidates(items, cur, vis);
        if self.list_open && !self.cands.is_empty() {
            let t = self.cands[self.cursor].clone();
            self.ui_preedit(&t);
        }
    }

    fn enter(&mut self, be: &mut dyn Backend) {
        let t0 = Instant::now();
        if self.cands_for.as_deref() == Some(self.keys.as_str()) && !self.cands.is_empty() {
            let i = if self.list_open { self.cursor } else { 0 };
            let t = self.cands[i].clone();
            return self.commit(be, &t, "ready", Some(t0), i, false);
        }
        if let Some(l) = self.learned(&self.keys) {
            return self.commit(be, &l, "learned", Some(t0), 0, false);
        }
        if guards::is_verbatim_first(&self.keys) {
            let k = self.keys.clone();
            return self.commit(be, &k, "verbatim", Some(t0), 0, false);
        }
        let (gen, keys) = (self.gen, self.keys.clone());
        match be.convert_sync(gen, &keys, COMMIT_WAIT_MS) {
            Some(t) if !t.is_empty() => self.commit(be, &t, "greedy", Some(t0), 0, false),
            _ => self.commit(be, &keys, "fail-open", Some(t0), 0, false),
        }
    }

    fn commit(&mut self, be: &mut dyn Backend, text: &str, source: &str, t0: Option<Instant>, index: usize, pick: bool) {
        let keys = self.keys.clone();
        self.ui_commit(text);
        let learned = self.maybe_learn(&keys, text, index, pick);
        self.log(&keys, text, source, t0, learned);
        self.reset_state(be);
    }

    /// macOS `commitShown` parity: only an explicit non-#1 choice learns.
    fn maybe_learn(&mut self, keys: &str, text: &str, index: usize, pick: bool) -> bool {
        if self.userdict.is_none() || !self.cfg.learning || self.secure {
            return false;
        }
        if index == 0 || keys.is_empty() || text.is_empty() {
            return false;
        }
        if !pick && guards::is_bare_single_token_ascii(text) {
            return false; // Red Line B
        }
        if guards::is_protected_digits(keys) || guards::is_protected_digits(text) {
            return false;
        }
        if !guards::is_short_auto_learnable(keys, text) {
            return false;
        }
        self.userdict.as_ref().unwrap().lock().unwrap_or_else(|e| e.into_inner()).record(keys, text).is_ok()
    }

    fn reset_state(&mut self, be: &mut dyn Backend) {
        if let Some(t) = self.timer.take() {
            be.cancel(t);
        }
        self.keys.clear();
        self.gen += 1;
        self.cands.clear();
        self.cands_for = None;
        self.cursor = 0;
        self.list_open = false;
        self.ui_preedit("");
        self.ui_candidates(Vec::new(), 0, false);
    }

    /// Latency log, $XDG_STATE_HOME/taipo/commits.jsonl, mode 0600. TAIPO_LOG_TEXT=1 adds keys and
    /// text for debugging, except for anything in the personal dictionary: a commit that was just
    /// learned, a learned row, or any keys the dictionary holds an entry for.
    fn log(&self, keys: &str, text: &str, source: &str, t0: Option<Instant>, learned: bool) {
        let Some(path) = &self.log_path else { return };
        if self.secure {
            return;
        }
        let ms = |t: Instant| (t.elapsed().as_secs_f64() * 10000.0).round() / 10.0;
        let mut rec = serde_json::json!({
            "ts": crate::util::local_timestamp(),
            "source": source,
            "n_keys": keys.chars().count(),
            "commit_wait_ms": t0.map(ms),
            "since_last_key_ms": self.t_last_key.map(ms).unwrap_or(0.0),
        });
        if std::env::var("TAIPO_LOG_TEXT").as_deref() == Ok("1") {
            let personal = learned
                || source == "learned"
                // Any dictionary entry for these keys, not only the top one (a lower-ranked entry or
                // a model candidate equal to one is just as personal).
                || self.userdict.as_ref().is_some_and(|d| d.lock().unwrap_or_else(|e| e.into_inner()).has(keys));
            if personal {
                rec["text_omitted"] = "personal dictionary".into();
            } else {
                rec["keys"] = keys.into();
                rec["text"] = text.into();
            }
        }
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).mode(0o600).open(path) {
            // An older log may have been created 0644: tighten it before writing.
            let _ = f.set_permissions(std::fs::Permissions::from_mode(0o600));
            let _ = writeln!(f, "{rec}");
        }
    }
}
