//! Item #232: real runs of `PersonalMemory` with several handles and processes, written as JSONL traces that
//! docs/formal/personal-memory/validate_trace.py checks against PersonalMemoryConcurrency.tla.
//!
//! `TAIPO_PM_TLA_TRACE_OUT=FILE` appends every scenario's rows to FILE. Without it the tests still run and
//! assert; the rows are dropped. Every path is in a new temporary directory.
//!
//! Tests named `fixed_f*` are regression tests for the findings F1-F4, F6 and F7, and `accepted_f5_*` shows a
//! known trade-off (docs/formal/personal-memory/README.md, "Findings").
#![cfg(feature = "apple-modules")]

use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use taipo_core::personal_memory::{Language, MemoryError, Origin, PersonalEntry, PersonalMemory, PersonalTombstone, RecordResult};

const NFC: &str = "\u{e9}"; // é
const NFD: &str = "e\u{301}"; // the same word, decomposed

/// Long texts go into the log as "#<char>*<length>".
fn short(s: &str) -> String {
    if s.len() > 64 { format!("#{}*{}", &s[..1], s.len()) } else { s.into() }
}

fn rows_of(entries: &[PersonalEntry], tombs: &[PersonalTombstone]) -> (Value, Value) {
    (
        entries
            .iter()
            .map(|e| {
                let o = if e.origin == Origin::Auto { "auto" } else { "manual" };
                json!({"id": e.id, "k": e.keys, "t": short(&e.text), "o": o, "c": e.count, "ts": e.last_used_at})
            })
            .collect(),
        tombs.iter().map(|t| json!({"id": t.id, "k": t.keys, "t": short(&t.text), "ts": t.created_at})).collect(),
    )
}

fn result_of(e: &MemoryError) -> &'static str {
    match e {
        MemoryError::Io { kind } if kind == "TimedOut" => "timeout",
        MemoryError::UnsupportedVersion { version: 3 } => "unsupported",
        MemoryError::TooLarge => "tooLarge",
        MemoryError::WriteBlocked => "writeBlocked",
        e => panic!("unexpected error {e:?}"),
    }
}

/// One append per row, so rows of several processes keep their real order.
fn append(log: &Path, row: Value) {
    let mut f = fs::OpenOptions::new().create(true).append(true).open(log).unwrap();
    f.write_all(format!("{row}\n").as_bytes()).unwrap();
}

/// A named handle that logs a `call` row before and a `ret` row after each API call.
struct Handle {
    p: String,
    log: PathBuf,
    m: PersonalMemory,
}

impl Handle {
    fn open(p: &str, path: &Path, log: &Path, now: i64) -> Result<Handle, MemoryError> {
        append(log, json!({"e": "call", "p": p, "op": "open", "now": now}));
        match PersonalMemory::open_with_now(path.into(), Some(now as f64)) {
            Ok(m) => {
                let h = Handle { p: p.into(), log: log.into(), m };
                h.ret("ok", None);
                Ok(h)
            }
            Err(e) => {
                append(log, json!({"e": "ret", "p": p, "res": result_of(&e), "id": null, "entries": [], "tombs": [], "blocked": true}));
                Err(e)
            }
        }
    }

    fn call(&mut self, now: i64, mut args: Value) {
        self.m.set_now(Some(now as f64)).unwrap();
        for (k, v) in [("e", json!("call")), ("p", json!(self.p)), ("now", json!(now))] {
            args[k] = v;
        }
        append(&self.log, args);
    }

    fn ret(&self, res: &str, id: Option<&str>) {
        let (entries, tombs) = rows_of(&self.m.list_entries(), &self.m.list_tombstones());
        append(&self.log, json!({"e": "ret", "p": self.p, "res": res, "id": id, "entries": entries, "tombs": tombs, "blocked": self.m.is_write_blocked()}));
    }

    fn done<T>(&self, r: Result<T, MemoryError>) -> Result<T, MemoryError> {
        self.ret(r.as_ref().map_or_else(result_of, |_| "ok"), None);
        r
    }

    /// `Ok(None)` = blocked by a tombstone.
    fn learn(&mut self, now: i64, text: &str) -> Result<Option<String>, MemoryError> {
        self.call(now, json!({"op": "learn", "k": "k", "t": short(text), "o": "auto"}));
        let r = self.m.record("k", text, "", None, true);
        match &r {
            Ok(RecordResult::Recorded { id }) => self.ret("recorded", Some(id)),
            Ok(RecordResult::BlockedByTombstone) => self.ret("blocked", None),
            Err(e) => self.ret(result_of(e), None),
        }
        r.map(|r| match r {
            RecordResult::Recorded { id } => Some(id),
            RecordResult::BlockedByTombstone => None,
        })
    }

