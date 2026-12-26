//! `CompositionCore`: the pure state machine of Spec 078 第 2、3 節. No clock, no I/O, no model calls.

use std::sync::Arc;

use super::memory::MemoryApplier;
use super::numbers::{keeps_numbers, may_hold_grouped_number, number_ranges, text_holds_long_number};
use super::text::{
    align_with_budget, case_variants, is_single_syllable, joined, keep_typed_case, raw_grains, split_text,
    verbatim_grain, AlignBudget, AlignBudgetExceeded, Grain, GrainKind, Lexicon, LexiconSource,
};
use super::types::*;
use crate::guards::{has_phone_number, is_protected_digits};

pub const MAX_GRAIN_SCALARS: usize = 16;
pub const MAX_DRAFT_BYTES: usize = 4096;
pub const MAX_KEYS: usize = 256;
pub const MAX_TOUCH_KEY_PROBS: usize = 16;
pub const MAX_TEXT_BYTES: usize = 4096;
pub const MAX_CONTEXT_BYTES: usize = 65536;
pub const CONTEXT_TAIL_SCALARS: usize = crate::personal_memory::CONTEXT_TAIL_SCALARS;
pub const MAX_REPLY_ROWS: usize = 32;
pub const MAX_ROW_SCALARS: usize = 512;

const STACK_LIMIT: usize = 64;
const RECOMPUTE_MAX_KEYS: usize = 157;

/// Shared single-grain replacement and total draft size invariant used by `ends_draft`, `is_inert`,
/// surfaced candidate filters, and every single-grain write path.
pub(crate) fn grain_replacement_fits(
    total_bytes: usize,
    old_text: &str,
    new_text: &str,
    keeps_old_text: bool,
) -> bool {
    if keeps_old_text {
        return total_bytes <= MAX_DRAFT_BYTES;
    }
    new_text.chars().count() <= MAX_GRAIN_SCALARS
        && total_bytes.saturating_sub(old_text.len()).saturating_add(new_text.len()) <= MAX_DRAFT_BYTES
}

fn grains_bytes(grains: &[Grain]) -> usize {
    grains.iter().map(|g| g.text.len()).sum()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum LayerKind {
    Segment,
    Homophone,
    Pick,
}

/// Grains and candidates at one moment (lock stack, Spec 069 SH16).
#[derive(Clone, Debug, PartialEq)]
struct Snap {
    keys: Vec<char>,
    grains: Vec<Grain>,
    locked: usize,
    cands: Vec<Candidate>,
    cand_base: usize,
}

#[derive(Clone, Debug)]
struct Layer {
    kind: LayerKind,
    keys_len: usize,
    before: Snap,
    /// `None` once a deletion of a grain made it invalid (only lock layers survive such a deletion).
    after: Option<Snap>,
}

#[derive(Clone, Debug)]
struct Pending {
    id: u64,
    purpose: Purpose,
    /// Grains before this index are fixed for the request; `kend` is their key end.
    fixed: usize,
    kend: usize,
    /// The answer rows are the text after the fixed prefix, not whole sentences.
    tail: bool,
    forced: Option<String>,
    /// The key ranges to decode, one request each: the keys between the long numbers (Spec 078 外殼 3).
    parts: Vec<(usize, usize)>,
    /// Answer rows of the parts before the one the core waits for.
    answers: Vec<Vec<Row>>,
    /// The model gave a row for at least one of them.
    answered: bool,
}

/// An answer row as grains, aligned to the keys.
type Row = Vec<Grain>;

/// The grains `from..to` for the keys `start..end` between two long numbers.
struct Part {
    from: usize,
    to: usize,
    start: usize,
    end: usize,
}

/// The caret as a place in the keys: an answer or a deletion can change the number of grains before it.
enum Place {
    End,
    /// The framed grain.
    Frame(Grain),
    At(usize),
}

/// How many grains stay when the keys become `keys`: up to the last decoded or chosen grain (the raw tail after it is
/// split again), and up to the first grain that no longer matches the long numbers in `keys`.
struct Kept {
    decoded: usize,
    matching: usize,
}

fn kept<'a>(mut grains: impl DoubleEndedIterator<Item = &'a Grain> + ExactSizeIterator + Clone, keys: &[char]) -> Kept {
    let numbers = number_ranges(keys);
    let matches = |g: &Grain| match g.kind {
        GrainKind::Verbatim => numbers.contains(&(g.start, g.end)),
        _ => !numbers.iter().any(|n| g.start < n.1 && n.0 < g.end),
    };
    let matching = grains.clone().position(|g| !matches(g)).unwrap_or(grains.len());
    let decoded = grains
        .rposition(|g| g.chosen || !matches!(g.kind, GrainKind::Raw | GrainKind::Verbatim))
        .map_or(0, |i| i + 1);
    Kept { decoded: decoded.min(matching), matching }
}

/// `new` as the text of grain `i` keeps the long numbers: a number takes no other text, and the text next to one gets
/// no digit there that it does not have now (Spec 078 外殼 3).
fn pick_keeps_numbers<G>(grains: &[G], view: impl Fn(&G) -> (&str, bool), i: usize, new: &str) -> bool {
    let (old, verbatim) = view(&grains[i]);
    if old == new || !grains.iter().any(|g| view(g).1) {
        return true;
    }
    let from = grains[..i].iter().rposition(|g| view(g).1).map_or(0, |n| n + 1);
    let to = grains[i..].iter().position(|g| view(g).1).map_or(grains.len(), |n| i + n);
    let text = |range: &[G]| -> String { range.iter().map(|g| view(g).0).collect() };
    !verbatim && {
        let (left, right) = (text(&grains[from..i]), text(&grains[i + 1..to]));
        let before = from.checked_sub(1).map(|n| view(&grains[n]).0);
        let after = grains.get(to).map(|g| view(g).0);
        keeps_numbers(&format!("{left}{new}{right}"), &format!("{left}{old}{right}"), before, after)
    }
}

/// Is the event `PickCharacter` or `TapHomophone` an end-of-draft send (Spec 078 第 3 節 末格自動送出)?
/// The same rule as the core: current `revision`, a valid target (an unlocked grain that is not the protected
/// verbatim draft; a homophone the screen offers), the last grain, and within `grain_replacement_fits`.
pub fn ends_draft(display: &DisplayState, event: &InputEvent) -> bool {
    let n = display.grains.len();
    let total_bytes: usize = display.grains.iter().map(|g| g.text.len()).sum();
    match event {
        InputEvent::PickCharacter { revision, index, text } => {
            *revision == display.revision
                && display.segment_prefix
                && n > 0
                && *index + 1 == n
                && *index >= display.locked
                && !shows_verbatim(display)
                && pick_keeps_numbers(&display.grains, |g| (g.text.as_str(), g.verbatim), *index, text)
                && {
                    let old_text = display.grains[*index].text.as_str();
                    grain_replacement_fits(total_bytes, old_text, text, text.as_str() == old_text)
                }
        }
        InputEvent::TapHomophone { revision, text } => {
            *revision == display.revision
                && n > 0
                && display.locked + 1 == n
                && display.homophones.contains(text)
                && {
                    let old_text = display.grains[display.locked].text.as_str();
                    grain_replacement_fits(total_bytes, old_text, text, text.as_str() == old_text)
                }
        }
        _ => false,
    }
}

/// The draft is the protected verbatim draft (Spec 078 外殼 3). It reads the flag the core sets from the raw keys,
/// never the screen text: a model answer that happens to be digits is an ordinary grain.
fn shows_verbatim(display: &DisplayState) -> bool {
    display.protected_digits
}

pub struct CompositionCore {
    settings: Settings,
    secure: bool,
    lex: LexiconSource,
    applier: Box<dyn MemoryApplier>,
    keys: Vec<char>,
    touches: Vec<Option<Touch>>,
    grains: Vec<Grain>,
    locked: usize,
    caret: usize,
    framed: bool,
    cands: Vec<Candidate>,
    /// Number of grains left of the rows in `cands` (0: whole sentences; else tail rows).
    cand_base: usize,
    context: String,
    stack: Vec<Layer>,
    pending: Option<Pending>,
    forcing: bool,
    /// A forced decode answered empty or failed: the next `Pause` sends a plain decode even with no raw key
    /// (Spec 078 第 3 節 失敗處理, Spec 062 SP11).
    redo: bool,
    send_wait: Option<SendWait>,
    revision: u64,
    next_id: u64,
    next_token: u64,
}

type Signature = (Vec<char>, Vec<(String, usize, usize, bool)>, usize, usize, bool);

impl CompositionCore {
    pub fn new(settings: Settings, lex: Arc<Lexicon>, applier: Box<dyn MemoryApplier>) -> Self {
        Self::with_lexicon(settings, LexiconSource::Parsed(lex), applier)
    }

    pub fn with_lexicon(settings: Settings, lex: LexiconSource, applier: Box<dyn MemoryApplier>) -> Self {
        CompositionCore {
            settings,
            secure: false,
            lex,
            applier,
            keys: Vec::new(),
            touches: Vec::new(),
            grains: Vec::new(),
            locked: 0,
            caret: 0,
            framed: false,
            cands: Vec::new(),
            cand_base: 0,
            context: String::new(),
            stack: Vec::new(),
            pending: None,
            forcing: settings.segment_prefix,
            redo: false,
            send_wait: None,
            revision: 0,
            next_id: 1,
            next_token: 1,
        }
    }

    pub fn keys(&self) -> String {
        self.keys.iter().collect()
    }

    /// The `id` of the request the core still waits for.
    pub fn pending_id(&self) -> Option<u64> {
        self.pending.as_ref().map(|p| p.id)
    }

    pub fn display(&self) -> DisplayState {
        self.view(true)
    }

    pub fn handle(&mut self, event: InputEvent) -> Step {
        let mut fx = Vec::new();
        if self.is_stale(&event) || self.is_inert(&event) {
            return Step { display: self.view(true), effects: fx };
        }
        let before = self.signature();
        let reply = matches!(event, InputEvent::DecodeReply { .. } | InputEvent::DecodeFailed { .. });
        let mut consumed = true;
        match event {
            InputEvent::SetSecure(true) | InputEvent::FieldLost => {
                if event == InputEvent::SetSecure(true) {
                    self.secure = true;
                }
                self.clear(&mut fx);
            }
            InputEvent::SendPicked { .. } => self.commit(self.send_text(), &mut fx),
            InputEvent::SendRejected { .. } => self.send_wait = None,
            ev => {
                let setting = matches!(
                    ev,
                    InputEvent::SetSegmentPrefix(_)
                        | InputEvent::SetLearning(_)
                        | InputEvent::SetContext(_)
                        | InputEvent::SetSecure(false)
                );
                let click_or_move = matches!(
                    ev,
                    InputEvent::TapSegment { .. }
                        | InputEvent::TapHomophone { .. }
                        | InputEvent::PickCharacter { .. }
                        | InputEvent::ChooseCandidate { .. }
                        | InputEvent::Flick(_)
                        | InputEvent::Step(_)
                );
                let wait = self.send_wait;
                if !setting {
                    self.send_wait = None;
                }
                consumed = self.dispatch(ev, &mut fx);
                // A click or move that changed nothing is not a valid event: the wait stays (Spec 078 第 3 節).
                if click_or_move && fx.is_empty() && self.signature() == before {
                    self.send_wait = wait;
                }
            }
        }
        // An answer keeps the revision, unless it took the frame or the place inside the draft away: a click on a row
        // of that grain must not count as one on a whole sentence.
        let lost_place = reply && before.3 < before.1.len() + usize::from(before.4) && self.at_end();
        if !reply && self.signature() != before || lost_place {
            self.revision += 1;
        }
        Step { display: self.view(consumed), effects: fx }
    }

