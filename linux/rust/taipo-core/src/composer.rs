//! Composition state machine. Started as a port of `linux/src/taipo_linux/composer.py` (the Python
//! fallback engine); the review / selection mode below (segment and character focus, in-place
//! retype, Vim keys, `-`/`=` paging) exists only here, so both native engines (IBus, Fcitx5) get it.
//! Contract: `tests/fixtures/composer_cases.json` (run by `cargo test` and by the Python ctypes
//! harness; rows with `"impls": ["rust"]` are native only) and the unit tests at the end of this file.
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
    /// Focused segment or character in `preedit`, as char offsets [start, end) (review mode).
    pub focus: Option<(usize, usize)>,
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
    // ---- review / selection mode (see `Slot`)
    /// The sentence row the review edits (0 unless entered from the open sentence list).
    sel: usize,
    /// User edits by key range; they survive more typing when the new sentence aligns the same keys.
    locks: Vec<Lock>,
    /// Focused slot range [a, b): a segment, or one character.
    focus: Option<(usize, usize)>,
    /// Candidates of the focused range (row 0 = its current text) and the highlighted row.
    choices: Vec<String>,
    choice: usize,
    /// Keys typed in place of the focused range (Backspace in review); None when not retyping.
    retype: Option<String>,
    /// Down/Tab asked for the sentence list before its candidates arrived: open it on arrival. The
    /// list counts as shown only once it is open for the current keys (`list_shown`).
    want_list: bool,
    /// ←/→ pressed before the candidates arrived: apply it on arrival (the first Left focuses).
    pending_nav: Option<bool>,
    /// The personal dictionary supplied part of this composition (a retyped piece or a locked
    /// range with a dictionary entry): the debug log then omits keys and text.
    personal: bool,
}

/// One piece of the shown sentence: a Chinese character with its Zhuyin syllable keys
/// (`keys[k0..k1]`, tone key included), or an opaque run (English, digits, punctuation).
#[derive(Clone, Debug, PartialEq)]
pub struct Slot {
    pub k0: usize,
    pub k1: usize,
    pub text: String,
    pub zh: bool,
}

#[derive(Clone, Debug, PartialEq)]
struct Lock {
    k0: usize,
    k1: usize,
    text: String,
}

const TONES: &[u8] = b"3467 ";

