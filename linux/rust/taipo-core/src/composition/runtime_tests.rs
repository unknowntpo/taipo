//! `CompositionRuntime` with a clock of plain numbers and a backend that answers only when the test says so.
//! No test sleeps. `HANG` only turns a deadlock into a failure.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::time::Duration;

use super::*;
use crate::composition::{k2t_backend, Lexicon, NoMemory, Settings};

const HANG: Duration = Duration::from_secs(10);
const DRAFT: &str = "ji3cl3";
/// The test clock panics at this time.
const BROKEN: u64 = u64::MAX;

/// Reports each `decode` and `cancel`. It ignores the cancel, unless `on_cancel` ends the blocked `decode`.
struct Fake {
    started: Sender<u64>,
    cancelled: Sender<u64>,
    on_cancel: Option<Sender<Option<Answer>>>,
    /// `None` panics inside `decode`.
    answers: Mutex<Receiver<Option<Answer>>>,
}

impl InferenceBackend for Fake {
    fn decode(&self, request: &DecodeRequest) -> Answer {
        let _ = self.started.send(request.id);
        let answer = self.answers.lock().unwrap().recv_timeout(HANG); // the lock ends here, before a panic
        match answer {
            Ok(answer) => answer.expect("synthetic backend panic"),
            Err(_) => Err(DecodeError::Unavailable),
        }
    }
}

impl CancelableBackend for Fake {
    fn cancel(&self, id: u64) {
        let _ = self.cancelled.send(id);
        if let Some(end) = &self.on_cancel {
            let _ = end.send(Some(Err(DecodeError::Unavailable)));
        }
    }
    fn for_new_core(self) -> Self {
        self
    }
}

/// `answer` is the first field: when a test ends, the blocked `decode` ends before `rt` joins its thread.
struct Rig {
    answer: Sender<Option<Answer>>,
    rt: CompositionRuntime,
    /// What the decode thread reads as the time an answer is ready.
    clock: Arc<AtomicU64>,
    started: Receiver<u64>,
    cancelled: Receiver<u64>,
    wakes: Receiver<()>,
}

fn core(segment_prefix: bool) -> CompositionCore {
    let lex = Lexicon::parse_zh("ji3\t我\t900\nji3\t握\t100\ncl3\t好\t900\ncl3\t號\t100\n");
    CompositionCore::new(Settings { segment_prefix, learning: false }, Arc::new(lex), Box::new(NoMemory))
}

fn no_clock() -> ClockFn {
    Arc::new(|| 0)
}

fn rig(segment_prefix: bool) -> Rig {
    rig_with(segment_prefix, false, || {})
}

/// `obeys`: a cancel ends the blocked `decode`. `after_wake` runs at the end of `on_wake`.
fn rig_with(segment_prefix: bool, obeys: bool, after_wake: impl Fn() + Send + Sync + 'static) -> Rig {
    let ((started_tx, started), (cancelled_tx, cancelled)) = (channel(), channel());
    let ((answer, answers), (wake, wakes)) = (channel(), channel());
    let on_cancel = obeys.then(|| answer.clone());
    let fake = Fake { started: started_tx, cancelled: cancelled_tx, on_cancel, answers: Mutex::new(answers) };
    let on_wake: WakeFn = Arc::new(move || {
        let _ = wake.send(());
        after_wake();
    });
    let clock = Arc::new(AtomicU64::new(0));
    let time = clock.clone();
    let read: ClockFn = Arc::new(move || {
        let now = time.load(Ordering::SeqCst);
        assert_ne!(now, BROKEN, "synthetic clock panic");
        now
    });
    let rt = CompositionRuntime::new(core(segment_prefix), fake, read, Some(on_wake)).unwrap();
    Rig { answer, rt, clock, started, cancelled, wakes }
}

fn typ(rt: &mut CompositionRuntime, keys: &str, now: u64) -> Step {
    keys.chars().map(|ch| rt.handle(InputEvent::Key { ch, touch: None }, now)).last().unwrap()
}

