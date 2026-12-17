//! Live driver shared by every engine instance in the process (IBus engine or Fcitx5 addon):
//! one Key2Text worker thread, one timer thread, the personal dictionary, homophones, config and
//! the voice helper process. Off-thread results go to the owning core's inbox and wake the adapter
//! through one socket fd (g_unix_fd_add / Fcitx5 addIOEvent); the adapter then calls dispatch on
//! the UI thread. Key handling never waits on the model except the bounded 200 ms Enter commit-wait.

use crate::composer::{Backend, SharedDict, TimerKind, Voice, VoiceStart};
use crate::config::{Config, Watcher};
use crate::k2t::{self, Model};
use crate::lexicon::Homophones;
use crate::paths;
use crate::userdict::UserDict;
use std::collections::{BinaryHeap, HashMap, VecDeque};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::io::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

pub enum Event {
    Timer { id: u64, kind: TimerKind },
    Result { gen: u64, keys: String, cands: Vec<String> },
    /// Transcript for voice request `id` (empty when the helper failed).
    VoiceText { id: u64, text: String },
    /// Voice request `id` could not start or the helper exited while recording.
    VoiceFailed { id: u64, busy: bool },
}

#[derive(Default)]
pub struct Inbox {
    q: Mutex<VecDeque<Event>>,
}

impl Inbox {
    pub fn pop(&self) -> Option<Event> {
        self.q.lock().unwrap().pop_front()
    }
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

// ---------------------------------------------------------------- wake socket
struct Wake {
    tx: UnixStream,
    rx: UnixStream,
}

impl Wake {
    fn new() -> std::io::Result<Wake> {
        let (tx, rx) = UnixStream::pair()?;
        tx.set_nonblocking(true)?;
        rx.set_nonblocking(true)?;
        Ok(Wake { tx, rx })
    }
    fn ping(&self) {
        let _ = (&self.tx).write(&[1]); // a full socket already means "pending"
    }
    fn drain(&self) {
        let mut b = [0u8; 256];
        while let Ok(n) = (&self.rx).read(&mut b) {
            if n == 0 {
                break;
            }
        }
    }
}

// ---------------------------------------------------------------- inference worker
type Done = Arc<(Mutex<Option<Option<Vec<String>>>>, Condvar)>;

struct Job {
    gen: u64,
    keys: String,
    beam: usize,
    inbox: Option<Arc<Inbox>>,
    done: Done,
}

#[derive(Default)]
struct Slot {
    pending: Option<Job>,
    inflight: Option<(u64, String, Done)>,
}

struct Worker {
    slot: Mutex<Slot>,
    cv: Condvar,
    has_pending: AtomicBool,
    model: Mutex<Option<Arc<Model>>>,
}

impl Worker {
    fn submit(&self, job: Job) {
        let mut s = lock(&self.slot);
        s.pending = Some(job);
        self.has_pending.store(true, Ordering::SeqCst);
        self.cv.notify_one();
    }
}

fn worker_loop(inner: Arc<Inner>) {
    let w = &inner.worker;
    loop {
        let job = {
            let mut s = lock(&w.slot);
            while s.pending.is_none() && !inner.stop.load(Ordering::SeqCst) {
                s = w.cv.wait(s).unwrap_or_else(|e| e.into_inner());
            }
            let Some(job) = s.pending.take() else { return }; // shutdown
            w.has_pending.store(false, Ordering::SeqCst);
            s.inflight = Some((job.gen, job.keys.clone(), job.done.clone()));
            job
        };
        let model = lock(&w.model).clone();
        let cancel = || w.has_pending.load(Ordering::SeqCst);
        let result: Option<Vec<String>> = match model {
            None => Some(Vec::new()), // NullModel: learned rows, homophones and raw keys still work
            Some(m) => match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| m.convert_topk(&job.keys, job.beam, &cancel))) {
                Ok(Ok(c)) => Some(c.into_iter().map(|x| x.0).collect()),
                Ok(Err(k2t::Error::Cancelled)) => None,
                Ok(Err(e)) => {
                    eprintln!("taipo: inference error: {e}");
                    None
                }
                Err(_) => {
                    eprintln!("taipo: inference error (recovered)");
                    None
                }
            },
        };
        {
            let (m, cv) = &*job.done;
            *lock(m) = Some(result.clone());
            cv.notify_all();
        }
        if let (Some(r), Some(inbox)) = (result, &job.inbox) {
            lock(&inbox.q).push_back(Event::Result { gen: job.gen, keys: job.keys.clone(), cands: r });
            inner.wake.ping();
        }
        lock(&w.slot).inflight = None;
    }
}

