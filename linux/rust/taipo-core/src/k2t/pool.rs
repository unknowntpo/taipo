//! Tiny persistent pool for row-parallel matmuls. Workers spin briefly between jobs (one decode
//! issues ~50 matmuls back to back) and park on a Condvar when idle, so an idle IME costs 0 CPU.

use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::*};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

type Job = dyn Fn(usize, usize) + Sync;

struct Shared {
    epoch: AtomicU64,
    job: UnsafeCell<(*const Job, usize, usize)>, // (fn, n, parts)
    remaining: AtomicUsize,
    /// A worker's span panicked in the current job: `run` re-raises it on the caller.
    panicked: AtomicBool,
    sleepers: AtomicUsize,
    stop: AtomicBool,
    m: Mutex<()>,
    cv: Condvar,
}

unsafe impl Sync for Shared {}
unsafe impl Send for Shared {}

pub struct Pool {
    threads: usize,
    /// One parallel job at a time (the shared job slot holds one).
    gate: Mutex<()>,
    sh: Arc<Shared>,
    handles: Vec<JoinHandle<()>>,
}

const MIN_ROWS_PER_PART: usize = 32;
const SPIN: Duration = Duration::from_micros(200);

fn span(n: usize, parts: usize, i: usize) -> (usize, usize) {
    (n * i / parts, n * (i + 1) / parts)
}

impl Pool {
    pub fn new(threads: usize) -> Pool {
        let threads = threads.clamp(1, 8);
        let noop: &Job = &|_, _| {};
        let sh = Arc::new(Shared {
            epoch: AtomicU64::new(0),
            job: UnsafeCell::new((noop as *const Job, 0, 1)),
            remaining: AtomicUsize::new(0),
            panicked: AtomicBool::new(false),
            sleepers: AtomicUsize::new(0),
            stop: AtomicBool::new(false),
            m: Mutex::new(()),
            cv: Condvar::new(),
        });
        let handles = (1..threads)
            .map(|idx| {
                let sh = sh.clone();
                std::thread::Builder::new()
                    .name(format!("taipo-k2t-{idx}"))
                    .stack_size(256 * 1024)
                    .spawn(move || worker(sh, idx))
                    .expect("spawn k2t worker")
            })
            .collect();
        Pool { threads, gate: Mutex::new(()), sh, handles }
    }

    pub fn threads(&self) -> usize {
        self.threads
    }

    /// Calls `f(start, end)` over disjoint spans covering 0..n, using up to `threads` threads.
    pub fn run<'a>(&self, n: usize, f: &'a (dyn Fn(usize, usize) + Sync + 'a)) {
        // All workers join every parallel job, so none can lag an epoch behind and see a stale job.
        let parts = if n >= self.threads * MIN_ROWS_PER_PART { self.threads } else { 1 };
        if parts == 1 {
            f(0, n);
            return;
        }
        let _gate = self.gate.lock().unwrap_or_else(|e| e.into_inner());
        let sh = &*self.sh;
        sh.panicked.store(false, SeqCst);
        // SAFETY: workers read `job` only after observing the new epoch, and `run` does not return
        // or unwind (so `f` stays alive) until every worker has decremented `remaining`: `Wait`
        // below spins in its Drop, which also runs when the caller's own span panics.
        unsafe { *sh.job.get() = (std::mem::transmute::<&'a (dyn Fn(usize, usize) + Sync + 'a), &'static Job>(f) as *const Job, n, parts) };
        sh.remaining.store(parts - 1, SeqCst);
        sh.epoch.fetch_add(1, SeqCst);
        if sh.sleepers.load(SeqCst) > 0 {
            let _g = sh.m.lock().unwrap_or_else(|e| e.into_inner());
            sh.cv.notify_all();
        }
        struct Wait<'s>(&'s Shared);
        impl Drop for Wait<'_> {
            fn drop(&mut self) {
                while self.0.remaining.load(Acquire) != 0 {
                    std::hint::spin_loop();
                }
            }
        }
        let wait = Wait(sh);
        let (a, b) = span(n, parts, 0);
        f(a, b);
        drop(wait);
        if sh.panicked.load(SeqCst) {
            panic!("k2t pool: a worker span panicked");
        }
    }
}