impl Rig {
    /// Types `keys` at `now` and lets the pause pass; returns the id of the request that now blocks the backend.
    fn blocked(&mut self, keys: &str, now: u64) -> u64 {
        typ(&mut self.rt, keys, now);
        self.rt.poll(now + PAUSE_MS).expect("the pause is due");
        let id = self.rt.core().pending_id().expect("a pause decode");
        assert_eq!(self.started.recv_timeout(HANG), Ok(id));
        id
    }

    fn reply(&self, text: &str) {
        self.answer.send(Some(Ok(vec![ReplyRow::plain(text)]))).unwrap();
    }

    /// The answer is ready at `at`, and `on_wake` has been called for it.
    fn ready(&self, text: &str, at: u64) {
        self.clock.store(at, Ordering::SeqCst);
        self.reply(text);
        self.woken();
    }

    fn cancels(&self) -> Vec<u64> {
        self.cancelled.try_iter().collect()
    }

    fn woken(&self) {
        self.wakes.recv_timeout(HANG).expect("on_wake");
    }
}

#[test]
fn the_pause_fires_after_150_ms_and_a_key_restarts_it() {
    let mut r = rig(false);
    assert_eq!((r.rt.next_deadline(), r.rt.poll(9_999)), (None, None), "no draft, no timer");
    typ(&mut r.rt, "ji3", 1_000);
    assert_eq!(r.rt.next_deadline(), Some(1_150));
    typ(&mut r.rt, "c", 1_100);
    assert_eq!(r.rt.next_deadline(), Some(1_250), "the new key restarts the pause");
    assert_eq!(r.rt.poll(1_249), None);
    assert_eq!(r.rt.core().pending_id(), None);
    assert!(r.rt.poll(1_250).unwrap().effects.is_empty(), "the runtime does the Decode itself");
    assert_eq!(r.started.recv_timeout(HANG), Ok(1));
    assert_eq!(r.rt.next_deadline(), Some(1_250 + 3_000));

    r.rt.handle(InputEvent::Backspace, 2_000);
    assert_eq!(r.rt.next_deadline(), Some(2_150), "a deleted key is a change too");
    r.rt.handle(InputEvent::Cancel, 2_010);
    assert_eq!(r.rt.next_deadline(), None);

    typ(&mut r.rt, "333", 3_000);
    assert!(r.rt.poll(3_150).is_some(), "protected digits: a pause without a decode");
    assert_eq!((r.rt.next_deadline(), r.rt.poll(9_999)), (None, None), "a pause fires once");
}

#[test]
fn an_answer_may_take_3_000_ms() {
    let mut r = rig(false);
    let id = r.blocked(DRAFT, 0);
    assert_eq!(r.rt.poll(3_149), None);
    assert_eq!((r.rt.core().pending_id(), r.cancels()), (Some(id), vec![]));
    assert_eq!(r.rt.poll(3_150).unwrap().display.preedit, DRAFT);
    assert_eq!((r.rt.core().pending_id(), r.cancels()), (None, vec![id]), "the model stops too");
    assert_eq!(r.rt.next_deadline(), None, "no retry without a new key");
}

#[test]
fn a_confirm_waits_250_ms_and_then_sends_the_screen() {
    let mut r = rig(false);
    let pause = r.blocked(DRAFT, 0);
    let step = r.rt.handle(InputEvent::Confirm, 1_000);
    assert_eq!((step.effects, r.cancels()), (vec![], vec![pause]));
    let commit = r.rt.core().pending_id().unwrap();
    assert!(r.rt.confirm_pending());
    assert_eq!(r.rt.next_deadline(), Some(1_250));
    assert_eq!(r.rt.poll(1_249), None);

    let step = r.rt.poll(1_250).unwrap();
    let token = step.display.send_wait.unwrap().token;
    assert_eq!(step.effects, vec![Effect::SendReady { token, kind: SendKind::Confirm }]);
    assert_eq!(r.cancels(), vec![commit]);
    assert!(r.rt.confirm_pending());
    assert_eq!((r.rt.next_deadline(), r.rt.poll(9_999)), (None, None), "no timer may end the send wait");
    assert_eq!(r.rt.handle(InputEvent::SendPicked { token }, 1_260).effects, vec![Effect::Commit(DRAFT.into())]);
    assert!(!r.rt.confirm_pending());

    typ(&mut r.rt, DRAFT, 2_000);
    r.rt.handle(InputEvent::Confirm, 2_010);
    assert_eq!(typ(&mut r.rt, "j", 2_020).display.preedit, "ji3cl3j");
    assert_eq!((r.rt.confirm_pending(), r.rt.next_deadline()), (false, Some(2_170)), "a key ends the send");
}

