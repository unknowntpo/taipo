//! Personal dictionary (`~/.local/share/taipo/user.json`, mode 0600, atomic writes, never logged).
//! Same schema as `linux/src/taipo_linux/userdict.py`; matches use exact keys.

use crate::platform;
use serde::de::{value::MapAccessDeserializer, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::{BTreeMap, LinkedList};
use std::fs;
use std::io::Write;
use std::marker::PhantomData;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const VERSION: u32 = 1;
const MAX_ENTRIES: usize = 20000;
/// How many choices memory holds above `MAX_ENTRIES` while they cannot be written.
const MAX_UNSAVED: usize = 64;
const SINGLE_HAN_MIN_COUNT: i64 = 3;

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(deny_unknown_fields)]
pub struct Entry {
    pub keys: String,
    pub text: String,
    #[serde(default = "one")]
    pub count: i64,
    #[serde(default)]
    pub last: f64,
}
fn one() -> i64 {
    1
}

fn is_valid(e: &Entry) -> bool {
    !e.keys.is_empty() && !e.text.is_empty() && e.count >= 1 && e.last.is_finite()
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct File {
    version: u32,
    /// Not a `Vec`: reading one would add a symbol to the shipped static library (Spec 078 CC15).
    entries: LinkedList<Object<Entry>>,
}

/// A `T` that is read from a JSON object only. The derived code alone would also take an array of the values in order.
/// It gets the fields one by one, so it still sees a field that is unknown or there twice.
#[derive(Serialize)]
struct Object<T>(T);

type Entries = BTreeMap<(String, String), Entry>;

/// Several handles (threads or processes) may share one path. Every write takes the lock of the directory, reads the
/// file again and changes that, so it never brings back what another handle has cleared or drops what it has added.
pub struct UserDict {
    pub path: PathBuf,
    entries: Entries,
    stamp: Option<(SystemTime, u64)>,
    /// The last read failed, so `entries` may lack words that are on disk. A successful read ends it.
    write_blocked: bool,
    pub clock: fn() -> f64,
    /// Test-only (`fork_in_memory`): writes keep the entries in memory and succeed.
    memory_only: bool,
}

fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

fn stamp(p: &Path) -> Option<(SystemTime, u64)> {
    let m = fs::metadata(p).ok()?;
    Some((m.modified().ok()?, m.len()))
}

/// What user.json holds; no entries when there is no file. Any other failure is an error, because a caller writes back
/// what it gets here, and all else in the file is lost. So the whole file must be understood: this version, no unknown
/// field, and every entry an object, valid and there once (`count` and `last` may be missing).
fn read_entries(path: &Path) -> std::io::Result<Entries> {
    let text = match platform::retry_busy(|| fs::read_to_string(path)) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Entries::new()),
        Err(e) => return Err(e),
    };
    // The JSON error could quote the user's words, so it is not passed on.
    let unknown = || std::io::Error::new(std::io::ErrorKind::InvalidData, "user.json is damaged or has another version");
    let Object(file): Object<File> = serde_json::from_str(&text).map_err(|_| unknown())?;
    if file.version != VERSION {
        return Err(unknown());
    }
    let mut entries = Entries::new();
    for Object(e) in file.entries {
        if !is_valid(&e) || entries.insert((e.keys.clone(), e.text.clone()), e).is_some() {
            return Err(unknown());
        }
    }
    Ok(entries)
}

/// Counts one use. A new word in a full dictionary replaces the oldest one if it will be `saved`. If not, memory keeps
/// every word it had: up to `MAX_UNSAVED` new ones go on top, and later ones are left out.
fn add(entries: &mut Entries, keys: &str, text: &str, t: f64, saved: bool) {
    let k = (keys.to_string(), text.to_string());
    if let Some(e) = entries.get_mut(&k) {
        e.count = e.count.saturating_add(1);
        e.last = t;
        return;
    }
    if !saved && entries.len() >= MAX_ENTRIES + MAX_UNSAVED {
        return;
    }
    entries.insert(k, Entry { keys: keys.into(), text: text.into(), count: 1, last: t });
    if saved && entries.len() > MAX_ENTRIES {
        if let Some(old) = entries.iter().min_by(|a, b| a.1.last.partial_cmp(&b.1.last).unwrap()).map(|(k, _)| k.clone()) {
            entries.remove(&old);
        }
    }
}