fn worker(sh: Arc<Shared>, idx: usize) {
    let mut seen = 0u64;
    loop {
        let t0 = Instant::now();
        let mut spins = 0u32;
        loop {
            if sh.stop.load(Relaxed) {
                return;
            }
            let e = sh.epoch.load(SeqCst);
            if e != seen {
                seen = e;
                break;
            }
            spins += 1;
            if spins % 64 == 0 && t0.elapsed() > SPIN {
                let mut g = sh.m.lock().unwrap_or_else(|e| e.into_inner());
                sh.sleepers.fetch_add(1, SeqCst);
                while sh.epoch.load(SeqCst) == seen && !sh.stop.load(SeqCst) {
                    g = sh.cv.wait(g).unwrap_or_else(|e| e.into_inner());
                }
                sh.sleepers.fetch_sub(1, SeqCst);
                drop(g);
                continue;
            }
            std::hint::spin_loop();
        }
        let (f, n, parts) = unsafe { *sh.job.get() };
        let (a, b) = span(n, parts, idx);
        // A panicking span must still count as done, or `run` would wait forever and the worker
        // thread would be gone; the caller re-raises it.
        if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| unsafe { (*f)(a, b) })).is_err() {
            sh.panicked.store(true, SeqCst);
        }
        sh.remaining.fetch_sub(1, Release);
    }
}

impl Drop for Pool {
    fn drop(&mut self) {
        self.sh.stop.store(true, SeqCst);
        {
            let _g = self.sh.m.lock().unwrap_or_else(|e| e.into_inner());
            self.sh.cv.notify_all();
        }
        for h in self.handles.drain(..) {
            let _ = h.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    #[test]
    fn covers_every_row_once() {
        let p = Pool::new(3);
        for n in [1usize, 31, 64, 97, 1000, 12288] {
            let hits: Vec<AtomicUsize> = (0..n).map(|_| AtomicUsize::new(0)).collect();
            p.run(n, &|a, b| {
                for h in &hits[a..b] {
                    h.fetch_add(1, Relaxed);
                }
            });
            assert!(hits.iter().all(|h| h.load(Relaxed) == 1), "n={n}");
        }
        std::thread::sleep(Duration::from_millis(5)); // let workers park, then wake them again
        p.run(500, &|_, _| {});
    }

    /// Audit 7817da1 P2: a panic in any span neither hangs `run` nor kills the pool, and the
    /// caller's span unwinding waits for the workers before the closure is dropped.
    #[test]
    fn panicking_span_is_reraised_and_the_pool_survives() {
        let p = Pool::new(3);
        let quiet = std::panic::take_hook();
        std::panic::set_hook(Box::new(|_| {}));
        for bad_start in [0usize, 400, 800] {
            let done = AtomicUsize::new(0);
            let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                p.run(1200, &|a, b| {
                    if a == bad_start {
                        panic!("span {a}");
                    }
                    std::thread::sleep(Duration::from_millis(20));
                    done.fetch_add(b - a, Relaxed);
                })
            }));
            assert!(r.is_err(), "panic at {bad_start} re-raised");
            assert_eq!(done.load(Relaxed), 800, "the other two spans finished before run returned");
        }
        std::panic::set_hook(quiet);
        let hits: Vec<AtomicUsize> = (0..1200).map(|_| AtomicUsize::new(0)).collect();
        p.run(1200, &|a, b| {
            for h in &hits[a..b] {
                h.fetch_add(1, Relaxed);
            }
        });
        assert!(hits.iter().all(|h| h.load(Relaxed) == 1), "all workers still alive");
    }
}