/// The model hangs in request 1 for the whole test, and no call waits for it.
#[test]
fn keys_do_not_wait_for_the_model() {
    let mut r = rig(false);
    let old = r.blocked("ji3", 0);
    assert_eq!(typ(&mut r.rt, "c", 200).display.preedit, "ji3c");
    assert_eq!(r.cancels(), vec![old], "the key cancels at once");

    r.rt.poll(350).unwrap();
    let queued = r.rt.core().pending_id().unwrap();
    assert_eq!(r.rt.shared.lock().job.as_ref().map(|j| j.id), Some(queued));
    typ(&mut r.rt, "l", 400);
    assert_eq!(r.cancels(), vec![queued]);
    assert!(r.rt.shared.lock().job.is_none(), "a cancelled request never starts");

    r.rt.poll(550).unwrap();
    let last = r.rt.core().pending_id().unwrap();
    r.reply("我");
    assert_eq!(r.started.recv_timeout(HANG), Ok(last), "the thread goes on with the newest request");
}

#[test]
fn a_late_answer_never_touches_the_new_draft() {
    let mut r = rig(false);
    // The answer comes after the cancel.
    r.blocked("ji3", 0);
    typ(&mut r.rt, "cl3", 200);
    r.reply("握");
    r.rt.poll(350).unwrap();
    let id = r.rt.core().pending_id().unwrap();
    assert_eq!(r.started.recv_timeout(HANG), Ok(id), "the old answer has been handled");
    assert_eq!((r.wakes.try_recv().is_err(), r.rt.poll(351)), (true, None));
    assert_eq!(r.rt.core().display().preedit, DRAFT);
    r.reply("我好");
    r.woken();
    assert_eq!(r.rt.poll(360).unwrap().display.preedit, "我好");
    assert_eq!(r.rt.next_deadline(), None);

    // The answer waits in the slot when the next key comes.
    r.blocked("ji3", 5_000);
    r.reply("我好握");
    r.woken();
    typ(&mut r.rt, "c", 5_200);
    assert_eq!(r.rt.poll(5_201), None);
    assert_eq!(r.rt.core().display().preedit, "我好ji3c");
}