impl UserDict {
    pub fn open(path: PathBuf) -> Self {
        let mut d = UserDict { path, entries: Entries::new(), stamp: None, write_blocked: false, clock: now, memory_only: false };
        d.reload();
        d
    }

    /// Re-reads the file. When that fails, memory keeps its words for reading, and nothing is written until the file
    /// can be read again.
    pub fn reload(&mut self) {
        let stamp = stamp(&self.path);
        let r = read_entries(&self.path);
        self.write_blocked = r.is_err();
        if let Ok(entries) = r {
            self.entries = entries;
            self.stamp = stamp;
        }
    }

    pub fn maybe_reload(&mut self) {
        if self.write_blocked || stamp(&self.path) != self.stamp {
            self.reload();
        }
    }

    /// Whether the dictionary holds any entry for exactly these keys (whatever its rank).
    pub fn has(&self, keys: &str) -> bool {
        self.entries.range((keys.to_string(), String::new())..).next().is_some_and(|((k, _), _)| k == keys)
    }

    pub fn best(&self, keys: &str) -> Option<&str> {
        self.best_matching(keys, |entry| {
            let mut chars = entry.text.chars();
            let single_han = chars.next().is_some_and(crate::text::is_han) && chars.next().is_none();
            !single_han || entry.count >= SINGLE_HAN_MIN_COUNT
        })
    }

    /// Review offers recorded candidates before they qualify for automatic promotion.
    pub(crate) fn best_for_review(&self, keys: &str) -> Option<&str> {
        self.best_matching(keys, |_| true)
    }

    fn best_matching(&self, keys: &str, eligible: impl Fn(&Entry) -> bool) -> Option<&str> {
        let mut best: Option<&Entry> = None;
        for ((k, _), e) in self.entries.range((keys.to_string(), String::new())..) {
            if k != keys {
                break;
            }
            if eligible(e) && best.map_or(true, |b| (e.count, e.last) > (b.count, b.last)) {
                best = Some(e);
            }
        }
        best.map(|e| e.text.as_str())
    }

    /// Counts one use on disk. After an error the choice still applies in memory (see `add`), until the next reload. An
    /// entry that `read_entries` would refuse is refused here (`InvalidInput`): it would block every later write.
    pub fn record(&mut self, keys: &str, text: &str) -> std::io::Result<()> {
        let t = (self.clock)();
        if !is_valid(&Entry { keys: keys.into(), text: text.into(), count: 1, last: t }) {
            return Err(std::io::ErrorKind::InvalidInput.into());
        }
        let r = self.change(|entries| add(entries, keys, text, t, true));
        if r.is_err() {
            add(&mut self.entries, keys, text, t, false);
        }
        r
    }