fn wait_done(done: &Done, timeout: Duration) -> Option<Option<Vec<String>>> {
    let (m, cv) = &**done;
    let deadline = Instant::now() + timeout;
    let mut g = lock(m);
    while g.is_none() {
        let now = Instant::now();
        if now >= deadline {
            return None;
        }
        g = cv.wait_timeout(g, deadline - now).unwrap_or_else(|e| e.into_inner()).0;
    }
    g.clone()
}

// ---------------------------------------------------------------- timers
#[derive(Default)]
struct TimerState {
    heap: BinaryHeap<std::cmp::Reverse<(Instant, u64)>>,
    live: HashMap<u64, (TimerKind, Arc<Inbox>)>,
}

fn timer_loop(inner: Arc<Inner>) {
    let mut st = lock(&inner.timers);
    loop {
        if inner.stop.load(Ordering::SeqCst) {
            return;
        }
        let now = Instant::now();
        let next = st.heap.peek().map(|r| r.0);
        match next {
            None => st = inner.timer_cv.wait(st).unwrap_or_else(|e| e.into_inner()),
            Some((t, id)) if t <= now => {
                st.heap.pop();
                if let Some((kind, inbox)) = st.live.remove(&id) {
                    lock(&inbox.q).push_back(Event::Timer { id, kind });
                    inner.wake.ping();
                }
            }
            Some((t, _)) => st = inner.timer_cv.wait_timeout(st, t - now).unwrap_or_else(|e| e.into_inner()).0,
        }
    }
}

// ---------------------------------------------------------------- voice helper process
/// `bin/taipo-voice-helper` speaks JSON lines on stdin/stdout. Every request has an id:
/// {"cmd":"start"|"stop"|"cancel","id":N} → exactly one {"id":N,"text":"..."} per stop, or
/// {"id":N,"error":"busy"|"unavailable"} when a start fails. It exits by itself after 5 minutes
/// without a command, so its recognizer memory (≈2.6 GB on the N150) is not held by the IME process.
///
/// A reply is routed only to the inbox that owns that id and only while the id is a stopped
/// request; cancel (reset, secure entry, focus change, disable, core freed) drops the route, so a
/// late transcript is discarded instead of being typed into whatever app has focus now.
struct VoiceProc {
    child: Child,
    stdin: Option<ChildStdin>,
    epoch: u64,
}

#[derive(Clone)]
struct Route {
    inbox: Weak<Inbox>,
    stopped: bool,
    epoch: u64,
}

#[derive(Default)]
struct VoiceState {
    proc_: Option<VoiceProc>,
    next_id: u64,
    epoch: u64,
    routes: HashMap<u64, Route>,
    threads: Vec<JoinHandle<()>>,
    closed: bool,
}

pub struct VoiceHelper {
    exe: PathBuf,
    st: Arc<Mutex<VoiceState>>,
    wake: Arc<Wake>,
}

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

/// Time the helper gets to exit after its stdin closes. It must cover the helper's own recorder
/// escalation (voice.py END_SECONDS = 2.5 s: SIGINT, SIGTERM, SIGKILL), so an EOF cancel is never
/// cut short. A helper killed earlier still takes its recorder along (PR_SET_PDEATHSIG = SIGKILL).
const HELPER_EXIT_GRACE: Duration = Duration::from_millis(3000);
const HELPER_TERM_GRACE: Duration = Duration::from_millis(1000);
/// Upper bound of one reap(), used by Service shutdown.
const REAP_MAX: Duration = Duration::from_millis(4500);

