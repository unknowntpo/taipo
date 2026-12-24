//! Personal dictionary (`~/.local/share/taipo/user.json`, mode 0600, atomic writes, never logged).
//! Same schema as `linux/src/taipo_linux/userdict.py`; matches use exact keys.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_ENTRIES: usize = 20000;
const SINGLE_HAN_MIN_COUNT: i64 = 3;

#[derive(Serialize, Deserialize, Clone, Debug)]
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

#[derive(Serialize, Deserialize)]
struct File {
    version: u32,
    entries: Vec<Entry>,
}

pub struct UserDict {
    pub path: PathBuf,
    entries: BTreeMap<(String, String), Entry>,
    stamp: Option<(SystemTime, u64)>,
    pub clock: fn() -> f64,
    /// Test-only (`fork_in_memory`): `save` keeps the entries in memory and succeeds.
    memory_only: bool,
}

fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

fn stamp(p: &Path) -> Option<(SystemTime, u64)> {
    let m = fs::metadata(p).ok()?;
    Some((m.modified().ok()?, m.len()))
}

impl UserDict {
    pub fn open(path: PathBuf) -> Self {
        let mut d = UserDict { path, entries: BTreeMap::new(), stamp: None, clock: now, memory_only: false };
        d.reload();
        d
    }

    pub fn reload(&mut self) {
        self.entries.clear();
        self.stamp = stamp(&self.path);
        let Ok(text) = fs::read_to_string(&self.path) else { return };
        let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) else { return };
        let Some(list) = v.get("entries").and_then(|e| e.as_array()) else { return };
        for e in list {
            if let Ok(e) = serde_json::from_value::<Entry>(e.clone()) {
                if !e.keys.is_empty() && !e.text.is_empty() && e.count >= 1 {
                    self.entries.insert((e.keys.clone(), e.text.clone()), e);
                }
            }
        }
    }

    pub fn maybe_reload(&mut self) {
        if stamp(&self.path) != self.stamp {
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

    pub fn record(&mut self, keys: &str, text: &str) -> std::io::Result<()> {
        let t = (self.clock)();
        let k = (keys.to_string(), text.to_string());
        if let Some(e) = self.entries.get_mut(&k) {
            e.count += 1;
            e.last = t;
        } else {
            self.entries.insert(k, Entry { keys: keys.into(), text: text.into(), count: 1, last: t });
            if self.entries.len() > MAX_ENTRIES {
                if let Some(old) = self
                    .entries
                    .iter()
                    .min_by(|a, b| a.1.last.partial_cmp(&b.1.last).unwrap())
                    .map(|(k, _)| k.clone())
                {
                    self.entries.remove(&old);
                }
            }
        }
        self.save()
    }

    pub fn clear(&mut self) -> std::io::Result<usize> {
        let n = self.entries.len();
        self.entries.clear();
        self.save()?;
        Ok(n)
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

    fn save(&mut self) -> std::io::Result<()> {
        if self.memory_only {
            return Ok(());
        }
        let dir = self.path.parent().unwrap_or(Path::new("."));
        if !dir.exists() {
            fs::create_dir_all(dir)?;
            let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
        }
        let file = File { version: 1, entries: self.entries.values().cloned().collect() };
        let body = serde_json::to_string_pretty(&file).map_err(std::io::Error::other)? + "\n";
        // A new file every time (O_CREAT|O_EXCL, mode 0600, unpredictable name): an existing file or
        // a planted symlink at the staging name is never opened, so nothing is written through it.
        let (tmp, mut f) = new_temp(dir)?;
        let r = f.write_all(body.as_bytes()).and_then(|_| f.sync_all()).and_then(|_| fs::rename(&tmp, &self.path));
        if r.is_err() {
            let _ = fs::remove_file(&tmp);
        }
        r?;
        self.stamp = stamp(&self.path);
        Ok(())
    }
}

/// Whether `name` is one that `new_temp` makes.
#[cfg(feature = "apple-modules")]
pub(crate) fn is_temp_name(name: &str) -> bool {
    let hex = name.strip_prefix(".user.json.").and_then(|n| n.strip_suffix(".tmp"));
    hex.is_some_and(|h| h.len() == 16 && h.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')))
}

/// Also used by `personal_memory` (Apple user.json v2): the same 0600, O_EXCL, rename-into-place write.
pub(crate) fn new_temp(dir: &Path) -> std::io::Result<(PathBuf, fs::File)> {
    use std::time::{SystemTime, UNIX_EPOCH};
    let seed = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    for i in 0..16u32 {
        let n = (seed ^ ((std::process::id() as u128) << 64)).wrapping_mul(6364136223846793005).wrapping_add(i as u128 * 1442695040888963407);
        let tmp = dir.join(format!(".user.json.{:016x}.tmp", (n >> 32) as u64));
        match fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp) {
            Ok(f) => return Ok((tmp, f)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "no free temp name for user.json"))
}