    fn is_stale(&self, event: &InputEvent) -> bool {
        match event {
            InputEvent::DecodeReply { id, .. } | InputEvent::DecodeFailed { id } => self.pending_id() != Some(*id),
            InputEvent::TapSegment { revision, .. }
            | InputEvent::TapHomophone { revision, .. }
            | InputEvent::PickCharacter { revision, .. }
            | InputEvent::ChooseCandidate { revision, .. } => *revision != self.revision,
            InputEvent::SendPicked { token } => self.send_wait.map(|w| w.token) != Some(*token),
            InputEvent::SendRejected { token } => {
                self.send_wait != Some(SendWait { token: *token, kind: SendKind::EndOfDraft })
            }
            _ => false,
        }
    }

    /// A click on a target the screen does not offer (Spec 078 第 3 節 送出等待 第 4 點) or an event
    /// that would exceed draft/grain bounds: it changes nothing and does not end a send wait or pending decode.
    fn is_inert(&self, event: &InputEvent) -> bool {
        if self.secure {
            return false;
        }
        match event {
            InputEvent::Key { ch, .. } => !self.can_append_key(*ch),
            InputEvent::TapSegment { text, .. } => !self.segments().contains(text),
            InputEvent::TapHomophone { text, .. } => !self.homophones().contains(text),
            InputEvent::PickCharacter { index, text, .. } => !self.can_pick_character(*index, text),
            InputEvent::ChooseCandidate { text, .. } => {
                let in_frame = self.framed || self.caret < self.grains.len();
                if self.protected() {
                    // Shell 3: only the verbatim row at the end sends; the frame offers nothing else.
                    in_frame || *text != self.keys()
                } else if in_frame {
                    self.caret <= self.locked || !self.can_replace_grain(self.caret - 1, text)
                } else {
                    // Shell 3: no row sends a draft with other digits than its long numbers have.
                    !self.row_keeps_numbers(&(self.text_to(self.cand_base.min(self.grains.len())) + text))
                }
            }
            _ => false,
        }
    }

    fn signature(&self) -> Signature {
        let g = self.grains.iter().map(|g| (g.text.clone(), g.start, g.end, g.chosen)).collect();
        (self.keys.clone(), g, self.locked, self.caret, self.framed)
    }

    fn dispatch(&mut self, event: InputEvent, fx: &mut Vec<Effect>) -> bool {
        if self.secure {
            let pass = match event {
                InputEvent::Key { ch, .. } => Some(PassKey::Char(ch)),
                InputEvent::Backspace => Some(PassKey::Backspace),
                InputEvent::Confirm => Some(PassKey::Confirm),
                InputEvent::Cancel => Some(PassKey::Cancel),
                InputEvent::Flick(d) => Some(PassKey::Flick(d)),
                InputEvent::Step(s) => Some(PassKey::Step(s)),
                InputEvent::SetSecure(false) => {
                    self.secure = false;
                    None
                }
                InputEvent::SetSegmentPrefix(v) => {
                    // No draft here, so the next draft starts with forcing as the setting says.
                    self.settings.segment_prefix = v;
                    self.forcing = v;
                    None
                }
                InputEvent::SetLearning(v) => {
                    self.settings.learning = v;
                    None
                }
                _ => None,
            };
            return match pass {
                Some(k) => {
                    fx.push(Effect::PassThrough(k));
                    false
                }
                None => true,
            };
        }
        match event {
            InputEvent::Key { ch, touch } => self.key(ch, touch, fx),
            InputEvent::Backspace => return self.backspace(fx),
            InputEvent::Confirm => {
                if self.keys.is_empty() {
                    fx.push(Effect::PassThrough(PassKey::Confirm));
                    return false;
                }
                if self.has_raw() && !self.protected() {
                    self.request(Purpose::CommitWait, fx);
                } else {
                    self.commit(self.send_text(), fx);
                }
            }
            InputEvent::Cancel => {
                if self.keys.is_empty() {
                    fx.push(Effect::PassThrough(PassKey::Cancel));
                    return false;
                }
                self.clear(fx);
            }
            InputEvent::Pause => {
                if self.has_raw() || self.redo {
                    self.request(Purpose::Pause, fx);
                } else if self.is_verbatim() {
                    self.cands = vec![Candidate::new(self.keys(), CandidateKind::Raw)];
                    self.cand_base = 0;
                }
            }
            InputEvent::DecodeReply { rows, .. } => self.reply(Some(rows), fx),
            InputEvent::DecodeFailed { .. } => self.reply(None, fx),
            InputEvent::TapSegment { text, .. } => self.tap_segment(&text, fx),
            InputEvent::TapHomophone { text, .. } => self.tap_homophone(text, fx),
            InputEvent::PickCharacter { index, text, .. } => self.pick(index, text, fx),
            InputEvent::ChooseCandidate { text, kind, .. } => self.choose(text, kind, fx),
            InputEvent::Flick(d) => self.flick(d, fx),
            InputEvent::Step(s) => self.step(s),
            InputEvent::SetSegmentPrefix(v) => self.set_segment_prefix(v, fx),
            InputEvent::SetLearning(v) => self.settings.learning = v,
            InputEvent::SetContext(c) => self.context = c,
            InputEvent::SetSecure(false) => {}
            InputEvent::SetSecure(true) | InputEvent::FieldLost | InputEvent::SendPicked { .. } => {}
            InputEvent::SendRejected { .. } => {}
        }
        true
    }

    // ---- derived state ----

    fn preedit(&self) -> String {
        joined(&self.grains)
    }

    fn protected(&self) -> bool {
        is_protected_digits(&self.keys())
    }

    /// What every send writes (Spec 078 外殼 3): protected digits as typed, else the preedit with
    /// its long numbers as typed.
    fn send_text(&self) -> String {
        if self.protected() {
            return self.keys();
        }
        // The last check: `settle` and the click checks keep the screen sound, so this does not change it.
        Some(self.preedit()).filter(|t| self.row_keeps_numbers(t)).unwrap_or_else(|| self.keys())
    }

    fn keys_in(&self, start: usize, end: usize) -> String {
        self.keys[start..end].iter().collect()
    }

    /// The grains between the long numbers, one entry per gap, also for an empty one.
    fn parts(&self, numbers: &[(usize, usize)]) -> Vec<Part> {
        let marks = self.grains.iter().enumerate().filter(|(_, g)| g.kind == GrainKind::Verbatim).map(|(i, _)| i);
        let starts = std::iter::once((0, 0)).chain(marks.clone().map(|i| i + 1).zip(numbers.iter().map(|n| n.1)));
        let ends = marks.zip(numbers.iter().map(|n| n.0)).chain([(self.grains.len(), self.keys.len())]);
        starts.zip(ends).map(|((from, start), (to, end))| Part { from, to, start, end }).collect()
    }

    fn part_text(&self, p: &Part) -> String {
        joined(&self.grains[p.from..p.to])
    }

    /// What the screen shows for the keys of `p` may stand next to the numbers around them.
    fn part_is_sound(&self, numbers: &[(usize, usize)], p: &Part) -> bool {
        numbers.is_empty() || self.may_stand_for(numbers, &self.part_text(p), p.start, p.end)
    }

    /// `text` may stand for `keys[start..end]`, all keys between two long numbers: the keys as typed, or an answer that
    /// adds no digit to the numbers.
    fn may_stand_for(&self, numbers: &[(usize, usize)], text: &str, start: usize, end: usize) -> bool {
        let keys = self.keys_in(start, end);
        text == keys || !text.is_empty() && !keys.is_empty() && self.is_answer(numbers, text, start, end)
    }

    fn is_answer(&self, numbers: &[(usize, usize)], text: &str, start: usize, end: usize) -> bool {
        let number = |n: &(usize, usize)| self.keys_in(n.0, n.1);
        let before = numbers.iter().find(|n| n.1 == start).map(number);
        let after = numbers.iter().find(|n| n.0 == end).map(number);
        numbers.is_empty() || keeps_numbers(text, &self.keys_in(start, end), before.as_deref(), after.as_deref())
    }

    /// The whole-draft text `full` has every long number as typed, and between them only texts that may stand there.
    fn row_keeps_numbers(&self, full: &str) -> bool {
        let numbers = number_ranges(&self.keys);
        numbers.is_empty()
            || self
                .split_at_numbers(full, 0)
                .is_some_and(|parts| parts.iter().all(|&(t, start, end)| self.may_stand_for(&numbers, t, start, end)))
    }

    fn text_to(&self, n: usize) -> String {
        joined(&self.grains[..n])
    }

    fn key_end(&self, n: usize) -> usize {
        if n == 0 {
            0
        } else {
            self.grains[n - 1].end
        }
    }

    fn keys_of(&self, g: &Grain) -> String {
        self.keys[g.start.min(self.keys.len())..g.end.min(self.keys.len())].iter().collect()
    }

    fn has_raw(&self) -> bool {
        self.grains.iter().any(|g| g.kind == GrainKind::Raw)
    }

    fn is_verbatim(&self) -> bool {
        !self.grains.is_empty() && self.grains.iter().all(|g| g.kind == GrainKind::Verbatim)
    }

    fn at_end(&self) -> bool {
        !self.framed && self.caret == self.grains.len()
    }

    fn all_locked(&self) -> bool {
        self.locked >= self.grains.len()
    }

    /// Fixed prefix: up to the last locked or chosen grain.
    fn fixed(&self) -> usize {
        let chosen = self.grains.iter().rposition(|g| g.chosen).map_or(0, |i| i + 1);
        self.locked.max(chosen)
    }

    fn suspicious(&self) -> Vec<usize> {
        let mut s: Vec<(f32, usize)> = self
            .grains
            .iter()
            .enumerate()
            .filter(|(i, g)| *i >= self.locked && !g.chosen)
            .filter_map(|(i, g)| g.margin.map(|m| (m, i)))
            .collect();
        s.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
        s.into_iter().take(3).map(|(_, i)| i).collect()
    }

    fn segments(&self) -> Vec<String> {
        if !self.settings.segment_prefix || !self.at_end() {
            return Vec::new();
        }
        let mut out = Vec::new();
        for cut in self.locked + 1..self.grains.len() {
            let g = &self.grains[cut - 1];
            if !g.kind.decoded() || !g.aligned {
                break;
            }
            out.push(joined(&self.grains[self.locked..cut]));
        }
        out
    }

