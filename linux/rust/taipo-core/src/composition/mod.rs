//! CompositionCore v2 (Spec 078): one Rust composition core for Mac, iPhone and Linux.
//!
//! - `types`: pure values (`InputEvent`, `DisplayState`, `Effect`, `InferenceBackend`).
//! - `text`: key units, grain splitting, key alignment, letter case.
//! - `core`: the state machine.
//! - `memory`: personal memory store and appliers.
//! - `driver`: runs effects synchronously.

pub mod core;
pub mod driver;
pub mod memory;
pub mod text;
pub mod types;

#[cfg(test)]
mod explore;
#[cfg(test)]
mod tests;

pub use self::core::{
    ends_draft, CompositionCore, CONTEXT_TAIL_SCALARS, MAX_CONTEXT_BYTES, MAX_DRAFT_BYTES,
    MAX_GRAIN_SCALARS, MAX_KEYS, MAX_REPLY_ROWS, MAX_ROW_SCALARS, MAX_TEXT_BYTES,
    MAX_TOUCH_KEY_PROBS,
};
pub use driver::{Driver, LogLine};
pub use memory::{
    HintBeforeDecode, LearnOutcome, MemoryApplier, MemoryStore, NoMemory, ReplaceAfterDecode,
    ReplaceAfterDecodeWithPolicy, SharedStore,
};
pub use text::{
    align_with_budget, edit_distance_bounded, AlignBudget, AlignBudgetExceeded, Lexicon,
    LexiconParseError, LexiconSource, MAX_ALIGN_EDIT_CELLS_PER_REPLY,
    MAX_ALIGN_TRANSITIONS_PER_REPLY, MAX_HOMOPHONES_PER_KEY, MAX_READINGS_PER_CHAR, MAX_TSV_BYTES,
    MAX_TSV_KEY_SCALARS,
};
pub use types::*;