    fn add_manual(&mut self, now: i64, text: &str) -> Result<String, MemoryError> {
        self.call(now, json!({"op": "learn", "k": "k", "t": short(text), "o": "manual"}));
        let r = self.m.add_manual_entry("k", "", text, Language::En, true).map(|e| e.id);
        self.ret(r.as_ref().map_or_else(result_of, |_| "recorded"), r.as_ref().ok().map(String::as_str));
        r
    }

    fn write(&mut self, now: i64, manual: bool, text: &str) -> String {
        if manual { self.add_manual(now, text).unwrap() } else { self.learn(now, text).unwrap().unwrap() }
    }

    fn forget(&mut self, now: i64, id: &str, tombstone: bool) -> Result<bool, MemoryError> {
        self.call(now, json!({"op": if tombstone { "forgetTomb" } else { "forget" }, "id": id}));
        let r = self.m.forget(id, tombstone, None);
        self.ret(r.as_ref().map_or_else(result_of, |ok| if *ok { "ok" } else { "false" }), None);
        r
    }

    /// `forget` with a tombstone id that the caller has used before.
    fn forget_reusing(&mut self, now: i64, id: &str, tombstone_id: &str) -> Result<bool, MemoryError> {
        self.call(now, json!({"op": "forgetTomb", "id": id, "tid": tombstone_id}));
        let r = self.m.forget(id, true, Some(tombstone_id.into()));
        self.ret(r.as_ref().map_or_else(result_of, |ok| if *ok { "ok" } else { "false" }), None);
        r
    }

    fn remove_tombstone(&mut self, now: i64, id: &str) -> Result<bool, MemoryError> {
        self.call(now, json!({"op": "removeTomb", "id": id}));
        let r = self.m.remove_tombstone(id);
        self.ret(r.as_ref().map_or_else(result_of, |ok| if *ok { "ok" } else { "false" }), None);
        r
    }

    fn clear_auto(&mut self, now: i64) -> Result<(), MemoryError> {
        self.call(now, json!({"op": "clearAuto"}));
        let r = self.m.clear_auto_entries();
        self.done(r)
    }

    fn reset_all(&mut self, now: i64) -> Result<(), MemoryError> {
        self.call(now, json!({"op": "resetAll"}));
        let r = self.m.reset_all();
        self.done(r)
    }

    fn save(&mut self, now: i64) -> Result<(), MemoryError> {
        self.call(now, json!({"op": "save"}));
        let r = self.m.save();
        self.done(r)
    }

    fn reload(&mut self, now: i64) -> Result<(), MemoryError> {
        self.call(now, json!({"op": "reload"}));
        let r = self.m.reload();
        self.done(r)
    }

    fn id_of(&self, text: &str) -> Option<String> {
        self.m.list_entries().into_iter().find(|e| e.text == text).map(|e| e.id)
    }
}

/// One trace: a temporary directory with `data/user.json` and its own log.
struct Scenario {
    name: &'static str,
    base: PathBuf,
    path: PathBuf,
    log: PathBuf,
}

impl Scenario {
    fn new(name: &'static str) -> Scenario {
        static N: AtomicU32 = AtomicU32::new(0);
        let n = N.fetch_add(1, Ordering::Relaxed);
        let base = std::env::temp_dir().join(format!("taipo-pm-tla-{}-{n}", std::process::id()));
        fs::create_dir_all(&base).unwrap();
        Scenario { name, path: base.join("data/user.json"), log: base.join("log.jsonl"), base }
    }

    fn open(&self, p: &str, now: i64) -> Handle {
        Handle::open(p, &self.path, &self.log, now).unwrap()
    }

    fn dir(&self) -> &Path {
        self.path.parent().unwrap()
    }

    fn temp_files(&self) -> Vec<PathBuf> {
        let Ok(list) = fs::read_dir(self.dir()) else { return vec![] };
        list.map(|e| e.unwrap().path()).filter(|p| p.to_string_lossy().ends_with(".tmp")).collect()
    }

    fn event(&self, e: &str) {
        append(&self.log, json!({ "e": e }));
    }