    fn draft_bytes(&self) -> usize {
        grains_bytes(&self.grains)
    }

    fn prefix_bytes(&self, n: usize) -> usize {
        grains_bytes(&self.grains[..n.min(self.grains.len())])
    }

    fn place(&self) -> Place {
        if self.framed {
            Place::Frame(self.grains[self.caret - 1].clone())
        } else if self.caret == self.grains.len() {
            Place::End
        } else {
            Place::At(self.key_end(self.caret))
        }
    }

    /// Puts the caret back after the grains changed. Only the one grain with the same keys takes the frame, and only
    /// the one gap at the same key takes the caret; else the caret goes to the end, never to another grain.
    fn put_back(&mut self, place: Place) {
        let one = |mut found: Vec<usize>| if found.len() == 1 { found.pop() } else { None };
        let caret = match &place {
            Place::End => None,
            Place::Frame(old) => one((self.locked..self.grains.len())
                .filter(|&i| {
                    let g = &self.grains[i];
                    (g.start, g.end) == (old.start, old.end) && (g.aligned || g.text == old.text)
                })
                .map(|i| i + 1)
                .collect()),
            Place::At(key) => one((self.locked..=self.grains.len()).filter(|&i| self.key_end(i) == *key).collect()),
        };
        self.framed = caret.is_some() && matches!(place, Place::Frame(_));
        self.caret = caret.unwrap_or(self.grains.len());
    }

    fn can_replace_grain(&self, i: usize, new_text: &str) -> bool {
        let Some(g) = self.grains.get(i) else { return false };
        if !self.pick_keeps_numbers(i, new_text) {
            return false;
        }
        let keeps_old_text = self.lex.text_eq(&g.text, new_text);
        grain_replacement_fits(self.draft_bytes(), &g.text, new_text, keeps_old_text)
    }

    fn can_pick_character(&self, index: usize, new_text: &str) -> bool {
        if index < self.locked || index >= self.grains.len() || self.protected() {
            return false;
        }
        let old_text = self.grains[index].text.as_str();
        self.pick_keeps_numbers(index, new_text)
            && grain_replacement_fits(self.draft_bytes(), old_text, new_text, old_text == new_text)
    }

    fn pick_keeps_numbers(&self, i: usize, new_text: &str) -> bool {
        pick_keeps_numbers(&self.grains, |g| (g.text.as_str(), g.kind == GrainKind::Verbatim), i, new_text)
    }

    fn can_append_key(&self, ch: char) -> bool {
        if ch == ' ' && !self.keys.is_empty() && !self.at_end() {
            return true;
        }
        if self.keys.len() >= MAX_KEYS {
            return false;
        }
        let next_keys: Vec<char> = self.keys.iter().copied().chain([ch]).collect();
        let next_keys_str: String = next_keys.iter().collect();
        if is_protected_digits(&next_keys_str) {
            return next_keys_str.len() <= MAX_DRAFT_BYTES;
        }
        let decoded = kept(self.grains.iter(), &next_keys).decoded;
        let kept_bytes = grains_bytes(&self.grains[..decoded]);
        let from = if decoded == 0 { 0 } else { self.grains[decoded - 1].end };
        let raw_tail_bytes: usize =
            self.keys[from.min(self.keys.len())..].iter().map(|c| c.len_utf8()).sum::<usize>() + ch.len_utf8();
        kept_bytes.saturating_add(raw_tail_bytes) <= MAX_DRAFT_BYTES
    }

    fn homophones(&self) -> Vec<String> {
        if !self.settings.segment_prefix || !self.at_end() || self.all_locked() {
            return Vec::new();
        }
        let g = &self.grains[self.locked];
        if g.kind != GrainKind::Zh || !g.aligned {
            return Vec::new();
        }
        self.lex
            .homophones(&self.keys_of(g))
            .into_iter()
            .filter(|t| !self.lex.text_eq(t, &g.text) && self.can_replace_grain(self.locked, t))
            .collect()
    }

    /// Candidates of one grain for the frame, the left grain and up/down flicks: its homophones, itself in its
    /// original slot (or first if absent), filtering out options that would exceed draft/grain bounds.
    fn grain_list(&self, i: usize) -> Vec<String> {
        let g = &self.grains[i];
        let raw: Vec<String> =
            if g.kind == GrainKind::Zh { self.lex.homophones(&self.keys_of(g)) } else { Vec::new() };
        let mut found = false;
        let mut list = Vec::with_capacity(raw.len() + 1);
        for t in raw {
            if self.lex.text_eq(&t, &g.text) {
                if !found {
                    list.push(g.text.clone());
                    found = true;
                }
            } else if self.can_replace_grain(i, &t) {
                list.push(t);
            }
        }
        if !found {
            list.insert(0, g.text.clone());
        }
        list
    }

    fn view(&self, consumed: bool) -> DisplayState {
        let shown = if self.framed {
            Some(self.caret - 1)
        } else if self.caret < self.grains.len() && self.caret > self.locked {
            Some(self.caret - 1)
        } else {
            None
        };
        let candidates = match shown {
            Some(i) => self.grain_list(i).into_iter().map(|t| Candidate::new(t, CandidateKind::Homophone)).collect(),
            None => self.cands.clone(),
        };
        DisplayState {
            revision: self.revision,
            preedit: self.preedit(),
            grains: self
                .grains
                .iter()
                .enumerate()
                .map(|(i, g)| GrainView {
                    text: g.text.clone(),
                    start: g.start,
                    end: g.end,
                    chosen: g.chosen,
                    locked: i < self.locked,
                    margin: g.margin,
                    verbatim: g.kind == GrainKind::Verbatim,
                })
                .collect(),
            locked: self.locked,
            caret: self.caret,
            framed: self.framed,
            suspicious: self.suspicious(),
            candidates,
            segments: self.segments(),
            homophones: self.homophones(),
            consumed,
            send_wait: self.send_wait,
            segment_prefix: self.settings.segment_prefix,
            protected_digits: self.protected(),
        }
    }

    fn snap(&self) -> Snap {
        Snap {
            keys: self.keys.clone(),
            grains: self.grains.clone(),
            locked: self.locked,
            cands: self.cands.clone(),
            cand_base: self.cand_base,
        }
    }

    fn snap_matches_keys(s: &Snap, target_keys: &[char]) -> bool {
        s.keys.as_slice() == target_keys
            && s.grains.iter().all(|g| g.start <= g.end && g.end <= target_keys.len())
            && s.locked <= s.grains.len()
            && grains_bytes(&s.grains) <= MAX_DRAFT_BYTES
    }

    fn snap_is_valid(&self, s: &Snap) -> bool {
        Self::snap_matches_keys(s, &self.keys)
    }

    fn restore(&mut self, s: Snap, fx: &mut Vec<Effect>) -> bool {
        if !self.snap_is_valid(&s) {
            return false;
        }
        self.cancel_pending(fx);
        self.grains = s.grains;
        self.locked = s.locked;
        self.cands = s.cands;
        self.cand_base = s.cand_base;
        self.caret = self.grains.len();
        self.framed = false;
        true
    }

    // ---- effects helpers ----

    fn cancel_pending(&mut self, fx: &mut Vec<Effect>) {
        if let Some(p) = self.pending.take() {
            fx.push(Effect::CancelDecode { id: p.id });
        }
    }

    /// Starts a request; `tail`: only for the text after the `fixed` grains. A draft with long numbers needs one
    /// request per part between them; the numbers stay as typed (Spec 078 外殼 3).
    fn send_decode(&mut self, purpose: Purpose, fixed: usize, tail: bool, fx: &mut Vec<Effect>) {
        self.cancel_pending(fx);
        if is_protected_digits(&self.keys()) {
            return; // Shell 3: protected digits never send `Decode`.
        }
        self.redo = false;
        let kend = self.key_end(fixed);
        let numbers = number_ranges(&self.keys);
        let mut parts = Vec::new();
        let mut at = 0;
        for &(start, stop) in &numbers {
            parts.push((at, start));
            at = stop;
        }
        parts.push((at, self.keys.len()));
        if !numbers.is_empty() {
            parts.retain(|&(start, end)| start < end && !(tail && end <= kend));
        }
        if parts.is_empty() {
            // Only numbers are left: the draft is ready as it is.
            if purpose == Purpose::CommitWait {
                self.send_ready(SendKind::Confirm, fx);
            }
            return;
        }
        self.decode_part(
            Pending { id: 0, purpose, fixed, kend, tail, forced: None, parts, answers: Vec::new(), answered: false },
            fx,
        );
    }

    /// Sends the request for the next part without an answer.
    fn decode_part(&mut self, mut p: Pending, fx: &mut Vec<Effect>) {
        let (start, end) = p.parts[p.answers.len()];
        p.forced = (p.tail && (start < p.kend || start == 0)).then(|| {
            let fixed = &self.grains[..p.fixed];
            let from = fixed.iter().rposition(|g| g.kind == GrainKind::Verbatim).map_or(0, |i| i + 1);
            joined(&fixed[from..])
        });
        let beam = match p.purpose {
            Purpose::CommitWait => 1,
            _ if p.forced.is_some() => 2,
            _ => 4,
        };
        p.id = self.next_id;
        self.next_id += 1;
        let keys: String = self.keys[start..end].iter().collect();
        let hints = self.applier.hints(&keys, &self.context);
        fx.push(Effect::Decode(DecodeRequest {
            id: p.id,
            purpose: p.purpose,
            keys,
            forced_prefix: p.forced.clone(),
            beam,
            hints,
            touches: self.touches[start..end].to_vec(),
        }));
        self.pending = Some(p);
    }

    /// A `Pause` or `CommitWait` decode: with the fixed prefix when forcing is on.
    fn request(&mut self, purpose: Purpose, fx: &mut Vec<Effect>) {
        let f = self.fixed();
        self.send_decode(purpose, f, f > 0 && self.forcing, fx);
    }

    fn send_ready(&mut self, kind: SendKind, fx: &mut Vec<Effect>) {
        let token = self.next_token;
        self.next_token += 1;
        self.send_wait = Some(SendWait { token, kind });
        fx.push(Effect::SendReady { token, kind });
    }

    fn commit(&mut self, text: String, fx: &mut Vec<Effect>) {
        fx.push(Effect::Commit(text));
        self.clear(fx);
    }

    /// Drops the draft: keys, grains, locks, stack, candidates, frame, waits and context.
    fn clear(&mut self, fx: &mut Vec<Effect>) {
        self.cancel_pending(fx);
        self.keys.clear();
        self.touches.clear();
        self.grains.clear();
        self.locked = 0;
        self.caret = 0;
        self.framed = false;
        self.cands.clear();
        self.cand_base = 0;
        self.context.clear();
        self.stack.clear();
        self.forcing = self.settings.segment_prefix;
        self.redo = false;
        self.send_wait = None;
    }

    /// Re-splits the undecoded tail into raw grains after the last decoded or chosen grain. A raw grain the user
    /// picked (`PickCharacter` on an undecoded grain) keeps its `chosen` text when more keys follow.
    fn reraw(&mut self) {
        let k = kept(self.grains.iter(), &self.keys);
        self.split_from(k.decoded);
        self.unlock_from(k.matching);
        self.settle();
    }

