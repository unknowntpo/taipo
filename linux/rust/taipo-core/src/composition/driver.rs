//! `Driver`: runs a core's effects synchronously against a backend and a memory store (Spec 078 第 1 節).

use super::core::CompositionCore;
use super::memory::{LearnOutcome, SharedStore};
use super::types::{DecodeRequest, Effect, InferenceBackend, InputEvent, Step};

/// One log line (Spec 078 CC16): event kind, key count and revision only; never text, keys or context.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LogLine {
    pub event: &'static str,
    pub keys: usize,
    pub revision: u64,
}

pub struct Driver<B: InferenceBackend> {
    pub core: CompositionCore,
    pub backend: B,
    pub store: Option<SharedStore>,
    /// When set, the next `Decode` is kept in `held` instead of being answered (a test adapter's late answer).
    pub hold: bool,
    pub held: Option<DecodeRequest>,
    pub learned: Vec<LearnOutcome>,
    pub log: Vec<LogLine>,
}

impl<B: InferenceBackend> Driver<B> {
    pub fn new(core: CompositionCore, backend: B, store: Option<SharedStore>) -> Self {
        Driver { core, backend, store, hold: false, held: None, learned: Vec::new(), log: Vec::new() }
    }

    /// Handles one event and every event its effects cause; returns the last display and all effects in order.
    pub fn handle(&mut self, event: InputEvent) -> Step {
        let mut queue = vec![event];
        let mut effects = Vec::new();
        let mut display = self.core.display();
        while let Some(ev) = queue.pop() {
            let kind = ev.kind_name();
            let step = self.core.handle(ev);
            self.log.push(LogLine { event: kind, keys: self.core.keys().chars().count(), revision: step.display.revision });
            display = step.display.clone();
            let mut next = Vec::new();
            for fx in &step.effects {
                match fx {
                    Effect::Decode(req) if self.hold => {
                        self.hold = false;
                        self.held = Some(req.clone());
                    }
                    Effect::Decode(req) => next.push(match self.backend.decode(req) {
                        Ok(rows) => InputEvent::DecodeReply { id: req.id, rows },
                        Err(_) => InputEvent::DecodeFailed { id: req.id },
                    }),
                    Effect::Learn { keys, text, context } => {
                        if let Some(store) = &self.store {
                            let outcome = match store.lock() {
                                Ok(mut s) => s.learn(keys, text, context),
                                Err(_) => LearnOutcome::Refused,
                            };
                            self.learned.push(outcome);
                        }
                    }
                    _ => {}
                }
            }
            effects.extend(step.effects);
            next.reverse();
            queue.extend(next);
        }
        Step { display, effects }
    }
}
