//! `K2tInferenceBackend`: the pure Rust Key2Text CPU engine (`crate::k2t`) behind `InferenceBackend` (Spec 078 第 1 節).
//!
//! What the engine cannot do is an error, never a silent drop: the core then takes its own failure path.
//! - `forced_prefix`: `k2t` has no fixed-prefix decoding. The core reads a forced answer as the tail after the
//!   prefix, so a plain answer here would put wrong text behind locked grains. The core falls back to a plain decode
//!   after a failed `Lock`; an adapter on this backend should start with `Settings.segment_prefix` off.
//! - `Touch.key_probs`: a TPK1 pack takes one key id per position. A bare landing point (`x`, `y`) is not decoder input.
//! - `hints`: use `ReplaceAfterDecode`, not `HintBeforeDecode`, with this backend.
//!
//! Errors carry no keys or text (Spec 078 CC16).

use std::io;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use super::core::{MAX_REPLY_ROWS, MAX_ROW_SCALARS};
use super::runtime::CancelableBackend;
use super::types::{DecodeError, DecodeRequest, InferenceBackend, ReplyRow};
use crate::k2t::Model;

/// `DecodeError::Failed` text of a cancelled request (the same text as `k2t::Error::Cancelled`).
pub const CANCELLED: &str = "cancelled";

/// One value per `CompositionCore`: request ids grow within one core and start again in the next one. Cores share the
/// weights through `new(model.clone())`. A `clone()` shares the cancel state too: the worker thread decodes on one
/// clone while the input thread calls `cancel` on another.
#[derive(Clone)]
pub struct K2tInferenceBackend {
    model: Arc<Model>,
    /// Every request with an id up to this one is cancelled. The core waits for one request at a time and ids grow,
    /// so a late `cancel` of an old request never stops a newer one.
    cancelled_through: Arc<AtomicU64>,
}

impl K2tInferenceBackend {
    pub fn new(model: Arc<Model>) -> Self {
        K2tInferenceBackend { model, cancelled_through: Arc::new(AtomicU64::new(0)) }
    }

    /// Opens a TPK1 pack; `threads` and `domain` as in `Model::open`.
    pub fn open(path: &Path, threads: usize, domain: &str) -> io::Result<Self> {
        Ok(Self::new(Arc::new(Model::open(path, threads, domain)?)))
    }

    /// Answers `Effect::CancelDecode { id }`, from any thread, before or during `decode`. A running decode stops at its
    /// next output token; the encoder pass before the first token (at most `k2t::ENC_LEN` ids) is not interrupted.
    pub fn cancel(&self, id: u64) {
        self.cancelled_through.fetch_max(id, Ordering::Release);
    }

    fn is_cancelled(&self, id: u64) -> bool {
        id <= self.cancelled_through.load(Ordering::Acquire)
    }

    fn decode_until(&self, request: &DecodeRequest, stop: &dyn Fn() -> bool) -> Result<Vec<ReplyRow>, DecodeError> {
        check_supported(request)?;
        if stop() {
            return Err(failed(CANCELLED));
        }
        if request.keys.is_empty() {
            return Ok(Vec::new());
        }
        // A panic in a pool worker is raised again on this thread; it must not end the adapter's decode thread.
        let run = || self.model.convert_topk(&request.keys, usize::from(request.beam), stop);
        let rows = catch_unwind(AssertUnwindSafe(run))
            .map_err(|_| failed("k2t panicked"))?
            .map_err(|e| failed(&e.to_string()))?;
        if stop() {
            return Err(failed(CANCELLED));
        }
        if rows.iter().any(|(text, _)| text.chars().count() > MAX_ROW_SCALARS) {
            return Err(failed("row too long"));
        }
        // Best first already. The score is per sentence, so there are no per-grain margins.
        Ok(rows.into_iter().map(|(text, _)| ReplyRow::plain(text)).collect())
    }
}

impl InferenceBackend for K2tInferenceBackend {
    fn decode(&self, request: &DecodeRequest) -> Result<Vec<ReplyRow>, DecodeError> {
        self.decode_until(request, &|| self.is_cancelled(request.id))
    }
}

impl CancelableBackend for K2tInferenceBackend {
    fn cancel(&self, id: u64) {
        K2tInferenceBackend::cancel(self, id);
    }

    fn for_new_core(self) -> Self {
        Self::new(self.model)
    }
}

fn failed(why: &str) -> DecodeError {
    DecodeError::Failed(why.to_string())
}

fn check_supported(r: &DecodeRequest) -> Result<(), DecodeError> {
    if r.forced_prefix.is_some() {
        return Err(failed("k2t does not support forced_prefix"));
    }
    if r.touches.iter().flatten().any(|t| !t.key_probs.is_empty()) {
        return Err(failed("k2t does not support touch key_probs"));
    }
    if !r.hints.is_empty() {
        return Err(failed("k2t does not support hints"));
    }
    if r.beam == 0 || usize::from(r.beam) > MAX_REPLY_ROWS {
        return Err(failed("beam out of range"));
    }
    Ok(())
}

#[cfg(test)]
#[path = "k2t_backend_tests.rs"]
pub(super) mod tests;
