//! `Core` = composer + its driver. The test driver is synchronous (mirrors tests/fakes.py
//! FakeBackend/FakeVoice); the live driver (`service.rs`) runs inference and timers off-thread.

use crate::composer::{Backend, Composer, TimerKind, Voice, VoiceStart};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;

#[derive(Default)]
pub struct FakeBackend {
    pub table: HashMap<String, Vec<String>>,
    pub sync: HashMap<String, String>,
    pub timers: Vec<(u64, TimerKind)>,
    pub calls: Vec<String>,
    next: u64,
}

impl Backend for FakeBackend {
    fn request(&mut self, _gen: u64, keys: &str, _beam: usize) -> Option<Vec<String>> {
        self.calls.push(keys.to_string());
        Some(self.table.get(keys).cloned().unwrap_or_default())
    }
    fn convert_sync(&mut self, _gen: u64, keys: &str, _timeout_ms: u64) -> Option<String> {
        self.calls.push(keys.to_string());
        self.sync.get(keys).cloned()
    }
    fn schedule(&mut self, _ms: u64, kind: TimerKind) -> u64 {
        self.next += 1;
        self.timers.push((self.next, kind));
        self.next
    }
    fn cancel(&mut self, id: u64) {
        self.timers.retain(|t| t.0 != id);
    }
}

#[derive(Clone, Default)]
pub struct VoiceCounts {
    pub started: Arc<AtomicU32>,
    pub cancelled: Arc<AtomicU32>,
}

pub struct FakeVoice {
    pub text: String,
    pub ok: bool,
    pub counts: VoiceCounts,
}

impl Voice for FakeVoice {
    fn available(&mut self) -> bool {
        self.ok
    }
    fn start(&mut self) -> VoiceStart {
        let n = self.counts.started.fetch_add(1, Ordering::Relaxed) + 1;
        if self.ok {
            VoiceStart::Started(n as u64)
        } else {
            VoiceStart::Unavailable
        }
    }
    fn stop(&mut self, _id: u64) -> Option<String> {
        Some(self.text.clone())
    }
    fn cancel(&mut self, _id: u64) {
        self.counts.cancelled.fetch_add(1, Ordering::Relaxed);
    }
}

pub enum Driver {
    Fake(FakeBackend),
    #[cfg(unix)]
    Live(Box<crate::service::Live>),
}

impl Backend for Driver {
    fn request(&mut self, gen: u64, keys: &str, beam: usize) -> Option<Vec<String>> {
        match self {
            Driver::Fake(b) => b.request(gen, keys, beam),
            #[cfg(unix)]
            Driver::Live(b) => b.request(gen, keys, beam),
        }
    }
    fn convert_sync(&mut self, gen: u64, keys: &str, timeout_ms: u64) -> Option<String> {
        match self {
            Driver::Fake(b) => b.convert_sync(gen, keys, timeout_ms),
            #[cfg(unix)]
            Driver::Live(b) => b.convert_sync(gen, keys, timeout_ms),
        }
    }
    fn schedule(&mut self, ms: u64, kind: TimerKind) -> u64 {
        match self {
            Driver::Fake(b) => b.schedule(ms, kind),
            #[cfg(unix)]
            Driver::Live(b) => b.schedule(ms, kind),
        }
    }
    fn cancel(&mut self, id: u64) {
        match self {
            Driver::Fake(b) => b.cancel(id),
            #[cfg(unix)]
            Driver::Live(b) => b.cancel(id),
        }
    }
}

pub struct Core {
    pub composer: Composer,
    pub driver: Driver,
    pub marked: u64,
    pub voice_counts: Option<VoiceCounts>,
    #[cfg(unix)]
    pub service: Option<crate::service::Service>,
    #[cfg(unix)]
    pub inbox: Option<Arc<crate::service::Inbox>>,
}