    /// Logs user.json as a plain JSON parser sees it, without `PersonalMemory`. Returns the texts by origin.
    fn disk(&self) -> BTreeMap<String, Vec<String>> {
        let mut out = BTreeMap::<String, Vec<String>>::new();
        let temps = self.temp_files().len();
        let Ok(bytes) = fs::read(&self.path) else {
            append(&self.log, json!({"e": "disk", "ver": 0, "entries": [], "tombs": [], "temps": temps}));
            return out;
        };
        let v: Value = serde_json::from_slice(&bytes).expect("user.json is always complete JSON");
        let list = |key: &str| v[key].as_array().cloned().unwrap_or_default();
        let text = |x: &Value| short(x["text"].as_str().unwrap());
        for e in list("entries") {
            out.entry(e["origin"].as_str().unwrap().into()).or_default().push(text(&e));
        }
        for t in list("tombstones") {
            out.entry("tombstone".into()).or_default().push(text(&t));
        }
        out.values_mut().for_each(|v| v.sort());
        let entries: Value = list("entries")
            .iter()
            .map(|e| json!({"id": e["id"], "k": e["keys"], "t": text(e), "o": e["origin"], "c": e["count"], "ts": e["lastUsedAt"]}))
            .collect();
        let tombs: Value = list("tombstones").iter().map(|t| json!({"id": t["id"], "k": t["keys"], "t": text(t), "ts": t["createdAt"]})).collect();
        append(&self.log, json!({"e": "disk", "ver": v["version"], "entries": entries, "tombs": tombs, "temps": temps}));
        out
    }

    /// The texts on disk must be exactly these.
    fn expect_disk(&self, auto: &[&str], manual: &[&str], tombstones: &[&str]) {
        let d = self.disk();
        for (key, want) in [("auto", auto), ("manual", manual), ("tombstone", tombstones)] {
            assert_eq!(d.get(key).cloned().unwrap_or_default(), want, "{}: {key}", self.name);
        }
    }

    /// Runs `child_worker` in another process.
    fn spawn(&self, p: &str, now: i64, script: &[&str]) -> std::process::Child {
        Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "child_worker", "--nocapture"])
            .env("TAIPO_PM_TLA_CHILD", p)
            .env("TAIPO_PM_TLA_PATH", &self.path)
            .env("TAIPO_PM_TLA_LOG", &self.log)
            .env("TAIPO_PM_TLA_NOW", now.to_string())
            .env("TAIPO_PM_TLA_SCRIPT", script.join(","))
            .env("TAIPO_PM_TLA_GO", self.base.join("go"))
            .stdout(Stdio::null())
            .spawn()
            .unwrap()
    }

    fn finish(self) {
        if let Some(out) = std::env::var_os("TAIPO_PM_TLA_TRACE_OUT") {
            let mut rows = json!({"e": "start", "s": self.name}).to_string() + "\n";
            for line in fs::read_to_string(&self.log).unwrap().lines() {
                let mut row: Value = serde_json::from_str(line).unwrap();
                row["s"] = json!(self.name);
                rows += &format!("{row}\n");
            }
            let mut f = fs::OpenOptions::new().create(true).append(true).open(out).unwrap();
            f.write_all(rows.as_bytes()).unwrap();
        }
        let _ = fs::remove_dir_all(&self.base);
    }
}