fn is_cjk(c: char) -> bool {
    matches!(c as u32, 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0x20000..=0x2FFFF)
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
            sel: 0,
            locks: Vec::new(),
            focus: None,
            choices: Vec::new(),
            choice: 0,
            retype: None,
            want_list: false,
            pending_nav: None,
            personal: false,
        }
    }

    // ------------------------------------------------------------ UI protocol
    fn ui_preedit(&mut self, t: &str) {
        self.ui.preedit = t.to_string();
        self.ui.focus = None;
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
        if self.retype.is_some() {
            return self.retype_key(be, name, ch);
        }
        // Vim keys only in review / selection (focus or a shown list), never while typing.
        let review = self.focus.is_some() || self.list_shown();
        let vim = self.cfg.vim_mode && review;
        let (name, ch) = match (vim, name) {
            (true, "h") => ("Left", None),
            (true, "l") => ("Right", None),
            (true, "j") => ("Down", None),
            (true, "k") => ("Up", None),
            _ => (name, ch),
        };
        if review {
            if let Some(r) = self.review_key(be, name, ch, vim) {
                return r;
            }
        }

        if self.list_shown() {
            let n = self.rows().len();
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
                "space" => {
                    let i = self.cursor;
                    self.commit_row(be, i, "list", true);
                    return true;
                }
                _ => {}
            }
            if let Some(c) = ch {
                if ('1'..='9').contains(&c) {
                    let d = c as usize - '0' as usize;
                    let i = (self.cursor / ps) * ps + d - 1;
                    if d <= ps && i < n {
                        self.commit_row(be, i, "digit", true);
                        return true;
                    }
                }
            }
        }

        if ch == Some('=') {
            // Item #232 PD-05/PD-27 owner ruling (macOS parity): `=` is not a Zhuyin key on the
            // standard layout. While composing (no review), commit the shown text without learning
            // and pass `=` to the app; with nothing composing, pass it.
            if !self.keys.is_empty() {
                self.enter_with(be, false);
            }
            return false;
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
                    // Not shown until the candidates for these keys arrive (see `on_result`).
                    self.want_list = true;
                    self.request_now(be);
                }
                return true;
            }
            "Left" | "Right" if !self.keys.is_empty() => return self.arrow(be, name == "Left"),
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
        if self.secure {
            return false;
        }
        if self.focus.is_some() && self.list_open {
            // Review: the click replaces only the focused segment / character and keeps composing.
            if i >= self.choices.len() {
                return false;
            }
            self.confirm(i);
            return true;
        }
        // Only a row of the shown list: a stray callback for a hidden or closed list does nothing.
        if !self.list_shown() || i >= self.rows().len() {
            return false;
        }
        self.commit_row(be, i, "click", true);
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
        if self.focus.is_some() || self.retype.is_some() {
            return; // a second reply for these keys: the review already started on the shown list
        }
        let model: Vec<String> = cands.into_iter().filter(|c| !c.is_empty()).collect();
        self.cands = self.build(keys, &model);
        self.cands_for = Some(keys.to_string());
        if self.dict_has(keys) {
            // A learned row may now be shown; later edits (a retype) replace these keys, so remember
            // it until reset.
            self.personal = true;
        }
        if std::mem::take(&mut self.want_list) {
            self.list_open = true;
        }
        self.choices.clear();
        self.sel = 0;
        self.cursor = 0;
        self.show();
        if let Some(left) = self.pending_nav.take() {
            self.arrow_ready(left);
        }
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

    // ------------------------------------------------------------ review / selection mode
    // macOS desktop parity (Sources/TaipoIME/CompositionSession.swift, ReviewSettings.swift), kept
    // to what the Linux composer has: one sentence row plus its Beam alternatives, aligned to the
    // keys syllable by syllable.
    //   ←/→ (list closed): focus the previous / next segment (a Beam-diff word, else one character);
    //       → past the last one leaves review with the edits kept.
    //   ↓/↑/Tab: open, then step, the focused segment's list; on one character it holds every exact
    //       single-syllable homophone. With a list open, ←/→ walk single characters (drill into a word).
    //   -/= and PgUp/PgDn page; 1–9, Space or a click replace only the focused range (locked).
    //   Backspace retypes the focused range in place; Esc cancels the retype, closes the list, then
    //       leaves the focus. Enter commits the whole shown sentence.
    //   vim_mode (off by default; only here, never while typing): h/l = ←/→, j/k = ↓/↑, Tab jumps
    //       to the next ambiguous segment, Space/Enter commit.

    fn ready(&self) -> bool {
        self.cands_for.as_deref() == Some(self.keys.as_str()) && !self.cands.is_empty()
    }

    /// The whole-sentence list is open and holds the candidates of the current keys.
    fn list_shown(&self) -> bool {
        self.list_open && self.ready()
    }

    fn dict_has(&self, keys: &str) -> bool {
        self.userdict.as_ref().is_some_and(|d| d.lock().unwrap_or_else(|e| e.into_inner()).has(keys))
    }

    /// Length of the Zhuyin syllable for `c` at `kb[p..]`: 1–4 keys ending in a tone key, not
    /// starting with one. `member`: `c` must be one of that syllable's exact homophones.
    fn syllable(&self, kb: &[u8], p: usize, c: char, member: bool) -> Option<usize> {
        if p >= kb.len() || TONES.contains(&kb[p]) {
            return None;
        }
        (1..=4).find(|&l| {
            p + l <= kb.len()
                && TONES.contains(&kb[p + l - 1])
                && std::str::from_utf8(&kb[p..p + l]).is_ok_and(|tok| {
                    Homophones::shape_ok(tok) && (!member || self.homophones.lookup(tok).iter().any(|h| h.starts_with(c)))
                })
        })
    }

    /// Splits `text` (a sentence for `keys`) into slots: one per Chinese character with its syllable
    /// keys, one per non-Chinese run. None when the keys do not line up (review is then off).
    pub fn align(&self, keys: &str, text: &str) -> Option<Vec<Slot>> {
        let kb = keys.as_bytes();
        let chars: Vec<char> = text.chars().collect();
        let (mut p, mut i, mut out) = (0, 0, Vec::new());
        while i < chars.len() {
            if is_cjk(chars[i]) {
                let l = self.syllable(kb, p, chars[i], true).or_else(|| self.syllable(kb, p, chars[i], false))?;
                out.push(Slot { k0: p, k1: p + l, text: chars[i].to_string(), zh: true });
                p += l;
                i += 1;
                continue;
            }
            let j = (i..chars.len()).find(|&j| is_cjk(chars[j])).unwrap_or(chars.len());
            let q = if j == chars.len() {
                kb.len()
            } else {
                let find = |member| (p..kb.len()).find(|&q| self.syllable(kb, q, chars[j], member).is_some());
                find(true).or_else(|| find(false))?
            };
            out.push(Slot { k0: p, k1: q, text: chars[i..j].iter().collect(), zh: false });
            p = q;
            i = j;
        }
        if p < kb.len() {
            if !kb[p..].iter().all(|&c| c == b' ') {
                return None;
            }
            out.push(Slot { k0: p, k1: kb.len(), text: String::new(), zh: false });
        }
        Some(out)
    }

    fn base_slots(&self) -> Option<Vec<Slot>> {
        if !self.ready() {
            return None;
        }
        self.align(&self.keys, &self.cands[self.sel.min(self.cands.len() - 1)])
    }

    /// The reviewed sentence's slots with the user's locks applied.
    fn slots(&self) -> Option<Vec<Slot>> {
        Some(self.apply_locks(self.base_slots()?))
    }

    /// Re-applies the user's locks to `s` wherever the same keys align to Chinese characters.
    fn apply_locks(&self, mut s: Vec<Slot>) -> Vec<Slot> {
        for l in &self.locks {
            let Some(a) = s.iter().position(|x| x.k0 == l.k0) else { continue };
            let Some(b) = s.iter().position(|x| x.k1 == l.k1).map(|b| b + 1) else { continue };
            if a < b && s[a..b].iter().all(|x| x.zh) && l.text.chars().count() == b - a {
                for (x, c) in s[a..b].iter_mut().zip(l.text.chars()) {
                    x.text = c.to_string();
                }
            }
        }
        s
    }

    /// `text` (a sentence for the current keys) with the locks applied; as is when it does not align.
    fn locked(&self, text: &str) -> String {
        if self.locks.is_empty() {
            return text.to_string();
        }
        match self.align(&self.keys, text) {
            Some(s) => self.apply_locks(s).iter().map(|x| x.text.as_str()).collect(),
            None => text.to_string(),
        }
    }

    /// The whole-sentence rows as shown: locks applied, duplicates dropped (first one kept). Each
    /// with the index of its sentence in `cands`. `cursor` indexes this list.
    fn rows(&self) -> Vec<(String, usize)> {
        let mut out: Vec<(String, usize)> = Vec::new();
        for (i, c) in self.cands.iter().enumerate() {
            let t = self.locked(c);
            if !out.iter().any(|r| r.0 == t) {
                out.push((t, i));
            }
        }
        out
    }

    /// Shown row `i`: (text, sentence index in `cands`).
    fn row(&self, i: usize) -> (String, usize) {
        let mut r = self.rows();
        let i = i.min(r.len().saturating_sub(1));
        if r.is_empty() {
            return (String::new(), 0);
        }
        r.swap_remove(i)
    }

    /// Commits shown row `i`. It learns only when the text differs from the plain top sentence.
    fn commit_row(&mut self, be: &mut dyn Backend, i: usize, source: &str, pick: bool) {
        let (t, _) = self.row(i);
        let index = (t != self.cands[0]) as usize;
        self.commit(be, &t, source, None, index, pick);
    }

    /// Every sentence row that aligns to the same syllables as `base` (Beam alternatives).
    fn alts(&self, base: &[Slot]) -> Vec<Vec<Slot>> {
        let same = |al: &Vec<Slot>| al.len() == base.len() && al.iter().zip(base).all(|(x, y)| x.k0 == y.k0 && x.k1 == y.k1 && x.zh == y.zh);
        self.cands.iter().filter_map(|c| self.align(&self.keys, c)).filter(same).collect()
    }

    /// Editable segments in order, (start, end, ambiguous): runs where a Beam alternative differs
    /// form one word segment (ambiguous); every other Chinese character is its own segment.
    fn segments(&self) -> Vec<(usize, usize, bool)> {
        let Some(base) = self.base_slots() else { return Vec::new() };
        let diff = |al: &[Slot], i: usize| base[i].zh && al[i].text != base[i].text;
        let mut ranges: Vec<(usize, usize)> = Vec::new();
        for al in self.alts(&base) {
            let mut i = 0;
            while i < base.len() {
                if !diff(&al, i) {
                    i += 1;
                    continue;
                }
                let st = i;
                while i < base.len() && diff(&al, i) {
                    i += 1;
                }
                ranges.push((st, i));
            }
        }
        ranges.sort();
        let mut merged: Vec<(usize, usize)> = Vec::new();
        for r in ranges {
            match merged.last_mut() {
                Some(m) if r.0 < m.1 => m.1 = m.1.max(r.1),
                _ => merged.push(r),
            }
        }
        let (mut out, mut i) = (Vec::new(), 0);
        while i < base.len() {
            if let Some(r) = merged.iter().find(|r| r.0 == i) {
                out.push((r.0, r.1, true));
                i = r.1;
            } else {
                if base[i].zh {
                    out.push((i, i + 1, false));
                }
                i += 1;
            }
        }
        out
    }

    /// Candidates for slots [a, b): its current text, a learned row for its keys, the Beam
    /// alternatives' text there, and on one character all exact single-syllable homophones.
    fn choices_for(&self, slots: &[Slot], a: usize, b: usize) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        let mut add = |t: String| {
            if t.chars().count() == b - a && !out.contains(&t) {
                out.push(t);
            }
        };
        add(slots[a..b].iter().map(|s| s.text.as_str()).collect());
        let keys = &self.keys[slots[a].k0..slots[b - 1].k1];
        if let Some(l) = self.learned(keys) {
            add(l);
        }
        if let Some(base) = self.base_slots() {
            for al in self.alts(&base) {
                add(al[a..b].iter().map(|s| s.text.as_str()).collect());
            }
        }
        if b - a == 1 {
            for h in self.homophones.lookup(keys) {
                add(h.clone());
            }
        }
        out
    }

    fn open_focus(&mut self, a: usize, b: usize) {
        let Some(slots) = self.slots() else { return };
        self.focus = Some((a, b));
        self.choices = self.choices_for(&slots, a, b);
        self.choice = 0;
        self.list_open = true;
    }

    fn close_list(&mut self) {
        self.list_open = false;
        self.choices.clear();
        self.choice = 0;
    }

    /// Locks `text` over slots [a, b). An older lock it overlaps is split, so the rest of that
    /// word keeps its text.
    fn lock_range(&mut self, a: usize, b: usize, text: String) {
        let Some(slots) = self.slots() else { return };
        let (k0, k1) = (slots[a].k0, slots[b - 1].k1);
        if self.dict_has(&self.keys[k0..k1]) {
            self.personal = true; // the range's list may hold a learned row
        }
        let mut keep: Vec<Lock> = Vec::new();
        for l in std::mem::take(&mut self.locks) {
            if l.k1 <= k0 || l.k0 >= k1 {
                keep.push(l);
                continue;
            }
            for (i, s) in slots.iter().enumerate() {
                if s.zh && s.k0 >= l.k0 && s.k1 <= l.k1 && !(a..b).contains(&i) {
                    keep.push(Lock { k0: s.k0, k1: s.k1, text: s.text.clone() });
                }
            }
        }
        keep.push(Lock { k0, k1, text });
        self.locks = keep;
    }

    /// The highlighted row of an open focused list becomes that range's text.
    fn apply_choice(&mut self) {
        if let (Some((a, b)), true) = (self.focus, self.list_open) {
            if self.choice > 0 && self.choice < self.choices.len() {
                let t = self.choices[self.choice].clone();
                self.lock_range(a, b, t);
            }
        }
    }

    fn confirm(&mut self, i: usize) {
        if i < self.choices.len() {
            self.choice = i;
            self.apply_choice();
        }
        self.close_list();
        self.show();
    }

    /// Preedit text and the focused range in it (char offsets).
    fn render(&self) -> (String, Option<(usize, usize)>) {
        if self.list_shown() && self.focus.is_none() {
            return (self.row(self.cursor).0, None);
        }
        if !self.ready() {
            return (self.keys.clone(), None);
        }
        let Some(slots) = self.slots() else { return (self.cands[self.sel.min(self.cands.len() - 1)].clone(), None) };
        let (mut out, mut focus, mut n, mut i) = (String::new(), None, 0, 0);
        while i < slots.len() {
            if let Some((a, b)) = self.focus.filter(|f| f.0 == i) {
                let t = match (&self.retype, self.list_open && self.choice < self.choices.len()) {
                    (Some(r), _) => r.clone(),
                    (None, true) => self.choices[self.choice].clone(),
                    _ => slots[a..b].iter().map(|s| s.text.as_str()).collect(),
                };
                let c = t.chars().count();
                focus = Some((n, n + c));
                n += c;
                out.push_str(&t);
                i = b;
                continue;
            }
            n += slots[i].text.chars().count();
            out.push_str(&slots[i].text);
            i += 1;
        }
        (out, focus)
    }

    /// ←/→ (Vim h/l). Before the candidates arrive the key is kept and applied on arrival.
    fn arrow(&mut self, be: &mut dyn Backend, left: bool) -> bool {
        if self.keys.is_empty() {
            return false;
        }
        if !self.ready() {
            self.pending_nav = Some(left);
            self.request_now(be);
            return true;
        }
        self.arrow_ready(left);
        true
    }

    fn arrow_ready(&mut self, left: bool) {
        if self.list_open && self.focus.is_none() {
            self.sel = self.row(self.cursor).1; // the highlighted sentence is the one reviewed
        }
        let Some(slots) = self.slots() else { return };
        let chars: Vec<usize> = (0..slots.len()).filter(|&i| slots[i].zh).collect();
        if chars.is_empty() {
            return;
        }
        if self.list_open {
            // TB23 parity: with a list open, walk single characters and keep the list open.
            let (lo, hi) = self.focus.map_or((chars[0], chars[chars.len() - 1]), |(a, b)| (a, b - 1));
            self.apply_choice();
            let t = if left {
                chars.iter().rev().find(|&&c| c < hi).or_else(|| chars.iter().find(|&&c| c >= lo))
            } else {
                chars.iter().find(|&&c| c > hi).or_else(|| chars.iter().rev().find(|&&c| c <= hi))
            };
            let t = *t.unwrap_or(&chars[0]);
            self.open_focus(t, t + 1);
        } else {
            // Item #232 PD-08 owner ruling: with the list closed, ←/→ walk single characters. The
            // first ← focuses the last character; ← at the first one stays; → past the last one
            // leaves review with the edits kept.
            let next = match self.focus {
                None if left => chars.last().copied(),
                None => return,
                Some((a, _)) if left => chars.iter().rev().find(|&&c| c < a).or_else(|| chars.first()).copied(),
                Some((_, b)) => chars.iter().find(|&&c| c >= b).copied(),
            };
            self.focus = next.map(|t| (t, t + 1));
            self.close_list();
        }
        self.show();
    }

    /// The segment after the focused one (wrapping); `ambiguous` prefers Beam-diff segments.
    fn next_segment(&self, ambiguous: bool) -> Option<(usize, usize)> {
        let segs = self.segments();
        let n = segs.len();
        let cur = self.focus.and_then(|(a, _)| segs.iter().position(|s| s.0 <= a && a < s.1));
        let order: Vec<usize> = (1..=n).map(|d| (cur.unwrap_or(n - 1) + d) % n).collect();
        let k = order.iter().find(|&&k| ambiguous && segs[k].2).or(order.first())?;
        Some((segs[*k].0, segs[*k].1))
    }

    /// Vim Tab: jump to the next ambiguous segment (else the next one), list closed.
    fn vim_tab(&mut self, be: &mut dyn Backend) -> bool {
        if !self.ready() {
            self.request_now(be);
            return true;
        }
        if self.list_open && self.focus.is_none() {
            self.sel = self.row(self.cursor).1;
        }
        self.apply_choice();
        if let Some(f) = self.next_segment(true) {
            self.focus = Some(f);
            self.close_list();
        }
        self.show();
        true
    }

    fn step(&mut self, delta: isize) {
        if let (Some((a, b)), false) = (self.focus, self.list_open) {
            self.open_focus(a, b);
        } else if !self.choices.is_empty() {
            let n = self.choices.len() as isize;
            self.choice = ((self.choice as isize + delta).rem_euclid(n)) as usize;
        }
        self.show();
    }

    /// `-`/`=`, PgUp/PgDn: page the open list (a focused range's list opens first).
    fn page(&mut self, down: bool) {
        if let (Some((a, b)), false) = (self.focus, self.list_open) {
            self.open_focus(a, b);
        }
        let ps = self.cfg.page_size;
        let rows = if self.focus.is_some() { 0 } else { self.rows().len() };
        let (cur, n) = if self.focus.is_some() { (&mut self.choice, self.choices.len()) } else { (&mut self.cursor, rows) };
        if n == 0 || !self.list_open {
            return;
        }
        *cur = if down {
            let start = (*cur / ps + 1) * ps;
            if start < n {
                start
            } else {
                0
            }
        } else {
            let page = *cur / ps;
            if page >= 1 {
                (page - 1) * ps
            } else {
                ((n - 1) / ps) * ps
            }
        };
        self.show();
    }

    /// Keys while focused or with a list open. None: the regular handlers take the key.
    fn review_key(&mut self, be: &mut dyn Backend, name: &str, ch: Option<char>, vim: bool) -> Option<bool> {
        match name {
            "Left" | "Right" => return Some(self.arrow(be, name == "Left")),
            "Page_Up" | "Prior" => {
                self.page(false);
                return Some(true);
            }
            "Page_Down" | "Next" => {
                self.page(true);
                return Some(true);
            }
            "Tab" if vim => return Some(self.vim_tab(be)),
            _ if ch == Some('-') || ch == Some('=') => {
                self.page(ch == Some('='));
                return Some(true);
            }
            _ => {}
        }
        self.focus?;
        match name {
            "Down" | "Tab" => self.step(1),
            "Up" | "ISO_Left_Tab" => self.step(-1),
            "Return" | "KP_Enter" => self.enter(be),
            "space" if vim => self.enter(be),
            "space" if self.list_open => self.confirm(self.choice),
            "space" => {
                // macOS: Space on a segment moves on to the next one and opens its list.
                if let Some((a, b)) = self.next_segment(false) {
                    self.open_focus(a, b);
                }
                self.show();
            }
            "Escape" => {
                if self.list_open {
                    self.close_list();
                } else {
                    self.focus = None;
                }
                self.show();
            }
            "BackSpace" => {
                self.close_list();
                self.retype = Some(String::new());
                self.show();
            }
            _ => match ch {
                Some(c @ '1'..='9') => {
                    let (d, ps) = (c as usize - '0' as usize, self.cfg.page_size);
                    let i = (self.choice / ps) * ps + d - 1;
                    if self.list_open && d <= ps && i < self.choices.len() {
                        self.confirm(i);
                    }
                }
                Some(' '..='~') => {
                    // Typing on: keep the edits, leave review, and let the key compose.
                    self.apply_choice();
                    self.focus = None;
                    self.close_list();
                    return None;
                }
                _ => return None,
            },
        }
        Some(true)
    }

    /// Keys while retyping the focused range in place (entered with Backspace in review).
    fn retype_key(&mut self, be: &mut dyn Backend, name: &str, ch: Option<char>) -> bool {
        let Some(r) = self.retype.as_mut() else { return false };
        match name {
            "Escape" => self.retype = None,
            "BackSpace" => {
                r.pop();
            }
            "Return" | "KP_Enter" => {
                self.enter(be);
                return true;
            }
            _ if ch == Some('=') => {
                // PD-05 (macOS parity): keep the retyped piece, commit without learning, pass `=`.
                self.enter_with(be, false);
                return false;
            }
            "Down" | "Up" | "Tab" | "ISO_Left_Tab" => {
                self.finish_retype(be);
                if let Some((a, b)) = self.focus {
                    self.open_focus(a, b);
                }
            }
            "Left" | "Right" => {
                self.finish_retype(be);
                return self.arrow(be, name == "Left");
            }
            "space" if !r.is_empty() && !TONES.contains(&r.as_bytes()[r.len() - 1]) => r.push(' '),
            "space" => self.finish_retype(be),
            _ => {
                if let Some(c) = ch.filter(|c| (' '..='~').contains(c)) {
                    r.push(c);
                }
            }
        }
        self.show();
        true
    }

    /// Text for retyped keys: a learned row, the top exact homophone, the model (bounded wait),
    /// else the keys as typed.
    fn convert_piece(&mut self, be: &mut dyn Backend, keys: &str) -> String {
        if let Some(l) = self.learned(keys) {
            self.personal = true;
            return l;
        }
        if let Some(h) = self.homophones.lookup(keys).first() {
            return h.clone();
        }
        match be.convert_sync(self.gen, keys, COMMIT_WAIT_MS) {
            Some(t) if !t.is_empty() => t,
            _ => keys.to_string(),
        }
    }

    /// Puts the retyped keys and their text in place of the focused range. The rest of the shown
    /// sentence stays as it was (no new model call), and the new text is locked.
    fn finish_retype(&mut self, be: &mut dyn Backend) {
        let Some(rk) = self.retype.take() else { return };
        let (Some((a, b)), Some(slots)) = (self.focus, self.slots()) else { return };
        if rk.is_empty() {
            return;
        }
        let (k0, k1) = (slots[a].k0, slots[b - 1].k1);
        let text = self.convert_piece(be, &rk);
        let join = |r: &[Slot]| r.iter().map(|s| s.text.as_str()).collect::<String>();
        let sentence = format!("{}{text}{}", join(&slots[..a]), join(&slots[b..]));
        let keys = format!("{}{rk}{}", &self.keys[..k0], &self.keys[k1..]);
        let end = k0 + rk.len();
        let mut locks: Vec<Lock> = Vec::new();
        for l in std::mem::take(&mut self.locks) {
            if l.k1 <= k0 {
                locks.push(l);
            } else if l.k0 >= k1 {
                locks.push(Lock { k0: l.k0 - k1 + end, k1: l.k1 - k1 + end, text: l.text });
            }
        }
        locks.push(Lock { k0, k1: end, text });
        if let Some(t) = self.timer.take() {
            be.cancel(t);
        }
        self.gen += 1; // a reply still on its way is for the old keys
        self.keys = keys.clone();
        self.cands = vec![sentence];
        self.cands_for = Some(keys);
        self.sel = 0;
        self.cursor = 0;
        self.locks = locks;
        self.focus = self.slots().and_then(|s| {
            let a = s.iter().position(|x| x.k0 == k0)?;
            let b = s.iter().position(|x| x.k1 == end)? + 1;
            (a < b && s[a..b].iter().all(|x| x.zh)).then_some((a, b))
        });
        self.close_list();
    }

    // ------------------------------------------------------------ internals
    fn edit(&mut self, be: &mut dyn Backend, new: String) {
        // Typing extends the keys and Backspace shortens them: a lock whose keys are all still
        // there stays, so the next sentence keeps the user's edit where it aligns.
        self.locks.retain(|l| l.k1 <= new.len());
        self.keys = new;
        self.gen += 1;
        self.list_open = false;
        self.cursor = 0;
        self.sel = 0;
        self.focus = None;
        self.choices.clear();
        self.retype = None;
        self.want_list = false;
        self.pending_nav = None;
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
            self.locked(&self.cands[0]) // the cached sentence as review showed it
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
        let learned = self.learned(keys);
        if let Some(l) = &learned {
            add(l);
        }
        if guards::is_verbatim_first(keys) || (learned.is_none() && self.typed_token_first(keys)) {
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

    /// Item #232 PD-02/PD-03 owner ruling (macOS Safeguard 3): a typed initial-consonant token
    /// with no exact Chinese reading keeps its verbatim text #1, so a wrong model rewrite of an
    /// English token (`rex` -> `re`) never wins by default.
    fn typed_token_first(&self, keys: &str) -> bool {
        guards::is_initial_consonant_token(keys) && self.homophones.lookup(&keys.to_ascii_lowercase()).is_empty()
    }

    fn show(&mut self) {
        let (items, cur) = if self.focus.is_some() {
            (self.choices.clone(), self.choice)
        } else {
            // Sentence rows as they would commit: the user's locked edits applied.
            (self.rows().into_iter().map(|r| r.0).collect(), self.cursor)
        };
        let visible = self.list_open && (self.focus.is_some() || self.ready());
        self.ui_candidates(items, cur, visible);
        let (pre, focus) = self.render();
        self.ui_preedit(&pre);
        self.ui.focus = focus;
    }

    fn enter(&mut self, be: &mut dyn Backend) {
        self.enter_with(be, true)
    }

    /// Commits the shown sentence (Enter). `learn` false: a commit that is not the user's choice
    /// (`=` passing through) never learns.
    fn enter_with(&mut self, be: &mut dyn Backend, learn: bool) {
        let t0 = Instant::now();
        let learn = learn as usize;
        self.finish_retype(be);
        if self.ready() {
            if self.list_open && self.focus.is_none() {
                let (t, _) = self.row(self.cursor);
                let index = (t != self.cands[0]) as usize * learn;
                return self.commit(be, &t, "ready", Some(t0), index, false);
            }
            // The shown sentence, with every review edit in it. Learning only when it differs from
            // the top row (an explicit change), and Enter still blocks a bare ASCII token (Red Line B).
            self.apply_choice();
            self.focus = None;
            self.list_open = false;
            let (t, _) = self.render();
            let changed = t != self.cands[0];
            let source = if self.locks.is_empty() { "ready" } else { "review" };
            return self.commit(be, &t, source, Some(t0), changed as usize * learn, false);
        }
        // Not ready (fast Enter): a confirmed edit still applies wherever the keys align, so the
        // commit matches what waiting for the sentence would have shown.
        if let Some(l) = self.learned(&self.keys) {
            let t = self.locked(&l);
            let index = (t != l) as usize * learn;
            return self.commit(be, &t, "learned", Some(t0), index, false);
        }
        if guards::is_verbatim_first(&self.keys) || self.typed_token_first(&self.keys) {
            let k = self.keys.clone();
            return self.commit(be, &k, "verbatim", Some(t0), 0, false);
        }
        let (gen, keys) = (self.gen, self.keys.clone());
        match be.convert_sync(gen, &keys, COMMIT_WAIT_MS) {
            Some(g) if !g.is_empty() => {
                let t = self.locked(&g);
                let (source, index) = if t != g { ("review", learn) } else { ("greedy", 0) };
                self.commit(be, &t, source, Some(t0), index, false)
            }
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
        self.sel = 0;
        self.locks.clear();
        self.focus = None;
        self.choices.clear();
        self.choice = 0;
        self.retype = None;
        self.want_list = false;
        self.pending_nav = None;
        self.personal = false;
        self.ui_preedit("");
        self.ui_candidates(Vec::new(), 0, false);
    }

    /// Latency log, $XDG_STATE_HOME/taipo/commits.jsonl, mode 0600. TAIPO_LOG_TEXT=1 adds keys and
    /// text for debugging, except for anything in the personal dictionary: a commit that was just
    /// learned, a learned row, any keys the dictionary holds an entry for, or a composition the
    /// dictionary supplied part of (a retyped piece, a locked range with an entry).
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
                || self.personal
                || self.locks.iter().any(|l| keys.get(l.k0..l.k1).is_some_and(|k| self.dict_has(k)))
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

#[cfg(test)]
#[path = "composer_explore.rs"]
mod explore;

#[cfg(test)]
impl Composer {
    /// Test-only deep copy for the BFS explorer: the personal dictionary is copied into memory (no
    /// disk writes), voice is dropped, the immutable homophone table is shared.
    fn fork(&self) -> Composer {
        let dict = self.userdict.as_ref().map(|d| Arc::new(Mutex::new(d.lock().unwrap_or_else(|e| e.into_inner()).fork_in_memory())));
        Composer {
            ui: self.ui.clone(),
            cfg: self.cfg.clone(),
            userdict: dict,
            homophones: self.homophones.clone(),
            voice: None,
            log_path: None,
            keys: self.keys.clone(),
            english: self.english,
            secure: self.secure,
            gen: self.gen,
            cands: self.cands.clone(),
            cands_for: self.cands_for.clone(),
            cursor: self.cursor,
            list_open: self.list_open,
            recording: self.recording,
            timer: self.timer,
            hold_timer: self.hold_timer,
            hold_key: self.hold_key.clone(),
            shift_alone: self.shift_alone,
            t_last_key: self.t_last_key,
            voice_req: self.voice_req,
            voice_wait: self.voice_wait,
            sel: self.sel,
            locks: self.locks.clone(),
            focus: self.focus,
            choices: self.choices.clone(),
            choice: self.choice,
            retype: self.retype.clone(),
            want_list: self.want_list,
            pending_nav: self.pending_nav,
            personal: self.personal,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::FakeBackend;

    const LEX: &str = "su3\t你\t9\nsu3\t妳\t5\ncl3\t好\t9\ncl3\t郝\t1\nji3\t我\t9\nm/4\t用\t9\n5j; \t裝\t9\nwl4\t套\t9\nru04\t件\t9\nji \t窩\t9\n";

    fn composer() -> Composer {
        Composer::new(Config::default(), None, Arc::new(Homophones::parse(LEX)), None)
    }

    fn typed(keys: &str, cands: &[&str]) -> (Composer, FakeBackend) {
        let mut c = composer();
        let mut be = FakeBackend::default();
        be.table.insert(keys.into(), cands.iter().map(|s| s.to_string()).collect());
        for ch in keys.chars() {
            c.key(&mut be, if ch == ' ' { "space" } else { "x" }, Some(ch), 0, false);
        }
        c.request_now(&mut be);
        (c, be)
    }

    #[test]
    fn align_mixed_sentence_keeps_english_opaque() {
        let c = composer();
        let s = c.align("ji3m/4 npm 5j; wl4ru04", "我用 npm 裝套件").unwrap();
        let got: Vec<(&str, &str, bool)> = s.iter().map(|x| (&"ji3m/4 npm 5j; wl4ru04"[x.k0..x.k1], x.text.as_str(), x.zh)).collect();
        assert_eq!(
            got,
            [("ji3", "我", true), ("m/4", "用", true), (" npm ", " npm ", false), ("5j; ", "裝", true), ("wl4", "套", true), ("ru04", "件", true)]
        );
        // Tone-1 syllables end with a space key; a trailing space is an empty opaque slot.
        let s = c.align("ji ji3 ", "窩我").unwrap();
        assert_eq!((s[0].k1, s[1].k0, s[1].k1, s.len()), (3, 3, 6, 3));
    }

    #[test]
    fn align_refuses_keys_that_do_not_line_up() {
        let c = composer();
        assert!(c.align("abc", "候選1").is_none()); // no tone key: no syllable
        assert!(c.align("su3cl3", "你").is_none()); // keys left over: review stays off
        assert!(c.align("su3cl3x", "你好").is_none());
        assert_eq!(c.align("su3cl", "你ㄘㄠ").unwrap()[1].text, "ㄘㄠ"); // an unfinished tail is one opaque slot
    }

    #[test]
    fn locking_one_character_of_a_word_keeps_the_other() {
        let (mut c, _be) = typed("su3cl3", &["你好", "妳郝"]);
        assert_eq!(c.segments(), [(0, 2, true)]); // both characters differ: one word segment
        c.lock_range(0, 2, "妳郝".into());
        c.lock_range(1, 2, "好".into());
        assert_eq!(c.render().0, "妳好");
        assert_eq!(c.locks.len(), 2);
    }

    #[test]
    fn retype_shifts_later_locks_by_the_new_key_length() {
        let (mut c, mut be) = typed("su3cl3", &["你好"]);
        c.lock_range(1, 2, "郝".into());
        c.focus = Some((0, 1));
        c.retype = Some("ji3".into());
        c.finish_retype(&mut be);
        assert_eq!((c.keys.as_str(), c.render().0.as_str()), ("ji3cl3", "我郝"));
        assert!(c.locks.contains(&Lock { k0: 3, k1: 6, text: "郝".into() }));
        assert_eq!(c.focus, Some((0, 1)));
    }

    #[test]
    fn retype_uses_the_model_for_keys_without_a_homophone_row() {
        let (mut c, mut be) = typed("su3cl3", &["你好"]);
        be.sync.insert("hk4g4".into(), "測試".into());
        c.focus = Some((1, 2));
        c.retype = Some("hk4g4".into());
        c.finish_retype(&mut be);
        assert_eq!((c.keys.as_str(), c.render().0.as_str()), ("su3hk4g4", "你測試"));
        assert_eq!(c.focus, Some((1, 3)));
    }

    /// The live core: Beam replies arrive later through `on_result`, never at once.
    #[derive(Default)]
    struct AsyncBe {
        sync: std::collections::HashMap<String, String>,
        requests: Vec<String>,
        next: u64,
    }

    impl Backend for AsyncBe {
        fn request(&mut self, _gen: u64, keys: &str, _beam: usize) -> Option<Vec<String>> {
            self.requests.push(keys.to_string());
            None
        }
        fn convert_sync(&mut self, _gen: u64, keys: &str, _timeout_ms: u64) -> Option<String> {
            self.sync.get(keys).cloned()
        }
        fn schedule(&mut self, _ms: u64, _kind: TimerKind) -> u64 {
            self.next += 1;
            self.next
        }
        fn cancel(&mut self, _id: u64) {}
    }

    fn press(c: &mut Composer, be: &mut dyn Backend, name: &str, ch: Option<char>) -> bool {
        c.key(be, name, ch, 0, false)
    }

    fn type_async(c: &mut Composer, be: &mut AsyncBe, keys: &str) {
        for ch in keys.chars() {
            press(c, be, if ch == ' ' { "space" } else { "x" }, Some(ch));
        }
    }

    fn reply(c: &mut Composer, cands: &[&str]) {
        let (gen, keys) = (c.gen, c.keys.clone());
        c.on_result(gen, &keys, cands.iter().map(|s| s.to_string()).collect());
    }

    #[test]
    fn pending_list_does_not_eat_vim_keys() {
        let mut c = composer();
        c.cfg.vim_mode = true;
        let mut be = AsyncBe::default();
        type_async(&mut c, &mut be, "su3");
        press(&mut c, &mut be, "Down", None); // asks for the list; nothing shown yet
        assert!(!c.list_open && c.focus.is_none());
        press(&mut c, &mut be, "j", Some('j'));
        assert_eq!((c.keys.as_str(), c.focus), ("su3j", None)); // j typed, not taken as Down
        reply(&mut c, &["你"]);
        assert!(!c.list_open, "the typing cancelled the list request");
    }

    #[test]
    fn pending_list_opens_on_arrival() {
        let mut c = composer();
        let mut be = AsyncBe::default();
        type_async(&mut c, &mut be, "su3");
        press(&mut c, &mut be, "Down", None);
        assert!(!c.ui.visible);
        reply(&mut c, &["你"]);
        assert!(c.list_open && c.ui.visible && c.ui.items[0] == "你");
    }

    #[test]
    fn space_never_commits_a_stale_list() {
        let mut c = composer();
        let mut be = AsyncBe::default();
        type_async(&mut c, &mut be, "su3");
        press(&mut c, &mut be, "Down", None);
        reply(&mut c, &["你"]);
        press(&mut c, &mut be, "c", Some('c'));
        press(&mut c, &mut be, "Down", None); // list for su3c not arrived yet
        press(&mut c, &mut be, "space", Some(' '));
        assert!(c.ui.commits.is_empty(), "{:?}", c.ui.commits);
        assert_eq!(c.keys, "su3c ");
        assert!(!c.select(&mut be, 0), "a click on the old list does nothing");
    }

    #[test]
    fn early_left_focuses_when_the_sentence_arrives() {
        let mut c = composer();
        let mut be = AsyncBe::default();
        type_async(&mut c, &mut be, "su3cl3");
        assert!(press(&mut c, &mut be, "Left", None));
        assert_eq!(c.focus, None);
        reply(&mut c, &["你好"]);
        assert_eq!((c.focus, c.ui.focus), (Some((1, 2)), Some((1, 2))));
        press(&mut c, &mut be, "Left", None);
        assert_eq!(c.focus, Some((0, 1)), "the next Left moves on, nothing was lost");
    }

    #[test]
    fn duplicate_reply_keeps_review_and_retype() {
        let mut c = composer();
        let mut be = AsyncBe::default();
        type_async(&mut c, &mut be, "su3cl3");
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "Left", None); // two requests for the same keys
        reply(&mut c, &["你好"]);
        assert_eq!(c.focus, Some((1, 2)));
        press(&mut c, &mut be, "BackSpace", None);
        reply(&mut c, &["你好"]); // second reply of the same generation
        assert_eq!((c.retype.as_deref(), c.focus), (Some(""), Some((1, 2))));
        reply(&mut c, &["妳好"]);
        type_async(&mut c, &mut be, "ji3");
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, ["你我"]);
    }

    #[test]
    fn fast_enter_applies_locks_to_the_greedy_sentence() {
        let mut c = composer();
        let mut be = AsyncBe::default();
        be.sync.insert("su3cl3ji3".into(), "你好我".into());
        type_async(&mut c, &mut be, "su3cl3");
        reply(&mut c, &["你好"]);
        c.focus = Some((1, 2));
        c.lock_range(1, 2, "郝".into());
        c.focus = None;
        type_async(&mut c, &mut be, "ji3");
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, ["你郝我"]);
    }

    #[test]
    fn retype_and_locked_ranges_mark_dictionary_use() {
        let dir = std::env::temp_dir().join(format!("taipo-personal-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let dict = Arc::new(Mutex::new(UserDict::open(dir.join("user.json"))));
        dict.lock().unwrap().record("ji3", "婐").unwrap();
        let mut c = Composer::new(Config::default(), Some(dict), Arc::new(Homophones::parse(LEX)), None);
        let mut be = FakeBackend::default();
        be.table.insert("su3cl3".into(), vec!["你好".into()]);
        type_async_fake(&mut c, &mut be, "su3cl3");
        c.focus = Some((1, 2));
        c.retype = Some("ji3".into());
        c.finish_retype(&mut be);
        assert!(c.personal && c.render().0 == "你婐");
        c.reset_state(&mut be);
        assert!(!c.personal);
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn type_async_fake(c: &mut Composer, be: &mut FakeBackend, keys: &str) {
        for ch in keys.chars() {
            press(c, be, "x", Some(ch));
        }
        c.request_now(be);
    }
}
