//! Pure values exchanged between an input adapter and `CompositionCore` (Spec 078 第 1 節).

/// Touch data of one key (iPhone: landing point and per-key probabilities; Mac: `None`).
#[derive(Clone, Debug, PartialEq, Default)]
pub struct Touch {
    pub x: f32,
    pub y: f32,
    pub key_probs: Vec<(char, f32)>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Dir {
    Left,
    Right,
    Up,
    Down,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Side {
    Left,
    Right,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CandidateKind {
    Sentence,
    CaseVariant,
    Homophone,
    Memory,
    Raw,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Candidate {
    pub text: String,
    pub kind: CandidateKind,
}

impl Candidate {
    pub fn new(text: impl Into<String>, kind: CandidateKind) -> Self {
        Candidate { text: text.into(), kind }
    }
}

/// One row of a model answer, best first. `margins`: per-grain confidence (first minus second score, Spec 072).
#[derive(Clone, Debug, PartialEq)]
pub struct ReplyRow {
    pub text: String,
    pub margins: Option<Vec<f32>>,
}

impl ReplyRow {
    pub fn plain(text: impl Into<String>) -> Self {
        ReplyRow { text: text.into(), margins: None }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum InputEvent {
    Key { ch: char, touch: Option<Touch> },
    Backspace,
    Confirm,
    Cancel,
    Pause,
    DecodeReply { id: u64, rows: Vec<ReplyRow> },
    DecodeFailed { id: u64 },
    TapSegment { revision: u64, text: String },
    TapHomophone { revision: u64, text: String },
    PickCharacter { revision: u64, index: usize, text: String },
    SendPicked { token: u64 },
    SendRejected { token: u64 },
    ChooseCandidate { revision: u64, text: String, kind: CandidateKind },
    Flick(Dir),
    Step(Side),
    SetSecure(bool),
    SetSegmentPrefix(bool),
    SetLearning(bool),
    SetContext(String),
    FieldLost,
}

impl InputEvent {
    /// Event kind for logs (Spec 078 CC16: no text, keys or context).
    pub fn kind_name(&self) -> &'static str {
        match self {
            InputEvent::Key { .. } => "Key",
            InputEvent::Backspace => "Backspace",
            InputEvent::Confirm => "Confirm",
            InputEvent::Cancel => "Cancel",
            InputEvent::Pause => "Pause",
            InputEvent::DecodeReply { .. } => "DecodeReply",
            InputEvent::DecodeFailed { .. } => "DecodeFailed",
            InputEvent::TapSegment { .. } => "TapSegment",
            InputEvent::TapHomophone { .. } => "TapHomophone",
            InputEvent::PickCharacter { .. } => "PickCharacter",
            InputEvent::SendPicked { .. } => "SendPicked",
            InputEvent::SendRejected { .. } => "SendRejected",
            InputEvent::ChooseCandidate { .. } => "ChooseCandidate",
            InputEvent::Flick(_) => "Flick",
            InputEvent::Step(_) => "Step",
            InputEvent::SetSecure(_) => "SetSecure",
            InputEvent::SetSegmentPrefix(_) => "SetSegmentPrefix",
            InputEvent::SetLearning(_) => "SetLearning",
            InputEvent::SetContext(_) => "SetContext",
            InputEvent::FieldLost => "FieldLost",
        }
    }
}

/// A key the core does not consume; the adapter sends it to the host.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum PassKey {
    Char(char),
    Backspace,
    Confirm,
    Cancel,
    Flick(Dir),
    Step(Side),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Purpose {
    Pause,
    Lock,
    Recompute,
    CommitWait,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Hint {
    pub keys: String,
    pub text: String,
}

/// `keys` never hold a long number (Spec 078 外殼 3). A draft with one is decoded in parts, the keys between the
/// numbers, one request after the other: the reply to one part returns the `Decode` of the next. `forced_prefix` and
/// `touches` belong to `keys`, not to the whole draft. All parts share the time limit of the first request.
#[derive(Clone, Debug, PartialEq)]
pub struct DecodeRequest {
    pub id: u64,
    pub purpose: Purpose,
    pub keys: String,
    pub forced_prefix: Option<String>,
    pub beam: u8,
    pub hints: Vec<Hint>,
    pub touches: Vec<Option<Touch>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SendKind {
    EndOfDraft,
    Confirm,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct SendWait {
    pub token: u64,
    pub kind: SendKind,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    Commit(String),
    PassThrough(PassKey),
    Decode(DecodeRequest),
    CancelDecode { id: u64 },
    Learn { keys: String, text: String, context: String },
    SendReady { token: u64, kind: SendKind },
}

#[derive(Clone, Debug, PartialEq)]
pub struct GrainView {
    pub text: String,
    pub start: usize,
    pub end: usize,
    pub chosen: bool,
    pub locked: bool,
    pub margin: Option<f32>,
    /// A long number, as typed (Spec 078 外殼 3): no other text can be picked for it.
    pub verbatim: bool,
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct DisplayState {
    pub revision: u64,
    pub preedit: String,
    pub grains: Vec<GrainView>,
    pub locked: usize,
    pub caret: usize,
    pub framed: bool,
    pub suspicious: Vec<usize>,
    pub candidates: Vec<Candidate>,
    pub segments: Vec<String>,
    pub homophones: Vec<String>,
    pub consumed: bool,
    pub send_wait: Option<SendWait>,
    pub segment_prefix: bool,
    /// The keys (not the screen text) are protected digits (Spec 078 外殼 3): the draft is the verbatim grain.
    pub protected_digits: bool,
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct Step {
    pub display: DisplayState,
    pub effects: Vec<Effect>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DecodeError {
    Unavailable,
    Failed(String),
}

/// Dependency inversion: CoreML on Apple, `k2t` on Linux, a mock in tests.
pub trait InferenceBackend {
    fn decode(&self, request: &DecodeRequest) -> Result<Vec<ReplyRow>, DecodeError>;
}

/// User settings the core reads (Spec 078 第 2 節).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Settings {
    pub segment_prefix: bool,
    pub learning: bool,
}