/// Not a test of its own: the body of the second process. Does nothing unless `Scenario::spawn` started it.
#[test]
fn child_worker() {
    let Ok(p) = std::env::var("TAIPO_PM_TLA_CHILD") else { return };
    let env = |k: &str| std::env::var(format!("TAIPO_PM_TLA_{k}")).unwrap();
    let (path, log, go) = (PathBuf::from(env("PATH")), PathBuf::from(env("LOG")), PathBuf::from(env("GO")));
    let mut now: i64 = env("NOW").parse().unwrap();
    let mut h = Handle::open(&p, &path, &log, now).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(120);
    fs::write(go.with_extension(&p), b"").unwrap();
    while !go.exists() {
        assert!(std::time::Instant::now() < deadline, "no start signal");
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    for step in env("SCRIPT").split(',') {
        now += 2;
        let (what, text) = step.split_once(':').unwrap_or((step, ""));
        match what {
            "learn" => drop(h.learn(now, text)),
            "manual" => drop(h.add_manual(now, text)),
            "big" => drop(h.learn(now, &"z".repeat(text.parse().unwrap()))),
            "reload" => drop(h.reload(now)),
            "clear" => drop(h.clear_auto(now)),
            "reset" => drop(h.reset_all(now)),
            "forget" | "never" => {
                if let Some(id) = h.id_of(text) {
                    let _ = h.forget(now, &id, what == "never");
                }
            }
            "allow" => {
                if let Some(t) = h.m.list_tombstones().into_iter().find(|t| t.text == text) {
                    let _ = h.remove_tombstone(now, &t.id);
                }
            }
            other => panic!("unknown step {other}"),
        }
    }
}

/// The lock that `PersonalMemory` takes, held by someone else: on the directory, on Windows on a file in it.
fn hold_lock(dir: &Path) -> fs::File {
    let f = if cfg!(windows) { fs::File::open(dir.join(".user.json.lock")) } else { fs::File::open(dir) }.unwrap();
    f.lock().unwrap();
    f
}

/// Whether `Child::kill` ended the process: signal 9, on Windows exit code 1 (a failed test exits with 101).
fn was_killed(status: std::process::ExitStatus) -> bool {
    #[cfg(unix)]
    return std::os::unix::process::ExitStatusExt::signal(&status) == Some(9);
    #[cfg(windows)]
    return status.code() == Some(1);
}

/// Waits until both children have opened the file, then starts them together.
fn release(s: &Scenario, names: &[&str]) {
    let go = s.base.join("go");
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(120);
    while !names.iter().all(|p| go.with_extension(p).exists()) {
        assert!(std::time::Instant::now() < deadline, "children did not start");
        std::thread::sleep(std::time::Duration::from_millis(2));
    }
    fs::write(go, b"").unwrap();
}

// MARK: - Scenarios the model calls safe

#[test]
fn disjoint_learns_from_stale_handles_both_stay() {
    let s = Scenario::new("disjoint_learns");
    let (mut kb, mut app) = (s.open("kb", 10), s.open("app", 10));
    kb.learn(20, "one").unwrap().unwrap();
    app.learn(21, "two").unwrap().unwrap();
    kb.add_manual(22, "three").unwrap();
    s.expect_disk(&["one", "two"], &["three"], &[]);
    kb.reload(23).unwrap();
    s.finish();
}

#[test]
fn stale_writers_cannot_bring_back_a_never_learn_word() {
    let s = Scenario::new("stale_never_learn");
    let mut kb = s.open("kb", 10);
    let mut early = s.open("early", 10); // opened before the word existed
    let id = kb.learn(20, NFC).unwrap().unwrap();
    let mut seen = s.open("seen", 30); // has the word in memory
    let mut saver = s.open("saver", 30);
    assert!(kb.forget(40, &id, true).unwrap());
    s.expect_disk(&[], &[], &[NFC]);
    saver.save(50).unwrap();
    assert_eq!(seen.learn(60, NFD).unwrap(), None, "the decomposed spelling is the same word");
    assert_eq!(early.learn(70, NFD).unwrap(), None);
    assert_eq!(early.learn(71, NFC).unwrap(), None);
    s.expect_disk(&[], &[], &[NFC]);
    // Taking the tombstone back makes the word learnable again.
    let tomb = kb.m.list_tombstones()[0].id.clone();
    assert!(kb.remove_tombstone(80, &tomb).unwrap());
    kb.learn(81, NFD).unwrap().unwrap();
    s.expect_disk(&[NFD], &[], &[]);
    s.finish();
}

#[test]
fn a_learn_after_another_handles_plain_delete_stays() {
    // The 6 combinations of Spec 062 UF17.
    for (name, how, manual) in [
        ("plain_delete_forget_auto", "forget", false),
        ("plain_delete_forget_manual", "forget", true),
        ("plain_delete_clear_auto", "clear", false),
        ("plain_delete_clear_manual", "clear", true),
        ("plain_delete_reset_auto", "reset", false),
        ("plain_delete_reset_manual", "reset", true),
    ] {
        let s = Scenario::new(name);
        let mut app = s.open("app", 10);
        let x = app.write(20, manual, "word");
        app.write(21, manual, "other");
        let mut kb = s.open("kb", 30);
        match how {
            "forget" => assert!(app.forget(40, &x, false).unwrap()),
            "clear" => app.clear_auto(40).unwrap(),
            _ => app.reset_all(40).unwrap(),
        }
        s.disk();
        let id = kb.write(50, manual, "word");
        let d = s.disk();
        assert!(d[if manual { "manual" } else { "auto" }].contains(&"word".to_string()), "{name}");
        assert_eq!(kb.id_of("word"), Some(id.clone()), "{name}");
        assert!(kb.forget(60, &id, true).unwrap());
        s.disk();
        s.finish();
    }
}

#[test]
fn the_returned_id_is_the_one_that_survived_the_merge() {
    for (name, first, second) in [("dedup_id_later_first", 200, 100), ("dedup_id_later_second", 100, 200), ("dedup_id_same_time", 100, 100)] {
        for manual in [false, true] {
            let s = Scenario::new(match (name, manual) {
                ("dedup_id_later_first", true) => "dedup_id_later_first_manual",
                ("dedup_id_later_second", true) => "dedup_id_later_second_manual",
                ("dedup_id_same_time", true) => "dedup_id_same_time_manual",
                (n, _) => n,
            });
            let (mut a, mut b) = (s.open("kb", first), s.open("app", second));
            a.write(first, manual, NFC);
            let id = b.write(second, manual, NFD);
            s.disk();
            assert_eq!(b.m.list_entries().iter().map(|e| &e.id).collect::<Vec<_>>(), [&id], "{name}");
            assert!(b.forget(second + 1, &id, true).unwrap());
            s.expect_disk(&[], &[], &[if b.m.list_tombstones()[0].text == NFC { NFC } else { NFD }]);
            s.finish();
        }
    }
}

#[test]
fn a_version_3_file_is_never_replaced() {
    let s = Scenario::new("schema_v3");
    let (mut kb, mut app) = (s.open("kb", 10), s.open("app", 10));
    let id = kb.learn(20, "word").unwrap().unwrap();
    s.disk();
    let v3 = br#"{"version":3,"entries":[],"future":"x"}"#;
    fs::write(&s.path, v3).unwrap();
    s.event("v3");
    assert_eq!(app.learn(30, "new"), Err(MemoryError::UnsupportedVersion { version: 3 }));
    assert_eq!(app.learn(31, "new"), Err(MemoryError::WriteBlocked));
    assert_eq!(kb.reload(32), Err(MemoryError::UnsupportedVersion { version: 3 }));
    assert_eq!(kb.forget(33, &id, true), Err(MemoryError::WriteBlocked));
    assert_eq!(kb.reset_all(34), Err(MemoryError::WriteBlocked));
    assert!(Handle::open("late", &s.path, &s.log, 35).is_err());
    s.disk();
    assert_eq!(fs::read(&s.path).unwrap(), v3, "byte for byte");
    s.finish();
}

#[test]
fn a_merge_over_the_size_cap_is_refused_and_rolled_back() {
    // 9 MiB + 9 MiB > 16 MiB: each file is fine alone, the merged one is not.
    let s = Scenario::new("size_cap");
    let (mut kb, mut app) = (s.open("kb", 10), s.open("app", 10));
    let (x, y) = ("x".repeat(9 << 20), "y".repeat(9 << 20));
    let id = kb.learn(20, &x).unwrap().unwrap();
    let before = fs::read(&s.path).unwrap();
    assert_eq!(app.learn(30, &y), Err(MemoryError::TooLarge));
    assert_eq!(app.m.entry_count(), 0, "rolled back");
    assert_eq!(fs::read(&s.path).unwrap(), before);
    s.disk();
    app.learn(40, "small").unwrap().unwrap();
    assert!(app.forget(41, &id, false).unwrap());
    app.learn(42, &y).unwrap().unwrap();
    s.disk();
    s.finish();
}

#[test]
fn a_held_lock_times_out_and_the_learn_is_written_later() {
    let s = Scenario::new("lock_timeout");
    let (mut kb, mut app) = (s.open("kb", 10), s.open("app", 10));
    app.learn(20, "one").unwrap().unwrap();
    kb.reload(21).unwrap();
    let held = hold_lock(s.dir());
    let timed_out = MemoryError::Io { kind: "TimedOut".into() };
    assert_eq!(kb.learn(30, "two"), Err(timed_out.clone()));
    assert_eq!(app.reload(31), Err(timed_out));
    drop(held);
    s.expect_disk(&["one"], &[], &[]);
    assert_eq!(app.learn(32, "three"), Err(MemoryError::WriteBlocked), "a failed reload blocks writes");
    app.reload(33).unwrap();
    app.learn(34, "three").unwrap().unwrap();
    kb.save(35).unwrap();
    s.expect_disk(&["one", "three", "two"], &[], &[]);
    s.finish();
}

#[test]
fn fixed_f7_a_killed_writers_temp_file_is_removed_by_the_next_call() {
    // SIGKILL as soon as the temp file has content: after the lock and the merge, before the rename. The child
    // sometimes wins that race; then this attempt shows nothing and a new one starts.
    for name in ["fixed_f7_open", "fixed_f7_save", "fixed_f7_reload", "fixed_f7_reset"] {
        assert!((0..40).any(|_| killed_writer(name)), "{name}: no attempt stopped the child between the temp file and the rename");
    }
}

fn killed_writer(name: &'static str) -> bool {
    let s = Scenario::new(name);
    let mut app = s.open("app", 10);
    app.learn(20, "one").unwrap().unwrap();
    let before = fs::read(&s.path).unwrap();
    let mut child = s.spawn("kb", 30, &["big:14680064"]);
    release(&s, &["kb"]);
    while child.try_wait().unwrap().is_none() {
        if s.temp_files().iter().any(|t| fs::metadata(t).is_ok_and(|m| m.len() > 4096)) {
            let _ = child.kill();
        }
    }
    let killed = was_killed(child.wait().unwrap());
    if !killed || s.temp_files().is_empty() || fs::read(&s.path).unwrap() != before {
        let _ = fs::remove_dir_all(&s.base);
        return false;
    }
    append(&s.log, json!({"e": "crash", "p": "kb"}));
    s.expect_disk(&["one"], &[], &[]);
    let orphan = s.temp_files();
    assert_eq!(orphan.len(), 1);
    assert!(String::from_utf8_lossy(&fs::read(&orphan[0]).unwrap()).contains("\"one\""), "it holds user text");
    // The system released the lock, so every call goes through.
    match name {
        "fixed_f7_open" => drop(s.open("late", 40)),
        "fixed_f7_save" => app.save(40).unwrap(),
        "fixed_f7_reload" => app.reload(40).unwrap(),
        _ => app.reset_all(40).unwrap(),
    }
    assert_eq!(s.temp_files(), Vec::<PathBuf>::new(), "{name}");
    s.expect_disk(if name == "fixed_f7_reset" { &[] } else { &["one"] }, &[], &[]);
    s.finish();
    true
}

#[test]
fn two_processes_write_at_the_same_time() {
    let s = Scenario::new("two_processes");
    s.disk();
    let w1 = ["learn:a", "learn:b", "never:a", "learn:c", "learn:a", "forget:b", "manual:a", "allow:a", "learn:a", "learn:d"];
    let w2 = ["learn:b", "learn:a", "learn:e", "forget:a", "learn:b", "reload", "learn:a", "manual:c", "never:b", "learn:b"];
    let mut children = [s.spawn("kb", 100, &w1), s.spawn("app", 101, &w2)];
    release(&s, &["kb", "app"]);
    for c in &mut children {
        assert!(c.wait().unwrap().success());
    }
    let d = s.disk();
    assert!(d["auto"].contains(&"d".to_string()) && d["auto"].contains(&"e".to_string()), "disjoint learns stay: {d:?}");
    s.finish();
}

/// The secure-input and backup guards are Swift code (Sources/TaipoCore/PersonalMemoryStore.swift:129, 182, 193).
/// This copy of their order of checks only drives the model: it is NOT evidence about the Swift code, which
/// Tests/TaipoIMETests/RustPersonalMemoryGuardTests.swift covers.
#[test]
fn two_processes_clear_and_reset_at_the_same_time() {
    let s = Scenario::new("two_processes_clear");
    s.disk();
    let w1 = ["learn:a", "reset", "learn:b", "never:b", "learn:b", "clear", "learn:c", "reset", "learn:d"];
    let w2 = ["learn:a", "manual:m", "learn:b", "allow:b", "learn:b", "clear", "learn:a", "learn:e"];
    let mut children = [s.spawn("kb", 100, &w1), s.spawn("app", 101, &w2)];
    release(&s, &["kb", "app"]);
    for c in &mut children {
        assert!(c.wait().unwrap().success());
    }
    s.disk(); // which words are left depends on the order; TLC checks it
    s.finish();
}

#[test]
fn guard_mirror_secure_input_and_backup_folder() {
    let s = Scenario::new("guard_mirror");
    let mut kb = s.open("kb", 10);
    let refused = |kb: &mut Handle, now: i64, secure: bool| {
        kb.call(now, json!({"op": "learn", "k": "k", "t": "secret", "o": "auto", "sec": secure}));
        let bad_backup = fs::symlink_metadata(s.path.with_extension("json.pre-rust.bak")).is_ok_and(|m| !m.is_file());
        let res = if secure { "secure" } else if bad_backup { "backupFailed" } else { unreachable!() };
        kb.ret(res, None);
    };
    refused(&mut kb, 20, true);
    s.disk();
    assert!(!s.path.exists());
    kb.learn(21, "one").unwrap().unwrap();
    s.disk();
    fs::create_dir(s.path.with_extension("json.pre-rust.bak")).unwrap();
    s.event("bakdir");
    refused(&mut kb, 30, false);
    s.expect_disk(&["one"], &[], &[]);
    // Real Rust behavior: `PersonalMemory` itself knows nothing about the backup. Not part of the trace.
    let mut raw = PersonalMemory::open(s.path.clone()).unwrap();
    raw.record("k", "two", "", None, true).unwrap();
    assert_eq!(PersonalMemory::open(s.path.clone()).unwrap().entry_count(), 2);
    s.finish();
}

// MARK: - Regression tests for the findings

#[test]
fn fixed_f1_a_reset_keeps_what_others_write_later() {
    for (name, clear) in [("fixed_f1_reset", false), ("fixed_f1_clear", true)] {
        let s = Scenario::new(name);
        let mut app = s.open("app", 10);
        app.learn(20, "old").unwrap().unwrap();
        app.learn(21, "used-again").unwrap().unwrap();
        let mut ime = s.open("ime", 22);
        if clear { ime.clear_auto(30).unwrap() } else { ime.reset_all(30).unwrap() }
        s.expect_disk(&[], &[], &[]);
        app.add_manual(40, "new").unwrap();
        app.learn(41, "used-again").unwrap().unwrap();
        ime.learn(50, "other").unwrap().unwrap();
        ime.save(51).unwrap();
        s.expect_disk(&["other", "used-again"], &["new"], &[]); // only "old" is gone
        s.finish();
    }
}

#[test]
fn fixed_f1_a_tombstone_written_again_under_its_id_stays() {
    let s = Scenario::new("fixed_f1_reused_tombstone_id");
    let mut app = s.open("app", 10);
    let id = app.learn(20, "word").unwrap().unwrap();
    app.forget(21, &id, true).unwrap();
    let tomb = app.m.list_tombstones()[0].id.clone();
    let mut ime = s.open("ime", 22);
    ime.reset_all(30).unwrap();
    let manual = app.add_manual(40, "word").unwrap();
    assert!(app.forget_reusing(41, &manual, &tomb).unwrap());
    ime.save(50).unwrap();
    s.expect_disk(&[], &[], &["word"]);
    ime.reset_all(60).unwrap();
    app.save(61).unwrap();
    s.expect_disk(&[], &[], &[]);
    s.finish();
}

#[test]
fn a_tombstone_written_again_never_gets_an_earlier_time() {
    let s = Scenario::new("tombstone_time");
    let (mut app, mut ime) = (s.open("app", 10), s.open("ime", 10));
    let id = app.learn(20, "word").unwrap().unwrap();
    ime.reload(21).unwrap();
    app.forget(40, &id, true).unwrap();
    assert!(ime.forget(30, &id, true).unwrap()); // its clock is behind
    s.expect_disk(&[], &[], &["word"]);
    assert_eq!(ime.m.list_tombstones()[0].created_at, 40.0);
    // Written again under the same id, also with an earlier clock: a handle that knows the old one keeps it.
    let tomb = ime.m.list_tombstones()[0].id.clone();
    app.reload(50).unwrap();
    let manual = ime.add_manual(35, "word").unwrap();
    assert!(ime.forget_reusing(36, &manual, &tomb).unwrap());
    app.save(52).unwrap();
    s.expect_disk(&[], &[], &["word"]);
    assert_eq!(app.m.list_tombstones()[0].created_at, 40.0);
    s.finish();
}

#[test]
fn fixed_f1_a_reset_that_timed_out_deletes_nothing_later() {
    for (name, clear) in [("fixed_f1_reset_timed_out", false), ("fixed_f1_clear_timed_out", true)] {
        let s = Scenario::new(name);
        let mut app = s.open("app", 10);
        app.learn(20, "old").unwrap().unwrap();
        let mut ime = s.open("ime", 21);
        let held = hold_lock(s.dir());
        assert!(if clear { ime.clear_auto(30) } else { ime.reset_all(30) }.is_err(), "the caller is told that it failed");
        drop(held);
        assert!(ime.id_of("old").is_some(), "memory is as before the call");
        app.add_manual(40, "new").unwrap();
        ime.learn(50, "other").unwrap().unwrap();
        s.expect_disk(&["old", "other"], &["new"], &[]);
        ime.reset_all(60).unwrap(); // a retry works
        s.expect_disk(&[], &[], &[]);
        s.finish();
    }
}

#[test]
fn fixed_f2_clear_auto_clears_words_the_handle_has_not_loaded() {
    let s = Scenario::new("fixed_f2_clear_auto");
    let (mut kb, mut app) = (s.open("kb", 10), s.open("app", 10));
    let id = kb.learn(20, "never").unwrap().unwrap();
    kb.forget(21, &id, true).unwrap();
    kb.learn(22, "word").unwrap().unwrap();
    kb.add_manual(23, "manual").unwrap();
    app.clear_auto(30).unwrap();
    s.expect_disk(&[], &["manual"], &["never"]);
    kb.learn(40, "word").unwrap().unwrap(); // after the clear, so it stays
    app.save(50).unwrap();
    s.expect_disk(&["word"], &["manual"], &["never"]);
    s.finish();
}

#[test]
fn fixed_f3_forget_removes_the_word_under_another_id() {
    for (name, manual, tombstone) in [("fixed_f3_forget_auto", false, false), ("fixed_f3_forget_manual", true, false), ("fixed_f3_never_learn_manual", true, true)] {
        let s = Scenario::new(name);
        let (mut kb, mut app) = (s.open("kb", 10), s.open("app", 10));
        let old = app.write(20, manual, NFC);
        kb.write(30, manual, NFD); // the later entry replaces `old` on disk
        assert!(app.forget(40, &old, tombstone).unwrap());
        s.expect_disk(&[], &[], if tombstone { &[NFC] } else { &[] });
        s.finish();
    }
}

#[test]
fn fixed_f3_forget_returns_false_when_another_handle_was_first() {
    let s = Scenario::new("fixed_f3_already_gone");
    let mut app = s.open("app", 10);
    let id = app.learn(20, "word").unwrap().unwrap();
    let mut kb = s.open("kb", 30);
    assert!(app.forget(40, &id, false).unwrap());
    assert!(!kb.forget(50, &id, false).unwrap());
    assert_eq!(kb.m.entry_count(), 0);
    let late = app.learn(60, "late").unwrap().unwrap();
    assert!(kb.forget(70, &late, false).unwrap(), "an id this handle has not loaded");
    s.expect_disk(&[], &[], &[]);
    s.finish();
}

#[test]
fn fixed_f4_a_removed_tombstone_does_not_block_a_stale_handle() {
    let s = Scenario::new("fixed_f4_stale_tombstone");
    let mut app = s.open("app", 10);
    let id = app.learn(20, "word").unwrap().unwrap();
    app.forget(21, &id, true).unwrap();
    let mut kb = s.open("kb", 30);
    assert_eq!(kb.learn(31, "word").unwrap(), None, "still on disk");
    let tomb = app.m.list_tombstones()[0].id.clone();
    app.remove_tombstone(40, &tomb).unwrap();
    s.expect_disk(&[], &[], &[]);
    assert!(kb.learn(50, "word").unwrap().is_some());
    s.expect_disk(&["word"], &[], &[]);
    s.finish();
}

#[test]
fn fixed_f6_remove_tombstone_removes_a_newer_one_for_the_word() {
    let s = Scenario::new("fixed_f6_remove_tombstone");
    let mut kb = s.open("kb", 10);
    let id = kb.learn(20, NFC).unwrap().unwrap();
    let mut app = s.open("app", 30);
    app.forget(40, &id, true).unwrap();
    let old = app.m.list_tombstones()[0].id.clone();
    kb.forget(50, &id, true).unwrap(); // the later tombstone replaces `old` on disk
    assert!(app.remove_tombstone(60, &old).unwrap());
    s.expect_disk(&[], &[], &[]);
    let newer = kb.m.list_tombstones()[0].id.clone();
    assert!(!kb.remove_tombstone(61, &newer).unwrap(), "nothing left to remove");
    assert!(app.learn(70, NFD).unwrap().is_some());
    s.finish();
}

#[test]
fn accepted_f5_a_learn_that_meets_another_handles_entry_is_not_counted() {
    let s = Scenario::new("accepted_f5_lost_use");
    let (mut kb, mut app) = (s.open("kb", 10), s.open("app", 10));
    kb.learn(20, "word").unwrap().unwrap();
    app.learn(30, "word").unwrap().unwrap(); // a new id; the merge drops kb's entry
    kb.learn(40, "word").unwrap().unwrap();
    s.disk();
    let e = &kb.m.list_entries()[0];
    assert_eq!((e.count, e.last_used_at), (1, 30.0), "3 uses, the last at 40");
    s.finish();
}