    /// After the keys changed: every long number is one grain, and the text next to it adds no digit to it. An answer
    /// that was fine without the number (`u4` as `74`, then `0912345678`) goes back to its keys, so the next `Pause` or
    /// `Confirm` decodes it again; the other parts stay.
    fn settle(&mut self) {
        let place = self.place();
        let matching = kept(self.grains.iter(), &self.keys).matching;
        if matching < self.grains.len() {
            self.split_from(matching);
            self.unlock_from(matching);
        }
        let numbers = number_ranges(&self.keys);
        for p in self.parts(&numbers).into_iter().rev() {
            if !self.part_is_sound(&numbers, &p) {
                self.grains.splice(p.from..p.to, raw_grains(&self.keys[..p.end], p.start, &[]));
                self.unlock_from(p.from);
                self.cands.clear();
                self.cand_base = 0;
            }
        }
        if self.draft_bytes() > MAX_DRAFT_BYTES {
            self.split_from(0);
            self.unlock_from(0);
        }
        self.put_back(place);
    }

    /// Splits the keys after the first `n` grains again: raw units and verbatim numbers.
    fn split_from(&mut self, n: usize) {
        self.grains.truncate(n);
        let from = self.grains.last().map_or(0, |g| g.end);
        self.grains.extend(raw_grains(&self.keys, from, &number_ranges(&self.keys)));
        self.locked = self.locked.min(self.grains.len());
        self.caret = self.caret.min(self.grains.len());
    }

    /// A locked grain that became part of a number is no longer locked, nor is any grain after it.
    fn unlock_from(&mut self, n: usize) {
        if n < self.locked {
            self.locked = n;
            self.stack.retain(|l| l.before.locked < n);
        }
    }

    /// Shell 3 (Spec 078 第 4 節): once the keys are protected digits, the draft is one verbatim grain. Earlier
    /// locks, picks, the lock stack and the frame go, so every send writes the keys as typed.
    fn protect(&mut self, fx: &mut Vec<Effect>) {
        if !self.protected() {
            return;
        }
        self.cancel_pending(fx);
        let keys = self.keys();
        self.grains = vec![verbatim_grain(&self.keys, 0, self.keys.len())];
        self.locked = 0;
        self.stack.clear();
        self.caret = 1;
        self.framed = false;
        self.cands = vec![Candidate::new(keys, CandidateKind::Raw)];
        self.cand_base = 0;
    }

    fn push_layer(&mut self, kind: LayerKind, before: Snap) {
        let after = Some(self.snap());
        self.stack.push(Layer { kind, keys_len: self.keys.len(), before, after });
        if self.stack.len() > STACK_LIMIT {
            self.stack.remove(0);
        }
    }

    /// After a Lock or Recompute answer: the top layer's `after` follows the applied state (Swift `updateLastStep`).
    fn update_after(&mut self) {
        let snap = self.snap();
        if let Some(top) = self.stack.last_mut() {
            if top.after.is_some() && self.keys.len() == top.keys_len {
                top.after = Some(snap);
            }
        }
    }

    // ---- events ----

    fn key(&mut self, ch: char, touch: Option<Touch>, fx: &mut Vec<Effect>) {
        if !self.can_append_key(ch) {
            return;
        }
        if ch == ' ' && !self.keys.is_empty() && !self.at_end() {
            self.caret = self.grains.len();
            self.framed = false;
            return;
        }
        self.cancel_pending(fx);
        self.keys.push(ch);
        self.touches.push(touch);
        self.reraw();
        self.cands.clear();
        self.cand_base = 0;
        self.caret = self.grains.len();
        self.framed = false;
        self.protect(fx);
    }

    fn fail_pending(&mut self, p: &Pending, fx: &mut Vec<Effect>) {
        match p.purpose {
            Purpose::Pause => self.apply_sentence_empty(p),
            Purpose::CommitWait => {
                self.apply_sentence_empty(p);
                self.send_ready(SendKind::Confirm, fx);
            }
            Purpose::Lock => {
                self.forcing = false;
                self.redo = true;
                self.update_after();
            }
            Purpose::Recompute => {}
        }
    }

    fn apply_sentence_empty(&mut self, p: &Pending) {
        let keys = self.keys();
        let f = p.fixed.min(self.grains.len());
        if p.tail {
            self.forcing = false;
            self.redo = true;
        }
        if f == 0 {
            let mut list = vec![Candidate::new(keys.clone(), CandidateKind::Raw)];
            list.extend(self.exact(&keys));
            self.cands = self.dedupe(list);
            self.cand_base = 0;
        }
    }

    /// `rows`: the answer to the part the core waits for; `None` when the request failed. After the last part, the
    /// answers join into rows of the whole draft.
    fn reply(&mut self, rows: Option<Vec<ReplyRow>>, fx: &mut Vec<Effect>) {
        let Some(mut p) = self.pending.take() else { return };
        let failed = rows.is_none();
        let mut budget = AlignBudget::default();
        let Ok(rows) = self.part_rows(&p, rows.unwrap_or_default(), &mut budget) else {
            return self.fail_pending(&p, fx);
        };
        if !rows.is_empty() {
            p.answered = true;
            p.answers.push(rows);
        } else if p.parts.len() > 1 && !p.tail && matches!(p.purpose, Purpose::Pause | Purpose::CommitWait) {
            // This part keeps what the screen shows. After a failure there is no time for the other parts either.
            // With a fixed prefix it is one request: without an answer to every part, nothing changes.
            let parts = if failed { p.parts.len() } else { p.answers.len() + 1 };
            for &(start, end) in &p.parts[p.answers.len()..parts] {
                p.answers.push(vec![self.screen_row(self.part_start(&p, start), end)]);
            }
        } else {
            return self.finish(&p, Vec::new(), budget, fx);
        }
        if p.answers.len() < p.parts.len() {
            return self.decode_part(p, fx);
        }
        let rows = if p.answered { self.join_parts(&p) } else { Vec::new() };
        self.finish(&p, rows, budget, fx)
    }

    /// Applies the rows of the whole draft, or of the text after the fixed prefix.
    fn finish(&mut self, p: &Pending, rows: Vec<Row>, mut budget: AlignBudget, fx: &mut Vec<Effect>) {
        let done = match p.purpose {
            Purpose::Pause | Purpose::CommitWait => self.apply_sentence(p, rows, &mut budget),
            Purpose::Lock => self.apply_lock(p, rows),
            Purpose::Recompute => self.apply_recompute(p, rows),
        };
        if done.is_err() {
            self.fail_pending(p, fx);
        } else if p.purpose == Purpose::CommitWait {
            self.send_ready(SendKind::Confirm, fx);
        }
    }

    /// The first key an answer to the part from `start` on stands for.
    fn part_start(&self, p: &Pending, start: usize) -> usize {
        if p.tail {
            start.max(p.kend)
        } else {
            start
        }
    }

    fn screen_row(&self, start: usize, end: usize) -> Row {
        self.grains.iter().filter(|g| start <= g.start && g.end <= end).cloned().collect()
    }

    /// The answer rows of the current part, aligned to its keys. A row that would add digits to a number next to it, or
    /// that makes up a phone number, is no answer: every backend can read `u4` before a number as `74`.
    fn part_rows(
        &self,
        p: &Pending,
        rows: Vec<ReplyRow>,
        budget: &mut AlignBudget,
    ) -> Result<Vec<Row>, AlignBudgetExceeded> {
        let (first, end) = p.parts[p.answers.len()];
        let start = self.part_start(p, first);
        let numbers = number_ranges(&self.keys);
        let fixed = joined(&self.screen_row(first, start));
        let mut out = Vec::with_capacity(rows.len());
        for r in rows {
            if r.text.is_empty() || !self.is_answer(&numbers, &(fixed.clone() + &r.text), first, end) {
                continue;
            }
            let mut g = align_with_budget(&self.lex, &r.text, &self.keys[start..end], start, budget)?;
            keep_typed_case(&mut g, &self.keys);
            let margins = r.margins.filter(|m| {
                m.len() == g.len() && matches!(p.purpose, Purpose::Pause | Purpose::CommitWait)
            });
            for (g, m) in g.iter_mut().zip(margins.into_iter().flatten()) {
                g.margin = Some(m);
            }
            out.push(g);
        }
        Ok(out)
    }

    /// Whole rows from the rows of the parts, best first: every part's best row, then one part at a time with its next
    /// best row.
    fn join_parts(&self, p: &Pending) -> Vec<Row> {
        let numbers = number_ranges(&self.keys);
        let from = if p.tail { p.kend } else { 0 };
        let row = |part: usize, rank: usize| -> Row {
            let mut numbers = numbers.iter().filter(|n| n.0 >= from).peekable();
            let mut out = Vec::new();
            for (i, rows) in p.answers.iter().enumerate() {
                while let Some(n) = numbers.next_if(|n| n.1 <= p.parts[i].0) {
                    out.push(verbatim_grain(&self.keys, n.0, n.1));
                }
                out.extend_from_slice(&rows[if i == part { rank } else { 0 }]);
            }
            out.extend(numbers.map(|n| verbatim_grain(&self.keys, n.0, n.1)));
            out
        };
        let ranks = p.answers.iter().map(Vec::len).max().unwrap_or(0);
        let others = (1..ranks).flat_map(|rank| (0..p.answers.len()).map(move |part| (part, rank)));
        let others = others.filter(|&(part, rank)| rank < p.answers[part].len());
        std::iter::once((0, 0)).chain(others).take(MAX_REPLY_ROWS).map(|(part, rank)| row(part, rank)).collect()
    }

