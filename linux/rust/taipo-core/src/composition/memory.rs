//! Personal memory in two layers (Spec 078 第 6 節): the store, and the replaceable applier.

use std::sync::{Arc, Mutex};

use super::core::MAX_ROW_SCALARS;
use super::types::{Candidate, CandidateKind, Hint};
use crate::personal_memory::{same_text, PersonalMemory, RecordResult};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LearnOutcome {
    Learned { id: String },
    Tombstoned,
    Refused,
}

/// Storage layer: PR #124 `PersonalMemory` (user.json v2). Deletion goes through the settings screen, not here.
pub trait MemoryStore {
    fn lookup(&self, keys: &str, context: &str) -> Option<String>;
    fn learn(&mut self, keys: &str, text: &str, context: &str) -> LearnOutcome;
}

pub type SharedStore = Arc<Mutex<dyn MemoryStore + Send>>;

impl MemoryStore for PersonalMemory {
    fn lookup(&self, keys: &str, context: &str) -> Option<String> {
        self.best_match(keys, context).map(|e| e.text)
    }

    fn learn(&mut self, keys: &str, text: &str, context: &str) -> LearnOutcome {
        match self.record(keys, text, context, None, true) {
            Ok(RecordResult::Recorded { id }) => LearnOutcome::Learned { id },
            Ok(RecordResult::BlockedByTombstone) => LearnOutcome::Tombstoned,
            Err(_) => LearnOutcome::Refused,
        }
    }
}

/// Applier layer: how memory shapes the output. It never decides learning.
pub trait MemoryApplier: Send {
    /// Before a decode: hints for `DecodeRequest.hints`.
    fn hints(&self, keys: &str, context: &str) -> Vec<Hint>;
    /// After a decode: may reorder or replace rows; each row keeps its kind, added rows are `Memory`.
    fn rerank(&self, keys: &str, context: &str, rows: Vec<Candidate>) -> Vec<Candidate>;
}

pub struct NoMemory;

impl MemoryApplier for NoMemory {
    fn hints(&self, _: &str, _: &str) -> Vec<Hint> {
        Vec::new()
    }
    fn rerank(&self, _: &str, _: &str, rows: Vec<Candidate>) -> Vec<Candidate> {
        rows
    }
}

fn lookup(store: &SharedStore, keys: &str, context: &str) -> Option<String> {
    let text = store.lock().ok()?.lookup(keys, context)?;
    if text.is_empty() || text.chars().count() > MAX_ROW_SCALARS {
        return None;
    }
    Some(text)
}

fn rerank_impl(
    store: &SharedStore,
    nfc: bool,
    keys: &str,
    context: &str,
    mut rows: Vec<Candidate>,
) -> Vec<Candidate> {
    let Some(text) = lookup(store, keys, context) else { return rows };
    let eq = |a: &str, b: &str| if nfc { same_text(a, b) } else { a == b };
    let pos = rows
        .iter()
        .position(|r| r.kind == CandidateKind::Sentence && eq(&r.text, &text))
        .or_else(|| rows.iter().position(|r| r.kind == CandidateKind::CaseVariant && eq(&r.text, &text)));
    let row = match pos {
        Some(i) => rows.remove(i),
        None => Candidate::new(text, CandidateKind::Memory),
    };
    rows.insert(0, row);
    rows
}

/// The current Swift behavior: after the decode, the remembered sentence becomes row 1.
pub struct ReplaceAfterDecode(pub SharedStore);

impl MemoryApplier for ReplaceAfterDecode {
    fn hints(&self, _: &str, _: &str) -> Vec<Hint> {
        Vec::new()
    }
    fn rerank(&self, keys: &str, context: &str, rows: Vec<Candidate>) -> Vec<Candidate> {
        rerank_impl(&self.0, false, keys, context, rows)
    }
}

/// `ReplaceAfterDecode` with configurable Unicode NFC comparison policy (`nfc = true` for `Bundled`,
/// `nfc = false` for `Parsed`).
pub struct ReplaceAfterDecodeWithPolicy {
    store: SharedStore,
    nfc: bool,
}

impl ReplaceAfterDecodeWithPolicy {
    pub fn new(store: SharedStore, nfc: bool) -> Self {
        ReplaceAfterDecodeWithPolicy { store, nfc }
    }
}

impl MemoryApplier for ReplaceAfterDecodeWithPolicy {
    fn hints(&self, _: &str, _: &str) -> Vec<Hint> {
        Vec::new()
    }
    fn rerank(&self, keys: &str, context: &str, rows: Vec<Candidate>) -> Vec<Candidate> {
        rerank_impl(&self.store, self.nfc, keys, context, rows)
    }
}

/// Memory goes to the model as a hint; the answer is not changed afterwards.
pub struct HintBeforeDecode(pub SharedStore);

impl MemoryApplier for HintBeforeDecode {
    fn hints(&self, keys: &str, context: &str) -> Vec<Hint> {
        lookup(&self.0, keys, context).map(|text| Hint { keys: keys.to_string(), text }).into_iter().collect()
    }
    fn rerank(&self, _: &str, _: &str, rows: Vec<Candidate>) -> Vec<Candidate> {
        rows
    }
}
