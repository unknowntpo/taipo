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
use crate::text::is_han;
use crate::userdict::UserDict;
use std::sync::{Arc, Mutex};

pub type SharedDict = Arc<Mutex<UserDict>>;
use std::collections::VecDeque;
use std::io::Write;
use std::path::PathBuf;
use std::time::Instant;

pub const PAUSE_MS: u64 = 150;
pub const COMMIT_WAIT_MS: u64 = 200;
const LONG_DRAFT_SOFT_LIMIT: usize = 142;
const MODEL_KEY_LIMIT: usize = crate::k2t::ENC_LEN - 3; // BOS, domain, EOS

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
    model_ready: bool,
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
    /// The settled start of the sentence: every slot up to the last protected number (always the last
    /// slot here), empty without one. Only the keys after it, the tail, ever go to the model, so a
    /// number is never sent again and the text before it stays as shown.
    head: Vec<Slot>,
    /// Backspace cut into the number that ends `head`: digits typed next go on with that number.
    number_open: bool,
    /// The remaining chunk of a long draft still needs the rule fallback if inference fails.
    rolled_over: bool,
    /// The first run of digits and separators continued across the hard wall.
    carried_number: bool,
}

/// One piece of the shown sentence: a Chinese character with its Zhuyin syllable keys
/// (`keys[k0..k1]`, tone key included), or an opaque run (English, digits, punctuation).
#[derive(Clone, Debug, PartialEq)]
pub struct Slot {
    pub k0: usize,
    pub k1: usize,
    pub text: String,
    pub zh: bool,
    /// A number the user retyped (`guards::is_protected_digits`): always its own keys, verbatim.
    pub protected: bool,
}

/// `slots` moved from key offset `from` to `to`.
fn moved(slots: &[Slot], from: usize, to: usize) -> impl Iterator<Item = Slot> + '_ {
    slots.iter().map(move |s| Slot { k0: s.k0 - from + to, k1: s.k1 - from + to, ..s.clone() })
}

fn text_of(slots: &[Slot]) -> String {
    slots.iter().map(|s| s.text.as_str()).collect()
}

#[derive(Clone, Debug, PartialEq)]
struct Lock {
    k0: usize,
    k1: usize,
    text: String,
    /// The original text per slot before a review pick. Retype locks have no original.
    original: Option<Vec<String>>,
}

#[derive(Clone, Copy)]
enum Learning {
    Disabled,
    Enter { changed_row: bool },
    Pick { changed_row: bool },
}

