//! `CompositionRuntime`: the clock and the decode thread around `CompositionCore` (Spec 078 第 7 節 A9).
//!
//! The shell (Windows TSF, Linux v2) owns one runtime per core and calls it from its input thread:
//! 1. `handle(event, now)` for every input event. It never waits for the model.
//! 2. `poll(now)` when `on_wake` was called and when `next_deadline()` is reached (`SetTimer`, a poll timeout).
//!
//! `now` is a reading of the monotonic millisecond clock that the shell also gives to `new`. The decode thread reads
//! that clock to date an answer: an answer that was ready in time counts, also when the shell polls late.

use std::io;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::{self, JoinHandle};

use super::core::CompositionCore;
use super::types::{
    DecodeError, DecodeRequest, Effect, InferenceBackend, InputEvent, Purpose, ReplyRow, SendKind, SendWait, Step,
};

/// No draft change for this long: `Pause`.
pub const PAUSE_MS: u64 = 150;
/// The longest wait for a `CommitWait` answer; then the draft is sent as the screen shows it.
pub const COMMIT_WAIT_MS: u64 = 250;
/// The longest wait for any other answer.
pub const DECODE_WAIT_MS: u64 = 3_000;

/// Milliseconds of one monotonic clock, read on any thread. It must not block. When it panics, that answer is late.
pub type ClockFn = Arc<dyn Fn() -> u64 + Send + Sync>;

/// Called on the decode thread, without a lock, when an answer came (`PostMessageW`, an eventfd write). It is only a
/// hint to call `poll`: a cancel can remove the answer first, and then `poll` returns `None`. When it panics, the
/// answer waits for the next `poll`.
pub type WakeFn = Arc<dyn Fn() + Send + Sync>;

/// A backend that decodes on one thread while the input thread cancels.
pub trait CancelableBackend: InferenceBackend + Send + Sync + 'static {
    /// Stops request `id` and every older one as soon as possible. It must not block. It can come before `decode`
    /// starts and after it ended.
    fn cancel(&self, id: u64);

    /// The same engine with a cancel state of its own: request ids start again at 1 in every core.
    fn for_new_core(self) -> Self
    where
        Self: Sized;
}

type Answer = Result<Vec<ReplyRow>, DecodeError>;

struct Done {
    id: u64,
    at_ms: u64,
    answer: Answer,
}

/// The core waits for one request at a time, so one slot is the whole queue: a cancel empties it.
#[derive(Default)]
struct Slot {
    /// The request that is queued, runs, or has its answer here. The decode thread drops an answer to any other one.
    live: Option<u64>,
    job: Option<DecodeRequest>,
    done: Option<Done>,
    stop: bool,
}