    /// Removes every word that is on disk now and returns their number. After an error nothing has changed.
    pub fn clear(&mut self) -> std::io::Result<usize> {
        self.change(|entries| std::mem::take(entries).len())
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Test-only copy whose writes never reach a disk: `save` succeeds without touching a file, so
    /// the learning path runs as in production (the BFS explorer forks thousands of composers).
    /// The clock is a process-wide counter, so recency order is exact and never ties.
    #[cfg(test)]
    pub fn fork_in_memory(&self) -> UserDict {
        fn tick() -> f64 {
            use std::sync::atomic::{AtomicU64, Ordering};
            static T: AtomicU64 = AtomicU64::new(1);
            T.fetch_add(1, Ordering::Relaxed) as f64
        }
        UserDict {
            path: PathBuf::from("/dev/null/taipo-explore/user.json"),
            entries: self.entries.clone(),
            stamp: None,
            write_blocked: false,
            clock: tick,
            memory_only: true,
        }
    }

    /// Test-only: every entry as (keys, text, count, recency rank), sorted by (keys, text). The rank
    /// is the entry's place in last-use order (0 = oldest), so equal histories compare equal.
    #[cfg(test)]
    pub fn snapshot(&self) -> Vec<(String, String, i64, usize)> {
        let mut by_last: Vec<&Entry> = self.entries.values().collect();
        by_last.sort_by(|a, b| a.last.partial_cmp(&b.last).unwrap());
        self.entries
            .values()
            .map(|e| {
                let rank = by_last.iter().position(|x| std::ptr::eq(*x, e)).unwrap();
                (e.keys.clone(), e.text.clone(), e.count, rank)
            })
            .collect()
    }

    /// Applies `change` to what is on disk now and writes the result, all under the lock. Memory follows only when that
    /// worked. A file that cannot be read stays as it is, also in `clear`.
    fn change<R>(&mut self, change: impl FnOnce(&mut Entries) -> R) -> std::io::Result<R> {
        if self.memory_only {
            return Ok(change(&mut self.entries));
        }
        let dir = self.path.parent().filter(|d| !d.as_os_str().is_empty()).unwrap_or(Path::new("."));
        if !dir.exists() {
            platform::create_private_dir(dir)?;
        }
        let _lock = platform::lock_dir(dir, true)?;
        let r = read_entries(&self.path);
        self.write_blocked = r.is_err();
        let mut entries = r?;
        let out = change(&mut entries);
        let file = File { version: VERSION, entries: entries.values().cloned().map(Object).collect() };
        let body = serde_json::to_string_pretty(&file).map_err(std::io::Error::other)? + "\n";
        replace_file(dir, &self.path, body.as_bytes())?;
        self.entries = entries;
        self.stamp = stamp(&self.path);
        Ok(out)
    }
}

// Below `impl UserDict`: above it, this would rename the symbols of its methods in the shipped static library (Spec 078
// CC15).
impl<'de, T: Deserialize<'de>> Deserialize<'de> for Object<T> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct OnlyMap<T>(PhantomData<T>);
        impl<'de, T: Deserialize<'de>> Visitor<'de> for OnlyMap<T> {
            type Value = Object<T>;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("an object")
            }
            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
                T::deserialize(MapAccessDeserializer::new(map)).map(Object)
            }
        }
        d.deserialize_map(OnlyMap(PhantomData))
    }
}

/// Replaces `path`, a file in `dir`, with `body`. The caller holds the lock of `dir`, else a slow replacement could
/// put old content over newer. Also used by `personal_memory` (Apple user.json v2).
/// A new file every time (O_CREAT|O_EXCL, mode 0600, unpredictable name): an existing file or a planted link at the
/// staging name is never opened, so nothing is written through it.
pub(crate) fn replace_file(dir: &Path, path: &Path, body: &[u8]) -> std::io::Result<()> {
    let (tmp, f) = new_temp(dir)?;
    finish_replace(&tmp, f, path, body)
}

/// Writes `body` to `f`, the open file `tmp`, and moves it to `path`. On any error `path` is untouched and `tmp` is gone.
fn finish_replace(tmp: &Path, mut f: fs::File, path: &Path, body: &[u8]) -> std::io::Result<()> {
    let r = f.write_all(body).and_then(|_| f.sync_all());
    drop(f);
    let r = r.and_then(|_| platform::retry_busy(|| fs::rename(tmp, path)));
    if r.is_err() {
        let _ = fs::remove_file(tmp);
    }
    r
}