    /// Cuts `text`, which stands for `keys[from..]`, at the long numbers: every other piece with its key range.
    /// `None`: a number is missing.
    fn split_at_numbers<'a>(&self, text: &'a str, from: usize) -> Option<Vec<(&'a str, usize, usize)>> {
        let (mut rest, mut at) = (text, from);
        let mut out = Vec::new();
        for &(start, end) in number_ranges(&self.keys).iter().filter(|n| n.0 >= from) {
            let number: String = self.keys[start..end].iter().collect();
            let (piece, after) = rest.split_once(number.as_str())?;
            out.push((piece, at, start));
            (rest, at) = (after, end);
        }
        out.push((rest, at, self.keys.len()));
        Some(out)
    }

    /// Aligned grains of a row that is not a model row (memory, or a case row memory moved up): its own spelling
    /// stays, so row 1, the screen and `Confirm` agree (Spec 078 第 5 節 CA1 applies to model rows only).
    /// The row keeps the long numbers (`offer`).
    fn own_grains(&self, text: &str, budget: &mut AlignBudget) -> Result<Row, AlignBudgetExceeded> {
        let mut out = Vec::new();
        let mut at = 0;
        for (piece, start, end) in self.split_at_numbers(text, 0).unwrap_or_default() {
            if at < start {
                out.push(verbatim_grain(&self.keys, at, start));
            }
            out.extend(align_with_budget(&self.lex, piece, &self.keys[start..end], start, budget)?);
            at = end;
        }
        Ok(out)
    }

    /// The rows after grain `f` that a click may send: the whole draft keeps its long numbers and fits
    /// `MAX_DRAFT_BYTES`, the most an adapter takes back in a click.
    fn offer(&self, mut list: Vec<Candidate>, f: usize) -> Vec<Candidate> {
        let fixed = self.text_to(f);
        list.retain(|c| fixed.len() + c.text.len() <= MAX_DRAFT_BYTES && self.row_keeps_numbers(&(fixed.clone() + &c.text)));
        list
    }

    /// Rule 2 (`Pause`, `CommitWait`): row 1 replaces the grains after the fixed prefix (Spec 062 LK2).
    /// With a fixed prefix every row is a tail after it: a forced answer already is one; a plain answer is cut at
    /// the prefix's key end, and a row that cannot be cut there safely is dropped, so no row, screen or send ever
    /// overwrites a locked or chosen grain (Spec 078 第 3 節 失敗處理、`ChooseCandidate`).
    /// Compute-before-mutate: returns `Err(())` without touching state on budget exhaustion or `MAX_DRAFT_BYTES` overflow.
    fn apply_sentence(&mut self, p: &Pending, rows: Vec<Row>, budget: &mut AlignBudget) -> Result<(), ()> {
        let keys = self.keys();
        let f = p.fixed.min(self.grains.len());
        if rows.is_empty() {
            self.apply_sentence_empty(p);
            return Ok(());
        }
        let built: Vec<(Candidate, Row)> =
            rows.into_iter().map(|g| (Candidate::new(joined(&g), CandidateKind::Sentence), g)).collect();
        if f == 0 {
            let mut list: Vec<Candidate> = built.iter().map(|(c, _)| c.clone()).collect();
            list.extend(case_variants(&built[0].1).into_iter().map(|t| Candidate::new(t, CandidateKind::CaseVariant)));
            list.extend(self.exact(&keys));
            let mut list = self.dedupe(self.applier.rerank(&keys, &self.context, list));
            list.retain(|c| self.row_keeps_numbers(&c.text)); // A memory row can have another number.
            let mut new_grains: Option<Row> = None;
            if let Some(first) = list.first().filter(|c| c.kind != CandidateKind::Raw).cloned() {
                let new = match built.iter().find(|(c, _)| c.text == first.text) {
                    Some((_, g)) => g.clone(),
                    None => self.own_grains(&first.text, budget).map_err(|_| ())?,
                };
                if grains_bytes(&new) > MAX_DRAFT_BYTES {
                    return Err(());
                }
                // Row 1 is final only after the rerank (Spec 078 第 5 節 CA3: case rows come from row 1). When the
                // rerank put another row first, every case row below row 1 goes and row 1's own come in, after
                // every sentence row and before the lexicon rows. A case row moved to row 1 keeps its kind.
                if first.text != built[0].0.text {
                    let below = list.split_off(1);
                    list.extend(below.into_iter().filter(|c| c.kind != CandidateKind::CaseVariant));
                    let at = list.iter().rposition(|c| c.kind != CandidateKind::Homophone).map_or(0, |i| i + 1);
                    let variants = case_variants(&new);
                    list.splice(at..at, variants.into_iter().map(|t| Candidate::new(t, CandidateKind::CaseVariant)));
                }
                new_grains = Some(new);
            }
            let final_cands = self.offer(self.dedupe(list), 0);
            if let Some(new) = new_grains {
                self.replace_tail(0, new);
            }
            self.cands = final_cands;
            self.cand_base = 0;
            return Ok(());
        }
        // Tail rows after the fixed prefix.
        let tails: Vec<(Candidate, Row)> = if !p.tail {
            let sentences: Vec<Candidate> = built.iter().map(|(c, _)| c.clone()).collect();
            let reranked = self.applier.rerank(&keys, &self.context, sentences);
            let mut out = Vec::with_capacity(reranked.len());
            for c in reranked {
                let g = match built.iter().find(|(b, _)| b.text == c.text) {
                    Some((_, g)) => g.clone(),
                    None if !self.row_keeps_numbers(&c.text) => continue,
                    None => self.own_grains(&c.text, budget).map_err(|_| ())?,
                };
                // The fixed text and the tail of another row can stand next to the same number.
                let tail = cut_at(g, p.kend).filter(|t| self.row_keeps_numbers(&(self.text_to(f) + &joined(t))));
                if let Some(tail) = tail {
                    out.push((Candidate::new(joined(&tail), c.kind), tail));
                }
            }
            out
        } else {
            built
        };
        let Some((_, first)) = tails.first() else {
            // No row fits after the prefix: the screen stays; its own tail is the one row.
            let kind = if self.grains[f..].iter().any(|g| g.kind == GrainKind::Raw) {
                CandidateKind::Raw
            } else {
                CandidateKind::Sentence
            };
            self.cands = vec![Candidate::new(self.text_to_end(f), kind)];
            self.cand_base = f;
            return Ok(());
        };
        if self.prefix_bytes(f).saturating_add(grains_bytes(first)) > MAX_DRAFT_BYTES {
            return Err(());
        }
        let first = first.clone();
        let mut list: Vec<Candidate> = tails.into_iter().map(|(c, _)| c).collect();
        list.extend(case_variants(&first).into_iter().map(|t| Candidate::new(t, CandidateKind::CaseVariant)));
        let final_cands = self.offer(self.dedupe(list), f);
        self.replace_tail(f, first);
        self.cands = final_cands;
        self.cand_base = f;
        Ok(())
    }

    /// Shell 4: every lexicon row of a single-syllable draft.
    fn exact(&self, keys: &str) -> Vec<Candidate> {
        if is_single_syllable(keys) {
            self.lex.homophones(keys).into_iter().map(|t| Candidate::new(t, CandidateKind::Homophone)).collect()
        } else {
            Vec::new()
        }
    }

    /// The case rows (Spec 078 CA3) of the final row 1 after grain `f`: the screen tail once the answer is applied.
    fn tail_variants(&self, f: usize) -> Vec<Candidate> {
        case_variants(&self.grains[f..]).into_iter().map(|t| Candidate::new(t, CandidateKind::CaseVariant)).collect()
    }

    /// The row as the new tail after grain `f`, if it fits (Swift `CompositionSession.fitting`).
    fn fit(&self, row: &Row, f: usize) -> Option<Row> {
        let old = &self.grains[f..];
        let mut new = row.clone();
        if new.len() != old.len() {
            return None;
        }
        for (n, o) in new.iter_mut().zip(old) {
            let kinds = n.kind == o.kind || o.kind == GrainKind::Raw || n.kind == GrainKind::Raw;
            let punct = (n.kind != GrainKind::Punct && o.kind != GrainKind::Punct) || n.text == o.text;
            if !kinds || !punct || (o.chosen && n.text != o.text) || n.start != o.start || n.end != o.end {
                return None;
            }
            n.chosen = o.chosen;
        }
        Some(new)
    }

    /// Final filter (Spec 078 候選的最後過濾): with a chosen grain or a mark in the tail, every later row keeps them.
    fn final_filter(&self, list: Vec<Candidate>, f: usize) -> Vec<Candidate> {
        let tail = &self.grains[f..];
        let marks: Vec<(usize, &str)> = tail
            .iter()
            .enumerate()
            .filter(|(_, g)| g.chosen || g.kind == GrainKind::Punct)
            .map(|(i, g)| (i, g.text.as_str()))
            .collect();
        if marks.is_empty() {
            return list;
        }
        list.into_iter()
            .enumerate()
            .filter(|(i, c)| {
                *i == 0 || {
                    let pieces = self.pieces(&c.text, f);
                    pieces.len() == tail.len() && marks.iter().all(|(j, t)| pieces[*j] == *t)
                }
            })
            .map(|(_, c)| c)
            .collect()
    }

    /// The grain texts of a row after grain `f`: a long number is one grain.
    fn pieces(&self, text: &str, f: usize) -> Vec<String> {
        let mut out = Vec::new();
        let mut at = self.key_end(f);
        for (piece, start, end) in self.split_at_numbers(text, at).unwrap_or_default() {
            if at < start {
                out.push(self.keys[at..start].iter().collect());
            }
            out.extend(split_text(piece).into_iter().map(|(t, _)| t));
            at = end;
        }
        out
    }

    /// Rule 1 (`Lock`, Spec 069 SH18): a different, fitting row 1 replaces the tail; the old tail stays a candidate.
    /// Compute-before-mutate: returns `Err(())` without touching state on empty rows or overflow.
    fn apply_lock(&mut self, p: &Pending, rows: Vec<Row>) -> Result<(), ()> {
        let f = p.fixed.min(self.grains.len());
        if rows.is_empty() {
            return Err(());
        }
        let tail = Candidate::new(self.text_to_end(f), CandidateKind::Sentence);
        let texts: Vec<Candidate> =
            rows.iter().map(|g| Candidate::new(joined(g), CandidateKind::Sentence)).collect();
        let differs = strip_ws(&texts[0].text) != strip_ws(&tail.text);
        let fitted = if differs { self.fit(&rows[0], f) } else { None };
        if let Some(ref new) = fitted {
            if self.prefix_bytes(f).saturating_add(grains_bytes(new)) > MAX_DRAFT_BYTES {
                return Err(());
            }
        }
        let mut list = Vec::new();
        let variants = match fitted {
            Some(new) => {
                let v: Vec<Candidate> =
                    case_variants(&new).into_iter().map(|t| Candidate::new(t, CandidateKind::CaseVariant)).collect();
                self.replace_tail(f, new);
                list.extend(texts);
                list.push(tail);
                v
            }
            None => {
                list.push(tail);
                list.extend(texts);
                self.tail_variants(f)
            }
        };
        list.extend(variants);
        let deduped = self.offer(self.dedupe(list), f);
        self.cands = self.final_filter(deduped, f);
        self.cand_base = f;
        self.update_after();
        Ok(())
    }

    /// Rule 3 (`Recompute`, Spec 062 LK7): the right side changes only when row 1 fits; else it may be offered.
    /// Compute-before-mutate: returns `Err(())` without touching state on overflow.
    fn apply_recompute(&mut self, p: &Pending, rows: Vec<Row>) -> Result<(), ()> {
        let f = p.fixed;
        if rows.is_empty() || f >= self.grains.len() {
            return Ok(());
        }
        let right = Candidate::new(self.text_to_end(f), CandidateKind::Sentence);
        let texts: Vec<Candidate> =
            rows.iter().map(|g| Candidate::new(joined(g), CandidateKind::Sentence)).collect();
        let fitted = self.fit(&rows[0], f);
        let prefix_chosen = (0..f).all(|i| i < self.locked || self.grains[i].chosen) && !self.grains[f].chosen;
        let replace_with = match fitted {
            Some(new) if !self.lex.text_eq(&joined(&new), &right.text) => {
                if self.prefix_bytes(f).saturating_add(grains_bytes(&new)) > MAX_DRAFT_BYTES {
                    return Err(());
                }
                Some(new)
            }
            Some(_) => None,
            None if prefix_chosen => None,
            None => return Ok(()),
        };
        let mut list = Vec::new();
        let variants = match replace_with {
            Some(new) => {
                let v: Vec<Candidate> =
                    case_variants(&new).into_iter().map(|t| Candidate::new(t, CandidateKind::CaseVariant)).collect();
                self.replace_tail(f, new);
                list.extend(texts);
                list.push(right);
                v
            }
            None => {
                list.push(right);
                list.extend(texts);
                self.tail_variants(f)
            }
        };
        list.extend(variants);
        let deduped = self.offer(self.dedupe(list), f);
        self.cands = self.final_filter(deduped, f);
        self.cand_base = f;
        self.update_after();
        Ok(())
    }

    /// Replaces the grains from `f` on; the caret or the frame stays at its keys.
    fn replace_tail(&mut self, f: usize, new: Vec<Grain>) {
        let place = self.place();
        self.grains.truncate(f);
        self.grains.extend(new);
        self.locked = self.locked.min(self.grains.len());
        self.put_back(place);
    }

    fn text_to_end(&self, f: usize) -> String {
        joined(&self.grains[f..])
    }

    fn tap_segment(&mut self, text: &str, fx: &mut Vec<Effect>) {
        let Some(n) = self.segments().iter().position(|s| s == text) else { return };
        let cut = self.locked + n + 1;
        let before = self.snap();
        self.locked = cut;
        self.cands = vec![Candidate::new(self.text_to_end(cut), CandidateKind::Sentence)];
        self.cand_base = cut;
        self.push_layer(LayerKind::Segment, before);
        if self.forcing {
            self.send_decode(Purpose::Lock, cut, true, fx);
        } else {
            self.cancel_pending(fx);
        }
    }

    fn tap_homophone(&mut self, text: String, fx: &mut Vec<Effect>) {
        if !self.homophones().contains(&text) {
            return;
        }
        let end = ends_draft(&self.view(true), &InputEvent::TapHomophone { revision: self.revision, text: text.clone() });
        let before = self.snap();
        let i = self.locked;
        self.grains[i].text = text;
        self.grains[i].margin = None;
        self.locked = i + 1;
        self.cands = vec![Candidate::new(self.text_to_end(self.locked), CandidateKind::Sentence)];
        self.cand_base = self.locked;
        self.push_layer(LayerKind::Homophone, before);
        if end {
            self.cancel_pending(fx);
            self.send_ready(SendKind::EndOfDraft, fx);
        } else if self.forcing {
            self.send_decode(Purpose::Lock, self.locked, true, fx);
        } else {
            self.cancel_pending(fx);
        }
    }

    fn recompute_ok(&self, index: usize) -> bool {
        self.grains[..=index].iter().all(|g| g.aligned && g.kind.decoded() && g.kind != GrainKind::Punct)
            && self.grains[index + 1..]
                .iter()
                .any(|g| !g.chosen && !matches!(g.kind, GrainKind::Punct | GrainKind::Verbatim))
            && self.keys.len() <= RECOMPUTE_MAX_KEYS
    }

    fn pick(&mut self, index: usize, text: String, fx: &mut Vec<Effect>) {
        if !self.can_pick_character(index, &text) {
            return;
        }
        let event = InputEvent::PickCharacter { revision: self.revision, index, text: text.clone() };
        let end = ends_draft(&self.view(true), &event);
        let before = self.snap();
        let g = &mut self.grains[index];
        g.text = text;
        g.chosen = true;
        g.margin = None;
        self.cands.clear();
        self.cand_base = 0;
        if self.settings.segment_prefix {
            self.push_layer(LayerKind::Pick, before);
        }
        if end {
            self.cancel_pending(fx);
            self.send_ready(SendKind::EndOfDraft, fx);
        } else if self.settings.segment_prefix && self.recompute_ok(index) {
            self.send_decode(Purpose::Recompute, index + 1, true, fx);
        } else {
            self.cancel_pending(fx);
        }
    }

    /// `text` is the clicked row, `full` everything the click sends. A long number in the keys or in `full` is never
    /// learned, also inside other text (`u40912345678`), in groups (`u409 12 34 56 78`), or as keys that can be Zhuyin
    /// (`u403186186186`).
    fn learn_ok(&self, text: &str, full: &str, kind: CandidateKind) -> bool {
        let keys = self.keys();
        self.settings.learning
            && !self.secure
            && self.locked == 0
            && self.cands.first().is_some_and(|c| !self.lex.text_eq(&c.text, text))
            && kind != CandidateKind::CaseVariant
            && !is_protected_digits(&keys)
            && !has_phone_number(&keys)
            && !may_hold_grouped_number(&keys)
            && !text_holds_long_number(full)
    }

    fn replace(&mut self, i: usize, text: String, fx: &mut Vec<Effect>) {
        if !self.can_replace_grain(i, &text) {
            return;
        }
        if !self.lex.text_eq(&self.grains[i].text, &text) {
            self.cancel_pending(fx);
            self.grains[i].text = text;
        }
        self.grains[i].chosen = true;
        self.grains[i].margin = None;
    }

    fn choose(&mut self, text: String, kind: CandidateKind, fx: &mut Vec<Effect>) {
        if self.protected() {
            // Shell 3: only the verbatim row exists; `is_inert` already refused any other text and the frame.
            self.commit(self.keys(), fx);
            return;
        }
        if self.framed || self.caret < self.grains.len() {
            if self.caret > self.locked {
                self.replace(self.caret - 1, text, fx);
            }
            return;
        }
        let full = self.text_to(self.cand_base.min(self.grains.len())) + &text;
        if self.learn_ok(&text, &full, kind) {
            fx.push(Effect::Learn { keys: self.keys(), text: full.clone(), context: self.context.clone() });
        }
        self.commit(full, fx);
    }

    fn frame(&mut self, i: usize) {
        self.caret = i + 1;
        self.framed = true;
    }

    fn cycle(&mut self, i: usize, up: bool, fx: &mut Vec<Effect>) {
        let list = self.grain_list(i);
        let pos = list.iter().position(|t| self.lex.text_eq(t, &self.grains[i].text)).unwrap_or(0);
        let next = if up { (pos + 1).min(list.len() - 1) } else { pos.saturating_sub(1) };
        if next != pos {
            self.replace(i, list[next].clone(), fx);
        }
    }

    fn flick(&mut self, d: Dir, fx: &mut Vec<Effect>) {
        // Shell 3: the protected verbatim draft has no frame.
        if self.grains.is_empty() || self.all_locked() || self.protected() {
            return;
        }
        let (len, locked) = (self.grains.len(), self.locked);
        let sus = self.suspicious();
        match d {
            Dir::Left => {
                if self.at_end() {
                    self.frame(sus.first().copied().unwrap_or(len - 1));
                } else {
                    let c = if self.framed { self.caret - 1 } else { self.caret };
                    if c == 0 || c - 1 < locked {
                        return;
                    }
                    let s = sus.iter().copied().filter(|&i| i < c && i >= locked).max();
                    self.frame(s.unwrap_or(c - 1));
                }
            }
            Dir::Right => {
                if self.at_end() {
                    return;
                }
                // Framed: right of the frame; between grains: right of the caret. Both start at `caret`.
                let c = self.caret;
                let s = sus.iter().copied().filter(|&i| i >= c).min();
                match s {
                    Some(i) => self.frame(i),
                    None if c < len => self.frame(c),
                    None => {}
                }
            }
            Dir::Up | Dir::Down => {
                let up = d == Dir::Up;
                if self.at_end() {
                    let i = sus.first().copied().unwrap_or(len - 1);
                    self.frame(i);
                    if up {
                        self.cycle(i, true, fx);
                    }
                } else if self.framed {
                    self.cycle(self.caret - 1, up, fx);
                } else if self.caret > locked {
                    self.cycle(self.caret - 1, up, fx);
                }
            }
        }
    }

    fn step(&mut self, s: Side) {
        if self.grains.is_empty() || self.all_locked() || self.protected() {
            return;
        }
        let len = self.grains.len();
        match s {
            Side::Left => {
                if self.at_end() {
                    self.frame(len - 1);
                } else {
                    let c = if self.framed { self.caret - 1 } else { self.caret };
                    if c > self.locked {
                        self.frame(c - 1);
                    }
                }
            }
            Side::Right => {
                if !self.at_end() && self.caret < len {
                    self.frame(self.caret);
                }
            }
        }
    }

    fn set_segment_prefix(&mut self, on: bool, fx: &mut Vec<Effect>) {
        let was = self.settings.segment_prefix;
        self.settings.segment_prefix = on;
        if on {
            // Only turning the setting on opens forcing again. A repeated `true` keeps a forcing that an empty or
            // failed forced decode closed (Spec 062 SP11: later pauses use a plain decode).
            if !was {
                self.forcing = true;
            }
            return;
        }
        self.locked = 0;
        self.stack.clear();
        self.forcing = false;
        if self.pending.as_ref().is_some_and(|p| p.tail) {
            let p = self.pending.take().expect("checked");
            fx.push(Effect::CancelDecode { id: p.id });
            if p.purpose == Purpose::CommitWait {
                self.send_ready(SendKind::Confirm, fx);
            }
        }
    }

    // ---- deletion ----

    fn backspace(&mut self, fx: &mut Vec<Effect>) -> bool {
        if self.keys.is_empty() {
            fx.push(Effect::PassThrough(PassKey::Backspace));
            return false;
        }
        if self.framed {
            self.delete_grain(self.caret - 1, fx);
        } else if self.caret < self.grains.len() {
            if self.caret > self.locked {
                self.delete_grain(self.caret - 1, fx);
            } else {
                self.reopen_lock(fx);
            }
        } else {
            loop {
                let Some(top) = self.stack.last().filter(|l| l.after.is_some()) else {
                    if self.keys.len() > self.key_end(self.locked) {
                        self.delete_last_key(fx);
                    } else {
                        self.reopen_lock(fx);
                    }
                    break;
                };
                if self.keys.len() > top.keys_len {
                    // Check if popping 1 key lands directly on a valid `top.after` BEFORE calling `delete_last_key`.
                    let next_keys = &self.keys[..self.keys.len() - 1];
                    if let Some(after) = top.after.clone().filter(|a| Self::snap_matches_keys(a, next_keys)) {
                        self.keys.pop();
                        self.touches.pop();
                        let restored = self.restore(after, fx);
                        debug_assert!(restored);
                        break;
                    }
                    self.delete_last_key(fx);
                    let after = self.stack.last().and_then(|l| l.after.clone());
                    if let Some(a) = after.filter(|a| self.snap_is_valid(a)) {
                        self.restore(a, fx);
                    }
                    break;
                } else {
                    let layer = self.stack.pop().expect("checked");
                    if self.restore(layer.before, fx) {
                        break;
                    }
                }
            }
        }
        true
    }

    fn prune_stack_after_truncation(&mut self) {
        let klen = self.keys.len();
        let locked = self.locked;
        let glen = self.grains.len();
        let old_stack = std::mem::take(&mut self.stack);
        let mut kept = Vec::with_capacity(old_stack.len());
        for mut layer in old_stack {
            match layer.kind {
                LayerKind::Pick => {
                    if layer.keys_len > klen {
                        continue;
                    }
                    if layer.keys_len == klen {
                        if let Some(ref a) = layer.after {
                            if !self.snap_is_valid(a) {
                                layer.after = None;
                            }
                        }
                    }
                    kept.push(layer);
                }
                LayerKind::Segment => {
                    if layer.keys_len > klen {
                        layer.after = None;
                        if layer.before.locked >= locked {
                            continue;
                        }
                    } else if layer.keys_len == klen {
                        if let Some(ref a) = layer.after {
                            if !self.snap_is_valid(a) {
                                layer.after = None;
                            }
                        }
                    }
                    kept.push(layer);
                }
                LayerKind::Homophone => {
                    if layer.keys_len > klen {
                        layer.after = None;
                        if layer.before.locked >= locked || layer.before.locked >= glen {
                            continue;
                        }
                    } else if layer.keys_len == klen {
                        if let Some(ref a) = layer.after {
                            if !self.snap_is_valid(a) {
                                layer.after = None;
                            }
                        }
                    }
                    kept.push(layer);
                }
            }
        }
        self.stack = kept;
    }

    fn delete_last_key(&mut self, fx: &mut Vec<Effect>) {
        let old_len = self.keys.len();
        if old_len <= 1 {
            self.clear(fx);
            return;
        }
        self.cancel_pending(fx);
        let n = old_len - 1;
        let next_keys = &self.keys[..n];
        let next_keys_str: String = next_keys.iter().collect();
        let retained: Vec<&Grain> = self.grains.iter().filter(|g| g.end <= n).collect();
        let decoded = kept(retained.iter().copied(), next_keys).decoded;
        let kept_bytes: usize = retained[..decoded].iter().map(|g| g.text.len()).sum();
        let from = if decoded == 0 { 0 } else { retained[decoded - 1].end };
        let fits_single_pop = if is_protected_digits(&next_keys_str) {
            next_keys_str.len() <= MAX_DRAFT_BYTES
        } else {
            let raw_tail_bytes: usize = next_keys[from.min(n)..].iter().map(|c| c.len_utf8()).sum();
            kept_bytes.saturating_add(raw_tail_bytes) <= MAX_DRAFT_BYTES
        };
        if fits_single_pop {
            self.keys.pop();
            self.touches.pop();
            self.grains.retain(|g| g.end <= n);
            self.reraw();
            self.cands.clear();
            self.cand_base = 0;
            self.caret = self.grains.len();
            self.framed = false;
            self.protect(fx);
            return;
        }
        // Raw expansion would exceed MAX_DRAFT_BYTES: first check for highest compatible intermediate `after`
        // snapshot with `from < a.keys.len() < old_len`.
        let best_after = self
            .stack
            .iter()
            .enumerate()
            .filter_map(|(idx, l)| {
                let a = l.after.as_ref()?;
                let alen = a.keys.len();
                if alen > from && alen < old_len && Self::snap_matches_keys(a, &self.keys[..alen]) {
                    Some((alen, idx, a.clone()))
                } else {
                    None
                }
            })
            .max_by_key(|(alen, idx, _)| (*alen, *idx));
        if let Some((alen, _, snap)) = best_after {
            self.keys.truncate(alen);
            self.touches.truncate(alen);
            self.grains.retain(|g| g.end <= alen);
            self.locked = self.locked.min(self.grains.len());
            self.prune_stack_after_truncation();
            let restored = self.restore(snap, fx);
            debug_assert!(restored);
            return;
        }
        // Otherwise truncate back to `from`, keeping live prefix unlock layers with `after = None`.
        self.keys.truncate(from);
        self.touches.truncate(from);
        if self.keys.is_empty() {
            self.clear(fx);
            return;
        }
        self.grains.retain(|g| g.end <= from);
        self.locked = self.locked.min(self.grains.len());
        self.prune_stack_after_truncation();
        self.cands.clear();
        self.cand_base = 0;
        self.caret = self.grains.len();
        self.framed = false;
        self.settle();
        self.protect(fx);
    }

    /// Deletes grain `i` with its keys (framed or left of the caret). Pick layers go; lock layers lose `after`.
    fn delete_grain(&mut self, i: usize, fx: &mut Vec<Effect>) {
        let g = self.grains.remove(i);
        let n = g.end - g.start;
        self.keys.drain(g.start..g.end);
        self.touches.drain(g.start..g.end);
        for later in &mut self.grains[i..] {
            later.start -= n;
            later.end -= n;
        }
        self.stack.retain(|l| l.kind != LayerKind::Pick);
        for l in &mut self.stack {
            l.after = None;
        }
        if self.keys.is_empty() {
            self.clear(fx);
            return;
        }
        self.cancel_pending(fx);
        self.cands.clear();
        self.cand_base = 0;
        self.framed = false;
        self.caret = i;
        self.locked = self.locked.min(self.grains.len());
        // The keys on both sides now stand together: they can hold a long number that was none before, or the reverse.
        self.settle();
        self.protect(fx);
    }

    /// Reopens the latest lock layer (layers above it go): only its locked grains unlock, keys and text stay.
    fn reopen_lock(&mut self, fx: &mut Vec<Effect>) {
        let Some(i) = self.stack.iter().rposition(|l| l.kind != LayerKind::Pick) else { return };
        let layer = self.stack.remove(i);
        self.stack.truncate(i);
        let from = layer.before.locked;
        if layer.kind == LayerKind::Homophone && from < self.grains.len() {
            if let Some(orig) = layer.before.grains.get(from) {
                let old_len = self.grains[from].text.len();
                if self.draft_bytes().saturating_sub(old_len).saturating_add(orig.text.len()) <= MAX_DRAFT_BYTES {
                    self.grains[from].text = orig.text.clone();
                }
            }
        }
        self.locked = from.min(self.grains.len());
        self.settle(); // The first text of a homophone lock may add a digit to a number typed after it.
        self.cancel_pending(fx);
    }

    fn dedupe(&self, list: Vec<Candidate>) -> Vec<Candidate> {
        let mut out: Vec<Candidate> = Vec::with_capacity(list.len());
        for c in list {
            if !out.iter().any(|o| self.lex.text_eq(&o.text, &c.text)) {
                out.push(c);
            }
        }
        out
    }
}

