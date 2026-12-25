//! `CompositionCore`: the pure state machine of Spec 078 第 2、3 節. No clock, no I/O, no model calls.

use std::sync::Arc;

use super::memory::MemoryApplier;
use super::text::{
    align_with_budget, case_variants, is_single_syllable, joined, keep_typed_case, raw_grains, split_text,
    AlignBudget, AlignBudgetExceeded, Grain, GrainKind, Lexicon, LexiconSource,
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
    forced: Option<String>,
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
        if !reply && self.signature() != before {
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
                    false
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
            InputEvent::DecodeReply { rows, .. } => self.reply(rows, fx),
            InputEvent::DecodeFailed { .. } => self.reply(Vec::new(), fx),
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

    /// What every send writes (Spec 078 外殼 3): protected digits as typed, else the preedit.
    fn send_text(&self) -> String {
        if self.protected() {
            self.keys()
        } else {
            self.preedit()
        }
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
        self.grains.len() == 1 && self.grains[0].kind == GrainKind::Verbatim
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
            if !g.kind.decoded() || g.kind == GrainKind::Verbatim || !g.aligned {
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

    fn can_replace_grain(&self, i: usize, new_text: &str) -> bool {
        let Some(g) = self.grains.get(i) else { return false };
        let keeps_old_text = self.lex.text_eq(&g.text, new_text);
        grain_replacement_fits(self.draft_bytes(), &g.text, new_text, keeps_old_text)
    }

    fn can_pick_character(&self, index: usize, new_text: &str) -> bool {
        if index < self.locked || index >= self.grains.len() || self.protected() {
            return false;
        }
        let old_text = self.grains[index].text.as_str();
        grain_replacement_fits(self.draft_bytes(), old_text, new_text, old_text == new_text)
    }

    fn can_append_key(&self, ch: char) -> bool {
        if ch == ' ' && !self.keys.is_empty() && !self.at_end() {
            return true;
        }
        if self.keys.len() >= MAX_KEYS {
            return false;
        }
        let mut next_keys = self.keys();
        next_keys.push(ch);
        if is_protected_digits(&next_keys) {
            return next_keys.len() <= MAX_DRAFT_BYTES;
        }
        let decoded = self
            .grains
            .iter()
            .rposition(|g| g.chosen || !matches!(g.kind, GrainKind::Raw | GrainKind::Verbatim))
            .map_or(0, |i| i + 1);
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

    fn send_decode(&mut self, purpose: Purpose, fixed: usize, forced: Option<String>, fx: &mut Vec<Effect>) {
        self.cancel_pending(fx);
        if is_protected_digits(&self.keys()) {
            return; // Shell 3: protected digits never send `Decode`.
        }
        let beam = match purpose {
            Purpose::CommitWait => 1,
            _ if forced.is_some() => 2,
            _ => 4,
        };
        self.redo = false;
        let id = self.next_id;
        self.next_id += 1;
        let keys = self.keys();
        let hints = self.applier.hints(&keys, &self.context);
        fx.push(Effect::Decode(DecodeRequest {
            id,
            purpose,
            keys,
            forced_prefix: forced.clone(),
            beam,
            hints,
            touches: self.touches.clone(),
        }));
        self.pending = Some(Pending { id, purpose, fixed, kend: self.key_end(fixed), forced });
    }

    /// A `Pause` or `CommitWait` decode: with the fixed prefix when forcing is on.
    fn request(&mut self, purpose: Purpose, fx: &mut Vec<Effect>) {
        let f = self.fixed();
        let forced = (f > 0 && self.forcing).then(|| self.text_to(f));
        self.send_decode(purpose, f, forced, fx);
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
        let decoded = self
            .grains
            .iter()
            .rposition(|g| g.chosen || !matches!(g.kind, GrainKind::Raw | GrainKind::Verbatim))
            .map_or(0, |i| i + 1);
        self.grains.truncate(decoded);
        let from = self.grains.last().map_or(0, |g| g.end);
        self.grains.extend(raw_grains(&self.keys, from));
        self.locked = self.locked.min(self.grains.len());
        self.caret = self.caret.min(self.grains.len());
    }

    /// Shell 3 (Spec 078 第 4 節): once the keys are protected digits, the draft is one verbatim grain. Earlier
    /// locks, picks, the lock stack and the frame go, so every send writes the keys as typed.
    fn protect(&mut self, fx: &mut Vec<Effect>) {
        if !self.protected() {
            return;
        }
        self.cancel_pending(fx);
        let keys = self.keys();
        self.grains = vec![Grain {
            text: keys.clone(),
            start: 0,
            end: self.keys.len(),
            kind: GrainKind::Verbatim,
            chosen: false,
            margin: None,
            aligned: true,
        }];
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
        let whole = p.forced.is_none();
        let f = p.fixed.min(self.grains.len());
        if !whole {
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

    fn reply(&mut self, rows: Vec<ReplyRow>, fx: &mut Vec<Effect>) {
        let Some(p) = self.pending.take() else { return };
        let rows: Vec<ReplyRow> = rows.into_iter().filter(|r| !r.text.is_empty()).collect();
        let mut budget = AlignBudget::default();
        match p.purpose {
            Purpose::Pause => {
                if self.apply_sentence(&p, rows, &mut budget).is_err() {
                    self.fail_pending(&p, fx);
                }
            }
            Purpose::CommitWait => {
                if self.apply_sentence(&p, rows, &mut budget).is_err() {
                    self.fail_pending(&p, fx);
                } else {
                    self.send_ready(SendKind::Confirm, fx);
                }
            }
            Purpose::Lock => {
                if self.apply_lock(&p, rows, &mut budget).is_err() {
                    self.fail_pending(&p, fx);
                }
            }
            Purpose::Recompute => {
                if self.apply_recompute(&p, rows, &mut budget).is_err() {
                    self.fail_pending(&p, fx);
                }
            }
        }
    }

    /// Aligned grains of one answer row over the keys the request reads after its fixed prefix.
    fn row_grains(
        &self,
        p: &Pending,
        row: &ReplyRow,
        budget: &mut AlignBudget,
    ) -> Result<Vec<Grain>, AlignBudgetExceeded> {
        let from = if p.forced.is_some() { p.kend } else { 0 };
        let mut g = align_with_budget(&self.lex, &row.text, &self.keys[from..], from, budget)?;
        keep_typed_case(&mut g, &self.keys);
        if let Some(m) = &row.margins {
            if m.len() == g.len() {
                for (g, m) in g.iter_mut().zip(m) {
                    g.margin = Some(*m);
                }
            }
        }
        Ok(g)
    }

    /// Aligned grains of a row that is not a model row (memory, or a case row memory moved up): its own spelling
    /// stays, so row 1, the screen and `Confirm` agree (Spec 078 第 5 節 CA1 applies to model rows only).
    fn own_grains(
        &self,
        p: &Pending,
        text: &str,
        budget: &mut AlignBudget,
    ) -> Result<Vec<Grain>, AlignBudgetExceeded> {
        let from = if p.forced.is_some() { p.kend } else { 0 };
        align_with_budget(&self.lex, text, &self.keys[from..], from, budget)
    }

    /// Rule 2 (`Pause`, `CommitWait`): row 1 replaces the grains after the fixed prefix (Spec 062 LK2).
    /// With a fixed prefix every row is a tail after it: a forced answer already is one; a plain answer is cut at
    /// the prefix's key end, and a row that cannot be cut there safely is dropped, so no row, screen or send ever
    /// overwrites a locked or chosen grain (Spec 078 第 3 節 失敗處理、`ChooseCandidate`).
    /// Compute-before-mutate: returns `Err(())` without touching state on budget exhaustion or `MAX_DRAFT_BYTES` overflow.
    fn apply_sentence(&mut self, p: &Pending, rows: Vec<ReplyRow>, budget: &mut AlignBudget) -> Result<(), ()> {
        let keys = self.keys();
        let whole = p.forced.is_none();
        let f = p.fixed.min(self.grains.len());
        if rows.is_empty() {
            self.apply_sentence_empty(p);
            return Ok(());
        }
        let mut built: Vec<(Candidate, Vec<Grain>)> = Vec::with_capacity(rows.len());
        for r in &rows {
            let g = self.row_grains(p, r, budget).map_err(|_| ())?;
            built.push((Candidate::new(joined(&g), CandidateKind::Sentence), g));
        }
        if f == 0 {
            let mut list: Vec<Candidate> = built.iter().map(|(c, _)| c.clone()).collect();
            list.extend(case_variants(&built[0].1).into_iter().map(|t| Candidate::new(t, CandidateKind::CaseVariant)));
            list.extend(self.exact(&keys));
            let mut list = self.dedupe(self.applier.rerank(&keys, &self.context, list));
            let mut new_grains: Option<Vec<Grain>> = None;
            if let Some(first) = list.first().filter(|c| c.kind != CandidateKind::Raw).cloned() {
                let new = match built.iter().find(|(c, _)| c.text == first.text) {
                    Some((_, g)) => g.clone(),
                    None => self.own_grains(p, &first.text, budget).map_err(|_| ())?,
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
            let final_cands = self.dedupe(list);
            if let Some(new) = new_grains {
                self.replace_tail(0, new);
            }
            self.cands = final_cands;
            self.cand_base = 0;
            return Ok(());
        }
        // Tail rows after the fixed prefix.
        let tails: Vec<(Candidate, Vec<Grain>)> = if whole {
            let sentences: Vec<Candidate> = built.iter().map(|(c, _)| c.clone()).collect();
            let reranked = self.applier.rerank(&keys, &self.context, sentences);
            let mut out = Vec::with_capacity(reranked.len());
            for c in reranked {
                let g = match built.iter().find(|(b, _)| b.text == c.text) {
                    Some((_, g)) => g.clone(),
                    None => self.own_grains(p, &c.text, budget).map_err(|_| ())?,
                };
                if let Some(tail) = cut_at(g, p.kend) {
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
        let final_cands = self.dedupe(list);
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

    /// Answer rows as tail rows after key `kend`: aligned, typed letter case kept (Spec 078 CA1).
    fn tail_rows(
        &self,
        rows: &[ReplyRow],
        kend: usize,
        budget: &mut AlignBudget,
    ) -> Result<Vec<Candidate>, AlignBudgetExceeded> {
        let mut out = Vec::with_capacity(rows.len());
        for r in rows {
            let mut g = align_with_budget(&self.lex, &r.text, &self.keys[kend..], kend, budget)?;
            keep_typed_case(&mut g, &self.keys);
            out.push(Candidate::new(joined(&g), CandidateKind::Sentence));
        }
        Ok(out)
    }

    /// The case rows (Spec 078 CA3) of the final row 1 after grain `f`: the screen tail once the answer is applied.
    fn tail_variants(&self, f: usize) -> Vec<Candidate> {
        case_variants(&self.grains[f..]).into_iter().map(|t| Candidate::new(t, CandidateKind::CaseVariant)).collect()
    }

    /// The row as the new tail after grain `f`, if it fits (Swift `CompositionSession.fitting`).
    fn fit(
        &self,
        text: &str,
        f: usize,
        kend: usize,
        budget: &mut AlignBudget,
    ) -> Result<Option<Vec<Grain>>, AlignBudgetExceeded> {
        let old = &self.grains[f..];
        let mut new = align_with_budget(&self.lex, text, &self.keys[kend..], kend, budget)?;
        keep_typed_case(&mut new, &self.keys);
        if new.len() != old.len() {
            return Ok(None);
        }
        for (n, o) in new.iter_mut().zip(old) {
            let kinds = n.kind == o.kind || o.kind == GrainKind::Raw || n.kind == GrainKind::Raw;
            let punct = (n.kind != GrainKind::Punct && o.kind != GrainKind::Punct) || n.text == o.text;
            if !kinds || !punct || (o.chosen && n.text != o.text) || n.start != o.start || n.end != o.end {
                return Ok(None);
            }
            n.chosen = o.chosen;
        }
        Ok(Some(new))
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
                    let pieces = split_text(&c.text);
                    pieces.len() == tail.len() && marks.iter().all(|(j, t)| pieces[*j].0 == *t)
                }
            })
            .map(|(_, c)| c)
            .collect()
    }

    /// Rule 1 (`Lock`, Spec 069 SH18): a different, fitting row 1 replaces the tail; the old tail stays a candidate.
    /// Compute-before-mutate: returns `Err(())` without touching state on empty rows, budget exhaustion, or overflow.
    fn apply_lock(&mut self, p: &Pending, rows: Vec<ReplyRow>, budget: &mut AlignBudget) -> Result<(), ()> {
        let f = p.fixed.min(self.grains.len());
        if rows.is_empty() {
            return Err(());
        }
        let tail = Candidate::new(self.text_to_end(f), CandidateKind::Sentence);
        let texts = self.tail_rows(&rows, p.kend, budget).map_err(|_| ())?;
        let differs = strip_ws(&texts[0].text) != strip_ws(&tail.text);
        let fitted = if differs {
            self.fit(&texts[0].text, f, p.kend, budget).map_err(|_| ())?
        } else {
            None
        };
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
        let deduped = self.dedupe(list);
        self.cands = self.final_filter(deduped, f);
        self.cand_base = f;
        self.update_after();
        Ok(())
    }

    /// Rule 3 (`Recompute`, Spec 062 LK7): the right side changes only when row 1 fits; else it may be offered.
    /// Compute-before-mutate: returns `Err(())` without touching state on budget exhaustion or overflow.
    fn apply_recompute(&mut self, p: &Pending, rows: Vec<ReplyRow>, budget: &mut AlignBudget) -> Result<(), ()> {
        let f = p.fixed;
        if rows.is_empty() || f >= self.grains.len() {
            return Ok(());
        }
        let right = Candidate::new(self.text_to_end(f), CandidateKind::Sentence);
        let texts = self.tail_rows(&rows, p.kend, budget).map_err(|_| ())?;
        let fitted = self.fit(&texts[0].text, f, p.kend, budget).map_err(|_| ())?;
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
        let deduped = self.dedupe(list);
        self.cands = self.final_filter(deduped, f);
        self.cand_base = f;
        self.update_after();
        Ok(())
    }

    /// Replaces the grains from `f` on; a caret at the end stays at the end.
    fn replace_tail(&mut self, f: usize, new: Vec<Grain>) {
        let at_end = self.at_end();
        self.grains.truncate(f);
        self.grains.extend(new);
        self.locked = self.locked.min(self.grains.len());
        self.caret = if at_end { self.grains.len() } else { self.caret.min(self.grains.len()) };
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
            let forced = Some(self.text_to(cut));
            self.send_decode(Purpose::Lock, cut, forced, fx);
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
            let forced = Some(self.text_to(self.locked));
            self.send_decode(Purpose::Lock, self.locked, forced, fx);
        } else {
            self.cancel_pending(fx);
        }
    }

    fn recompute_ok(&self, index: usize) -> bool {
        self.grains[..=index].iter().all(|g| g.aligned && g.kind.decoded() && g.kind != GrainKind::Punct)
            && self.grains[index + 1..].iter().any(|g| !g.chosen && g.kind != GrainKind::Punct)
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
            let forced = Some(self.text_to(index + 1));
            self.send_decode(Purpose::Recompute, index + 1, forced, fx);
        } else {
            self.cancel_pending(fx);
        }
    }

    /// `text` is the clicked row, `full` everything the click sends. A phone number in the keys or in `full` is
    /// never learned, also inside other text (`u40912345678`).
    fn learn_ok(&self, text: &str, full: &str, kind: CandidateKind) -> bool {
        let keys = self.keys();
        self.settings.learning
            && !self.secure
            && self.locked == 0
            && self.cands.first().is_some_and(|c| !self.lex.text_eq(&c.text, text))
            && kind != CandidateKind::CaseVariant
            && !is_protected_digits(&keys)
            && !has_phone_number(&keys)
            && !has_phone_number(full)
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
        if self.pending.as_ref().is_some_and(|p| p.forced.is_some()) {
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
        let decoded = retained
            .iter()
            .rposition(|g| g.chosen || !matches!(g.kind, GrainKind::Raw | GrainKind::Verbatim))
            .map_or(0, |i| i + 1);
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
        core.pending = Some(Pending { id: 99, purpose: Purpose::Pause, fixed: 0, kend: 0, forced: None });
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
        core_nfc.pending = Some(Pending { id: 7, purpose: Purpose::Pause, fixed: 0, kend: 0, forced: None });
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
        core.pending = Some(Pending { id: 5, purpose: Purpose::Pause, fixed: 0, kend: 0, forced: None });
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
        let mut budget = AlignBudget::default();
        assert!(core.fit("\u{5140}", 0, 0, &mut budget).unwrap().is_none());
    }
}