/// Whether `name` is one that `new_temp` makes.
#[cfg(feature = "apple-modules")]
pub(crate) fn is_temp_name(name: &str) -> bool {
    let hex = name.strip_prefix(".user.json.").and_then(|n| n.strip_suffix(".tmp"));
    hex.is_some_and(|h| h.len() == 16 && h.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')))
}

fn new_temp(dir: &Path) -> std::io::Result<(PathBuf, fs::File)> {
    use std::time::{SystemTime, UNIX_EPOCH};
    let seed = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    for i in 0..16u32 {
        let n = (seed ^ ((std::process::id() as u128) << 64)).wrapping_mul(6364136223846793005).wrapping_add(i as u128 * 1442695040888963407);
        let tmp = dir.join(format!(".user.json.{:016x}.tmp", (n >> 32) as u64));
        match platform::private_file_options().write(true).create_new(true).open(&tmp) {
            Ok(f) => return Ok((tmp, f)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "no free temp name for user.json"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::ErrorKind::{InvalidData, TimedOut};
    use std::time::{Duration, Instant};

    fn temp_path(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("taipo-userdict-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir.join("user.json")
    }

    fn cleanup(p: &Path) {
        assert!(!fs::read_dir(p.parent().unwrap()).unwrap().any(|e| e.unwrap().file_name().to_string_lossy().ends_with(".tmp")), "no temp file left");
        fs::remove_dir_all(p.parent().unwrap()).unwrap();
    }

    fn open_with(p: &Path, texts: &[&str]) -> UserDict {
        let mut d = UserDict::open(p.into());
        texts.iter().for_each(|t| d.record("k", t).unwrap());
        d
    }

    fn on_disk(p: &Path) -> Vec<(String, i64)> {
        read_entries(p).unwrap().into_values().map(|e| (e.text, e.count)).collect()
    }

    fn words(list: &[(&str, i64)]) -> Vec<(String, i64)> {
        list.iter().map(|(t, n)| (t.to_string(), *n)).collect()
    }

    #[test]
    fn a_stale_handle_neither_restores_cleared_words_nor_drops_new_ones() {
        let p = temp_path("stale");
        let mut a = open_with(&p, &["sensitive"]);
        let mut b = UserDict::open(p.clone());
        assert_eq!(b.clear().unwrap(), 1);
        a.record("k", "two").unwrap();
        assert_eq!(on_disk(&p), words(&[("two", 1)]), "a clear by another handle is final");
        assert_eq!(a.best_for_review("k"), Some("two"));
        assert_eq!(a.len(), 1, "memory follows the disk");
        b.record("k", "three").unwrap();
        a.record("k", "three").unwrap();
        a.record("k", "two").unwrap();
        assert_eq!(on_disk(&p), words(&[("three", 2), ("two", 2)]));
        // `b` has not seen the last word, and clears it all the same.
        assert_eq!(b.clear().unwrap(), 2);
        assert_eq!(on_disk(&p), []);
        cleanup(&p);
    }

    #[test]
    fn a_writer_that_waited_for_the_lock_uses_the_file_as_it_is_then() {
        let p = temp_path("waited");
        let mut a = open_with(&p, &["sensitive"]);
        let held = platform::lock_dir(p.parent().unwrap(), true).unwrap();
        std::thread::scope(|s| {
            let writer = s.spawn(|| a.record("k", "two"));
            std::thread::sleep(Duration::from_millis(200));
            assert!(!writer.is_finished(), "nobody writes while another handle holds the lock");
            // The holder clears the file and adds a word.
            fs::write(&p, r#"{"version": 1, "entries": [{"keys": "k", "text": "three", "count": 1, "last": 1}]}"#).unwrap();
            drop(held);
            writer.join().unwrap().unwrap();
        });
        assert_eq!(on_disk(&p), words(&[("three", 1), ("two", 1)]));
        cleanup(&p);
    }

    #[test]
    fn a_held_lock_times_out_and_changes_nothing_on_disk() {
        let p = temp_path("held");
        let mut a = open_with(&p, &["one"]);
        let before = fs::read(&p).unwrap();
        let held = platform::lock_dir(p.parent().unwrap(), true).unwrap();
        assert_eq!(a.clear().unwrap_err().kind(), TimedOut);
        assert_eq!(a.len(), 1, "a clear that failed clears nothing");
        assert_eq!(a.record("k", "two").unwrap_err().kind(), TimedOut);
        assert_eq!((a.len(), fs::read(&p).unwrap()), (2, before), "the choice applies in memory only");
        drop(held);
        a.record("k", "three").unwrap();
        assert_eq!(on_disk(&p), words(&[("one", 1), ("three", 1)]), "a write never stores what failed before");
        cleanup(&p);
    }

    #[test]
    fn concurrent_handles_lose_no_word_and_a_clear_is_final() {
        use std::sync::atomic::{AtomicBool, Ordering};
        // On a very busy machine a waiter can time out. That changes nothing on disk, so it is tried again.
        fn retry<T>(mut op: impl FnMut() -> std::io::Result<T>) -> T {
            for _ in 0..10 {
                match op() {
                    Err(e) if e.kind() == TimedOut => {}
                    r => return r.unwrap(),
                }
            }
            panic!("timed out 10 times");
        }
        let p = temp_path("threads");
        let (mut a, mut b) = (open_with(&p, &["sensitive"]), UserDict::open(p.clone()));
        let cleared = AtomicBool::new(false);
        let mut kept: Vec<String> = std::thread::scope(|s| {
            let a = s.spawn(|| {
                let mut after = Vec::new();
                for i in 0..120 {
                    let (text, sure) = (format!("a{i}"), cleared.load(Ordering::SeqCst));
                    retry(|| a.record("k", &text));
                    if sure {
                        after.push(text);
                    }
                }
                after
            });
            (0..20).for_each(|i| retry(|| b.record("k", &format!("old{i}"))));
            retry(|| b.clear());
            cleared.store(true, Ordering::SeqCst);
            let mine: Vec<String> = (0..60).map(|i| format!("b{i}")).collect();
            mine.iter().for_each(|t| retry(|| b.record("k", t)));
            a.join().unwrap().into_iter().chain(mine).collect()
        });
        let disk: Vec<String> = on_disk(&p).into_iter().map(|(t, _)| t).collect();
        kept.retain(|t| !disk.contains(t));
        assert!(kept.is_empty(), "lost: {kept:?}");
        assert!(!disk.iter().any(|t| t == "sensitive" || t.starts_with("old")), "a cleared word came back: {disk:?}");
        cleanup(&p);
    }

    /// Makes `p` unreadable until the returned value drops.
    #[cfg(unix)]
    fn deny_reads(p: &Path) -> impl Drop {
        use std::os::unix::fs::PermissionsExt;
        struct Denied(PathBuf);
        impl Drop for Denied {
            fn drop(&mut self) {
                fs::set_permissions(&self.0, fs::Permissions::from_mode(0o600)).unwrap();
            }
        }
        fs::set_permissions(p, fs::Permissions::from_mode(0)).unwrap();
        Denied(p.into())
    }
    #[cfg(windows)]
    fn deny_reads(p: &Path) -> impl Drop {
        use std::os::windows::fs::OpenOptionsExt;
        struct Denied(#[allow(dead_code)] fs::File);
        impl Drop for Denied {
            fn drop(&mut self) {}
        }
        Denied(fs::OpenOptions::new().read(true).share_mode(0).open(p).unwrap())
    }

    #[test]
    fn a_file_that_cannot_be_read_is_never_replaced() {
        for reload_first in [true, false] {
            let p = temp_path(if reload_first { "denied-reload" } else { "denied" });
            let mut old = open_with(&p, &["one"]);
            let before = fs::read(&p).unwrap();
            let mut writer = UserDict::open(p.clone());
            let denied = deny_reads(&p);
            assert!(fs::read(&p).is_err(), "this test needs a user who can be refused (not root)");
            let start = Instant::now();
            let mut new = UserDict::open(p.clone());
            old.reload();
            assert_eq!((old.len(), new.len()), (1, 0), "a failed reload keeps what memory has");
            assert!(old.write_blocked && new.write_blocked && !writer.write_blocked);
            let mut checked = 0;
            // At least once (on Windows the two reads above have used up the time), and for longer than any single
            // operation is tried again (`BUSY_TIMEOUT`).
            loop {
                for d in [&mut old, &mut new] {
                    d.maybe_reload();
                    assert!(d.record("k", "lost").is_err() && d.clear().is_err());
                    checked += 1;
                }
                if start.elapsed() > Duration::from_millis(700) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            assert!(checked >= 2, "both handles tried to write while the file could not be read");
            assert!(writer.record("k", "lost").is_err(), "never reloaded, so only the write itself can notice");
            drop(denied);
            assert_eq!(fs::read(&p).unwrap(), before);
            for d in [&mut old, &mut new, &mut writer] {
                if reload_first {
                    d.maybe_reload(); // the file has the same time and size as before
                    assert_eq!((d.len(), d.best_for_review("k")), (1, Some("one")));
                }
            }
            new.record("k", "two").unwrap();
            old.record("k", "two").unwrap();
            assert_eq!(on_disk(&p), words(&[("one", 1), ("two", 2)]));
            cleanup(&p);
        }
    }

    /// Puts `bad` in the place of a good file: no handle takes it over or replaces it, and all is well once the good
    /// file is back.
    fn assert_refused(p: &Path, bad: &[u8]) {
        let at = String::from_utf8_lossy(bad);
        let _ = fs::remove_file(p);
        let mut d = open_with(p, &["one"]);
        let (good, seen) = (fs::read(p).unwrap(), d.stamp);
        assert!(seen.is_some());
        fs::write(p, bad).unwrap();
        d.reload();
        assert_eq!((d.len(), d.best_for_review("k")), (1, Some("one")), "memory stays: {at}");
        assert!(d.write_blocked && d.stamp == seen, "still the stamp of the last good read: {at}");
        assert_eq!(d.clear().unwrap_err().kind(), InvalidData, "{at}");
        assert_eq!(d.record("k", "two").unwrap_err().kind(), InvalidData, "{at}");
        assert!(d.write_blocked && d.stamp == seen, "{at}");
        assert_eq!(UserDict::open(p.into()).clear().unwrap_err().kind(), InvalidData, "{at}");
        assert_eq!(UserDict::open(p.into()).record("k", "two").unwrap_err().kind(), InvalidData, "{at}");
        assert_eq!(fs::read(p).unwrap(), bad, "byte for byte: {at}");
        fs::write(p, &good).unwrap();
        d.maybe_reload();
        assert_eq!((d.len(), d.write_blocked), (1, false), "{at}");
        d.record("k", "two").unwrap();
        assert_eq!(on_disk(p), words(&[("one", 1), ("two", 1)]), "{at}");
    }

    #[test]
    fn a_file_with_anything_unknown_is_never_replaced() {
        let p = temp_path("unknown");
        for bad in [&b""[..], b"{", b"{broken", b"[]", b"{\"version\": 1}", b"{\"version\": 1, \"entries\": [\"\xff\"]}"] {
            assert_refused(&p, bad);
        }
        for version in ["", r#""version": 0,"#, r#""version": 2,"#, r#""version": "1","#, r#""version": null,"#] {
            assert_refused(&p, format!(r#"{{{version} "entries": [{{"keys": "k", "text": "valuable"}}]}}"#).as_bytes());
        }
        assert_refused(&p, br#"{"version": 1, "entries": [], "tombstones": []}"#);
        let good = r#"{"keys": "ok", "text": "keep", "count": 1, "last": 1.5}"#;
        for entry in [
            "null",
            r#"{"keys": "bad", "text": "valuable", "count": "3"}"#,
            r#"{"keys": "bad", "text": "valuable", "count": 0}"#,
            r#"{"keys": "bad", "text": "valuable", "count": -1}"#,
            r#"{"keys": "bad", "text": "valuable", "last": null}"#,
            r#"{"keys": "", "text": "valuable"}"#,
            r#"{"keys": "bad", "text": ""}"#,
            r#"{"keys": "bad"}"#,
            r#"{"keys": "bad", "text": "valuable", "text": "other"}"#,
            r#"{"keys": "bad", "text": "valuable", "context": "x"}"#,
            good, // twice
        ] {
            assert_refused(&p, format!(r#"{{"version": 1, "entries": [{good}, {entry}]}}"#).as_bytes());
        }
        assert_refused(&p, br#"{"version": 1, "entries": [null]}"#);
        // Arrays with the right values in the right order.
        for bad in [
            r#"[1,[{"keys":"k","text":"valuable"}]]"#,
            r#"{"version":1,"entries":[["k","valuable"]]}"#,
            r#"{"version":1,"entries":[["k","valuable",3,123.0]]}"#,
        ] {
            assert_refused(&p, bad.as_bytes());
        }
        cleanup(&p);
    }

    #[test]
    fn a_failed_record_in_a_full_dictionary_drops_no_word() {
        let p = temp_path("full");
        let list: Vec<String> = (0..MAX_ENTRIES).map(|i| format!(r#"{{"keys":"k{i}","text":"w{i}","last":{i}}}"#)).collect();
        let good = format!(r#"{{"version":1,"entries":[{}]}}"#, list.join(","));
        fs::write(&p, &good).unwrap();
        let mut d = UserDict::open(p.clone());
        assert_eq!(d.len(), MAX_ENTRIES);
        let bad = r#"{"version":1,"entries":[null]}"#;
        fs::write(&p, bad).unwrap();
        d.reload();
        for i in 0..MAX_UNSAVED + 2 {
            assert_eq!(d.record(&format!("new{i}"), "new").unwrap_err().kind(), InvalidData);
            assert_eq!(d.len(), MAX_ENTRIES + (i + 1).min(MAX_UNSAVED));
            assert_eq!(d.best_for_review(&format!("new{i}")), (i < MAX_UNSAVED).then_some("new"));
        }
        assert_eq!(d.record("k0", "w0").unwrap_err().kind(), InvalidData);
        assert_eq!(d.entries[&("k0".into(), "w0".into())].count, 2, "a word that is there still counts");
        assert!((0..MAX_ENTRIES).all(|i| d.has(&format!("k{i}"))), "every loaded word stays");
        assert_eq!(fs::read_to_string(&p).unwrap(), bad);
        fs::write(&p, &good).unwrap();
        d.maybe_reload();
        assert_eq!((d.len(), d.has("k0"), d.has("new0")), (MAX_ENTRIES, true, false));
        d.record("new", "new").unwrap();
        assert_eq!((d.len(), d.has("k0"), d.has("k1"), d.has("new")), (MAX_ENTRIES, false, true, true), "a write that works drops the oldest");
        assert_eq!(on_disk(&p).len(), MAX_ENTRIES);
        cleanup(&p);
    }

    #[cfg(feature = "apple-modules")]
    #[test]
    fn a_v2_file_is_never_replaced() {
        let p = temp_path("v2");
        let mut m = crate::personal_memory::PersonalMemory::open(p.clone()).unwrap();
        m.record("k", "valuable", "", None, true).unwrap();
        let v2 = fs::read(&p).unwrap();
        assert_refused(&p, &v2);
        cleanup(&p);
    }

    #[test]
    fn count_and_last_may_be_missing() {
        let p = temp_path("defaults");
        fs::write(&p, r#"{"entries": [{"text": "one", "keys": "k"}, {"keys": "k", "text": "two", "count": 9223372036854775807, "last": 3}], "version": 1}"#).unwrap();
        let mut d = UserDict::open(p.clone());
        d.record("k", "one").unwrap();
        d.record("k", "two").unwrap();
        assert_eq!(on_disk(&p), words(&[("one", 2), ("two", i64::MAX)]));
        cleanup(&p);
    }

    #[test]
    fn a_record_that_could_not_be_read_back_is_refused() {
        let p = temp_path("invalid-record");
        let mut d = open_with(&p, &["one"]);
        let before = fs::read(&p).unwrap();
        for (keys, text) in [("", "x"), ("k", ""), ("", "")] {
            assert_eq!(d.record(keys, text).unwrap_err().kind(), std::io::ErrorKind::InvalidInput);
        }
        d.clock = || f64::NAN;
        assert_eq!(d.record("k", "two").unwrap_err().kind(), std::io::ErrorKind::InvalidInput);
        assert_eq!((d.len(), fs::read(&p).unwrap()), (1, before));
        cleanup(&p);
    }

    #[test]
    fn a_missing_file_is_empty() {
        let p = temp_path("missing");
        let mut d = open_with(&p, &["one"]);
        fs::remove_file(&p).unwrap();
        d.maybe_reload();
        assert_eq!(d.len(), 0);
        d.record("k", "two").unwrap();
        assert_eq!(on_disk(&p), words(&[("two", 1)]));
        cleanup(&p);
    }

    /// `/dev/null` takes every write and refuses fsync, like a disk that fails at the end.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_failed_sync_replaces_nothing() {
        let p = temp_path("sync");
        fs::write(&p, "old").unwrap();
        let tmp = p.with_file_name(".user.json.0123456789abcdef.tmp");
        fs::write(&tmp, "new").unwrap();
        let f = fs::OpenOptions::new().write(true).open("/dev/null").unwrap();
        assert!(finish_replace(&tmp, f, &p, b"new").is_err());
        assert_eq!(fs::read_to_string(&p).unwrap(), "old");
        cleanup(&p);
    }

    /// While one handle tries its replacement again, because another program has the file open, a clear must wait:
    /// else the old words would come back after it.
    #[cfg(windows)]
    #[test]
    fn windows_a_clear_during_a_retried_replacement_is_final() {
        use std::os::windows::fs::OpenOptionsExt;
        let p = temp_path("retried");
        let mut a = open_with(&p, &["sensitive"]);
        let mut b = UserDict::open(p.clone());
        // 1 = others may read, but not replace.
        let reader = fs::OpenOptions::new().read(true).share_mode(1).open(&p).unwrap();
        std::thread::scope(|s| {
            let record = s.spawn(|| a.record("k", "two"));
            std::thread::sleep(Duration::from_millis(100));
            let clear = s.spawn(|| b.clear());
            std::thread::sleep(Duration::from_millis(100));
            assert!(!record.is_finished() && !clear.is_finished());
            drop(reader);
            record.join().unwrap().unwrap();
            assert_eq!(clear.join().unwrap().unwrap(), 2);
        });
        assert_eq!(on_disk(&p), []);
        cleanup(&p);
    }
}