/// The deadline is about when the answer was ready, not about when the shell came to `poll` (Spec 078 A9). An answer
/// of the shell is ready when it comes.
#[test]
fn an_answer_counts_when_it_was_ready_before_its_deadline() {
    let answer = |r: &mut Rig, id: u64, by_shell: bool, ready: u64, poll: u64| {
        if by_shell {
            return r.rt.handle(InputEvent::DecodeReply { id, rows: vec![ReplyRow::plain("我好")] }, ready);
        }
        r.ready("我好", ready);
        r.rt.poll(poll).unwrap()
    };
    let cases = |times: [(u64, &'static str); 3]| times.into_iter().flat_map(|(at, s)| [(false, at, s), (true, at, s)]);
    for (by_shell, ready, shown) in cases([(249, "我好"), (250, DRAFT), (285, DRAFT)]) {
        let mut r = rig(false);
        typ(&mut r.rt, DRAFT, 0);
        r.rt.handle(InputEvent::Confirm, 0);
        let id = r.started.recv_timeout(HANG).unwrap();
        let step = answer(&mut r, id, by_shell, ready, 285);
        assert_eq!((step.display.preedit.as_str(), r.rt.confirm_pending()), (shown, true), "{by_shell} {ready}");
        assert_eq!(r.cancels(), if ready < 250 && !by_shell { vec![] } else { vec![id] });
        let token = step.display.send_wait.unwrap().token;
        let sent = r.rt.handle(InputEvent::SendPicked { token }, 290).effects;
        assert_eq!((sent, r.rt.poll(9_999)), (vec![Effect::Commit(shown.into())], None));
    }
    for (by_shell, ready, shown) in cases([(3_149, "我好"), (3_150, DRAFT), (3_185, DRAFT)]) {
        let mut r = rig(false);
        let id = r.blocked(DRAFT, 0);
        let step = answer(&mut r, id, by_shell, ready, 3_185);
        assert_eq!(step.display.preedit, shown, "{by_shell} {ready}");
        assert_eq!(r.cancels(), if ready < 3_150 && !by_shell { vec![] } else { vec![id] });
        assert_eq!((r.rt.next_deadline(), r.rt.poll(9_999)), (None, None));
    }
}

/// A `Pause` that comes too late from the shell must not replace the request or end the send.
#[test]
fn a_pause_from_the_shell_keeps_the_request_and_the_send() {
    let mut r = rig(false);
    typ(&mut r.rt, DRAFT, 0);
    r.rt.handle(InputEvent::Confirm, 0);
    let step = r.rt.handle(InputEvent::Pause, 200);
    assert_eq!((step.display.preedit.as_str(), step.effects), (DRAFT, vec![]));
    assert_eq!((r.rt.core().pending_id(), r.rt.next_deadline(), r.rt.confirm_pending()), (Some(1), Some(250), true));
    assert!(r.cancels().is_empty());
    let token = r.rt.poll(250).unwrap().display.send_wait.unwrap().token;
    assert!(r.rt.handle(InputEvent::Pause, 255).effects.is_empty());
    assert!(r.rt.confirm_pending(), "nor does it end the send check");
    assert_eq!(r.rt.handle(InputEvent::SendPicked { token }, 260).effects, vec![Effect::Commit(DRAFT.into())]);

    let mut r = rig(false);
    typ(&mut r.rt, DRAFT, 0);
    r.rt.handle(InputEvent::Pause, 100);
    assert_eq!((r.rt.core().pending_id(), r.rt.next_deadline()), (Some(1), Some(3_100)), "an early pause");
    r.rt.handle(InputEvent::Pause, 200);
    assert_eq!((r.rt.core().pending_id(), r.rt.next_deadline()), (Some(1), Some(3_100)));
    assert!(r.cancels().is_empty());
    r.ready("我好", 300);
    assert_eq!(r.rt.poll(300).unwrap().display.preedit, "我好");
}

/// The shell answers the request itself while the model still runs: the runtime gives that decode up at once.
#[test]
fn an_answer_from_the_shell_ends_the_decode() {
    let mut r = rig(false);
    let old = r.blocked("ji3", 0);
    let own = InputEvent::DecodeReply { id: old, rows: vec![ReplyRow::plain("握")] };
    assert_eq!(r.rt.handle(own, 160).display.preedit, "握");
    assert_eq!((r.cancels(), r.rt.next_deadline()), (vec![old], None));
    typ(&mut r.rt, "cl3", 200);
    r.reply("我");
    assert!(r.rt.poll(350).unwrap().effects.is_empty());
    let new = r.rt.core().pending_id().expect("this poll runs the pause, not the old answer");
    assert_eq!(r.started.recv_timeout(HANG), Ok(new));
    assert_eq!((r.wakes.try_recv().is_err(), r.cancels()), (true, vec![]));

    // The answer of the model is already in the slot.
    r.ready("我好", 400);
    r.rt.handle(InputEvent::DecodeFailed { id: new }, 410);
    assert_eq!((r.cancels(), r.rt.poll(9_999)), (vec![new], None));
    assert_eq!(r.rt.core().display().preedit, "握cl3");

    // This model stops only when it is told to.
    let mut r = rig_with(false, true, || {});
    let id = r.blocked(DRAFT, 0);
    r.rt.handle(InputEvent::DecodeReply { id, rows: vec![ReplyRow::plain("我好")] }, 160);
    drop(r.rt);
    assert_eq!(r.cancelled.try_iter().collect::<Vec<_>>(), [id]);
}

/// Keys whose request was cancelled still need an answer, also when no key follows (Spec 078 第 3 節
/// `SetSegmentPrefix(false)`: the next `Pause` decodes them again).
#[test]
fn a_cancelled_request_starts_the_pause_again() {
    let mut r = rig(true);
    r.blocked(DRAFT, 0);
    r.reply("我好");
    r.woken();
    let revision = r.rt.poll(200).unwrap().display.revision;
    r.rt.handle(InputEvent::TapSegment { revision, text: "我".into() }, 300);
    let lock = r.rt.core().pending_id().unwrap();
    assert_eq!(r.rt.next_deadline(), Some(3_300));
    r.rt.handle(InputEvent::SetLearning(false), 350);
    r.rt.handle(InputEvent::Pause, 360);
    assert_eq!((r.rt.core().pending_id(), r.rt.next_deadline()), (Some(lock), Some(3_300)), "both stay");
    r.rt.handle(InputEvent::SetSegmentPrefix(false), 400);
    assert_eq!((r.cancels(), r.rt.next_deadline()), (vec![lock], Some(550)));

    // A cancelled `CommitWait` goes to its send check, and no pause may end that wait.
    let mut r = rig(true);
    r.blocked(DRAFT, 0);
    r.reply("我好");
    r.woken();
    let revision = r.rt.poll(200).unwrap().display.revision;
    r.rt.handle(InputEvent::TapSegment { revision, text: "我".into() }, 300);
    typ(&mut r.rt, "ji3", 400);
    r.rt.handle(InputEvent::Confirm, 410);
    let step = r.rt.handle(InputEvent::SetSegmentPrefix(false), 420);
    assert!(matches!(step.effects[..], [Effect::SendReady { kind: SendKind::Confirm, .. }]));
    assert_eq!((r.rt.confirm_pending(), r.rt.next_deadline()), (true, None));

    // A pick that ends the draft stops the pause; when the shell rejects the send, the raw keys need it again.
    let mut r = rig(true);
    let revision = typ(&mut r.rt, DRAFT, 0).display.revision;
    let step = r.rt.handle(InputEvent::PickCharacter { revision, index: 1, text: "好".into() }, 100);
    let token = step.display.send_wait.unwrap().token;
    assert_eq!((r.rt.confirm_pending(), r.rt.next_deadline()), (false, None));
    r.rt.handle(InputEvent::SendRejected { token }, 110);
    assert_eq!(r.rt.next_deadline(), Some(260));
}

#[test]
fn a_failed_or_panicked_decode_keeps_the_keys_and_the_thread() {
    let mut r = rig(false);
    for (now, answer) in [(0, Some(Err(DecodeError::Unavailable))), (1_000, None)] {
        r.blocked("j", now);
        r.answer.send(answer).unwrap();
        r.woken();
        assert!(r.rt.poll(now + 200).unwrap().display.preedit.ends_with('j'));
        assert_eq!((r.rt.core().pending_id(), r.rt.next_deadline()), (None, None));
        assert!(r.cancels().is_empty(), "it is over; there is nothing to cancel");
    }
    r.rt.handle(InputEvent::Cancel, 1_900);
    r.blocked(DRAFT, 2_000);
    r.ready("我好", 2_200);
    assert_eq!(r.rt.poll(2_200).unwrap().display.preedit, "我好");
}

#[test]
fn a_panic_in_on_wake_keeps_the_answer_and_the_thread() {
    let first = AtomicBool::new(true);
    let mut r = rig_with(false, false, move || {
        assert!(!first.swap(false, Ordering::SeqCst), "synthetic on_wake panic");
    });
    for (now, keys, text) in [(0, "ji3", "我"), (1_000, "cl3", "我好")] {
        r.blocked(keys, now);
        r.ready(text, now + 200);
        assert_eq!(r.rt.poll(now + 200).unwrap().display.preedit, text);
    }
}

#[test]
fn a_panic_in_the_clock_is_a_late_answer() {
    let mut r = rig(false);
    let id = r.blocked(DRAFT, 0);
    r.ready("我好", BROKEN);
    assert_eq!(r.rt.poll(3_149), None);
    assert_eq!((r.rt.poll(3_150).unwrap().display.preedit.as_str(), r.cancels()), (DRAFT, vec![id]));
}

#[test]
fn deadlines_stop_at_the_end_of_the_clock() {
    let mut r = rig(false);
    typ(&mut r.rt, DRAFT, u64::MAX - 100);
    assert_eq!((r.rt.next_deadline(), r.rt.poll(u64::MAX - 1)), (Some(u64::MAX), None));
    r.rt.poll(u64::MAX).unwrap();
    assert_eq!((r.rt.core().pending_id(), r.rt.next_deadline()), (Some(1), Some(u64::MAX)));
    r.rt.handle(InputEvent::Confirm, u64::MAX - 100);
    assert_eq!((r.rt.core().pending_id(), r.rt.next_deadline()), (Some(2), Some(u64::MAX)));
}

/// The usual shell keeps the runtime in one lock and may use it inside `on_wake`.
#[test]
fn on_wake_may_use_and_drop_the_runtime() {
    let shell = Arc::new(Mutex::new(None::<CompositionRuntime>));
    let ((seen_tx, seen), inner) = (channel(), Arc::downgrade(&shell));
    let on_wake: WakeFn = Arc::new(move || {
        let shell = inner.upgrade().unwrap();
        let mut owner = shell.lock().unwrap();
        let rt = owner.as_mut().unwrap();
        let shown = rt.poll(200).unwrap().display.preedit;
        let _ = seen_tx.send((shown, rt.next_deadline()));
        *owner = None; // on the decode thread: `Drop` must not join it
        let _ = seen_tx.send(("dropped".into(), None));
    });
    let rt = CompositionRuntime::new(core(false), k2t_backend::tests::backend(), no_clock(), Some(on_wake)).unwrap();
    {
        let mut owner = shell.lock().unwrap();
        let rt = owner.insert(rt);
        typ(rt, DRAFT, 0);
        rt.poll(150).unwrap();
    }
    assert_eq!(seen.recv_timeout(HANG), Ok(("我好".into(), None)));
    assert_eq!(seen.recv_timeout(HANG), Ok(("dropped".into(), None)));
    assert_eq!(seen.recv_timeout(HANG), Err(RecvTimeoutError::Disconnected), "the thread ended");
}

#[test]
fn drop_cancels_the_request_and_joins_the_thread() {
    let mut r = rig(false);
    let id = r.blocked(DRAFT, 0);
    let Rig { answer, rt, cancelled, wakes, .. } = r;
    let (dropped_tx, dropped) = channel();
    let dropper = thread::spawn(move || {
        drop(rt);
        dropped_tx.send(()).unwrap();
    });
    assert_eq!(cancelled.recv_timeout(HANG), Ok(id));
    assert_eq!(dropped.recv_timeout(Duration::from_millis(50)), Err(RecvTimeoutError::Timeout), "still in decode");
    answer.send(Some(Ok(vec![ReplyRow::plain("我好")]))).unwrap();
    assert_eq!(dropped.recv_timeout(HANG), Ok(()));
    assert_eq!(wakes.recv(), Err(std::sync::mpsc::RecvError), "no wake, and the thread has freed `on_wake`");
    dropper.join().unwrap();

    // `Drop` goes by the work of the decode thread, also when the core has forgotten the request.
    let mut r = rig_with(false, true, || {});
    let id = r.blocked(DRAFT, 0);
    r.rt.core = core(false);
    drop(r.rt);
    assert_eq!(r.cancelled.try_iter().collect::<Vec<_>>(), [id]);
}

/// Keys → 150 ms → `k2t` on the decode thread → `on_wake` → `poll` → send, for `Pause` and `CommitWait`. Two runtimes
/// share the weights of one synthetic TPK1 pack; the cancels of the first do not reach the second.
#[test]
fn k2t_end_to_end_with_shared_weights() {
    let model = k2t_backend::tests::backend();
    let runtime = || {
        let (wake, wakes) = channel();
        let on_wake: WakeFn = Arc::new(move || _ = wake.send(()));
        (CompositionRuntime::new(core(false), model.clone(), no_clock(), Some(on_wake)).unwrap(), wakes)
    };
    let (mut first, _wakes) = runtime();
    for now in [0, 1_000, 2_000] {
        typ(&mut first, "ji3", now);
        first.poll(now + 150).unwrap();
        first.handle(InputEvent::Cancel, now + 160);
    }

    let (mut rt, wakes) = runtime();
    typ(&mut rt, DRAFT, 0);
    assert_eq!(rt.poll(149), None);
    assert_eq!(rt.poll(150).unwrap().display.preedit, DRAFT);
    wakes.recv_timeout(HANG).unwrap();
    let display = rt.poll(160).unwrap().display;
    let rows: Vec<&str> = display.candidates.iter().map(|c| c.text.as_str()).collect();
    assert_eq!((display.preedit.as_str(), &rows[..4]), ("我好", &["我好", "我號", "握好", "握號"][..]));
    assert_eq!(rt.handle(InputEvent::Confirm, 500).effects, vec![Effect::Commit("我好".into())]);

    typ(&mut rt, DRAFT, 1_000);
    assert!(rt.handle(InputEvent::Confirm, 1_010).effects.is_empty());
    wakes.recv_timeout(HANG).unwrap();
    let token = rt.poll(1_020).unwrap().display.send_wait.unwrap().token;
    assert_eq!(rt.handle(InputEvent::SendPicked { token }, 1_021).effects, vec![Effect::Commit("我好".into())]);
    assert_eq!(rt.next_deadline(), None);
}

/// Item 232: a draft with a phone number asks for the keys on each side of it. Both answers share the 250 ms of the
/// `Confirm`, and no call waits: what has no answer in time is sent as typed.
#[test]
fn the_parts_around_a_number_share_one_deadline() {
    let mut r = rig(false);
    typ(&mut r.rt, "ji30912345678cl3", 1_000);
    r.rt.handle(InputEvent::Confirm, 1_010);
    assert_eq!((r.started.recv_timeout(HANG), r.rt.next_deadline()), (Ok(1), Some(1_010 + COMMIT_WAIT_MS)));
    r.clock.store(1_200, Ordering::SeqCst);
    r.reply("我");
    r.wakes.recv_timeout(HANG).unwrap();
    let step = r.rt.poll(1_200).expect("the first answer");
    assert!(step.effects.is_empty() && step.display.preedit == "ji30912345678cl3", "{step:?}");
    assert_eq!((r.started.recv_timeout(HANG), r.rt.next_deadline()), (Ok(2), Some(1_010 + COMMIT_WAIT_MS)));
    assert!(r.rt.confirm_pending());
    let step = r.rt.poll(1_010 + COMMIT_WAIT_MS).expect("the time is over");
    let [Effect::SendReady { token, .. }] = step.effects[..] else { panic!("{:?}", step.effects) };
    let step = r.rt.handle(InputEvent::SendPicked { token }, 1_261);
    assert_eq!(step.effects, [Effect::Commit("我0912345678cl3".into())]);
}

/// Item 232: a key between the two answers cancels the second request; the next pause asks for all parts again.
#[test]
fn a_key_between_the_parts_cancels_the_rest() {
    let mut r = rig(false);
    let first = r.blocked("ji30912345678cl3", 1_000);
    r.clock.store(1_160, Ordering::SeqCst);
    r.reply("我");
    r.wakes.recv_timeout(HANG).unwrap();
    r.rt.poll(1_160).expect("the first answer");
    assert_eq!(r.started.recv_timeout(HANG), Ok(first + 1));
    assert_eq!(r.rt.next_deadline(), Some(1_000 + PAUSE_MS + DECODE_WAIT_MS));
    let step = typ(&mut r.rt, " ", 1_170);
    assert!(step.effects.is_empty() && step.display.preedit == "ji30912345678cl3 ", "{step:?}");
    assert_eq!(r.cancelled.recv_timeout(HANG), Ok(first + 1));
    assert_eq!(r.rt.next_deadline(), Some(1_170 + PAUSE_MS));
}