impl Core {
    /// Live core on a shared service.
    #[cfg(unix)]
    pub fn live(svc: &crate::service::Service) -> Core {
        let cfg = svc.inner.cfg.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let (be, inbox) = svc.live();
        let mut composer = Composer::new(cfg, Some(svc.inner.userdict.clone()), svc.inner.homophones.clone(), Some(crate::paths::log_file()));
        composer.voice = Some(Box::new(svc.voice(inbox.clone())));
        Core { composer, driver: Driver::Live(Box::new(be)), marked: 0, voice_counts: None, service: Some(svc.clone()), inbox: Some(inbox) }
    }

    /// Apply every queued off-thread event (timer, model result, voice text) on the UI thread.
    #[cfg(unix)]
    pub fn dispatch(&mut self) {
        use crate::service::Event;
        let Some(inbox) = self.inbox.clone() else { return };
        while let Some(ev) = inbox.pop() {
            match ev {
                Event::Timer { id, kind } => self.composer.on_timer(&mut self.driver, kind, id),
                Event::Result { gen, keys, cands } => self.composer.on_result(gen, &keys, cands),
                Event::VoiceText { id, text } => self.composer.on_voice_text(id, &text),
                Event::VoiceFailed { id, busy } => self.composer.on_voice_failed(id, busy),
            }
        }
    }

    /// Focus-in: re-read config.json (taipo-settings writes it) and apply it.
    pub fn focus_in(&mut self) {
        // A hold, recording or pending transcript belongs to the previous field.
        self.composer.focus_changed(&mut self.driver);
        #[cfg(unix)]
        if let Some(s) = &self.service {
            let cfg = s.refresh();
            self.composer.apply_config(&mut self.driver, cfg);
        }
    }

    pub fn key(&mut self, name: &str, ch: Option<char>, mods: u32, release: bool) -> bool {
        self.composer.key(&mut self.driver, name, ch, mods, release)
    }
    pub fn set_secure(&mut self, on: bool) {
        self.composer.set_secure(&mut self.driver, on)
    }
    pub fn select(&mut self, i: usize) -> bool {
        self.composer.select(&mut self.driver, i)
    }
    pub fn reset(&mut self) {
        self.composer.reset(&mut self.driver)
    }

    /// Test driver only: fire every pending timer once (FakeBackend.flush).
    pub fn flush_timers(&mut self) {
        let ts = match &mut self.driver {
            Driver::Fake(b) => std::mem::take(&mut b.timers),
            #[cfg(unix)]
            Driver::Live(_) => return,
        };
        for (id, kind) in ts {
            self.composer.on_timer(&mut self.driver, kind, id);
        }
    }

    /// Test driver: apply a config change the way focus-in does (cancels voice when disabled).
    pub fn apply_config(&mut self, cfg: crate::config::Config) {
        self.composer.apply_config(&mut self.driver, cfg);
    }

    pub fn test_state(&self) -> serde_json::Value {
        let c = &self.composer;
        let (calls, timers) = match &self.driver {
            Driver::Fake(b) => (b.calls.clone(), b.timers.len()),
            #[cfg(unix)]
            Driver::Live(_) => (Vec::new(), 0),
        };
        let vc = self.voice_counts.clone().unwrap_or_default();
        serde_json::json!({
            "commits": c.ui.commits.iter().collect::<Vec<_>>(),
            "pre": c.ui.preedit, "items": c.ui.items, "cursor": c.ui.cursor, "visible": c.ui.visible,
            "english": c.english, "keys": c.keys, "aux": c.ui.aux, "recording": c.recording,
            "model_calls": calls, "timers": timers,
            "voice_started": vc.started.load(Ordering::Relaxed),
            "voice_cancelled": vc.cancelled.load(Ordering::Relaxed),
            "focus": c.ui.focus.map(|(a, b)| vec![a, b]),
        })
    }
}

impl Drop for Core {
    /// Session destroyed (IBus engine destroy, Fcitx5 input context gone): cancel the session's
    /// voice request so its transcript is dropped and the helper stops recording.
    fn drop(&mut self) {
        self.composer.release_voice(&mut self.driver);
    }
}