const TONES: &[u8] = b"3467 ";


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
            model_ready: false,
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
            head: Vec::new(),
            number_open: false,
            rolled_over: false,
            carried_number: false,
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
                    self.commit_row(be, i, "list");
                    return true;
                }
                _ => {}
            }
            if let Some(c @ '1'..='9') = ch {
                let d = c as usize - '0' as usize;
                let i = (self.cursor / ps) * ps + d - 1;
                if d <= ps && i < n {
                    self.commit_row(be, i, "digit");
                }
                // Spec 014: a missing row leaves the list and composition intact.
                return true;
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
                self.roll_over(be, c);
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
        self.commit_row(be, i, "click");
        true
    }

    pub fn toggle_english(&mut self, be: &mut dyn Backend) {
        if !self.keys.is_empty() {
            let k = self.keys.clone();
            self.commit(be, &k, "toggle-raw", None, Learning::Disabled);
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
        if gen != self.gen || keys != self.tail() || self.secure {
            return; // stale
        }
        if self.focus.is_some() || self.retype.is_some() {
            return; // a second reply for these keys: the review already started on the shown list
        }
        let mut model: Vec<String> = cands.into_iter().filter(|c| !c.is_empty()).collect();
        self.model_ready = !model.is_empty();
        if self.needs_long_draft_fallback() && model.is_empty() {
            let slots = self.long_draft_slots(keys, 0);
            model = vec![text_of(&slots)];
        }
        self.cands = self.build(keys, &model).iter().map(|t| self.with_head(t)).collect();
        self.cands_for = Some(self.keys.clone());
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
        if let Some(left) = self.pending_nav.take() {
            self.arrow_ready(left);
        }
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
        self.dictionary_candidate(keys, UserDict::best)
    }

    fn dictionary_candidate(&self, keys: &str, lookup: for<'a> fn(&'a UserDict, &str) -> Option<&'a str>) -> Option<String> {
        if !self.cfg.learning {
            return None;
        }
        let dict = self.userdict.as_ref()?.lock().unwrap_or_else(|e| e.into_inner());
        lookup(&dict, keys).map(String::from)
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
            if is_han(chars[i]) {
                let l = self.syllable(kb, p, chars[i], true).or_else(|| self.syllable(kb, p, chars[i], false))?;
                out.push(Slot { k0: p, k1: p + l, text: chars[i].to_string(), zh: true, protected: false });
                p += l;
                i += 1;
                continue;
            }
            let j = (i..chars.len()).find(|&j| is_han(chars[j])).unwrap_or(chars.len());
            let q = if j == chars.len() {
                kb.len()
            } else {
                let find = |member| (p..kb.len()).find(|&q| self.syllable(kb, q, chars[j], member).is_some());
                find(true).or_else(|| find(false))?
            };
            out.push(Slot { k0: p, k1: q, text: chars[i..j].iter().collect(), zh: false, protected: false });
            p = q;
            i = j;
        }
        if p < kb.len() {
            if !kb[p..].iter().all(|&c| c == b' ') {
                return None;
            }
            out.push(Slot { k0: p, k1: kb.len(), text: String::new(), zh: false, protected: false });
        }
        Some(out)
    }

    /// The keys after `head`: the only ones the model, the dictionary and the homophones see.
    fn tail(&self) -> &str {
        &self.keys[self.head.last().map_or(0, |s| s.k1)..]
    }

    /// The whole sentence for `tail_text`, a text for `tail()`.
    fn with_head(&self, tail_text: &str) -> String {
        text_of(&self.head) + tail_text
    }

    /// Slots of `text`, a whole sentence for the current keys: the settled head as it is, the rest
    /// aligned to the tail keys.
    fn sentence_slots(&self, text: &str) -> Option<Vec<Slot>> {
        let tail = self.align(self.tail(), text.strip_prefix(text_of(&self.head).as_str())?)?;
        let at = self.keys.len() - self.tail().len();
        Some(self.head.iter().cloned().chain(moved(&tail, 0, at)).collect())
    }

    /// Keeps `head` in step with an edit at the end of the keys (`new` replaces `self.keys`).
    /// Backspace into the number shortens it and, once it is gone, frees the text before it. Digits
    /// typed right after such a cut go on with the number; a space right after a number belongs to it.
    fn edit_head(&mut self, new: &str) {
        let at_end = self.tail().is_empty();
        let Some(last) = self.head.last_mut() else { return };
        let typed = new.strip_prefix(self.keys.as_str()).and_then(|t| t.chars().next());
        match typed {
            None if at_end => self.number_open = !self.keys.ends_with(' '),
            Some(c) if at_end && (c == ' ' || self.number_open && (c.is_ascii_digit() || c == '-')) => self.number_open = c != ' ',
            _ => {
                self.number_open = false;
                return;
            }
        }
        last.k1 = new.len();
        last.text = new[last.k0..].to_string();
        if last.k0 == last.k1 {
            self.head.pop();
            self.number_open = false;
            self.settle_numbers();
        }
    }

    /// Moves a number typed right after the settled head into it once more keys follow, so a second
    /// number does not go to the model with them either. A number typed after other keys (`tel0912345678`)
    /// is normal typing: the model gets it with them, and nothing is learned.
    fn settle_typed_number(&mut self) {
        let (tail, at) = (self.tail(), self.keys.len() - self.tail().len());
        let Some(&(0, end)) = guards::number_spans(tail).first() else { return };
        if self.head.is_empty() || end == tail.len() {
            return;
        }
        let end = end + tail[end..].bytes().take_while(|&c| c == b' ').count();
        let number = Slot { k0: at, k1: at + end, text: tail[..end].to_string(), zh: false, protected: true };
        self.head.push(number);
    }

    /// Ends `head` at its last protected number.
    fn settle_numbers(&mut self) {
        let n = self.head.iter().rposition(|s| s.protected).map_or(0, |i| i + 1);
        self.head.truncate(n);
    }

    fn base_slots(&self) -> Option<Vec<Slot>> {
        if !self.ready() {
            return None;
        }
        self.sentence_slots(&self.cands[self.sel.min(self.cands.len() - 1)])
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
        match self.sentence_slots(text) {
            Some(s) => text_of(&self.apply_locks(s)),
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

    /// Explicitly picks shown sentence row `i`.
    fn commit_row(&mut self, be: &mut dyn Backend, i: usize, source: &str) {
        let (t, row) = self.row(i);
        self.commit(be, &t, source, None, Learning::Pick { changed_row: row != 0 });
    }

    /// Every sentence row that aligns to the same syllables as `base` (Beam alternatives).
    fn alts(&self, base: &[Slot]) -> Vec<Vec<Slot>> {
        let same = |al: &Vec<Slot>| al.len() == base.len() && al.iter().zip(base).all(|(x, y)| x.k0 == y.k0 && x.k1 == y.k1 && x.zh == y.zh);
        self.cands.iter().filter_map(|c| self.sentence_slots(c)).filter(same).collect()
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
        if let Some(l) = self.dictionary_candidate(keys, UserDict::best_for_review) {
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
        let Some(base) = self.base_slots() else { return };
        let mut original: Vec<_> = base[a..b].iter().map(|slot| slot.text.clone()).collect();
        let slots = self.apply_locks(base);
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
            let Some(start) = slots.iter().position(|slot| slot.k0 == l.k0) else { continue };
            for (i, slot) in slots.iter().enumerate().skip(start).take_while(|(_, slot)| slot.k1 <= l.k1) {
                if !slot.zh {
                    continue;
                }
                let before = l.original.as_ref().and_then(|pieces| pieces.get(i - start));
                if (a..b).contains(&i) {
                    if let Some(before) = before {
                        original[i - a] = before.clone();
                    }
                } else {
                    keep.push(Lock {
                        k0: slot.k0,
                        k1: slot.k1,
                        text: slot.text.clone(),
                        original: before.map(|text| vec![text.clone()]),
                    });
                }
            }
        }
        keep.push(Lock { k0, k1, text, original: Some(original) });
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
            return (self.display(), None);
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
        self.show();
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
            // A number has no tone key: Space ends it like a toned syllable.
            "space" if guards::number_spans(&format!("{r} ")).last().is_some_and(|n| n.1 == r.len()) => self.finish_retype(be),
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

    /// Try a learned row first, then keep a short English token verbatim. For other keys, try the
    /// top exact homophone, the model (bounded wait), then the keys as typed.
    fn convert_piece(&mut self, be: &mut dyn Backend, keys: &str) -> String {
        if let Some(l) = self.dictionary_candidate(keys, UserDict::best_for_review) {
            self.personal = true;
            return l;
        }
        if self.typed_token_first(keys) {
            return keys.to_string();
        }
        if let Some(h) = self.homophones.lookup(keys).first() {
            return h.clone();
        }
        match be.convert_sync(self.gen, keys, COMMIT_WAIT_MS) {
            Some(t) if !t.is_empty() => t,
            _ => keys.to_string(),
        }
    }

    /// Slots of the retyped keys. The numbers in them (`guards::number_spans`) stay as typed and never
    /// reach the model; the keys around them convert on their own. Spaces and punctuation between
    /// numbers are text.
    fn retyped_slots(&mut self, be: &mut dyn Backend, rk: &str) -> Vec<Slot> {
        let numbers = guards::number_spans(rk);
        if numbers.is_empty() {
            return self.piece_slots(be, rk, 0);
        }
        let mut out: Vec<Slot> = Vec::new();
        let mut at = 0;
        for (k0, k1) in numbers {
            let between = &rk[at..k0];
            let keys = if between.bytes().any(|c| c.is_ascii_alphanumeric()) { guards::without_separator(between) } else { "" };
            out.extend(self.piece_slots(be, keys, at));
            if at + keys.len() < k0 {
                out.push(Slot { k0: at + keys.len(), k1: k0, text: rk[at + keys.len()..k0].to_string(), zh: false, protected: false });
            }
            at = k1 + rk[k1..].bytes().take_while(|&c| c == b' ').count();
            out.push(Slot { k0, k1: at, text: rk[k0..at].to_string(), zh: false, protected: true });
        }
        out.extend(self.piece_slots(be, &rk[at..], at));
        out
    }

    /// Slots of `keys`, a part of the retyped keys that starts at `at` and holds no number.
    fn piece_slots(&mut self, be: &mut dyn Backend, keys: &str, at: usize) -> Vec<Slot> {
        if keys.is_empty() {
            return Vec::new();
        }
        if keys.len() > MODEL_KEY_LIMIT {
            return self.long_draft_slots(keys, at);
        }
        let text = self.convert_piece(be, keys);
        match self.align(keys, &text) {
            Some(s) => moved(&s, 0, at).collect(),
            None => vec![Slot { k0: at, k1: at + keys.len(), text, zh: false, protected: false }],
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
        let piece = self.retyped_slots(be, &rk);
        let sentence = text_of(&slots[..a]) + &text_of(&piece) + &text_of(&slots[b..]);
        let keys = format!("{}{rk}{}", &self.keys[..k0], &self.keys[k1..]);
        let end = k0 + rk.len();
        let mut locks: Vec<Lock> = Vec::new();
        for l in std::mem::take(&mut self.locks) {
            if l.k1 <= k0 {
                locks.push(l);
            } else if l.k0 >= k1 {
                locks.push(Lock { k0: l.k0 - k1 + end, k1: l.k1 - k1 + end, ..l });
            }
        }
        // One lock per run between numbers, so the Chinese after a number keeps its text as well.
        for run in piece.chunk_by(|x, y| x.protected == y.protected) {
            locks.push(Lock { k0: k0 + run[0].k0, k1: k0 + run[run.len() - 1].k1, text: text_of(run), original: None });
        }
        self.head = slots[..a].iter().cloned().chain(moved(&piece, 0, k0)).chain(moved(&slots[b..], k1, end)).collect();
        self.settle_numbers();
        self.number_open = false;
        if let Some(t) = self.timer.take() {
            be.cancel(t);
        }
        self.gen += 1; // a reply still on its way is for the old keys
        self.keys = keys.clone();
        self.cands = vec![sentence];
        self.cands_for = Some(keys);
        self.model_ready = false;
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
    fn needs_long_draft_fallback(&self) -> bool {
        self.rolled_over || self.tail().len() >= LONG_DRAFT_SOFT_LIMIT
    }

    /// Two ordinary words indicate prose unless the draft contains consecutive exact
    /// syllables. First-tone spaces are part of their syllables, as in `rup wu0 `.
    fn looks_like_english_prose(&self, keys: &str, offset: usize, slots: &[Slot]) -> bool {
        // "up ai ui mp3" can match several syllables in succession. Look for stronger
        // evidence: a non-letter inside a syllable, or two digit tones with no spaces.
        let typed = |slot: &Slot| &keys[slot.k0 - offset..slot.k1 - offset];
        if slots.windows(2).any(|pair| {
            if !pair[0].zh || !pair[1].zh {
                return false;
            }
            let (a, b) = (typed(&pair[0]), typed(&pair[1]));
            !a.ends_with(' ') && !b.ends_with(' ')
                || [a, b].iter().any(|s| s[..s.len() - 1].bytes().any(|c| !c.is_ascii_alphabetic()))
        }) {
            return false;
        }
        let mut words = 0;
        for token in keys.split_ascii_whitespace() {
            let word = token.trim_matches(|c: char| c.is_ascii_punctuation());
            if word.len() >= 2 && word.bytes().all(|c| c.is_ascii_alphabetic())
                && word.bytes().any(|c| b"aeiou".contains(&c.to_ascii_lowercase()))
                && self.homophones.lookup(&format!("{} ", word.to_ascii_lowercase())).is_empty()
            {
                words += 1;
            }
        }
        words >= 2
    }

    fn draft_address(token: &str) -> bool {
        token.contains("://") || token.contains('@')
            || token.get(..4).is_some_and(|prefix| prefix.eq_ignore_ascii_case("www."))
    }

    /// Reserve literal tokens before looking for tones or protected phone numbers inside them.
    fn draft_literal(token: &str) -> bool {
        Self::draft_address(token)
            || token.starts_with(|c: char| c.is_ascii_digit()) && token.ends_with(|c: char| c.is_ascii_digit())
                && token.bytes().all(Self::numeric_key) && token.bytes().any(|c| matches!(c, b':' | b'-'))
    }

    fn numeric_key(key: u8) -> bool {
        key.is_ascii_digit() || matches!(key, b'-' | b':')
    }

    /// Find a number already being typed. A digit closing an exact Zhuyin syllable
    /// belongs to the preceding text even when the number is glued to it.
    fn numeric_carry_start(&self, keys: &str, next: char) -> Option<usize> {
        if !next.is_ascii() || !Self::numeric_key(next as u8) {
            return None;
        }
        let start = keys.bytes().rposition(|c| !Self::numeric_key(c)).map_or(0, |i| i + 1);
        let run = &keys[start..];
        if start == 0 || !run.bytes().any(|c| c.is_ascii_digit()) {
            return None;
        }
        let from = keys[..start].bytes().rposition(|c| TONES.contains(&c)).map_or(0, |i| i + 1);
        let tone = b"3467".contains(&run.as_bytes()[0]) && start - from < 4
            && !self.homophones.lookup(&keys[from..=start]).is_empty();
        let start = start + usize::from(tone);
        (start < keys.len()).then_some(start)
    }

    /// Decode exact toned syllables. An unknown span stops at its next tone, so a typo
    /// cannot prevent conversion of the syllables after it.
    fn long_draft_slots(&self, keys: &str, offset: usize) -> Vec<Slot> {
        let numeric_prefix = if self.carried_number { keys.bytes().take_while(|&c| Self::numeric_key(c)).count() } else { 0 };
        let protected = guards::is_only_numbers(keys);
        let literal = || Slot { k0: offset, k1: offset + keys.len(), text: keys.to_string(), zh: false, protected };
        if protected || guards::is_verbatim_first(keys.trim_end_matches(' ')) {
            return vec![literal()];
        }
        let mut reserved = Vec::new();
        if numeric_prefix > 0 {
            reserved.push((0, numeric_prefix, true));
        }
        let (mut at, mut gap) = (numeric_prefix, numeric_prefix);
        for token in keys[numeric_prefix..].split(' ') {
            let end = at + token.len();
            if Self::draft_literal(token) {
                reserved.extend(guards::number_spans(&keys[gap..at]).into_iter()
                    .map(|(a, b)| (gap + a, gap + b, true)));
                reserved.push((at, end, false));
                gap = end;
            }
            at = end + 1;
        }
        reserved.extend(guards::number_spans(&keys[gap..]).into_iter()
            .map(|(a, b)| (gap + a, gap + b, true)));
        let mut slots = Vec::new();
        let mut start = 0;
        for (a, b, protected) in reserved.into_iter().chain(std::iter::once((keys.len(), keys.len(), false))) {
            while start < a {
                let rest = &keys[start..a];
                let tone = rest.bytes().position(|c| TONES.contains(&c));
                let len = tone.map_or(rest.len(), |i| i + 1);
                let syllable = tone.filter(|_| len <= 4)
                    .and_then(|_| self.homophones.lookup(&rest[..len]).first().filter(|t| t.starts_with(is_han)));
                let text = syllable.cloned().unwrap_or_else(|| rest[..len].to_string());
                slots.push(Slot { k0: offset + start, k1: offset + start + len, text, zh: syllable.is_some(), protected: false });
                start += len;
            }
            if a < b {
                slots.push(Slot { k0: offset + a, k1: offset + b, text: keys[a..b].to_string(), zh: false, protected });
            }
            start = b;
        }
        if self.looks_like_english_prose(keys, offset, &slots) { vec![literal()] } else { slots }
    }

    fn draft_slots(&self, tail: &str) -> Vec<Slot> {
        let at = self.keys.len() - self.tail().len();
        let slots = self.head.iter().cloned().chain(self.long_draft_slots(tail, at)).collect();
        self.apply_locks(slots)
    }

    fn roll_over(&mut self, be: &mut dyn Backend, next: char) {
        let keys = self.tail();
        if keys.len() < LONG_DRAFT_SOFT_LIMIT {
            return;
        }
        let hard = keys.len() >= MODEL_KEY_LIMIT;
        let last_token = keys.rsplit(' ').next().unwrap_or("");
        let address_continues = next != ' ' && Self::draft_address(last_token);
        if (!hard && (!self.model_ready || !self.ready() || address_continues))
            || (!hard && (next == ' ' || !keys.ends_with(|c| matches!(c, ' ' | '3' | '4' | '6' | '7'))))
            || (!hard && keys.ends_with(|c: char| c.is_ascii_digit()) && next.is_ascii() && Self::numeric_key(next as u8))
            || guards::is_verbatim_first(keys)
            || (address_continues && last_token == keys)
            || (guards::is_only_numbers(keys) && (next.is_ascii_digit() || matches!(next, ' ' | '-')))
        {
            return;
        }
        let numeric_start = if hard && !address_continues { self.numeric_carry_start(keys, next) } else { None };
        let mut slots = self.draft_slots(&keys[..numeric_start.unwrap_or(keys.len())]);
        let fallback = text_of(&slots);
        let shown = (self.ready() && self.model_ready).then(|| self.locked(&self.cands[0])).filter(|text| {
            // The model can correct typos and read toneless input. Only reject obvious
            // truncation, measured against the syllables the rules can actually identify.
            text == &self.with_head(keys)
                || text.chars().filter(|c| !c.is_whitespace()).count() * 2 >= slots.iter().filter(|s| s.zh).count()
        });
        if !hard && !shown.as_ref().is_some_and(|text| keys.ends_with(' ') || text.ends_with(is_han)) {
            return;
        }
        // Keep the rest of an address or a space-delimited word out of a fresh Zhuyin draft.
        // An unfinished syllable can also carry if the incoming key continues it.
        let word_continues = next != ' ' && last_token != keys
            && (address_continues || last_token.bytes().any(|c| c.is_ascii_alphabetic()));
        let carry = numeric_start.map(|at| keys[at..].to_string()).or_else(|| slots.last().filter(|s| {
            hard && !s.zh && !s.protected
                && (word_continues && s.text == last_token
                    || shown.as_ref().is_none_or(|text| text == &fallback)
                        && self.homophones.starts_toned_syllable(&format!("{}{next}", s.text)))
        }).map(|s| s.text.clone()));
        if carry.is_some() && numeric_start.is_none() {
            slots.pop();
        }
        let text = match (shown, carry.as_deref()) {
            (Some(mut text), None) => {
                if fallback.ends_with(' ') && text.ends_with(|c: char| c.is_ascii_graphic()) {
                    text.push(' ');
                }
                text
            }
            (Some(mut text), Some(keys)) if text.ends_with(keys) => {
                text.truncate(text.len() - keys.len());
                text
            }
            _ => text_of(&slots),
        };
        if let Some(start) = numeric_start {
            // The commit log belongs to the outgoing prefix, not the partial number.
            let prefix_len = self.keys.len() - keys.len() + start;
            self.keys.truncate(prefix_len);
        }
        self.commit(be, &text, "long-draft", None, Learning::Disabled);
        self.rolled_over = true;
        if let Some(keys) = carry {
            self.carried_number = numeric_start.is_some();
            self.keys = keys;
        }
    }

    fn edit(&mut self, be: &mut dyn Backend, new: String) {
        // Typing extends the keys and Backspace shortens them: a lock whose keys are all still
        // there stays, so the next sentence keeps the user's edit where it aligns.
        self.locks.retain(|l| l.k1 <= new.len());
        self.edit_head(&new);
        self.keys = new;
        self.model_ready = false;
        self.settle_typed_number();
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
        // Nothing for the model: only numbers, or a sentence that ends with a retyped number.
        let settled = self.tail().is_empty() || guards::is_only_numbers(self.tail())
            || self.carried_number && self.tail().trim_end_matches(' ').bytes().all(Self::numeric_key);
        if settled {
            self.cands = vec![self.with_head(self.tail())];
            self.cands_for = Some(self.keys.clone());
        }
        let d = self.display();
        self.ui_preedit(&d);
        self.ui_candidates(Vec::new(), 0, false);
        if settled {
            return;
        }
        self.timer = Some(be.schedule(PAUSE_MS, TimerKind::Pause));
    }

    fn display(&self) -> String {
        if self.cands_for.as_deref() == Some(self.keys.as_str()) && !self.cands.is_empty() {
            self.locked(&self.cands[0]) // the cached sentence as review showed it
        } else {
            self.locked(&self.with_head(self.tail())) // the keys as typed, after the settled head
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
        let (gen, keys) = (self.gen, self.tail().to_string());
        if keys.len() > MODEL_KEY_LIMIT || self.needs_long_draft_fallback() && guards::has_phone_number(&keys) {
            self.on_result(gen, &keys, Vec::new());
            return;
        }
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
        let learning = |changed_row| if learn { Learning::Enter { changed_row } } else { Learning::Disabled };
        self.finish_retype(be);
        if self.ready() {
            if self.list_open && self.focus.is_none() {
                let (t, row) = self.row(self.cursor);
                return self.commit(be, &t, "ready", Some(t0), learning(row != 0));
            }
            // The shown sentence, with any review pick applied before committing.
            self.apply_choice();
            self.focus = None;
            self.list_open = false;
            let (t, _) = self.render();
            let changed = t != self.cands[0];
            let source = if self.locks.is_empty() { "ready" } else { "review" };
            return self.commit(be, &t, source, Some(t0), learning(changed));
        }
        // Not ready (fast Enter): a confirmed edit still applies wherever the keys align, so the
        // commit matches what waiting for the sentence would have shown.
        let (gen, keys) = (self.gen, self.tail().to_string());
        if let Some(l) = self.learned(&keys) {
            let l = self.with_head(&l);
            let t = self.locked(&l);
            return self.commit(be, &t, "learned", Some(t0), learning(false));
        }
        let raw = self.locked(&self.with_head(&keys));
        if guards::is_verbatim_first(&keys) || self.typed_token_first(&keys) {
            return self.commit(be, &raw, "verbatim", Some(t0), learning(false));
        }
        let generated = if keys.len() > MODEL_KEY_LIMIT || self.needs_long_draft_fallback() && guards::has_phone_number(&keys) {
            None
        } else {
            be.convert_sync(gen, &keys, COMMIT_WAIT_MS)
        };
        match generated {
            Some(g) if !g.is_empty() => {
                let g = self.with_head(&g);
                let t = self.locked(&g);
                let source = if t != g { "review" } else { "greedy" };
                self.commit(be, &t, source, Some(t0), learning(false))
            }
            _ => {
                let fallback = if self.needs_long_draft_fallback() { text_of(&self.draft_slots(&keys)) } else { raw };
                self.commit(be, &fallback, "fail-open", Some(t0), learning(false))
            }
        }
    }

    fn commit(&mut self, be: &mut dyn Backend, text: &str, source: &str, t0: Option<Instant>, learning: Learning) {
        let keys = self.keys.clone();
        self.ui_commit(text);
        let learned = self.maybe_learn(&keys, text, learning);
        self.log(&keys, text, source, t0, learned);
        self.reset_state(be);
    }

    fn maybe_learn(&self, keys: &str, text: &str, learning: Learning) -> bool {
        let (changed_row, explicit) = match learning {
            Learning::Disabled => return false,
            Learning::Enter { changed_row } => (changed_row, false),
            Learning::Pick { changed_row } => (changed_row, true),
        };
        let Some(dict) = &self.userdict else { return false };
        if !self.cfg.learning || self.secure || self.carried_number || keys.is_empty() || text.is_empty() {
            return false;
        }
        if !explicit && guards::is_bare_single_token_ascii(text) {
            return false; // Red Line B
        }
        // Check the whole commit before recording any part of it.
        let number = !guards::number_spans(keys).is_empty() || guards::has_phone_number(keys);
        if !self.head.is_empty() || number || guards::has_protected_digits(text) {
            return false;
        }
        let mut dict = dict.lock().unwrap_or_else(|e| e.into_inner());
        if self.locks.is_empty() {
            return changed_row && guards::is_short_auto_learnable(keys, text) && dict.record(keys, text).is_ok();
        }
        // Review learns only picks that survived into the committed text. Retyping can also
        // create locks to keep the displayed text, but it does not explicitly pick a candidate.
        let Some(slots) = self.sentence_slots(text) else { return false };
        let mut learned = false;
        for lock in &self.locks {
            let Some(original) = &lock.original else { continue };
            if lock.text == original.concat() {
                continue;
            }
            let Some(start) = slots.iter().position(|slot| slot.k0 == lock.k0) else { continue };
            let Some(end) = slots.iter().position(|slot| slot.k1 == lock.k1) else { continue };
            let Some(piece) = slots.get(start..=end) else { continue };
            let piece_keys = &keys[lock.k0..lock.k1];
            if piece.iter().all(|slot| slot.zh)
                && text_of(piece) == lock.text
                && guards::is_short_auto_learnable(piece_keys, &lock.text)
            {
                learned |= dict.record(piece_keys, &lock.text).is_ok();
            }
        }
        learned
    }

    fn reset_state(&mut self, be: &mut dyn Backend) {
        if let Some(t) = self.timer.take() {
            be.cancel(t);
        }
        self.keys.clear();
        self.gen += 1;
        self.cands.clear();
        self.cands_for = None;
        self.model_ready = false;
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
        self.head.clear();
        self.number_open = false;
        self.rolled_over = false;
        self.carried_number = false;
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
                || self.dict_has(self.tail())
                || self.locks.iter().any(|l| keys.get(l.k0..l.k1).is_some_and(|k| self.dict_has(k)))
                // Any dictionary entry for these keys, not only the top one (a lower-ranked entry or
                // a model candidate equal to one is just as personal).
                || self.userdict.as_ref().is_some_and(|d| d.lock().unwrap_or_else(|e| e.into_inner()).has(keys));
            if !self.head.is_empty() || guards::has_phone_number(keys) || guards::has_phone_number(text) {
                rec["text_omitted"] = "protected number".into();
            } else if personal {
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
            model_ready: self.model_ready,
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
            head: self.head.clone(),
            number_open: self.number_open,
            rolled_over: self.rolled_over,
            carried_number: self.carried_number,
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

    fn real_lexicon_composer() -> Composer {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../Sources/TaipoCore/Resources/zh.tsv");
        assert!(path.is_file(), "missing public zh.tsv");
        Composer::new(Config::default(), None, Arc::new(Homophones::load(&path)), None)
    }

    #[test]
    fn spec043_round3_carries_numeric_tokens_at_the_hard_wall() {
        for (prefix, rendered, token) in [
            (format!("{} ", "su3".repeat(50)), format!("{} ", "你".repeat(50)), "0912345684"),
            (format!("rup {}", "su3".repeat(50)), format!("今{}", "你".repeat(50)), "03-4184184"),
            (format!("rup {}", "su3".repeat(50)), format!("今{}", "你".repeat(50)), "14:30"),
            (format!("rup {}", "su3".repeat(50)), format!("今{}", "你".repeat(50)), "2026-12-20"),
        ] {
            let mut c = real_lexicon_composer();
            let mut be = FakeBackend::default();
            for ch in prefix.chars().chain(token.chars()) {
                c.key(&mut be, if ch == ' ' { "space" } else { "x" }, Some(ch), 0, false);
            }
            assert_eq!(c.ui.commits, [rendered.clone()], "{token}");
            assert_eq!(c.keys, token);
            c.key(&mut be, "Return", None, 0, false);
            assert_eq!(c.ui.commits, [rendered, token.into()]);
        }
    }

    #[test]
    fn spec043_round3_converts_toned_syllables_in_mixed_drafts() {
        for (keys, expected) in [
            (format!("{}rup wu0 fm4", "rup wu0 wu0 fu4cp3cl3".repeat(8)), format!("{}今天去", "今天天氣很好".repeat(8))),
            (format!("{}0912345678 rup wu0 fm4", "su3".repeat(43)), format!("{}0912345678 今天去", "你".repeat(43))),
            (format!("{}rup wu0 ji3 0912345678", "su3".repeat(42)), format!("{}今天我 0912345678", "你".repeat(42))),
        ] {
            let mut c = real_lexicon_composer();
            let mut be = FakeBackend::default();
            for ch in keys.chars() {
                c.key(&mut be, if ch == ' ' { "space" } else { "x" }, Some(ch), 0, false);
            }
            c.key(&mut be, "Return", None, 0, false);
            assert_eq!(c.ui.commits.iter().map(String::as_str).collect::<String>(), expected, "{keys}");
        }
    }

    #[test]
    fn spec043_round2_real_lexicon_preserves_literals() {
        let c = real_lexicon_composer();
        let literals = "meeting push install slack test email utf8 covid19 14:30 https://github.com/apache/kafka/pull/18374 https://example.com/v3/su3cl3/ji3 eric.w3@example3.com";
        let keys = format!("su3cl3 {literals} rup wu0 ");
        assert_eq!(text_of(&c.long_draft_slots(&keys, 0)), format!("你好 {literals} 今天"));
        assert_eq!(text_of(&c.long_draft_slots("https://example.com/v3/su3cl3/ji3 rup wu0 ", 0)),
                   "https://example.com/v3/su3cl3/ji3 今天");
        assert_eq!(text_of(&c.long_draft_slots("meeting today rup wu0 ", 0)), "meeting today 今天");
        let prose = "please review up ai ui mp3 x86 before publishing";
        assert_eq!(text_of(&c.long_draft_slots(prose, 0)), prose);
    }

    #[test]
    fn spec043_round2_soft_rollover_requires_model_with_real_lexicon() {
        let mut c = real_lexicon_composer();
        let mut be = FakeBackend::default();
        for ch in "su3".repeat(48).chars() {
            c.key(&mut be, "x", Some(ch), 0, false);
        }
        c.request_now(&mut be); // even a displayed rule fallback must not trigger soft rollover.
        for ch in "cl3".chars() {
            c.key(&mut be, "x", Some(ch), 0, false);
        }
        assert!(c.ui.commits.is_empty());
        let keys = c.keys.clone();
        let model = format!("{}好", "妳".repeat(48));
        c.on_result(c.gen, &keys, vec![model.clone()]);
        c.key(&mut be, "x", Some('s'), 0, false);
        assert_eq!(c.ui.commits, [model]);
        assert_eq!(c.keys, "s");
    }

    #[test]
    fn spec043_round2_real_lexicon_mixed_rollover_with_and_without_model() {
        for ready in [false, true] {
            let words = if ready { "meeting push install slack test email x86 mp3 utf8 covid19 14:30" }
                else { "meeting push install slack test email ssd usb utf8 covid19 14:30" };
            let prefix = format!("{} {words} ", "su3cl3".repeat(14));
            let rendered = format!("{} {words} ", "你好".repeat(14));
            let mut c = real_lexicon_composer();
            let mut be = FakeBackend::default();
            for ch in prefix.chars() {
                c.key(&mut be, if ch == ' ' { "space" } else { "x" }, Some(ch), 0, false);
            }
            if ready {
                c.on_result(c.gen, &prefix, vec![rendered.clone()]);
            }
            for ch in "rup wu0 ".chars() {
                c.key(&mut be, if ch == ' ' { "space" } else { "x" }, Some(ch), 0, false);
            }
            c.key(&mut be, "Return", None, 0, false);
            let chunks = if ready { [rendered.clone(), "今天".into()] } else { [format!("{rendered}今"), "天".into()] };
            assert_eq!(c.ui.commits, chunks);
        }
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
    fn spec043_audit_preserves_english_echo_in_both_model_paths() {
        let tail = "up and running";
        for paused in [false, true] {
            let mut c = Composer::new(
                Config::default(), None, Arc::new(Homophones::parse(&format!("{LEX}up \t因\t9\n"))), None,
            );
            let mut be = FakeBackend::default();
            be.sync.insert(tail.into(), tail.into());
            be.table.insert(tail.into(), vec![tail.into()]);
            let prefix = "su3".repeat(48);
            for ch in prefix.chars() {
                c.key(&mut be, "x", Some(ch), 0, false);
            }
            c.on_result(c.gen, &prefix, vec!["你".repeat(48)]);
            for ch in tail.chars() {
                c.key(&mut be, if ch == ' ' { "space" } else { "x" }, Some(ch), 0, false);
            }
            if paused {
                c.request_now(&mut be);
            }
            c.key(&mut be, "Return", None, 0, false);
            assert_eq!(c.ui.commits, ["你".repeat(48), tail.into()]);
        }
    }

    #[test]
    fn spec043_audit_keeps_a_long_url_before_a_space() {
        let url = format!("https://example.com/{}su3cl3/ji3", "a".repeat(144));
        let mut c = composer();
        let mut be = FakeBackend::default();
        for ch in url.chars().chain([' ', 'x']) {
            c.key(&mut be, if ch == ' ' { "space" } else { "x" }, Some(ch), 0, false);
        }
        assert_eq!(c.ui.commits, [format!("{url} ")]);
        assert_eq!(c.keys, "x");
        assert!(be.calls.is_empty());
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
        assert!(c.locks.contains(&Lock { k0: 3, k1: 6, text: "郝".into(), original: Some(vec!["好".into()]) }));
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

    /// The live core: Beam replies arrive later through `on_result`, never at once. `requests`
    /// counts every model call (Beam and the bounded Greedy wait).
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
            self.requests.push(keys.to_string());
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

    /// A composer with a real (temporary) personal dictionary and a model that answers 錯 for digits.
    fn guarded() -> (Composer, AsyncBe, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("taipo-digits-{}-{:?}", std::process::id(), std::thread::current().id()));
        let _ = std::fs::remove_dir_all(&dir);
        let dict = Arc::new(Mutex::new(UserDict::open(dir.join("user.json"))));
        let c = Composer::new(Config::default(), Some(dict), Arc::new(Homophones::parse(LEX)), None);
        let mut be = AsyncBe::default();
        for k in ["0912345678", "02-2345-6789"] {
            be.sync.insert(k.into(), "錯".into());
        }
        be.sync.insert("184184".into(), "爸爸".into());
        (c, be, dir)
    }

    #[test]
    fn pd35_single_character_requires_three_picks_to_promote() {
        let (mut c, mut be, dir) = guarded();
        c.homophones = Arc::new(Homophones::parse("ji3\t我\t9\nji3\t握\t5\nao6\t沒\t9\n204\t辦\t9\nz83\t法\t9\n"));
        be.sync.insert("ji3".into(), "我".into());
        for count in 1..=3 {
            type_async(&mut c, &mut be, "ji3ao6204z83");
            reply(&mut c, &["我沒辦法"]);
            for _ in 0..4 {
                assert!(press(&mut c, &mut be, "Left", None));
            }
            for (key, ch) in [("Down", None), ("2", Some('2')), ("Return", None)] {
                assert!(press(&mut c, &mut be, key, ch));
            }
            assert_eq!(c.ui.commits.back().unwrap(), "握沒辦法");
            let data: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(dir.join("user.json")).unwrap()).unwrap();
            let entries = data["entries"].as_array().unwrap();
            assert_eq!(entries.len(), 1);
            assert_eq!(entries[0]["keys"], "ji3");
            assert_eq!(entries[0]["text"], "握");
            assert_eq!(entries[0]["count"], count);

            type_async(&mut c, &mut be, "ji3");
            assert!(press(&mut c, &mut be, "Return", None));
            assert_eq!(c.ui.commits.back().unwrap(), if count < 3 { "我" } else { "握" }, "after {count} picks");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn pd35_reverting_a_character_pick_keeps_the_dictionary_empty() {
        let (mut c, mut be, dir) = guarded();
        c.homophones = Arc::new(Homophones::parse("ji3\t我\t9\nji3\t握\t5\n"));
        type_async(&mut c, &mut be, "ji3");
        reply(&mut c, &["我"]);
        assert!(press(&mut c, &mut be, "Left", None));
        for _ in 0..2 {
            assert!(press(&mut c, &mut be, "Down", None));
            assert!(press(&mut c, &mut be, "2", Some('2')));
        }
        assert!(press(&mut c, &mut be, "Return", None));
        assert_eq!(c.ui.commits, ["我"]);
        assert_nothing_learned(&c, &dir);
    }

    #[test]
    fn pd35_reverting_part_of_a_phrase_does_not_learn_unchanged_characters() {
        let (mut c, mut be, dir) = guarded();
        type_async(&mut c, &mut be, "su3cl3ji3");
        reply(&mut c, &["你好我", "你郝我"]);
        c.open_focus(0, 2);
        let row = c.choices.iter().position(|text| text == "你郝").unwrap();
        assert!(c.select(&mut be, row));
        assert_eq!(c.render().0, "你郝我");
        c.open_focus(1, 2);
        let row = c.choices.iter().position(|text| text == "好").unwrap();
        assert!(c.select(&mut be, row));
        assert!(press(&mut c, &mut be, "Return", None));
        assert_eq!(c.ui.commits, ["你好我"]);
        assert_nothing_learned(&c, &dir);
    }

    #[test]
    fn pd35_phone_free_rollover_keeps_learning_available() {
        let (mut c, mut be, dir) = guarded();
        let prefix = "su3".repeat(48);
        let shown = "你".repeat(48);
        type_async(&mut c, &mut be, &prefix);
        reply(&mut c, &[&shown]);
        type_async(&mut c, &mut be, "su3cl3");
        assert!(c.rolled_over && !c.carried_number);
        assert_eq!(c.keys, "su3cl3");
        reply(&mut c, &["你好"]);
        for (key, ch) in [("Left", None), ("Down", None), ("2", Some('2')), ("Return", None)] {
            assert!(press(&mut c, &mut be, key, ch));
        }
        assert_eq!(c.ui.commits, [shown, "你郝".into()]);
        assert_eq!(c.userdict.as_ref().unwrap().lock().unwrap().snapshot(), [("cl3".into(), "郝".into(), 1, 0)]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn pd35_phone_carry_after_rollover_still_blocks_learning() {
        let (mut c, mut be, dir) = guarded();
        c.homophones = real_lexicon_composer().homophones;
        let phone = "0912345684";
        let prefix = format!("{} ", "su3".repeat(50));
        type_async(&mut c, &mut be, &format!("{prefix}{phone}su3cl3"));
        assert!(c.rolled_over && c.carried_number);
        assert_eq!(c.keys, format!("{phone}su3cl3"));
        reply(&mut c, &[&format!("{phone}你好")]);
        for (key, ch) in [("Left", None), ("Down", None), ("2", Some('2')), ("Return", None)] {
            assert!(press(&mut c, &mut be, key, ch));
        }
        assert_eq!(c.ui.commits.back().unwrap(), &format!("{phone}你郝"));
        assert_nothing_learned(&c, &dir);
    }

    #[test]
    fn phone_numbers_stay_verbatim_in_typing_and_in_retype() {
        for phone in ["0912345678", "02-2345-6789"] {
            // Normal input.
            let (mut c, mut be, dir) = guarded();
            type_async(&mut c, &mut be, phone);
            press(&mut c, &mut be, "Return", None);
            assert_eq!(c.ui.commits, [phone]);
            // Mid-sentence retype: su3 -> 你, Left, Backspace, the number, Enter.
            type_async(&mut c, &mut be, "su3");
            reply(&mut c, &["你"]);
            press(&mut c, &mut be, "Left", None);
            press(&mut c, &mut be, "BackSpace", None);
            type_async(&mut c, &mut be, phone);
            press(&mut c, &mut be, "Return", None);
            assert_eq!(c.ui.commits, [phone, phone]);
            assert!(be.requests.is_empty(), "model called for {phone}: {:?}", be.requests);
            assert!(c.userdict.as_ref().unwrap().lock().unwrap().len() == 0, "learned {phone}");
            assert!(!dir.join("user.json").exists());
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[test]
    fn item272_short_english_retype_keeps_literal_without_learning() {
        let (mut c, mut be, dir) = guarded();
        be.sync.insert("rex".into(), "re".into());
        type_async(&mut c, &mut be, "cl3");
        reply(&mut c, &["好"]);
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "BackSpace", None);
        type_async(&mut c, &mut be, "rex");
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, ["rex"]);
        assert!(be.requests.is_empty());
        assert_nothing_learned(&c, &dir);
    }

    #[test]
    fn item272_arrow_after_number_retype_refreshes_focus() {
        for arrow in ["Left", "Right"] {
            let (mut c, mut be, dir) = guarded();
            type_async(&mut c, &mut be, "cl3");
            reply(&mut c, &["好"]);
            press(&mut c, &mut be, "Left", None);
            press(&mut c, &mut be, "BackSpace", None);
            type_async(&mut c, &mut be, "2026");
            assert!(c.ui.focus.is_some());
            assert!(press(&mut c, &mut be, arrow, None));
            assert_eq!(c.ui.focus, None, "{arrow}");
            assert_eq!(c.ui.preedit, "2026");
            assert_nothing_learned(&c, &dir);
        }
    }

    #[test]
    fn item272_prop13_ignores_digits_without_candidate_rows() {
        let (mut c, mut be, dir) = guarded();
        type_async(&mut c, &mut be, "2026");
        press(&mut c, &mut be, "Down", None);
        assert!(c.list_shown());
        assert_eq!(c.rows(), vec![("2026".into(), 0)]);
        assert!(press(&mut c, &mut be, "2", Some('2')));
        assert_eq!(c.keys, "2026");
        assert!(c.list_shown());
        type_async(&mut c, &mut be, "026");
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, ["2026026"]);
        assert_nothing_learned(&c, &dir);
    }

    #[test]
    fn item272_zero_composes_after_opening_candidate_list() {
        for focused in [false, true] {
            let mut c = composer();
            let mut be = AsyncBe::default();
            type_async(&mut c, &mut be, "ji3");
            reply(&mut c, &["我"]);
            if focused {
                assert!(press(&mut c, &mut be, "Left", None));
                assert!(c.focus.is_some());
            }
            assert!(press(&mut c, &mut be, "Down", None));
            assert!(c.list_shown());
            assert!(press(&mut c, &mut be, "0", Some('0')));
            assert_eq!(c.keys, "ji30", "focused: {focused}");
            assert!(!c.list_shown());
            assert!(press(&mut c, &mut be, "4", Some('4')));
            assert_eq!(c.keys, "ji304");
        }
    }

    #[test]
    fn item272_retype_prefers_learned_short_ascii() {
        let (mut c, mut be, dir) = guarded();
        let dict = c.userdict.as_ref().unwrap();
        dict.lock().unwrap().record("sc", "shortcut").unwrap();
        assert_eq!(c.learned("sc").as_deref(), Some("shortcut"));
        assert!(c.typed_token_first("sc"));
        let before = std::fs::read(dir.join("user.json")).unwrap();

        type_async(&mut c, &mut be, "cl3");
        reply(&mut c, &["好"]);
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "BackSpace", None);
        type_async(&mut c, &mut be, "sc");
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, ["shortcut"]);
        assert!(be.requests.is_empty());
        assert_eq!(std::fs::read(dir.join("user.json")).unwrap(), before);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn digit_zhuyin_still_converts_in_retype() {
        let (mut c, mut be, dir) = guarded();
        type_async(&mut c, &mut be, "su3");
        reply(&mut c, &["你"]);
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "BackSpace", None);
        type_async(&mut c, &mut be, "184184");
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, ["爸爸"]);
        assert_eq!(be.requests, ["184184"]); // the bounded Greedy wait, as before
        let _ = std::fs::remove_dir_all(&dir);
    }

    const PHONES: [&str; 2] = ["0912345678", "02-2345-6789"];

    /// Answers the last model request, as the service does (it echoes the keys it was asked for).
    fn answer(c: &mut Composer, be: &mut AsyncBe, cands: &[&str]) {
        if let Some(t) = c.timer {
            c.on_timer(be, TimerKind::Pause, t);
        }
        let keys = be.requests.last().unwrap().clone();
        c.on_result(c.gen, &keys, cands.iter().map(|s| s.to_string()).collect());
    }

    /// 你好 with 好 retyped as `rk`, still in the retype slot.
    fn retyping(rk: &str) -> (Composer, AsyncBe, std::path::PathBuf) {
        let (mut c, mut be, dir) = guarded();
        type_async(&mut c, &mut be, "su3cl3");
        answer(&mut c, &mut be, &["你好"]);
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "BackSpace", None);
        type_async(&mut c, &mut be, rk);
        be.requests.clear();
        (c, be, dir)
    }

    fn assert_nothing_learned(c: &Composer, dir: &std::path::Path) {
        assert_eq!(c.userdict.as_ref().unwrap().lock().unwrap().len(), 0);
        assert!(!dir.join("user.json").exists());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn sentence_with_a_retyped_phone_number_is_never_learned() {
        for phone in PHONES {
            let (mut c, mut be, dir) = retyping(phone);
            for (k, ch) in [("Left", None), ("Down", None), ("2", Some('2')), ("Return", None)] {
                press(&mut c, &mut be, k, ch);
            }
            assert_eq!(c.ui.commits, [format!("妳{phone}")]);
            assert!(be.requests.is_empty(), "{:?}", be.requests);
            assert_nothing_learned(&c, &dir);
        }
    }

    #[test]
    fn typed_phone_number_inside_an_edited_sentence_is_never_learned() {
        for phone in PHONES {
            let (mut c, mut be, dir) = guarded();
            type_async(&mut c, &mut be, &format!("su3{phone}"));
            answer(&mut c, &mut be, &[&format!("你{phone}")]);
            for (k, ch) in [("Left", None), ("Down", None), ("2", Some('2')), ("Return", None)] {
                press(&mut c, &mut be, k, ch);
            }
            assert_eq!(c.ui.commits, [format!("妳{phone}")]);
            assert_nothing_learned(&c, &dir);
            // The model rewrote the number: the picked text has none, but the keys still do.
            let (mut c, mut be, dir) = guarded();
            type_async(&mut c, &mut be, &format!("su3{phone}"));
            answer(&mut c, &mut be, &["你錯", "妳錯"]);
            press(&mut c, &mut be, "Down", None);
            press(&mut c, &mut be, "2", Some('2'));
            assert_eq!(c.ui.commits, ["妳錯"]);
            assert_nothing_learned(&c, &dir);
        }
    }

    #[test]
    fn picked_row_for_a_word_with_a_phone_number_is_never_learned() {
        for phone in PHONES {
            for keys in [format!("tel{phone}"), format!("tel {phone}"), format!("su3tel{phone}ji3")] {
                let (mut c, mut be, dir) = guarded();
                type_async(&mut c, &mut be, &keys);
                answer(&mut c, &mut be, &["你好", "妳好"]);
                press(&mut c, &mut be, "Down", None);
                press(&mut c, &mut be, "2", Some('2'));
                assert_eq!(c.ui.commits, ["妳好"]);
                assert_nothing_learned(&c, &dir);
            }
        }
        // Digits inside a word are no phone number.
        let (mut c, mut be, dir) = guarded();
        type_async(&mut c, &mut be, "h264ji3");
        answer(&mut c, &mut be, &["h264我", "h264握"]);
        press(&mut c, &mut be, "Down", None);
        press(&mut c, &mut be, "2", Some('2'));
        assert_eq!(c.learned("h264ji3"), None, "264 in the text is protected digits");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Retypes 好 of 你好 as `rk`, commits, and checks the sentence and the exact model requests.
    fn assert_retype(rk: &str, want: &str, asked: &[&str]) {
        let (mut c, mut be, dir) = retyping(rk);
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, [format!("你{want}")], "{rk}");
        assert_eq!(be.requests, asked, "{rk}");
        assert_nothing_learned(&c, &dir);
    }

    #[test]
    fn word_before_a_retyped_phone_number_converts_alone() {
        for phone in PHONES {
            assert_retype(&format!("tel{phone}"), &format!("tel{phone}"), &["tel"]);
            assert_retype(&format!("tel {phone}ji3"), &format!("tel {phone}我"), &["tel"]);
        }
    }

    #[test]
    fn back_to_back_retyped_phone_numbers_never_reach_the_model() {
        for (a, b) in [(PHONES[0], PHONES[1]), (PHONES[1], PHONES[0]), (PHONES[0], PHONES[0]), (PHONES[1], PHONES[1])] {
            for sep in ["", "-", "/"] {
                assert_retype(&format!("ji3{a}{sep}{b}ji3"), &format!("我{a}{sep}{b}我"), &[]);
                assert_retype(&format!("{a}{sep}{b}"), &format!("{a}{sep}{b}"), &[]);
            }
            // Space ends the retype; the second number is then typed right after the first one.
            assert_retype(&format!("{a} {b}ji3"), &format!("{a}{b}ji3"), &["ji3"]);
            assert_retype(&format!("{a}  {b} 184184"), &format!("{a} {b} 爸爸"), &["184184"]);
        }
    }

    #[test]
    fn digit_zhuyin_retyped_next_to_a_phone_number_converts() {
        for phone in PHONES {
            assert_retype(&format!("{phone}184184"), &format!("{phone}爸爸"), &["184184"]);
            assert_retype(&format!("184184{phone}"), &format!("爸爸{phone}"), &["184184"]);
            // Space ends the retype (no space in the text), a second one is text.
            assert_retype(&format!("{phone} 184184"), &format!("{phone}爸爸"), &["184184"]);
            assert_retype(&format!("{phone}  184184"), &format!("{phone} 爸爸"), &["184184"]);
            // Digits that are no whole Zhuyin stay with the number.
            for rest in ["1", "184184184182", "-184184"] {
                assert_retype(&format!("{phone}{rest}"), &format!("{phone}{rest}"), &[]);
            }
        }
    }

    #[test]
    fn edited_sentence_without_a_number_learns_only_the_pick() {
        let (mut c, mut be, dir) = retyping("ji3");
        for (k, ch) in [("Left", None), ("Left", None), ("Down", None), ("2", Some('2')), ("Return", None)] {
            press(&mut c, &mut be, k, ch);
        }
        assert_eq!(c.ui.commits, ["妳我"]);
        assert_eq!(c.userdict.as_ref().unwrap().lock().unwrap().snapshot(), [("su3".into(), "妳".into(), 1, 0)]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn typing_after_a_retyped_phone_number_sends_only_the_new_keys() {
        for phone in PHONES {
            // Beam reply, then Enter.
            let (mut c, mut be, dir) = retyping(phone);
            press(&mut c, &mut be, "Right", None);
            type_async(&mut c, &mut be, "ji3");
            assert_eq!(c.ui.preedit, format!("你{phone}ji3"));
            answer(&mut c, &mut be, &["我", "握"]);
            assert_eq!(c.ui.preedit, format!("你{phone}我"));
            assert_eq!(be.requests, ["ji3"]);
            // An explicit pick after the number and one before it: both stay, the number too.
            for (k, ch) in [("Left", None), ("Down", None), ("2", Some('2')), ("Left", None), ("Down", None), ("2", Some('2'))] {
                press(&mut c, &mut be, k, ch);
            }
            assert_eq!(c.ui.preedit, format!("妳{phone}握"));
            type_async(&mut c, &mut be, "cl3");
            answer(&mut c, &mut be, &["我好"]);
            press(&mut c, &mut be, "Return", None);
            assert_eq!(c.ui.commits, [format!("妳{phone}握好")]);
            assert_eq!(be.requests, ["ji3", "ji3cl3"]);
            assert_nothing_learned(&c, &dir);
            // Enter before the reply: the bounded wait gets the same keys.
            let (mut c, mut be, dir) = retyping(phone);
            be.sync.insert("ji3".into(), "我".into());
            press(&mut c, &mut be, "Right", None);
            type_async(&mut c, &mut be, "ji3");
            press(&mut c, &mut be, "Return", None);
            assert_eq!((c.ui.commits[0].as_str(), &be.requests[..]), (format!("你{phone}我").as_str(), &["ji3".to_string()][..]));
            assert_nothing_learned(&c, &dir);
        }
    }

    #[test]
    fn digit_zhuyin_after_a_retyped_phone_number_converts() {
        for phone in PHONES {
            let (mut c, mut be, dir) = retyping(phone);
            press(&mut c, &mut be, "Right", None);
            type_async(&mut c, &mut be, "184184");
            press(&mut c, &mut be, "Return", None);
            assert_eq!(c.ui.commits, [format!("你{phone}爸爸")]);
            assert_eq!(be.requests, ["184184"]);
            assert_nothing_learned(&c, &dir);
        }
    }

    #[test]
    fn a_number_between_other_retyped_keys_never_reaches_the_model() {
        for phone in PHONES {
            let (mut c, mut be, dir) = retyping(&format!("ji3{phone}cl3"));
            press(&mut c, &mut be, "Return", None);
            assert_eq!(c.ui.commits, [format!("你我{phone}好")]);
            assert!(be.requests.is_empty(), "{:?}", be.requests);
            assert_nothing_learned(&c, &dir);
        }
    }

    #[test]
    fn space_re_embeds_a_retyped_phone_number() {
        for phone in PHONES {
            let (mut c, mut be, dir) = retyping(phone);
            press(&mut c, &mut be, "space", Some(' '));
            assert_eq!((c.retype.as_deref(), c.ui.preedit.as_str()), (None, format!("你{phone}").as_str()));
            // The next space is text after the number; it goes with the number, not to the model.
            press(&mut c, &mut be, "space", Some(' '));
            type_async(&mut c, &mut be, "ji3");
            answer(&mut c, &mut be, &["我"]);
            press(&mut c, &mut be, "Return", None);
            assert_eq!(c.ui.commits, [format!("你{phone} 我")]);
            assert_eq!(be.requests, ["ji3"]);
            let _ = std::fs::remove_dir_all(&dir);
        }
        // 2845 may still become 大 + ㄓ: Space is the first tone there.
        let (mut c, mut be, dir) = retyping("2845");
        press(&mut c, &mut be, "space", Some(' '));
        assert_eq!(c.retype.as_deref(), Some("2845 "));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn several_retyped_phone_numbers_stay_in_place() {
        // 你好我: 好 becomes the mobile number, then 你 the landline; 我 and later keys still convert.
        let (mut c, mut be, dir) = guarded();
        type_async(&mut c, &mut be, "su3cl3ji3");
        answer(&mut c, &mut be, &["你好我"]);
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "BackSpace", None);
        type_async(&mut c, &mut be, PHONES[0]);
        press(&mut c, &mut be, "space", Some(' '));
        assert_eq!(c.ui.preedit, format!("你{}我", PHONES[0]));
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "BackSpace", None);
        type_async(&mut c, &mut be, PHONES[1]);
        press(&mut c, &mut be, "Right", None);
        be.requests.clear();
        type_async(&mut c, &mut be, "cl3");
        answer(&mut c, &mut be, &["我好"]);
        assert_eq!(be.requests, ["ji3cl3"]);
        // Esc cancels a retype between the numbers' neighbours and changes nothing.
        press(&mut c, &mut be, "Left", None);
        press(&mut c, &mut be, "BackSpace", None);
        type_async(&mut c, &mut be, "184");
        press(&mut c, &mut be, "Escape", None);
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, [format!("{}{}我好", PHONES[1], PHONES[0])]);
        assert_nothing_learned(&c, &dir);
    }

    #[test]
    fn backspace_into_a_retyped_phone_number_keeps_it_from_the_model() {
        let (mut c, mut be, dir) = retyping("0912345678");
        press(&mut c, &mut be, "Right", None);
        for _ in 0..8 {
            press(&mut c, &mut be, "BackSpace", None);
        }
        assert_eq!((c.ui.preedit.as_str(), c.timer), ("你09", None));
        type_async(&mut c, &mut be, "87654321"); // the corrected number
        assert_eq!((c.ui.preedit.as_str(), c.timer), ("你0987654321", None));
        type_async(&mut c, &mut be, "ji3");
        answer(&mut c, &mut be, &["我"]);
        assert_eq!((c.ui.preedit.as_str(), &be.requests[..]), ("你0987654321我", &["ji3".to_string()][..]));
        // Delete everything after 你: an ordinary composition again, learning included.
        for _ in 0..13 {
            press(&mut c, &mut be, "BackSpace", None);
        }
        assert_eq!(c.keys, "su3");
        type_async(&mut c, &mut be, "cl3");
        answer(&mut c, &mut be, &["你好", "妳好"]);
        assert_eq!(be.requests.last().unwrap(), "su3cl3");
        press(&mut c, &mut be, "Down", None);
        press(&mut c, &mut be, "2", Some('2'));
        assert_eq!(c.ui.commits, ["妳好"]);
        assert_eq!(c.learned("su3cl3").as_deref(), Some("妳好"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn number_spans_leave_zhuyin_and_words_alone() {
        let got = |k: &'static str| guards::number_spans(k).iter().map(|&(a, b)| &k[a..b]).collect::<Vec<_>>();
        for (keys, want) in [
            ("s830912345678", "0912345678"), // ㄋㄚˇ ends in final + tone digits
            ("09123456782k7", "0912345678"), // 的 starts with a digit key
            ("09123456784", "09123456784"),  // one digit too many: no part of it may go out
            ("0912345678-3", "0912345678-3"),
            ("02-2345-67894-3", "02-2345-67894-3"),
            ("0-9-1-2-3-4-5-6-7-8", "0-9-1-2-3-4-5-6-7-8"),
            ("00886912345678ji3", "00886912345678"),
            ("+886912345678", "886912345678"),
            ("tel03-4567890", "03-4567890"),
            ("tel0422345678", "0422345678"),
            ("tel3456-7890", "3456-7890"),
            ("tel02-2345-", "02-2345-"),
            ("s030912-345-678", "0912-345-678"), // ㄋㄢˇ, not 030-912…
            ("tel0800-123-456", "0800-123-456"),
            ("su323456789", "23456789"),
            ("ji3112", "112"),
            ("2845", "2845"), // nothing follows ㄓ: not Zhuyin
        ] {
            assert_eq!(got(keys), [want], "{keys}");
        }
        assert_eq!(got("0912.345.678"), ["0912", "345", "678"]);
        for keys in ["184184", "2845 ", "2845j3", "su3184", "28604", "h264", "covid19", "iphone16 ", "su3cl3", "-3", "", "２０２４"] {
            assert!(got(keys).is_empty(), "{keys}");
        }
    }

    /// Every digit of every phone number is inside a span, whatever stands around it, and Zhuyin and
    /// words next to it are not.
    #[test]
    fn number_spans_cover_phone_numbers_in_any_context() {
        let phones = ["0912345678", "02-2345-6789", "0912-345-678", "0223456789", "04-2345-6789", "03-4567890", "037-123456", "0800-123-456"];
        let before = ["", "tel", "tel ", "TEL", "t", "ji3", "su3cl3", "s83", "s03", "su3184", "184", "184 ", "ji ", "no", "telsu3", "(", "h264 "];
        let after = ["", " ", "ji3", "184184", " 184184", "2k7", "tel", " ok", "su3cl3", ")", ".", "18 "];
        let mut n = 0;
        for a in phones {
            for b in [""].iter().chain(&phones) {
                for sep in ["", " ", "-", "/", ",", "ji3", "tel", "184"] {
                    for pre in before {
                        for post in after {
                            if b.is_empty() && !sep.is_empty() {
                                continue;
                            }
                            let keys = format!("{pre}{a}{sep}{b}{post}");
                            let spans = guards::number_spans(&keys);
                            let inside = |from: usize, len: usize| (from..from + len).all(|i| spans.iter().any(|s| s.0 <= i && i < s.1));
                            let at = pre.len() + a.len() + sep.len();
                            assert!(inside(pre.len(), a.len()) && inside(at, b.len()), "{keys}: {spans:?}");
                            assert!(spans.windows(2).all(|w| w[0].1 <= w[1].0), "{keys}: {spans:?}");
                            // One number of the usual length: nothing around it is taken for digits.
                            if b.is_empty() {
                                assert_eq!(spans, [(pre.len(), pre.len() + a.len())], "{keys}");
                            }
                            n += 1;
                        }
                    }
                }
            }
        }
        assert!(n > 100_000, "{n}");
    }

    /// Round 3 audit: the digits of `03-4184841` read as ㄢˇㄦˋㄅㄚˋㄚˋㄅ, so it was no number before `cl3`.
    const REGIONAL: [&str; 6] = ["03-4184841", "034184841", "03-4184184", "04-2345678", "07-1234567", "04-1841-8494"];
    const EXTENSIONS: [&str; 6] = ["02-2345-6789-1", "0912345678-1", "03-4184841-123", "03-6086546-123", "04-4079420-123", "02-2345-6789-"];

    #[test]
    fn regional_landline_and_extension_retyped_never_reach_the_model() {
        for phone in REGIONAL.iter().chain(&EXTENSIONS) {
            assert_retype(phone, phone, &[]);
            assert_retype(&format!("{phone}cl3"), &format!("{phone}好"), &[]);
            assert_retype(&format!("{phone}ji3"), &format!("{phone}我"), &[]);
            assert_retype(&format!("{phone}tel"), &format!("{phone}tel"), &["tel"]);
            assert_retype(&format!("tel{phone}cl3"), &format!("tel{phone}好"), &["tel"]);
        }
    }

    #[test]
    fn regional_landline_and_extension_picked_rows_are_never_learned() {
        for phone in REGIONAL.iter().chain(&EXTENSIONS) {
            for keys in [format!("{phone}cl3"), format!("{phone}ji3"), format!("{phone}tel"), format!("tel{phone}"), format!("s{phone}")] {
                let (mut c, mut be, dir) = guarded();
                type_async(&mut c, &mut be, &keys);
                answer(&mut c, &mut be, &["你好", "妳好"]);
                press(&mut c, &mut be, "Down", None);
                press(&mut c, &mut be, "2", Some('2'));
                assert_eq!(c.ui.commits, ["妳好"], "{keys}");
                assert_nothing_learned(&c, &dir);
            }
        }
    }

    /// A number on its own asks the model for nothing, at every key from the one that completes it on:
    /// at the start, and after a retyped number.
    #[test]
    fn standalone_number_with_an_extension_never_reaches_the_model() {
        for phone in REGIONAL.iter().chain(&EXTENSIONS) {
            for after_number in [false, true] {
                let (mut c, mut be, dir) = if after_number { retyping("0912345678") } else { guarded() };
                let head = if after_number { "你0912345678" } else { "" };
                if after_number {
                    press(&mut c, &mut be, "Right", None);
                }
                for tail in ["", " "] {
                    for (i, ch) in format!("{phone}{tail}").chars().enumerate() {
                        press(&mut c, &mut be, if ch == ' ' { "space" } else { "x" }, Some(ch));
                        let whole = i + 1 == phone.len() + tail.len() || phone[..phone.len().min(i + 1)].bytes().filter(u8::is_ascii_digit).count() >= 10;
                        assert!(!whole || c.timer.is_none(), "{phone}: a model request is due after key {i}");
                    }
                    assert_eq!(c.ui.preedit, format!("{head}{phone}{tail}"));
                    for _ in 0..phone.len() + tail.len() {
                        press(&mut c, &mut be, "BackSpace", None);
                    }
                }
                type_async(&mut c, &mut be, phone);
                press(&mut c, &mut be, "Return", None);
                assert_eq!(c.ui.commits, [format!("{head}{phone}")]);
                assert!(be.requests.is_empty(), "{phone}: {:?}", be.requests);
                assert_nothing_learned(&c, &dir);
            }
        }
    }

    /// Spec 056 scope: a word with a number typed after `Right` is normal typing. The model gets those
    /// keys, never the number retyped before them, and nothing is learned.
    #[test]
    fn word_with_a_number_typed_after_a_retyped_number_is_never_learned() {
        for phone in PHONES.iter().chain(&REGIONAL) {
            let (mut c, mut be, dir) = retyping("0912345678");
            press(&mut c, &mut be, "Right", None);
            let keys = format!("tel{phone}");
            type_async(&mut c, &mut be, &keys);
            answer(&mut c, &mut be, &["你好", "妳好"]);
            press(&mut c, &mut be, "Down", None);
            press(&mut c, &mut be, "2", Some('2'));
            assert_eq!(c.ui.commits, ["你0912345678妳好"]);
            assert_eq!(be.requests, [keys]);
            assert_nothing_learned(&c, &dir);
        }
    }

    /// Round 4 audit: an 04 number has 9 or 10 digits; neither may hide the number or cut the Zhuyin
    /// after it.
    #[test]
    fn landline_04_of_9_or_10_digits_next_to_numbers_and_zhuyin() {
        for (rk, want, asked) in [
            ("04-41841840912345678", "04-41841840912345678", &[][..]),
            ("04-418418404-2345-6789", "04-418418404-2345-6789", &[]),
            ("04-23456781" /* 10 digits */, "04-23456781", &[]),
            ("04-2345678103-4184184", "04-2345678103-4184184", &[]),
            ("04-23456781ji3", "04-23456781我", &[]),
            ("04-7234567184184", "04-7234567爸爸", &["184184"]),
            ("04-4184184184184", "04-4184184爸爸", &["184184"]),
            ("04-2345678184184", "04-2345678爸爸", &["184184"]),
            ("04-2345-6789184184", "04-2345-6789爸爸", &["184184"]),
            ("049-2345678184184", "049-2345678爸爸", &["184184"]),
            ("184184047234567184184", "爸爸047234567爸爸", &["184184", "184184"]),
        ] {
            assert_retype(rk, want, asked);
        }
    }

    /// Round 4 audit: digits with a whole phone number typed alone stay as typed, also with Zhuyin
    /// digits or a space behind the number. `184184` alone converts.
    #[test]
    fn only_digits_with_a_phone_number_typed_alone_never_reach_the_model() {
        for phone in PHONES.iter().chain(&REGIONAL).chain(&EXTENSIONS) {
            for tail in ["184184", "184184 ", " 184184", " 184184 ", "184184  "] {
                let (mut c, mut be, dir) = guarded();
                let keys = format!("{phone}{tail}");
                for ch in keys.chars() {
                    press(&mut c, &mut be, if ch == ' ' { "space" } else { "x" }, Some(ch));
                }
                assert!(c.timer.is_none(), "{keys:?}: a model request is due");
                press(&mut c, &mut be, "Return", None);
                assert_eq!(c.ui.commits, [keys.as_str()]);
                assert!(be.requests.is_empty(), "{keys:?}: {:?}", be.requests);
                assert_nothing_learned(&c, &dir);
            }
        }
        let (mut c, mut be, dir) = guarded();
        type_async(&mut c, &mut be, "184184");
        press(&mut c, &mut be, "Return", None);
        assert_eq!(c.ui.commits, ["爸爸"]);
        assert_eq!(be.requests, ["184184"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Every area code with subscriber digits that spell Zhuyin as often as possible, with and without
    /// hyphens and an extension: every digit of the number is inside a span. A landline has no 0 after its
    /// area code (`03095…` could be ㄢˇ and a mobile number).
    #[test]
    fn number_spans_cover_every_area_code() {
        let mut seed = 1u32;
        let mut pick = |n: usize| {
            seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12_345);
            (seed >> 16) as usize % n
        };
        let mut zhuyin = 0;
        for (code, len) in [("02", 8), ("03", 7), ("037", 6), ("04", 8), ("04", 7), ("049", 7), ("05", 7), ("06", 7), ("07", 7), ("08", 7), ("089", 6), ("09", 8)] {
            for n in 0..400 {
                // Every other number is made of digit syllables.
                let mut number = String::new();
                while number.len() < len {
                    if n % 2 == 0 {
                        number += ["184", "284", "193", "503", "84", "94", "53", "56"][pick(8)];
                    } else {
                        number.push(b"1234567890"[pick(if number.is_empty() && code != "09" { 9 } else { 10 })] as char);
                    }
                }
                number.truncate(len);
                if (code, len) == ("04", 8) && number.starts_with(['7', '8']) {
                    number.replace_range(..1, "2"); // 04-7 and 04-8 numbers have 9 digits
                }
                for phone in [format!("{code}{number}"), format!("{code}-{number}"), format!("{code}-{}-{}", &number[..3], &number[3..])] {
                    zhuyin += (!guards::is_protected_digits(&phone)) as usize;
                    for pre in ["", "tel", "ji3", "184 ", "0912345678", "02-2345-6789-"] {
                        for post in ["", " ", "cl3", "ji3", "u3", "tel", "-1", "-123cl3", " 184184"] {
                            let keys = format!("{pre}{phone}{post}");
                            let spans = guards::number_spans(&keys);
                            let inside = |i: usize| spans.iter().any(|s| s.0 <= i && i < s.1);
                            assert!((pre.len()..pre.len() + phone.len()).all(inside), "{keys}: {spans:?}");
                        }
                    }
                }
            }
        }
        assert!(zhuyin > 100, "{zhuyin} numbers read as Zhuyin");
    }

    #[test]
    fn only_numbers_have_nothing_for_the_model() {
        for k in ["0912345678", "0912345678 ", "02-2345-6789-1", "02-2345-6789-", "02-2345-6", "03-4184184", "0912345678 02-2345-6789", "0912345678184184", "0912345678184184 ", "03-4184184184184", "0912345678 184184"] {
            assert!(guards::is_only_numbers(k), "{k}");
        }
        for k in ["", " ", "184184", "2845 ", "10 ", "03-4184", "ji3", "tel0912345678", "0912345678ji3", "184184 ", "184184 2024"] {
            assert!(!guards::is_only_numbers(k), "{k}");
        }
    }

    #[test]
    fn phone_numbers_are_found_whatever_else_the_keys_spell() {
        for k in ["0912345678", "0912-345-678", "03-4184841cl3", "031841841u3", "tel02-2345-6789-1", "s0418418494", "18403-4184184"] {
            assert!(guards::has_phone_number(k), "{k}");
        }
        for k in ["", "184184", "03-4184", "su3cl3", "2024", "0912 34567"] {
            assert!(!guards::has_phone_number(k), "{k}");
        }
    }

    /// No word of the shipped Zhuyin table is taken for a number.
    #[test]
    fn no_zhuyin_table_entry_is_a_number() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../Sources/TaipoCore/Resources/zh.tsv");
        let table = std::fs::read_to_string(path).unwrap();
        let number = |l: &&str| {
            let keys = l.split('\t').next().unwrap();
            guards::has_phone_number(keys) || !guards::number_spans(keys).is_empty() || guards::is_only_numbers(keys)
        };
        let wrong: Vec<&str> = table.lines().filter(number).collect();
        assert!(wrong.is_empty(), "{} entries: {:?}", wrong.len(), &wrong[..wrong.len().min(20)]);
        assert!(table.lines().count() > 100_000);
    }

    #[test]
    fn has_protected_digits_finds_a_number_in_a_sentence() {
        for t in ["0912345678", "妳0912345678", "打02-2345-6789給我", "-0912345678-", "0912 345 678", "tel0912345678", "0-9-1-2-3-4-5-6-7-8"] {
            assert!(guards::has_protected_digits(t), "{t}");
        }
        for t in ["", "妳好", "第18課", "covid-19", "-", "候選11"] {
            assert!(!guards::has_protected_digits(t), "{t}");
        }
    }
}