#[derive(Default)]
struct Shared {
    slot: Mutex<Slot>,
    changed: Condvar,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Slot> {
        self.slot.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Waits for the next request; `None` ends the thread.
    fn next_job(&self) -> Option<DecodeRequest> {
        let mut slot = self.lock();
        loop {
            if slot.stop {
                return None;
            }
            if let Some(job) = slot.job.take() {
                return Some(job);
            }
            slot = self.changed.wait(slot).unwrap_or_else(PoisonError::into_inner);
        }
    }

    /// Keeps the answer when its request is still live.
    fn post(&self, done: Done) -> bool {
        let mut slot = self.lock();
        let live = slot.live == Some(done.id);
        if live {
            slot.done = Some(done);
        }
        live
    }

    /// Takes an answer that was ready before `deadline`; its request is then over.
    fn take(&self, deadline: u64) -> Option<Done> {
        let mut slot = self.lock();
        let done = slot.done.take_if(|d| d.at_ms < deadline)?;
        slot.live = None;
        Some(done)
    }
}

fn decode_loop(shared: &Shared, backend: &dyn CancelableBackend, clock: ClockFn, on_wake: Option<WakeFn>) {
    while let Some(request) = shared.next_job() {
        // The thread must live on: a backend panic is a failed request, and a panic in `on_wake` is a lost hint.
        let answer = catch_unwind(AssertUnwindSafe(|| backend.decode(&request)))
            .unwrap_or_else(|_| Err(DecodeError::Failed("backend panicked".into())));
        let at_ms = catch_unwind(AssertUnwindSafe(|| clock())).unwrap_or(u64::MAX);
        if shared.post(Done { id: request.id, at_ms, answer }) {
            if let Some(wake) = &on_wake {
                let _ = catch_unwind(AssertUnwindSafe(|| wake()));
            }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Due {
    Pause,
    Timeout { id: u64, purpose: Purpose },
}

pub struct CompositionRuntime {
    core: CompositionCore,
    backend: Arc<dyn CancelableBackend>,
    shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
    /// One timer is enough: the pause runs only while no request is in flight.
    timer: Option<(u64, Due)>,
    send_wait: Option<SendWait>,
}

impl CompositionRuntime {
    /// `core` is a new core. Without `on_wake`, the shell must call `poll` often enough to see the answers.
    pub fn new<B: CancelableBackend>(
        core: CompositionCore,
        backend: B,
        clock: ClockFn,
        on_wake: Option<WakeFn>,
    ) -> io::Result<Self> {
        let backend: Arc<dyn CancelableBackend> = Arc::new(backend.for_new_core());
        let shared = Arc::new(Shared::default());
        let (s, b) = (shared.clone(), backend.clone());
        let worker = thread::Builder::new()
            .name("taipo-decode".into())
            .spawn(move || decode_loop(&s, b.as_ref(), clock, on_wake))?;
        Ok(CompositionRuntime { core, backend, shared, worker: Some(worker), timer: None, send_wait: None })
    }

    pub fn core(&self) -> &CompositionCore {
        &self.core
    }

    /// Handles one shell event. `Step.effects` has what is left for the shell: `Commit`, `PassThrough`, `Learn` and
    /// `SendReady`; the runtime has already done `Decode` and `CancelDecode`.
    ///
    /// The shell may settle a request itself with `DecodeReply` or `DecodeFailed`; its decode is then cancelled. From
    /// the deadline on, a `DecodeReply` is a timeout. `poll` runs the pause. A `Pause` from the shell only makes it
    /// earlier; it does nothing while a request or a send check is open.
    pub fn handle(&mut self, event: InputEvent, now_ms: u64) -> Step {
        let pending = self.core.pending_id();
        let late = self.next_deadline().is_some_and(|at| now_ms >= at);
        let event = match event {
            InputEvent::Pause if pending.is_some() || self.send_wait.is_some() => {
                return Step { display: self.core.display(), effects: Vec::new() };
            }
            InputEvent::DecodeReply { id, .. } if late && pending == Some(id) => InputEvent::DecodeFailed { id },
            other => other,
        };
        self.apply(event, now_ms)
    }

    /// `handle` for an event whose time has been checked.
    fn apply(&mut self, event: InputEvent, now_ms: u64) -> Step {
        let keys = self.core.keys();
        let had_wait = self.send_wait.is_some();
        // A `Decode` that comes from an answer is the next part of the same draft (Spec 078 外殼 3).
        let next_part = matches!(event, InputEvent::DecodeReply { .. });
        if event == InputEvent::Pause {
            self.timer = None; // No request is in flight, so this is the pause timer.
        }
        let mut step = self.core.handle(event);
        // Not only for `CancelDecode`: the core ends a request that failed or timed out without that effect.
        self.release(self.core.pending_id());
        self.send_wait = step.display.send_wait;
        let (mut cancelled, mut request) = (false, None);
        for effect in std::mem::take(&mut step.effects) {
            match effect {
                Effect::CancelDecode { .. } => cancelled = true,
                Effect::Decode(r) => request = Some(r),
                other => step.effects.push(other),
            }
        }

        if let Some(r) = request {
            let wait = if r.purpose == Purpose::CommitWait { COMMIT_WAIT_MS } else { DECODE_WAIT_MS };
            let at = self.timer.filter(|_| next_part).map_or(now_ms.saturating_add(wait), |(at, _)| at);
            self.timer = Some((at, Due::Timeout { id: r.id, purpose: r.purpose }));
            self.submit(r);
        } else if self.core.pending_id().is_some() {
            // The same request is still in flight; its deadline stays.
        } else if self.core.keys().is_empty() || self.send_wait.is_some() {
            self.timer = None; // A `Pause` would end the send wait (Spec 078 第 3 節 送出等待).
        } else if keys != self.core.keys() || cancelled || had_wait {
            // Also without a new key: the keys of a cancelled request still have no answer.
            self.timer = Some((now_ms.saturating_add(PAUSE_MS), Due::Pause));
        } else if self.timer.is_some_and(|(_, due)| due != Due::Pause) {
            self.timer = None; // Answered or failed. No retry before the next change.
        }
        step
    }

    /// Takes an answer that was ready before its deadline, or else runs the timer that is due. `None`: nothing to do.
    ///
    /// To refuse a late answer (Spec 078 A8 第 3 點), first `handle` a `FieldLost`, or a `DecodeFailed` with
    /// `core().pending_id()`.
    pub fn poll(&mut self, now_ms: u64) -> Option<Step> {
        let (deadline, due) = self.timer?; // A live request always has its timer.
        let event = match (self.shared.take(deadline), due) {
            (Some(Done { id, answer: Ok(rows), .. }), _) => InputEvent::DecodeReply { id, rows },
            (Some(Done { id, answer: Err(_), .. }), _) => InputEvent::DecodeFailed { id },
            (None, _) if now_ms < deadline => return None,
            (None, Due::Pause) => InputEvent::Pause,
            (None, Due::Timeout { id, .. }) => InputEvent::DecodeFailed { id },
        };
        Some(self.apply(event, now_ms))
    }

    /// When to call `poll` next, on the clock of `now_ms`. An answer can come earlier; `on_wake` tells.
    pub fn next_deadline(&self) -> Option<u64> {
        self.timer.map(|(at, _)| at)
    }

    /// From a `Confirm` that needs the model until its `SendPicked`. The shell holds later keys and clicks while this
    /// is true: in the core, a key that comes now ends the send and continues the draft.
    pub fn confirm_pending(&self) -> bool {
        matches!(self.timer, Some((_, Due::Timeout { purpose: Purpose::CommitWait, .. })))
            || self.send_wait.is_some_and(|w| w.kind == SendKind::Confirm)
    }

    fn submit(&self, request: DecodeRequest) {
        let mut slot = self.shared.lock();
        slot.live = Some(request.id);
        slot.job = Some(request);
        self.shared.changed.notify_one();
    }

    /// Empties the slot and stops the model, unless the live request is the `wanted` one.
    fn release(&self, wanted: Option<u64>) {
        let mut slot = self.shared.lock();
        let Some(id) = slot.live.filter(|id| Some(*id) != wanted) else { return };
        (slot.live, slot.job, slot.done) = (None, None, None);
        drop(slot);
        self.backend.cancel(id);
    }
}

/// Cancels the live request and waits for the decode thread, so `on_wake` is never called afterwards. The wait is
/// as long as the backend needs to stop. Do not drop a runtime under a lock that `on_wake` takes, or in `DllMain`.
impl Drop for CompositionRuntime {
    fn drop(&mut self) {
        self.release(None);
        self.shared.lock().stop = true;
        self.shared.changed.notify_one();
        if let Some(worker) = self.worker.take() {
            // `on_wake` may drop the last owner: a thread cannot join itself, and this one ends right after the call.
            if worker.thread().id() != thread::current().id() {
                let _ = worker.join();
            }
        }
    }
}

#[cfg(test)]
#[path = "runtime_tests.rs"]
mod tests;