/// The only place a helper child ends: close stdin (the helper cancels its recorder and exits),
/// then SIGTERM, then SIGKILL, and always wait() so no zombie is left. Runs off the UI thread.
fn reap(mut p: VoiceProc) {
    p.stdin = None;
    let pid = p.child.id() as i32;
    for (grace, sig) in [(HELPER_EXIT_GRACE, Some(15)), (HELPER_TERM_GRACE, None)] {
        let t0 = Instant::now();
        while t0.elapsed() < grace {
            if matches!(p.child.try_wait(), Ok(Some(_))) {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        match sig {
            // SAFETY: pid is our own unreaped child, so it cannot have been recycled.
            Some(sig) => unsafe {
                kill(pid, sig);
            },
            None => {
                let _ = p.child.kill();
            }
        }
    }
    let _ = p.child.wait();
}

fn post(wake: &Wake, r: &Route, ev: Event) {
    if let Some(inbox) = r.inbox.upgrade() {
        lock(&inbox.q).push_back(ev);
        wake.ping();
    }
}

impl VoiceHelper {
    fn new(exe: PathBuf, wake: Arc<Wake>) -> VoiceHelper {
        VoiceHelper { exe, st: Arc::default(), wake }
    }

    fn write(st: &mut VoiceState, cmd: &str, id: u64) -> bool {
        let line = format!("{{\"cmd\":\"{cmd}\",\"id\":{id}}}\n");
        let ok = st.proc_.as_mut().and_then(|p| p.stdin.as_mut()).map(|s| s.write_all(line.as_bytes()).and_then(|_| s.flush()).is_ok());
        ok == Some(true)
    }

    fn retire(st: &mut VoiceState) {
        if let Some(p) = st.proc_.take() {
            if let Ok(h) = std::thread::Builder::new().name("taipo-voice-reap".into()).spawn(move || reap(p)) {
                st.threads.push(h);
            }
        }
        st.threads.retain(|h| !h.is_finished());
    }

    /// New recording for `inbox`. None when the helper cannot be started.
    fn start(&self, inbox: &Arc<Inbox>) -> Option<u64> {
        let mut st = lock(&self.st);
        if st.closed {
            return None;
        }
        let alive = matches!(st.proc_.as_mut().map(|p| p.child.try_wait()), Some(Ok(None)));
        if !alive {
            Self::retire(&mut st);
            self.spawn(&mut st)?;
        }
        st.next_id += 1;
        let id = st.next_id;
        let epoch = st.epoch;
        st.routes.insert(id, Route { inbox: Arc::downgrade(inbox), stopped: false, epoch });
        if Self::write(&mut st, "start", id) {
            Some(id)
        } else {
            st.routes.remove(&id);
            Self::retire(&mut st);
            None
        }
    }

    /// Stop request `id`; false when the helper is gone (the caller shows nothing more).
    fn stop(&self, id: u64) -> bool {
        let mut st = lock(&self.st);
        match st.routes.get_mut(&id) {
            Some(r) if !r.stopped => r.stopped = true,
            _ => return false,
        }
        if Self::write(&mut st, "stop", id) {
            true
        } else {
            st.routes.remove(&id);
            false
        }
    }

    /// Drop request `id`: no reply for it is delivered any more.
    fn cancel(&self, id: u64) {
        let mut st = lock(&self.st);
        if st.routes.remove(&id).is_some() {
            Self::write(&mut st, "cancel", id);
        }
    }

    fn spawn(&self, st: &mut VoiceState) -> Option<()> {
        let mut c = Command::new(&self.exe)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .map_err(|e| eprintln!("taipo: voice helper: {e}"))
            .ok()?;
        let stdin = c.stdin.take();
        let out = c.stdout.take();
        st.epoch += 1;
        let epoch = st.epoch;
        st.proc_ = Some(VoiceProc { child: c, stdin, epoch });
        let Some(out) = out else {
            Self::retire(st);
            return None;
        };
        let shared = self.st.clone();
        let wake = self.wake.clone();
        let h = std::thread::Builder::new()
            .name("taipo-voice-rx".into())
            .spawn(move || {
                for line in BufReader::new(out).lines().map_while(Result::ok) {
                    let Ok(v) = serde_json::from_str::<serde_json::Value>(&line) else { continue };
                    let Some(id) = v.get("id").and_then(|x| x.as_u64()) else { continue };
                    let mut st = lock(&shared);
                    let Some(r) = st.routes.get(&id).cloned() else { continue }; // cancelled or unknown
                    if r.epoch != epoch {
                        continue;
                    }
                    if let Some(t) = v.get("text").and_then(|t| t.as_str()) {
                        if r.stopped {
                            st.routes.remove(&id);
                            post(&wake, &r, Event::VoiceText { id, text: t.to_string() });
                        }
                    } else if let Some(e) = v.get("error").and_then(|t| t.as_str()) {
                        st.routes.remove(&id);
                        post(&wake, &r, Event::VoiceFailed { id, busy: e == "busy" });
                    }
                }
                // Helper gone (crash, OOM, idle exit): every request of this process ends now, so the
                // aux line never stays at "辨識中…", and the child is reaped.
                let mut st = lock(&shared);
                let ids: Vec<u64> = st.routes.iter().filter(|(_, r)| r.epoch == epoch).map(|(k, _)| *k).collect();
                for id in ids {
                    if let Some(r) = st.routes.remove(&id) {
                        let ev = if r.stopped { Event::VoiceText { id, text: String::new() } } else { Event::VoiceFailed { id, busy: false } };
                        post(&wake, &r, ev);
                    }
                }
                if st.proc_.as_ref().map(|p| p.epoch) == Some(epoch) {
                    Self::retire(&mut st);
                }
            })
            .ok();
        match h {
            Some(h) => st.threads.push(h),
            None => Self::retire(st),
        }
        Some(())
    }

    /// Voice turned off in settings: end the helper (it cancels any recording) and reap it.
    fn stop_process(&self) {
        let mut st = lock(&self.st);
        st.routes.clear();
        Self::retire(&mut st);
    }

    /// Service shutdown: no new helper, end the current one, then join the reader and reaper threads.
    fn shutdown(&self) {
        let threads = {
            let mut st = lock(&self.st);
            st.closed = true;
            st.routes.clear();
            Self::retire(&mut st);
            std::mem::take(&mut st.threads)
        };
        // Reapers end within HELPER_EXIT_GRACE + HELPER_TERM_GRACE; a reader ends when the helper's
        // stdout closes. A grandchild that kept stdout open must not hang the IME, so give up
        // waiting after REAP_MAX and detach the rest.
        let deadline = Instant::now() + REAP_MAX;
        let mut threads = threads;
        loop {
            threads.extend(std::mem::take(&mut lock(&self.st).threads)); // reapers queued by a reader
            let (done, rest): (Vec<_>, Vec<_>) = threads.into_iter().partition(|h| h.is_finished());
            for h in done {
                let _ = h.join();
            }
            threads = rest;
            if threads.is_empty() || Instant::now() >= deadline {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

fn which(cmd: &str) -> bool {
    std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).any(|d| d.join(cmd).is_file()))
        .unwrap_or(false)
}

// ---------------------------------------------------------------- service
pub struct Inner {
    pub root: PathBuf,
    wake: Arc<Wake>,
    stop: AtomicBool,
    joins: Mutex<Vec<JoinHandle<()>>>,
    worker: Worker,
    timers: Mutex<TimerState>,
    timer_cv: Condvar,
    next_id: AtomicU64,
    pub cfg: Mutex<Config>,
    watcher: Mutex<Watcher>,
    variant: Mutex<Option<String>>,
    pub userdict: SharedDict,
    pub homophones: Arc<Homophones>,
    voice: VoiceHelper,
    threads: usize,
}

#[derive(Clone)]
pub struct Service {
    pub inner: Arc<Inner>,
}

impl Service {
    /// `root`: install root (bin/, data/, models/). `threads`: Key2Text threads (0 = auto).
    pub fn new(root: &Path, threads: usize) -> std::io::Result<Service> {
        let watcher = Watcher::new(paths::config_file());
        let cfg = Config::load(&watcher.path);
        let homophones = Arc::new(paths::lexicon(root).map(|p| Homophones::load(&p)).unwrap_or_default());
        let threads = if threads == 0 {
            std::thread::available_parallelism().map(|n| n.get().clamp(1, 3)).unwrap_or(2)
        } else {
            threads
        };
        let wake = Arc::new(Wake::new()?);
        let inner = Arc::new(Inner {
            root: root.to_path_buf(),
            wake: wake.clone(),
            stop: AtomicBool::new(false),
            joins: Mutex::default(),
            worker: Worker { slot: Mutex::new(Slot::default()), cv: Condvar::new(), has_pending: AtomicBool::new(false), model: Mutex::new(None) },
            timers: Mutex::new(TimerState::default()),
            timer_cv: Condvar::new(),
            next_id: AtomicU64::new(1),
            cfg: Mutex::new(cfg),
            watcher: Mutex::new(watcher),
            variant: Mutex::new(None),
            userdict: Arc::new(Mutex::new(UserDict::open(paths::user_dict_file()))),
            homophones,
            voice: VoiceHelper::new(root.join("bin").join("taipo-voice-helper"), wake),
            threads,
        });
        let i1 = inner.clone();
        let h1 = std::thread::Builder::new().name("taipo-k2t".into()).spawn(move || worker_loop(i1))?;
        let i2 = inner.clone();
        let h2 = std::thread::Builder::new().name("taipo-timers".into()).stack_size(128 * 1024).spawn(move || timer_loop(i2))?;
        lock(&inner.joins).extend([h1, h2]);
        let s = Service { inner };
        s.refresh();
        Ok(s)
    }

    pub fn fd(&self) -> i32 {
        self.inner.wake.rx.as_raw_fd()
    }

    pub fn drain(&self) {
        self.inner.wake.drain();
    }

    /// Focus-in: re-read config.json if it changed, reload the model when `variant` changed, and pick
    /// up an external dictionary reset (taipo-settings). Returns the current config.
    pub fn refresh(&self) -> Config {
        let inn = &self.inner;
        if let Some(c) = lock(&inn.watcher).poll() {
            *lock(&inn.cfg) = c;
        }
        let cfg = lock(&inn.cfg).clone();
        let mut v = lock(&inn.variant);
        if v.as_deref() != Some(cfg.variant.as_str()) {
            *v = Some(cfg.variant.clone());
            let m = match paths::k2t_pack(&inn.root, &cfg.variant) {
                Some(p) => match Model::open(&p, inn.threads, "mac") {
                    Ok(m) => {
                        eprintln!("taipo: typing model {}", p.display());
                        let _ = m.convert("su3cl3", &|| false); // warm-up: page in the weights
                        Some(Arc::new(m))
                    }
                    Err(e) => {
                        eprintln!("taipo: Key2Text unavailable ({e}); raw keys only");
                        None
                    }
                },
                None => {
                    eprintln!("taipo: Key2Text pack not found; raw keys only");
                    None
                }
            };
            *lock(&inn.worker.model) = m;
        }
        lock(&inn.userdict).maybe_reload();
        if !cfg.voice_enabled {
            inn.voice.stop_process();
        }
        cfg
    }

    /// Stop the worker and timer threads, end and reap the voice helper, and join every thread.
    /// Cores that outlive the service keep working without inference, timers or voice.
    pub fn shutdown(&self) {
        let inn = &self.inner;
        if inn.stop.swap(true, Ordering::SeqCst) {
            return;
        }
        {
            let _s = lock(&inn.worker.slot);
            inn.worker.has_pending.store(true, Ordering::SeqCst); // cancels a running beam
            inn.worker.cv.notify_all();
        }
        {
            let _t = lock(&inn.timers);
            inn.timer_cv.notify_all();
        }
        inn.voice.shutdown();
        let joins = std::mem::take(&mut *lock(&inn.joins));
        for h in joins {
            let _ = h.join();
        }
    }

    pub fn model_loaded(&self) -> bool {
        lock(&self.inner.worker.model).is_some()
    }

    pub fn live(&self) -> (Live, Arc<Inbox>) {
        let inbox = Arc::new(Inbox::default());
        (Live { inner: self.inner.clone(), inbox: inbox.clone() }, inbox)
    }

    pub fn voice(&self, inbox: Arc<Inbox>) -> LiveVoice {
        LiveVoice { inner: self.inner.clone(), inbox }
    }
}

/// Per-core `Backend`: requests carry the core's inbox so results come back to the right composer.
pub struct Live {
    inner: Arc<Inner>,
    inbox: Arc<Inbox>,
}

impl Backend for Live {
    fn request(&mut self, gen: u64, keys: &str, beam: usize) -> Option<Vec<String>> {
        let done: Done = Arc::default();
        self.inner.worker.submit(Job { gen, keys: keys.to_string(), beam, inbox: Some(self.inbox.clone()), done });
        None
    }

    fn convert_sync(&mut self, gen: u64, keys: &str, timeout_ms: u64) -> Option<String> {
        let w = &self.inner.worker;
        let t = Duration::from_millis(timeout_ms);
        let cur = lock(&w.slot).inflight.clone();
        let done = match cur {
            Some((g, k, d)) if g == gen && k == keys => d,
            _ => {
                let d: Done = Arc::default();
                w.submit(Job { gen, keys: keys.to_string(), beam: 1, inbox: None, done: d.clone() });
                d
            }
        };
        wait_done(&done, t).flatten().and_then(|r| r.into_iter().next())
    }

    fn schedule(&mut self, ms: u64, kind: TimerKind) -> u64 {
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        let mut st = lock(&self.inner.timers);
        st.heap.push(std::cmp::Reverse((Instant::now() + Duration::from_millis(ms), id)));
        st.live.insert(id, (kind, self.inbox.clone()));
        self.inner.timer_cv.notify_one();
        id
    }

    fn cancel(&mut self, id: u64) {
        lock(&self.inner.timers).live.remove(&id);
    }
}

pub struct LiveVoice {
    inner: Arc<Inner>,
    inbox: Arc<Inbox>,
}

impl Voice for LiveVoice {
    fn available(&mut self) -> bool {
        self.inner.voice.exe.is_file()
            && paths::voice_model_dir().join(".verified").is_file()
            && (which("pw-record") || which("parecord"))
    }
    fn start(&mut self) -> VoiceStart {
        // Read config.json itself right before starting: voice may have been turned off in settings
        // after the hold was armed, without any focus change. Not the watcher's (mtime, size)
        // cache: a same-size rewrite within the mtime granularity would look unchanged.
        let enabled = {
            let inn = &self.inner;
            let path = lock(&inn.watcher).path.clone();
            let fresh = Config::load(&path);
            let on = fresh.voice_enabled;
            *lock(&inn.cfg) = fresh;
            on
        };
        if !enabled || self.inner.stop.load(Ordering::SeqCst) {
            return VoiceStart::Disabled;
        }
        match self.inner.voice.start(&self.inbox) {
            Some(id) => VoiceStart::Started(id),
            None => VoiceStart::Unavailable,
        }
    }
    fn stop(&mut self, id: u64) -> Option<String> {
        if self.inner.voice.stop(id) {
            None // the text arrives as Event::VoiceText
        } else {
            Some(String::new())
        }
    }
    fn cancel(&mut self, id: u64) {
        self.inner.voice.cancel(id);
    }
}