/// The grains of a whole-sentence row from key `kend` on, if the row is aligned and has a grain boundary there.
fn cut_at(grains: Vec<Grain>, kend: usize) -> Option<Vec<Grain>> {
    if grains.iter().any(|g| !g.aligned) {
        return None;
    }
    let k = grains.iter().position(|g| g.start == kend)?;
    if k == 0 || grains[k - 1].end != kend {
        return None;
    }
    Some(grains.into_iter().skip(k).collect())
}

fn strip_ws(s: &str) -> String {
    s.chars().filter(|c| !c.is_whitespace()).collect()
}

/// Test-only view of the private state (Spec 078 CC12 explorer and unit tests).
#[cfg(test)]
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Probe {
    pub keys: Vec<char>,
    pub grains: Vec<Grain>,
    pub locked: usize,
    pub caret: usize,
    pub framed: bool,
    pub cands: Vec<Candidate>,
    pub cand_base: usize,
    pub context: String,
    /// Per-key touches as the core keeps them.
    pub touches: Vec<Option<Touch>>,
    /// Per layer: kind name, `keys_len`, whether `after` is valid.
    pub stack: Vec<(&'static str, usize, bool)>,
    /// Every layer in full (kind, `keys_len`, `before` and `after` snapshots), for the explorer's dedupe key.
    pub stack_full: Vec<String>,
    /// Purpose, fixed grains, key end and forced prefix of the request the core waits for.
    pub pending: Option<(Purpose, usize, usize, Option<String>)>,
    /// The answers so far to the parts of a draft with a long number.
    pub answers: Vec<Vec<Vec<Grain>>>,
    pub pending_id: Option<u64>,
    pub forcing: bool,
    pub redo: bool,
    pub send_wait: Option<SendWait>,
    pub secure: bool,
    pub segment_prefix: bool,
    pub learning: bool,
    pub revision: u64,
    pub next_id: u64,
    pub next_token: u64,
}

#[cfg(test)]
impl CompositionCore {
    pub(crate) fn probe(&self) -> Probe {
        Probe {
            keys: self.keys.clone(),
            grains: self.grains.clone(),
            locked: self.locked,
            caret: self.caret,
            framed: self.framed,
            cands: self.cands.clone(),
            cand_base: self.cand_base,
            context: self.context.clone(),
            touches: self.touches.clone(),
            stack_full: self.stack.iter().map(|l| format!("{l:?}")).collect(),
            stack: self
                .stack
                .iter()
                .map(|l| {
                    let k = match l.kind {
                        LayerKind::Segment => "Segment",
                        LayerKind::Homophone => "Homophone",
                        LayerKind::Pick => "Pick",
                    };
                    (k, l.keys_len, l.after.is_some())
                })
                .collect(),
            pending: self.pending.as_ref().map(|p| (p.purpose, p.fixed, p.kend, p.forced.clone())),
            answers: self.pending.as_ref().map(|p| p.answers.clone()).unwrap_or_default(),
            pending_id: self.pending_id(),
            forcing: self.forcing,
            redo: self.redo,
            send_wait: self.send_wait,
            secure: self.secure,
            segment_prefix: self.settings.segment_prefix,
            learning: self.settings.learning,
            revision: self.revision,
            next_id: self.next_id,
            next_token: self.next_token,
        }
    }

    /// A copy of the whole state with another applier (the explorer branches from every state).
    pub(crate) fn fork(&self, applier: Box<dyn MemoryApplier>) -> Self {
        CompositionCore {
            settings: self.settings,
            secure: self.secure,
            lex: self.lex.clone(),
            applier,
            keys: self.keys.clone(),
            touches: self.touches.clone(),
            grains: self.grains.clone(),
            locked: self.locked,
            caret: self.caret,
            framed: self.framed,
            cands: self.cands.clone(),
            cand_base: self.cand_base,
            context: self.context.clone(),
            stack: self.stack.clone(),
            pending: self.pending.clone(),
            forcing: self.forcing,
            redo: self.redo,
            send_wait: self.send_wait,
            revision: self.revision,
            next_id: self.next_id,
            next_token: self.next_token,
        }
    }
}

#[cfg(test)]
mod internal_tests {
    use super::*;
    use crate::composition::memory::NoMemory;

    fn settings(sp: bool, learning: bool) -> Settings {
        Settings { segment_prefix: sp, learning }
    }

    fn waiting(id: u64) -> Pending {
        Pending {
            id,
            purpose: Purpose::Pause,
            fixed: 0,
            kend: 0,
            tail: false,
            forced: None,
            parts: vec![(0, 0)],
            answers: Vec::new(),
            answered: false,
        }
    }

    fn key_ev(ch: char) -> InputEvent {
        InputEvent::Key { ch, touch: None }
    }

    #[test]
    fn internal_replace_guards_bounds_and_self_select() {
        // 1. 17-letter Raw grain self-select allowed directly via `replace`, keeping text, setting chosen & clearing margin.
        let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
        let word17 = "a".repeat(17);
        for c in word17.chars() {
            core.handle(key_ev(c));
        }
        core.grains[0].margin = Some(0.15);
        core.pending = Some(waiting(99));
        let mut fx = Vec::new();
        // External 17-scalar replacement rejected directly by `replace`.
        core.replace(0, "b".repeat(17), &mut fx);
        assert_eq!(core.grains[0].text, word17);
        assert!(!core.grains[0].chosen);
        assert_eq!(core.grains[0].margin, Some(0.15));
        assert!(core.pending.is_some());
        assert!(fx.is_empty());

        // Self-select 17-letter Raw grain accepted directly by `replace` without canceling pending.
        core.replace(0, word17.clone(), &mut fx);
        assert_eq!(core.grains[0].text, word17);
        assert!(core.grains[0].chosen);
        assert_eq!(core.grains[0].margin, None);
        assert!(core.pending.is_some());
        assert!(fx.is_empty());

        // 2. Bundled NFC-equivalent direct `replace` keeps original scalar spelling and does not cancel pending.
        let mut core_nfc = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
        core_nfc.keys = vec!['j', '4'];
        core_nfc.touches = vec![None, None];
        core_nfc.grains = vec![Grain {
            text: "\u{FA0C}".into(), // 兀
            start: 0,
            end: 2,
            kind: GrainKind::Zh,
            chosen: false,
            margin: Some(0.2),
            aligned: true,
        }];
        core_nfc.pending = Some(waiting(7));
        let mut fx2 = Vec::new();
        core_nfc.replace(0, "\u{5140}".into(), &mut fx2); // 兀
        assert_eq!(core_nfc.grains[0].text, "\u{FA0C}");
        assert!(core_nfc.grains[0].chosen);
        assert_eq!(core_nfc.grains[0].margin, None);
        assert!(core_nfc.pending.is_some());
        assert!(fx2.is_empty());

        // 3. Over-4096B replacement rejected directly by `replace`.
        let mut full = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
        let mut grains = Vec::new();
        for i in 0..64 {
            let text = if i == 63 { "a".repeat(64) } else { "😀".repeat(16) }; // 63*64 + 64 = 4096
            grains.push(Grain {
                text,
                start: i,
                end: i + 1,
                kind: GrainKind::Zh,
                chosen: false,
                margin: None,
                aligned: true,
            });
        }
        full.keys = vec!['a'; 64];
        full.touches = vec![None; 64];
        full.grains = grains;
        full.grains[63].text = "x".into();
        full.grains[62].text = format!("{}{}", "😀".repeat(15), "誤"); // 60 + 3 = 63, total = 62*64 + 63 + 1 = 4032? Wait:
        // Make exact 4096 bytes: 63 * 64 = 4032, grain 63 = "x" (1B), add grain 64 = 63B -> 4032 + 63 + 1 = 4096.
        full.grains[62].text = "😀".repeat(16); // 64B
        full.grains[63].text = format!("{}{}", "😀".repeat(15), "誤"); // 63B
        full.keys.push('a');
        full.touches.push(None);
        full.grains.push(Grain {
            text: "x".into(),
            start: 64,
            end: 65,
            kind: GrainKind::Zh,
            chosen: false,
            margin: None,
            aligned: true,
        });
        assert_eq!(full.draft_bytes(), MAX_DRAFT_BYTES);
        let mut fx3 = Vec::new();
        full.replace(64, "兀".into(), &mut fx3); // +2 bytes -> 4098 > 4096
        assert_eq!(full.grains[64].text, "x");
        assert!(!full.grains[64].chosen);
        assert_eq!(full.draft_bytes(), MAX_DRAFT_BYTES);
    }

    #[test]
    fn internal_key_guard_space_to_end_and_over_cap_preserves_waits() {
        let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
        for i in 0..64 {
            core.keys.push('a');
            core.touches.push(None);
            core.grains.push(Grain {
                text: "😀".repeat(16), // 64B each -> 64 * 64 = 4096B
                start: i,
                end: i + 1,
                kind: GrainKind::Zh,
                chosen: true,
                margin: None,
                aligned: true,
            });
        }
        core.caret = 64;
        assert_eq!(core.draft_bytes(), MAX_DRAFT_BYTES);
        core.pending = Some(waiting(5));
        core.send_wait = Some(SendWait { token: 11, kind: SendKind::EndOfDraft });

        // Direct `key('b')` at 4096B is rejected and preserves pending + send_wait + keys/touches.
        let mut fx = Vec::new();
        core.key('b', None, &mut fx);
        assert_eq!(core.keys.len(), 64);
        assert_eq!(core.touches.len(), 64);
        assert_eq!(core.pending_id(), Some(5));
        assert_eq!(core.send_wait, Some(SendWait { token: 11, kind: SendKind::EndOfDraft }));
        assert!(fx.is_empty());

        // Framing and sending direct `key(' ')` moves caret to end even at 4096B.
        core.frame(63);
        assert!(core.framed);
        core.key(' ', None, &mut fx);
        assert!(!core.framed);
        assert_eq!(core.caret, 64);
        assert_eq!(core.keys.len(), 64);
    }

    #[test]
    fn internal_restore_rejects_invalid_snapshots_and_backspace_discards_corrupt_layer() {
        let mut core = CompositionCore::with_lexicon(settings(true, false), LexiconSource::Bundled, Box::new(NoMemory));
        core.handle(key_ev('j'));
        core.handle(key_ev('4'));
        let orig_grains = core.grains.clone();
        let mut fx = Vec::new();

        // 1. Wrong keys
        let bad_keys = Snap {
            keys: vec!['j', '3'],
            grains: orig_grains.clone(),
            locked: 0,
            cands: Vec::new(),
            cand_base: 0,
        };
        assert!(!core.restore(bad_keys, &mut fx));

        // 2. Grain end > keys.len()
        let bad_end = Snap {
            keys: vec!['j', '4'],
            grains: vec![Grain {
                text: "誤".into(),
                start: 0,
                end: 5,
                kind: GrainKind::Zh,
                chosen: false,
                margin: None,
                aligned: true,
            }],
            locked: 0,
            cands: Vec::new(),
            cand_base: 0,
        };
        assert!(!core.restore(bad_end.clone(), &mut fx));

        // 3. Grain start > end
        let bad_start = Snap {
            keys: vec!['j', '4'],
            grains: vec![Grain {
                text: "誤".into(),
                start: 2,
                end: 1,
                kind: GrainKind::Zh,
                chosen: false,
                margin: None,
                aligned: true,
            }],
            locked: 0,
            cands: Vec::new(),
            cand_base: 0,
        };
        assert!(!core.restore(bad_start, &mut fx));

        // 4. locked > grains.len()
        let bad_locked = Snap {
            keys: vec!['j', '4'],
            grains: orig_grains.clone(),
            locked: 2,
            cands: Vec::new(),
            cand_base: 0,
        };
        assert!(!core.restore(bad_locked, &mut fx));

        // 5. Over MAX_DRAFT_BYTES
        let bad_bytes = Snap {
            keys: vec!['j', '4'],
            grains: vec![Grain {
                text: "a".repeat(MAX_DRAFT_BYTES + 1),
                start: 0,
                end: 2,
                kind: GrainKind::Raw,
                chosen: false,
                margin: None,
                aligned: false,
            }],
            locked: 0,
            cands: Vec::new(),
            cand_base: 0,
        };
        assert!(!core.restore(bad_bytes, &mut fx));
        assert_eq!(core.grains, orig_grains);

        // Inject corrupt layer with invalid `before` and valid `after`, then Backspace must discard it and delete_last_key safely.
        let valid_after = core.snap();
        core.stack.push(Layer {
            kind: LayerKind::Pick,
            keys_len: 2,
            before: bad_end,
            after: Some(valid_after),
        });
        core.handle(InputEvent::Backspace);
        assert_eq!(core.keys(), "j");
        assert_eq!(core.keys.len(), core.touches.len());
        assert!(core.grains.iter().all(|g| g.start <= g.end && g.end <= core.keys.len()));
    }

    #[test]
    fn internal_learn_ok_source_comparison_policy() {
        let mut bundled = CompositionCore::with_lexicon(settings(false, true), LexiconSource::Bundled, Box::new(NoMemory));
        bundled.keys = vec!['j', '4'];
        bundled.cands = vec![Candidate::new("\u{5140}", CandidateKind::Sentence)]; // 兀
        assert!(!bundled.learn_ok("\u{FA0C}", "\u{FA0C}", CandidateKind::Homophone)); // 兀 NFC-equivalent to top-1

        let lex = Arc::new(Lexicon::parse_zh("j4\t\u{5140}\t10\nj4\t\u{FA0C}\t5\n"));
        let mut parsed = CompositionCore::new(settings(false, true), lex, Box::new(NoMemory));
        parsed.keys = vec!['j', '4'];
        parsed.cands = vec![Candidate::new("\u{5140}", CandidateKind::Sentence)];
        assert!(parsed.learn_ok("\u{FA0C}", "\u{FA0C}", CandidateKind::Homophone)); // exact scalar != top-1
    }

    /// Item 392: each side is checked on its own: Han text for keys with a number, a number for keys without one.
    #[test]
    fn internal_learn_ok_phone_number_on_one_side() {
        let ok = |keys: &str, text: &str| {
            let mut core = CompositionCore::with_lexicon(settings(false, true), LexiconSource::Bundled, Box::new(NoMemory));
            core.keys = keys.chars().collect();
            core.cands = vec![Candidate::new("一", CandidateKind::Sentence)];
            core.learn_ok(text, text, CandidateKind::Sentence)
        };
        assert!(ok("u4", "意"), "positive control");
        assert!(!ok("u40912345678", "意零九一二三四五六七八"));
        assert!(!ok("u40912 345 678", "意"));
        assert!(!ok("u4", "意0912345678"));
    }

    /// The last check of every send: should the screen ever have a digit next to a number, the keys are sent.
    #[test]
    fn internal_send_text_checks_the_numbers() {
        let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
        for ch in "u40912345678".chars() {
            core.handle(InputEvent::Key { ch, touch: None });
        }
        for (text, sent) in [("意", "意0912345678"), ("以4", "u40912345678")] {
            core.grains[0].text = text.into();
            assert_eq!(core.send_text(), sent);
        }
    }

    #[test]
    fn chosen_fit_scalars() {
        let mut core = CompositionCore::with_lexicon(settings(false, false), LexiconSource::Bundled, Box::new(NoMemory));
        core.keys = vec!['j', '4'];
        core.touches = vec![None, None];
        core.grains = vec![Grain {
            text: "\u{FA0C}".into(), // 兀 (already chosen)
            start: 0,
            end: 2,
            kind: GrainKind::Zh,
            chosen: true,
            margin: None,
            aligned: true,
        }];
        let mut row = core.grains.clone();
        row[0].text = "\u{5140}".into();
        assert!(core.fit(&row, 0).is_none());
    }
}
