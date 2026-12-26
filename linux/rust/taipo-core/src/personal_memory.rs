//! Apple personal memory (`user.json` schema version 2, Spec 048), a pure-Rust port of the Swift
//! `UserDictionary` in `Sources/TaipoCore/UserDictionary.swift`. Item #232 Phase 1 (Spec 062).
//!
//! This is NOT the Linux dictionary (`userdict.rs`, `{version: 1, entries: [keys, text, count, last]}`).
//! The two formats are incompatible, so the Linux code must never open an Apple file and vice versa.
//!
//! Differences from Swift, on purpose:
//! - An unreadable file, corrupt JSON or an unknown version makes `open` fail with a typed error and
//!   leaves the file untouched. Swift moves it aside (`user.json.corrupt-<stamp>`) and starts empty.
//! - Writes are atomic with mode 0600 (Swift's `Data.write(options: .atomic)` leaves 0644).
//! - `Character` counts use a grapheme approximation (base scalar + extending scalars, regional
//!   indicator pairs). It is exact for CJK, ASCII, variation selectors and emoji modifiers.
//! - Error values never carry keys, text, context or JSON snippets (Spec 048 SL11, SL17).
//! - Keys, text and context prefixes compare by Unicode canonical equivalence (NFC), like Swift `String ==`
//!   and `String` dictionary keys. Stored entries keep the original string.
//! - Non-finite timestamps are rejected before any change and before any write (JSON has no NaN).
//! - Files over `MAX_FILE_BYTES` or with invalid UTF-8 anywhere are rejected and left untouched; `save` never
//!   writes a file over `MAX_FILE_BYTES`, so every saved file reopens.
//! - Several handles (threads or processes) may share one path. `save` holds an advisory lock on the parent
//!   directory (on Windows on a lock file in it, see `platform::open_lock`), re-reads the file, and merges another handle's changes three-way against the state this handle
//!   last loaded or wrote: deletions and tombstones from either side win, a tombstone purges matching `.auto`
//!   entries. A persistent `record` / `add_manual_entry` is newer than another handle's plain delete (one that
//!   left no tombstone), so it is written again as a new entry. A file this handle cannot read (corrupt, newer version, too large) is never overwritten; after a
//!   failed `reload` every `save` fails until a `reload` succeeds.
//! - A delete (`forget`, `remove_tombstone`, `clear_auto_entries`, `reset_all`) always writes: it applies to the
//!   merged state under the lock, so it also covers what other handles wrote before the lock. When it fails,
//!   neither the disk nor this handle's memory has changed. Only `record` and `add_manual_entry` can stay in memory.
//! - A process killed during `save` leaves a temp file with user text. The next `open`, `reload` or `save` of
//!   any handle removes it (see `sweep_orphans`).

use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::hash::{BuildHasher, Hash, Hasher};
use std::io::Read;
#[cfg(all(test, unix))]
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const SCHEMA_VERSION: i64 = 2;
pub const DEFAULT_HALF_LIFE_SECONDS: f64 = 14.0 * 86_400.0;
pub const ACTIVE_THRESHOLD: f64 = 0.25;
pub const MAX_AUTO_ENTRIES: usize = 2_000;
pub const MAX_TOMBSTONES: usize = 500;
pub const SINGLE_SYLLABLE_GLOBAL_MIN_COUNT: i64 = 3;
pub const SINGLE_SYLLABLE_GLOBAL_MIN_DAYS: i64 = 2;
/// Largest user.json `open` / `reload` / `save` reads (2,000 entries + 500 tombstones are well under 2 MB).
pub const MAX_FILE_BYTES: u64 = 16 * 1024 * 1024;
/// Context matching needs only the last 1–2 characters; only this many trailing scalars are inspected.
pub const CONTEXT_TAIL_SCALARS: usize = 32;
/// Longest wait for the directory lock; then the call fails with `Io { kind: "TimedOut" }`. A keyboard must
/// not hang on a lock held by a suspended process.
pub const LOCK_TIMEOUT: Duration = crate::platform::LOCK_TIMEOUT;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Language {
    Zh,
    En,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Origin {
    Auto,
    Manual,
}

/// One entry. Fields are in sorted-key order, like Swift's `JSONEncoder` with `.sortedKeys`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonalEntry {
    pub context_prefix: String,
    pub count: i64,
    /// Seconds since 1970 (Swift `dateEncodingStrategy = .secondsSince1970`).
    pub created_at: f64,
    pub distinct_days: i64,
    /// Uppercase RFC 4122 string, as Swift `UUID.uuidString` writes it.
    pub id: String,
    pub keys: String,
    pub language: Language,
    pub last_used_at: f64,
    pub last_used_day: i64,
    pub origin: Origin,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonalTombstone {
    pub created_at: f64,
    pub id: String,
    pub keys: String,
    pub text: String,
}

/// Swift `UserDictionary.Word`: `origin` and `lastUsedAt` are optional on disk.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Word {
    pub keys: String,
    pub language: Language,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_used_at: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<Origin>,
    pub text: String,
}

/// Every key is required, like Swift's synthesized `Codable` for `FileV2`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct FileV2 {
    entries: Vec<PersonalEntry>,
    tombstones: Vec<PersonalTombstone>,
    version: i64,
    words: Vec<Word>,
}

impl Default for FileV2 {
    fn default() -> Self {
        FileV2 { entries: vec![], tombstones: vec![], version: SCHEMA_VERSION, words: vec![] }
    }
}

#[derive(Deserialize)]
struct FileV1 {
    choices: BTreeMap<String, String>,
    words: Vec<WordV1>,
}

#[derive(Deserialize)]
struct WordV1 {
    text: String,
    language: Language,
    keys: String,
}

/// No variant carries user text, keys, context or serde messages.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MemoryError {
    /// Reading or writing failed; `kind` is `std::io::ErrorKind` as text.
    Io { kind: String },
    /// The file is not valid user.json JSON (or an entry has an invalid UUID).
    Corrupt,
    UnsupportedVersion { version: i64 },
    /// The file is larger than `MAX_FILE_BYTES`.
    TooLarge,
    /// A timestamp (fixed clock or stored value) is NaN or infinite.
    InvalidTimestamp,
    /// The last `reload` failed or the file on disk cannot be read, so this handle must not overwrite it.
    WriteBlocked,
}

impl std::fmt::Display for MemoryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            MemoryError::Io { kind } => write!(f, "user dictionary io error: {kind}"),
            MemoryError::Corrupt => write!(f, "user dictionary corrupt json"),
            MemoryError::UnsupportedVersion { version } => write!(f, "user dictionary unknown schema version {version}"),
            MemoryError::TooLarge => write!(f, "user dictionary file too large"),
            MemoryError::InvalidTimestamp => write!(f, "user dictionary timestamp is not finite"),
            MemoryError::WriteBlocked => write!(f, "user dictionary write blocked: the file on disk is unreadable or newer"),
        }
    }
}

impl std::error::Error for MemoryError {}

fn io_err(e: std::io::Error) -> MemoryError {
    MemoryError::Io { kind: format!("{:?}", e.kind()) }
}

#[derive(Debug, Clone, PartialEq)]
pub enum RecordResult {
    Recorded { id: String },
    BlockedByTombstone,
}

/// Swift `newWord`: a word the bundled lexicon lacks, stored in `words` next to the entry.
#[derive(Clone, Debug, PartialEq)]
pub struct NewWord {
    pub text: String,
    pub language: Language,
    pub keys: String,
}

/// One `record` / `add_manual_entry` call. `save` uses it to write the call again when the merge dropped its entry.
struct NewUse {
    entry: PersonalEntry,
    nk: String,
    nctx: String,
    nt: String,
    word: Option<NewWord>,
}

impl NewUse {
    fn new(
        origin: Origin,
        keys: &str,
        context_prefix: String,
        text: &str,
        language: Language,
        now: f64,
        word: Option<NewWord>,
    ) -> NewUse {
        let (nk, nt) = tomb_key(keys, text);
        let nctx = nfc(&context_prefix).into_owned();
        let entry = PersonalEntry {
            id: random_uuid(),
            keys: keys.into(),
            context_prefix,
            text: text.into(),
            language,
            origin,
            count: 1,
            created_at: now,
            last_used_at: now,
            distinct_days: 1,
            last_used_day: utc_day(now),
        };
        NewUse { entry, nk, nctx, nt, word }
    }

    fn bump(&self, e: &mut PersonalEntry) {
        let (now, day) = (self.entry.last_used_at, self.entry.last_used_day);
        e.count = e.count.saturating_add(1);
        if day > e.last_used_day {
            e.distinct_days = e.distinct_days.saturating_add(1);
            e.last_used_day = day;
        }
        e.last_used_at = now;
    }

    fn matches(&self, e: &PersonalEntry) -> bool {
        e.origin == self.entry.origin
            && nfc(&e.keys) == self.nk.as_str()
            && nfc(&e.context_prefix) == self.nctx.as_str()
            && nfc(&e.text) == self.nt.as_str()
    }

    /// Swift `upsertWord`.
    fn upsert_word(&self, words: &mut Vec<Word>) {
        let Some(w) = &self.word else { return };
        let (origin, now) = (self.entry.origin, self.entry.last_used_at);
        let found = words.iter_mut().find(|x| x.language == w.language && same_text(&x.keys, &w.keys) && same_text(&x.text, &w.text));
        if let Some(x) = found {
            if origin == Origin::Manual {
                x.origin = Some(origin);
            }
            x.last_used_at = Some(now);
        } else {
            words.push(Word { keys: w.keys.clone(), language: w.language, last_used_at: Some(now), origin: Some(origin), text: w.text.clone() });
        }
    }

    /// Puts this use into a merged file that lost it: another handle deleted the entry without a tombstone
    /// before this call. The entry starts over (count 1, new id); the deleted history stays deleted. A
    /// tombstone keeps blocking an automatic entry. Returns the id of the entry that holds this use.
    fn reapply(&self, f: &mut FileV2) -> Option<String> {
        if self.entry.origin == Origin::Auto && f.tombstones.iter().any(|t| nfc(&t.keys) == self.nk.as_str() && nfc(&t.text) == self.nt.as_str()) {
            return None;
        }
        self.upsert_word(&mut f.words);
        if let Some(e) = f.entries.iter().find(|e| self.matches(e)) {
            return Some(e.id.clone());
        }
        f.entries.push(self.entry.clone());
        Some(self.entry.id.clone())
    }
}

/// One delete call. It runs on the merged state under the lock. Entries and tombstones match by word, not by id:
/// another handle may have replaced the record this handle knows with one that has another id.
enum Delete<'a> {
    /// `tombstone` is the id and time of the new one.
    Entry { id: &'a str, tombstone: Option<(String, f64)> },
    Tombstone { id: &'a str },
    Auto,
    All,
}

impl Delete<'_> {
    /// `f` is `ours` (this handle's memory) merged with `disk`. `false` when there was nothing to delete; `f` is then
    /// unchanged. `disk` counts too: it may have an entry that this handle has not loaded or has pruned.
    fn apply(&self, f: &mut FileV2, ours: &FileV2, disk: &FileV2) -> bool {
        match self {
            Delete::Entry { id, tombstone } => {
                let Some(e) = ours.entries.iter().chain(&disk.entries).find(|e| e.id == *id) else { return false };
                let same_word = |keys: &str, text: &str| same_text(keys, &e.keys) && same_text(text, &e.text);
                let covers = |x: &PersonalEntry| {
                    same_word(&x.keys, &x.text)
                        && (x.origin == e.origin && same_text(&x.context_prefix, &e.context_prefix)
                            || tombstone.is_some() && x.origin == Origin::Auto)
                };
                if tombstone.is_none() && !f.entries.iter().chain(&disk.entries).any(covers) {
                    return false;
                }
                f.entries.retain(|x| !covers(x));
                if let Some((id, now)) = tombstone {
                    put_tombstone(&mut f.tombstones, id.clone(), &e.keys, &e.text, *now);
                }
                if tombstone.is_some() || !f.entries.iter().any(|x| same_word(&x.keys, &x.text)) {
                    f.words.retain(|w| is_manual(w) || !same_word(&w.keys, &w.text));
                }
                true
            }
            Delete::Tombstone { id } => {
                let Some(t) = ours.tombstones.iter().chain(&disk.tombstones).find(|t| t.id == *id) else { return false };
                let before = f.tombstones.len();
                f.tombstones.retain(|x| !(same_text(&x.keys, &t.keys) && same_text(&x.text, &t.text)));
                f.tombstones.len() < before
            }
            Delete::Auto => {
                f.entries.retain(|e| e.origin != Origin::Auto);
                f.words.retain(is_manual);
                true
            }
            Delete::All => {
                *f = FileV2::default();
                true
            }
        }
    }
}

/// Writes a tombstone in place of the ones for the same word; its time is the latest of theirs and `now`. The oldest
/// others go at `MAX_TOMBSTONES`, never this one. At the cap, if the clock is behind, it gets a time after the
/// others, so that the next tombstone does not evict it either.
fn put_tombstone(tombs: &mut Vec<PersonalTombstone>, id: String, keys: &str, text: &str, now: f64) {
    let mut created_at = now;
    tombs.retain(|t| {
        let same = same_text(&t.keys, keys) && same_text(&t.text, text);
        if same {
            created_at = created_at.max(t.created_at);
        }
        !same
    });
    keep_newest(tombs, MAX_TOMBSTONES - 1);
    if tombs.len() == MAX_TOMBSTONES - 1 {
        let latest = tombs.iter().fold(f64::NEG_INFINITY, |l, t| l.max(t.created_at));
        if created_at <= latest {
            // From 2^53 on, `latest + 1.0` can be `latest` again.
            created_at = (latest + 1.0).max(latest.next_up());
        }
        if !created_at.is_finite() {
            // Nothing is later than `f64::MAX`: take it and move down only those in the way, in the same order.
            // The first one that is already earlier ends it, so ordinary times never change.
            created_at = f64::MAX;
            tombs.sort_by(oldest_first);
            let mut next = created_at;
            for t in tombs.iter_mut().rev() {
                if t.created_at < next {
                    break;
                }
                next = next.next_down();
                t.created_at = next;
            }
        }
    }
    tombs.push(PersonalTombstone { id, keys: keys.into(), text: text.into(), created_at });
}

fn keep_newest(tombs: &mut Vec<PersonalTombstone>, max: usize) {
    if tombs.len() > max {
        tombs.sort_by(oldest_first);
        tombs.drain(..tombs.len() - max);
    }
}

fn oldest_first(a: &PersonalTombstone, b: &PersonalTombstone) -> std::cmp::Ordering {
    a.created_at.total_cmp(&b.created_at).then_with(|| a.id.cmp(&b.id))
}

/// The call a save belongs to.
#[derive(Clone, Copy)]
enum Change<'a> {
    None,
    Use(&'a NewUse),
    Delete(&'a Delete<'a>),
}

/// NFC comparison keys of one entry, same index as `FileV2::entries`. A field is `None` when the stored
/// string is already NFC (almost always), so the common case costs no extra string.
#[derive(Clone, Debug)]
struct Norm {
    keys: Option<String>,
    ctx: Option<String>,
    text: Option<String>,
    /// A tombstone matches `(keys, text)`; computed by `rebuild_indexes` so lookups never scan tombstones.
    tombstoned: bool,
}

fn owned_if_changed(c: Cow<'_, str>) -> Option<String> {
    match c {
        Cow::Borrowed(_) => None,
        Cow::Owned(s) => Some(s),
    }
}

impl Norm {
    fn of(e: &PersonalEntry, tombstones: &HashSet<(String, String)>) -> Norm {
        let n = Norm {
            keys: owned_if_changed(nfc(&e.keys)),
            ctx: owned_if_changed(nfc(&e.context_prefix)),
            text: owned_if_changed(nfc(&e.text)),
            tombstoned: false,
        };
        let tombstoned = tombstones.contains(&(n.keys(e).to_string(), n.text(e).to_string()));
        Norm { tombstoned, ..n }
    }

    fn keys<'a>(&'a self, e: &'a PersonalEntry) -> &'a str {
        self.keys.as_deref().unwrap_or(&e.keys)
    }

    fn ctx<'a>(&'a self, e: &'a PersonalEntry) -> &'a str {
        self.ctx.as_deref().unwrap_or(&e.context_prefix)
    }

    fn text<'a>(&'a self, e: &'a PersonalEntry) -> &'a str {
        self.text.as_deref().unwrap_or(&e.text)
    }
}

/// What this handle last loaded from or wrote to disk: the merge base for `save`.
#[derive(Default)]
struct Base {
    /// `None` = no file. Otherwise length and content hash of the bytes.
    disk: Option<(usize, u64)>,
    /// 64-bit hash of an entry id → hash of the entry's content (hashes keep the base small).
    entries: HashMap<u64, u64>,
    /// Hash of a word's `word_id` → hash of the word's content, and whether it was a manual word.
    words: HashMap<u64, (u64, bool)>,
}

impl Base {
    fn of(f: &FileV2, disk: Option<(usize, u64)>) -> Base {
        Base {
            disk,
            entries: f.entries.iter().map(|e| (content_hash(e.id.as_str()), entry_hash(e))).collect(),
            words: f.words.iter().map(|w| (content_hash(&word_id(w)), (word_hash(w), is_manual(w)))).collect(),
        }
    }
}

/// One look at user.json.
struct Disk {
    file: Option<FileV2>,
    sig: Option<(usize, u64)>,
    /// Another handle wrote since this one last loaded or wrote the file.
    changed: bool,
}

impl Disk {
    /// What to merge in.
    fn changed(&self) -> Option<&FileV2> {
        self.file.as_ref().filter(|_| self.changed)
    }
}

pub struct PersonalMemory {
    pub path: PathBuf,
    fixed_now: Option<f64>,
    file: FileV2,
    norms: Vec<Norm>,
    entries_by_keys: BTreeMap<String, Vec<usize>>,
    tombstone_keys: HashSet<(String, String)>,
    base: Base,
    /// Set by a failed `reload` (or an unreadable file seen by `save`); cleared by a successful `reload`.
    write_blocked: bool,
}

// MARK: - helpers

/// NFC form; borrows when `s` is already NFC (ASCII and almost all CJK), so lookups do not allocate.
pub fn nfc(s: &str) -> Cow<'_, str> {
    use unicode_normalization::{is_nfc_quick, IsNormalized, UnicodeNormalization};
    if s.is_ascii() || is_nfc_quick(s.chars()) == IsNormalized::Yes {
        Cow::Borrowed(s)
    } else {
        Cow::Owned(s.nfc().collect())
    }
}

/// Swift `String ==`: canonical equivalence.
pub fn same_text(a: &str, b: &str) -> bool {
    a == b || nfc(a) == nfc(b)
}

fn tomb_key(keys: &str, text: &str) -> (String, String) {
    (nfc(keys).into_owned(), nfc(text).into_owned())
}

/// The last `CONTEXT_TAIL_SCALARS` scalars of `s` (O(window), never a copy of the whole string).
pub fn context_tail(s: &str) -> &str {
    match s.char_indices().rev().nth(CONTEXT_TAIL_SCALARS - 1) {
        Some((i, _)) => &s[i..],
        None => s,
    }
}

pub fn utc_day(t: f64) -> i64 {
    (t / 86_400.0).floor() as i64
}

pub fn infer_language(text: &str) -> Language {
    if text.is_ascii() {
        Language::En
    } else {
        Language::Zh
    }
}

fn is_extend(c: char) -> bool {
    matches!(c as u32,
        0x0300..=0x036F | 0x1AB0..=0x1AFF | 0x1DC0..=0x1DFF | 0x20D0..=0x20FF | 0xFE20..=0xFE2F
        | 0xFE00..=0xFE0F | 0xE0100..=0xE01EF | 0x200D | 0x1F3FB..=0x1F3FF | 0xE0020..=0xE007F)
}

fn is_regional_indicator(c: char) -> bool {
    (0x1F1E6..=0x1F1FF).contains(&(c as u32))
}

/// Approximate Swift `Character`s: a base scalar plus its extending scalars; regional indicators pair.
pub fn graphemes(s: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut start: Option<usize> = None;
    let mut prev_ri = false;
    let mut prev_zwj = false;
    for (i, c) in s.char_indices() {
        let joins = match start {
            None => false,
            Some(_) => is_extend(c) || (prev_ri && is_regional_indicator(c)) || (prev_zwj && !is_extend(c) && (c as u32) >= 0x1F000),
        };
        if !joins {
            if let Some(st) = start {
                out.push(&s[st..i]);
            }
            start = Some(i);
            prev_ri = is_regional_indicator(c);
        } else {
            prev_ri = false;
        }
        prev_zwj = c == '\u{200D}';
    }
    if let Some(st) = start {
        out.push(&s[st..]);
    }
    out
}

pub fn char_count(s: &str) -> usize {
    graphemes(s).len()
}

pub fn is_single_syllable_zh(text: &str, language: Language) -> bool {
    language == Language::Zh && char_count(text) == 1
}

pub fn effective_weight(count: i64, last_used_at: f64, now: f64, half_life_seconds: f64) -> f64 {
    let age = (now - last_used_at).max(0.0);
    count as f64 * 0.5f64.powf(age / half_life_seconds)
}

fn is_cjk_scalar(v: u32) -> bool {
    matches!(v,
        0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0x20000..=0x2A6DF | 0x2A700..=0x2B73F
        | 0x2B740..=0x2B81F | 0x2B820..=0x2CEAF | 0x2CEB0..=0x2EE5F | 0x2F800..=0x2FA1F | 0x30000..=0x323AF)
}

fn is_cjk_ideograph(g: &str) -> bool {
    let mut it = g.chars();
    match it.next() {
        Some(c) if is_cjk_scalar(c as u32) => {
            it.all(|c| matches!(c as u32, 0xFE00..=0xFE0F | 0xE0100..=0xE01EF))
        }
        _ => false,
    }
}

/// `(ctx2, ctx1)`: the last 1–2 trailing CJK ideographs, or `("", "")` when the last character is not CJK.
pub fn normalize_context(preceding: &str) -> (String, String) {
    let g = graphemes(context_tail(preceding));
    let Some(last) = g.last() else { return (String::new(), String::new()) };
    if !is_cjk_ideograph(last) {
        return (String::new(), String::new());
    }
    if g.len() >= 2 && is_cjk_ideograph(g[g.len() - 2]) {
        return (format!("{}{}", g[g.len() - 2], last), last.to_string());
    }
    (String::new(), last.to_string())
}

pub fn extract_context_prefix(preceding: &str) -> String {
    let (c2, c1) = normalize_context(preceding);
    if !c2.is_empty() {
        c2
    } else {
        c1
    }
}

fn format_uuid(b: [u8; 16]) -> String {
    let h: String = b.iter().map(|x| format!("{x:02X}")).collect();
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

pub fn is_valid_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 36
        && b.iter().enumerate().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => *c == b'-',
            _ => c.is_ascii_hexdigit(),
        })
}

/// Random RFC 4122 v4 UUID. `RandomState` is seeded from the OS once per process; a counter makes every call distinct.
fn random_uuid() -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let rs = std::collections::hash_map::RandomState::new();
    let mut out = [0u8; 16];
    for half in 0..2u64 {
        let mut h = rs.build_hasher();
        h.write_u64(n);
        h.write_u64(half);
        h.write_u128(SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0));
        out[(half as usize) * 8..(half as usize) * 8 + 8].copy_from_slice(&h.finish().to_be_bytes());
    }
    out[6] = (out[6] & 0x0F) | 0x40;
    out[8] = (out[8] & 0x3F) | 0x80;
    format_uuid(out)
}

/// FIPS 180-4 SHA-256 (only for deterministic v1 → v2 migration UUIDs, same as Swift).
fn sha256(msg: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    let mut h: [u32; 8] =
        [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
    let mut b = msg.to_vec();
    let bit_len = (msg.len() as u64).wrapping_mul(8);
    b.push(0x80);
    while b.len() % 64 != 56 {
        b.push(0);
    }
    b.extend_from_slice(&bit_len.to_be_bytes());
    let mut w = [0u32; 64];
    for chunk in b.chunks(64) {
        for i in 0..16 {
            w[i] = u32::from_be_bytes([chunk[i * 4], chunk[i * 4 + 1], chunk[i * 4 + 2], chunk[i * 4 + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let mut v = h;
        for i in 0..64 {
            let s1 = v[4].rotate_right(6) ^ v[4].rotate_right(11) ^ v[4].rotate_right(25);
            let ch = (v[4] & v[5]) ^ (!v[4] & v[6]);
            let t1 = v[7].wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = v[0].rotate_right(2) ^ v[0].rotate_right(13) ^ v[0].rotate_right(22);
            let maj = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
            let t2 = s0.wrapping_add(maj);
            v = [t1.wrapping_add(t2), v[0], v[1], v[2], v[3].wrapping_add(t1), v[4], v[5], v[6]];
        }
        for i in 0..8 {
            h[i] = h[i].wrapping_add(v[i]);
        }
    }
    let mut out = [0u8; 32];
    for (i, x) in h.iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&x.to_be_bytes());
    }
    out
}

/// Swift `UserDictionary.deterministicMigrationUUID(kind:keys:text:)`.
pub fn deterministic_migration_uuid(kind: &str, keys: &str, text: &str) -> String {
    let d = sha256(format!("taipo.userdict.v1:{kind}\0{keys}\0{text}").as_bytes());
    let mut b = [0u8; 16];
    b.copy_from_slice(&d[..16]);
    b[6] = (b[6] & 0x0F) | 0x50;
    b[8] = (b[8] & 0x3F) | 0x80;
    format_uuid(b)
}

fn system_now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

/// Swift `pickBest` order: highest weight, then latest `lastUsedAt`, then the larger uuid string.
/// `total_cmp` makes it a total order even for values that validation should already have rejected.
fn rank_cmp(a: (&PersonalEntry, f64), b: (&PersonalEntry, f64)) -> std::cmp::Ordering {
    b.1.total_cmp(&a.1).then_with(|| b.0.last_used_at.total_cmp(&a.0.last_used_at)).then_with(|| b.0.id.cmp(&a.0.id))
}

fn better(a: (&PersonalEntry, f64), b: (&PersonalEntry, f64)) -> bool {
    rank_cmp(a, b) == std::cmp::Ordering::Less
}

fn content_hash<T: Hash + ?Sized>(v: &T) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    v.hash(&mut h);
    h.finish()
}

fn entry_hash(e: &PersonalEntry) -> u64 {
    content_hash(&(
        &e.id, &e.keys, &e.context_prefix, &e.text, e.language as u8, e.origin as u8, e.count,
        e.created_at.to_bits(), e.last_used_at.to_bits(), e.distinct_days, e.last_used_day,
    ))
}

fn word_key(w: &Word) -> (String, String) {
    tomb_key(&w.keys, &w.text)
}

/// What makes two words the same one, as in `NewUse::upsert_word`.
fn word_id(w: &Word) -> (Language, (String, String)) {
    (w.language, word_key(w))
}

fn is_manual(w: &Word) -> bool {
    w.origin == Some(Origin::Manual)
}

fn word_hash(w: &Word) -> u64 {
    content_hash(&(&w.keys, &w.text, w.language as u8, w.last_used_at.map(f64::to_bits), w.origin.map(|o| o as u8)))
}

fn file_is_valid(f: &FileV2) -> bool {
    f.entries.iter().all(|e| {
        e.created_at.is_finite() && e.last_used_at.is_finite() && e.count >= 0 && e.distinct_days >= 0 && is_valid_uuid(&e.id)
    }) && f.tombstones.iter().all(|t| t.created_at.is_finite() && is_valid_uuid(&t.id))
        && f.words.iter().all(|w| w.last_used_at.map_or(true, f64::is_finite))
}

fn check_now(now: f64) -> Result<f64, MemoryError> {
    if now.is_finite() {
        Ok(now)
    } else {
        Err(MemoryError::InvalidTimestamp)
    }
}

/// Reads at most `MAX_FILE_BYTES`; `None` when the file does not exist.
fn read_bounded(path: &Path) -> Result<Option<Vec<u8>>, MemoryError> {
    let f = match crate::platform::retry_busy(|| fs::File::open(path)) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(io_err(e)),
    };
    if f.metadata().map_err(io_err)?.len() > MAX_FILE_BYTES {
        return Err(MemoryError::TooLarge);
    }
    let mut bytes = Vec::new();
    f.take(MAX_FILE_BYTES + 1).read_to_end(&mut bytes).map_err(io_err)?;
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(MemoryError::TooLarge);
    }
    Ok(Some(bytes))
}

fn disk_sig(bytes: &[u8]) -> (usize, u64) {
    (bytes.len(), content_hash(bytes))
}

/// `platform::lock_dir` with this module's error.
fn lock_dir(dir: &Path, exclusive: bool) -> Result<fs::File, MemoryError> {
    crate::platform::lock_dir(dir, exclusive).map_err(io_err)
}

/// Removes the temp files of writers that died before their rename. They hold user text. The caller must hold
/// the directory lock, shared or exclusive: a live writer creates and renames its temp file under the exclusive
/// lock, so any temp file that is here now has no owner. Best effort: a file that cannot be removed stays.
fn sweep_orphans(dir: &Path) {
    let Ok(list) = fs::read_dir(dir) else { return };
    for e in list.flatten() {
        if e.file_name().to_str().is_some_and(crate::userdict::is_temp_name) && e.file_type().is_ok_and(|t| t.is_file()) {
            let _ = fs::remove_file(e.path());
        }
    }
}

/// Three-way merge of `ours` (this handle) and `theirs` (disk) against `base` (what this handle last saw).
/// Deletions from either side win; a changed record wins over an unchanged one; when both changed, the
/// later `lastUsedAt` (then higher count) wins. Every tombstone purges matching `.auto` entries and words.
/// Two handles that each learned the same word create two entries with the same NFC (keys, context, text,
/// origin); only the later one (then higher count, then larger id) is kept.
/// Deletions never take a word that the other handle has made manual since: they were about an automatic one.
/// The tombstones are theirs: every call that changes one writes it at once, so `ours` never has an unsaved one.
/// For the same reason, the only records that `ours` has deleted are those that `prune_file` dropped.
fn merge(base: &Base, ours: &FileV2, theirs: &FileV2) -> FileV2 {
    let their_entries: HashMap<&str, &PersonalEntry> = theirs.entries.iter().map(|e| (e.id.as_str(), e)).collect();
    let our_ids: HashSet<&str> = ours.entries.iter().map(|e| e.id.as_str()).collect();
    let mut entries = Vec::with_capacity(ours.entries.len().max(theirs.entries.len()));
    for o in &ours.entries {
        match (base.entries.get(&content_hash(o.id.as_str())), their_entries.get(o.id.as_str())) {
            (Some(_), None) => {} // deleted by the other handle
            (Some(&b), Some(t)) => {
                let (oc, tc) = (entry_hash(o) != b, entry_hash(t) != b);
                let pick = if !oc {
                    *t
                } else if !tc {
                    o
                } else if (t.last_used_at, t.count) > (o.last_used_at, o.count) {
                    *t
                } else {
                    o
                };
                entries.push(pick.clone());
            }
            (None, Some(t)) if (t.last_used_at, t.count) > (o.last_used_at, o.count) => entries.push((*t).clone()),
            (None, _) => entries.push(o.clone()),
        }
    }
    for t in &theirs.entries {
        if !our_ids.contains(t.id.as_str()) && !base.entries.contains_key(&content_hash(t.id.as_str())) {
            entries.push(t.clone()); // added by the other handle
        }
    }

    let mut tombs = theirs.tombstones.clone();
    // One tombstone per (keys, text): the newest wins.
    tombs.sort_by(|a, b| b.created_at.total_cmp(&a.created_at).then_with(|| b.id.cmp(&a.id)));
    let mut seen = HashSet::new();
    tombs.retain(|t| seen.insert(tomb_key(&t.keys, &t.text)));
    keep_newest(&mut tombs, MAX_TOMBSTONES);

    let their_words: HashMap<_, &Word> = theirs.words.iter().map(|w| (word_id(w), w)).collect();
    let mut our_word_ids = HashSet::new();
    let mut words = Vec::new();
    for o in &ours.words {
        let id = word_id(o);
        match (base.words.get(&content_hash(&id)), their_words.get(&id)) {
            (Some(&(_, was_manual)), None) if was_manual || !is_manual(o) => {} // deleted by the other handle
            (_, None) => words.push(o.clone()),
            (Some(&(b, _)), Some(t)) if word_hash(o) == b => words.push((*t).clone()),
            (Some(&(b, _)), Some(t)) if word_hash(t) == b => words.push(o.clone()),
            (_, Some(t)) => {
                // Both changed it: the later use, and manual if either side added it by hand.
                let mut w = if t.last_used_at > o.last_used_at { (*t).clone() } else { o.clone() };
                if is_manual(o) || is_manual(t) {
                    w.origin = Some(Origin::Manual);
                }
                words.push(w);
            }
        }
        our_word_ids.insert(id);
    }
    for t in &theirs.words {
        let id = word_id(t);
        let b = base.words.get(&content_hash(&id));
        if !our_word_ids.contains(&id) && b.map_or(true, |b| is_manual(t) && !b.1) {
            our_word_ids.insert(id);
            words.push(t.clone());
        }
    }

    let blocked: HashSet<(String, String)> = tombs.iter().map(|t| tomb_key(&t.keys, &t.text)).collect();
    entries.retain(|e| !(e.origin == Origin::Auto && blocked.contains(&tomb_key(&e.keys, &e.text))));
    words.retain(|w| !(w.origin.unwrap_or(Origin::Auto) == Origin::Auto && blocked.contains(&word_key(w))));
    let mut unique: Vec<PersonalEntry> = Vec::with_capacity(entries.len());
    let mut slot: HashMap<(String, String, String, Origin), usize> = HashMap::new();
    for e in entries {
        let (k, t) = tomb_key(&e.keys, &e.text);
        match slot.entry((k, nfc(&e.context_prefix).into_owned(), t, e.origin)) {
            std::collections::hash_map::Entry::Occupied(o) => {
                let kept = &mut unique[*o.get()];
                if (e.last_used_at, e.count, &e.id) > (kept.last_used_at, kept.count, &kept.id) {
                    *kept = e;
                }
            }
            std::collections::hash_map::Entry::Vacant(v) => {
                v.insert(unique.len());
                unique.push(e);
            }
        }
    }
    FileV2 { entries: unique, tombstones: tombs, version: SCHEMA_VERSION, words }
}

/// The JSON `save` writes (pretty, sorted keys). Fails instead of writing `null` for a non-finite time.
fn encode(f: &FileV2) -> Result<String, MemoryError> {
    if !file_is_valid(f) {
        return Err(MemoryError::InvalidTimestamp);
    }
    serde_json::to_string_pretty(f).map_err(|_| MemoryError::Corrupt)
}

/// Keeps every manual entry and at most `MAX_AUTO_ENTRIES` active `.auto` entries; `true` when it changed `file`.
/// `keep` is the id of the entry the current call wrote: it is never the one to go, so a returned id is live.
fn prune_file(file: &mut FileV2, now: f64, keep: Option<&str>) -> bool {
    let kept = |e: &PersonalEntry| Some(e.id.as_str()) == keep;
    let auto_count = file.entries.iter().filter(|e| e.origin == Origin::Auto).count();
    if auto_count <= MAX_AUTO_ENTRIES {
        return false;
    }
    let manual: Vec<PersonalEntry> = file.entries.iter().filter(|e| e.origin == Origin::Manual).cloned().collect();
    let active: Vec<PersonalEntry> = file
        .entries
        .iter()
        .filter(|e| e.origin == Origin::Auto && (kept(e) || PersonalMemory::weight_of(e, now) >= ACTIVE_THRESHOLD))
        .cloned()
        .collect();
    let auto = if active.len() <= MAX_AUTO_ENTRIES {
        active
    } else {
        let mut w: Vec<(PersonalEntry, f64)> = active.into_iter().map(|e| { let x = PersonalMemory::weight_of(&e, now); (e, x) }).collect();
        w.sort_by(|a, b| {
            kept(&a.0).cmp(&kept(&b.0)).then(a.1.total_cmp(&b.1)).then(a.0.last_used_at.total_cmp(&b.0.last_used_at)).then_with(|| a.0.id.cmp(&b.0.id))
        });
        let excess = w.len() - MAX_AUTO_ENTRIES;
        w.drain(..excess);
        w.into_iter().map(|(e, _)| e).collect()
    };
    file.entries = manual.into_iter().chain(auto).collect();
    let surviving: HashSet<(String, String)> =
        file.entries.iter().map(|e| tomb_key(&e.keys, &e.text)).collect();
    file.words.retain(|w| !(w.origin.unwrap_or(Origin::Auto) == Origin::Auto && !surviving.contains(&word_key(w))));
    true
}

fn pick_best<'a>(items: impl Iterator<Item = (&'a PersonalEntry, f64)>) -> Option<(&'a PersonalEntry, f64)> {
    let mut best: Option<(&PersonalEntry, f64)> = None;
    for it in items {
        if best.map_or(true, |b| better(it, b)) {
            best = Some(it);
        }
    }
    best
}

impl PersonalMemory {
    /// Loads `path` (missing file = empty). Never modifies the file on failure.
    pub fn open(path: PathBuf) -> Result<PersonalMemory, MemoryError> {
        Self::open_with_now(path, None)
    }

    /// `open` with a fixed clock already set, so a v1 migration is stamped with `now` (deterministic tests).
    pub fn open_with_now(path: PathBuf, now: Option<f64>) -> Result<PersonalMemory, MemoryError> {
        if let Some(t) = now {
            check_now(t)?;
        }
        let mut m = PersonalMemory {
            path,
            fixed_now: now,
            file: FileV2::default(),
            norms: vec![],
            entries_by_keys: BTreeMap::new(),
            tombstone_keys: HashSet::new(),
            base: Base::default(),
            write_blocked: false,
        };
        m.reload()?;
        Ok(m)
    }

    /// Fixed clock for deterministic tests and parity checks (`None` = system clock). NaN or infinity is
    /// rejected and the clock is left unchanged.
    pub fn set_now(&mut self, now: Option<f64>) -> Result<(), MemoryError> {
        if let Some(t) = now {
            check_now(t)?;
        }
        self.fixed_now = now;
        Ok(())
    }

    pub fn now(&self) -> f64 {
        self.fixed_now.unwrap_or_else(system_now)
    }

    fn checked_now(&self) -> Result<f64, MemoryError> {
        check_now(self.now())
    }

    /// `true` after a failed `reload` (or an unreadable disk file seen by `save`): `save` fails until a
    /// `reload` succeeds.
    pub fn is_write_blocked(&self) -> bool {
        self.write_blocked
    }

    fn dir(&self) -> &Path {
        match self.path.parent() {
            Some(d) if !d.as_os_str().is_empty() => d,
            _ => Path::new("."),
        }
    }

    /// Re-reads the file. On failure the in-memory state is kept for reading, and writes are blocked until a
    /// later `reload` succeeds, so stale state never replaces a file this handle cannot read.
    pub fn reload(&mut self) -> Result<(), MemoryError> {
        let r = self.reload_inner();
        self.write_blocked = r.is_err();
        r
    }

    fn reload_inner(&mut self) -> Result<(), MemoryError> {
        let now = self.checked_now()?;
        let lock = match lock_dir(self.dir(), false) {
            Ok(l) => Some(l),
            Err(_) if !self.dir().exists() => None, // no directory yet: no file
            Err(e) => return Err(e),
        };
        if lock.is_some() {
            sweep_orphans(self.dir());
        }
        let bytes = read_bounded(&self.path)?;
        // Release before the slow part. Waiters poll and do not queue, so a handle that reloads in a loop and holds
        // the lock while it decodes leaves a writer almost no moment to take it, and the writer times out.
        drop(lock);
        let (file, disk) = match bytes {
            Some(bytes) => (Self::decode(&bytes, now)?, Some(disk_sig(&bytes))),
            None => (FileV2::default(), None),
        };
        self.file = file;
        self.rebuild_indexes();
        self.base = Base::of(&self.file, disk);
        Ok(())
    }

    /// The file on disk, decoded only when it changed since this handle last saw it or with `always`. An
    /// unreadable one blocks writes.
    fn read_disk(&mut self, now: f64, always: bool) -> Result<Disk, MemoryError> {
        let bytes = read_bounded(&self.path).map_err(|e| self.block_on_unreadable(e))?;
        let sig = bytes.as_deref().map(disk_sig);
        let changed = sig != self.base.disk;
        let file = match bytes {
            _ if !changed && !always => None,
            Some(b) => Some(Self::decode(&b, now).map_err(|e| self.block_on_unreadable(e))?),
            None => Some(FileV2::default()),
        };
        Ok(Disk { file, sig, changed })
    }

    /// Takes in what other handles wrote and keeps this handle's unsaved changes. No lock: a save replaces the
    /// file with one rename, so a reader sees a complete file, and this never waits for a writer.
    fn refresh(&mut self) -> Result<(), MemoryError> {
        let now = self.checked_now()?;
        let disk = self.read_disk(now, false)?;
        if let Some(theirs) = disk.changed() {
            self.adopt(merge(&self.base, &self.file, theirs), Base::of(theirs, disk.sig));
        }
        Ok(())
    }

    fn adopt(&mut self, file: FileV2, base: Base) {
        self.file = file;
        self.base = base;
        self.rebuild_indexes();
    }

    fn decode(bytes: &[u8], migrated_at: f64) -> Result<FileV2, MemoryError> {
        #[derive(Deserialize)]
        struct Envelope {
            version: i64,
        }
        // Whole-file UTF-8 first: serde skips unknown fields without validating them.
        let text = std::str::from_utf8(bytes).map_err(|_| MemoryError::Corrupt)?;
        let env: Envelope = serde_json::from_str(text).map_err(|_| MemoryError::Corrupt)?;
        let f = match env.version {
            2 => serde_json::from_str::<FileV2>(text).map_err(|_| MemoryError::Corrupt)?,
            1 => {
                let v1: FileV1 = serde_json::from_str(text).map_err(|_| MemoryError::Corrupt)?;
                let day = utc_day(migrated_at);
                let entries = v1
                    .choices
                    .iter()
                    .map(|(keys, text)| PersonalEntry {
                        id: deterministic_migration_uuid("choice", keys, text),
                        keys: keys.clone(),
                        context_prefix: String::new(),
                        text: text.clone(),
                        language: infer_language(text),
                        origin: Origin::Auto,
                        count: 1,
                        created_at: migrated_at,
                        last_used_at: migrated_at,
                        distinct_days: 1,
                        last_used_day: day,
                    })
                    .collect();
                let words = v1
                    .words
                    .into_iter()
                    .map(|w| Word {
                        text: w.text,
                        language: w.language,
                        keys: w.keys,
                        origin: Some(Origin::Auto),
                        last_used_at: Some(migrated_at),
                    })
                    .collect();
                FileV2 { entries, tombstones: vec![], version: SCHEMA_VERSION, words }
            }
            v => return Err(MemoryError::UnsupportedVersion { version: v }),
        };
        if !file_is_valid(&f) {
            return Err(MemoryError::Corrupt);
        }
        Ok(f)
    }

    fn rebuild_indexes(&mut self) {
        self.tombstone_keys = self.file.tombstones.iter().map(|t| tomb_key(&t.keys, &t.text)).collect();
        self.norms = self.file.entries.iter().map(|e| Norm::of(e, &self.tombstone_keys)).collect();
        self.entries_by_keys.clear();
        for (i, (n, e)) in self.norms.iter().zip(&self.file.entries).enumerate() {
            self.entries_by_keys.entry(n.keys(e).to_string()).or_default().push(i);
        }
    }

    fn weight_of(e: &PersonalEntry, now: f64) -> f64 {
        if e.origin == Origin::Manual {
            f64::INFINITY
        } else {
            effective_weight(e.count, e.last_used_at, now, DEFAULT_HALF_LIFE_SECONDS)
        }
    }

    fn active(&self, keys: &str, now: f64) -> Vec<(&PersonalEntry, &Norm, f64)> {
        let Some(idx) = self.entries_by_keys.get(nfc(keys).as_ref()) else { return vec![] };
        idx.iter()
            .map(|&i| (&self.file.entries[i], &self.norms[i]))
            .filter(|(e, n)| !(e.origin == Origin::Auto && n.tombstoned))
            .map(|(e, n)| (e, n, Self::weight_of(e, now)))
            .filter(|(e, _, w)| e.origin == Origin::Manual || *w >= ACTIVE_THRESHOLD)
            .collect()
    }

    /// Swift `bestMatch(keys:precedingText:)` (Spec 048 Behavior 2), tier for tier.
    pub fn best_match(&self, keys: &str, preceding_text: &str) -> Option<PersonalEntry> {
        let active = self.active(keys, self.now());
        if active.is_empty() {
            return None;
        }
        let (ctx2, ctx1) = normalize_context(preceding_text);
        let (ctx2, ctx1) = (nfc(&ctx2).into_owned(), nfc(&ctx1).into_owned());
        fn ew<'a>(x: &(&'a PersonalEntry, &'a Norm, f64)) -> (&'a PersonalEntry, f64) {
            (x.0, x.2)
        }
        let tiered = |origin: Origin| -> Option<(&PersonalEntry, f64)> {
            if !ctx2.is_empty() {
                if let Some(h) = pick_best(active.iter().filter(|(e, n, _)| e.origin == origin && n.ctx(e) == ctx2).map(ew)) {
                    return Some(h);
                }
            }
            if !ctx1.is_empty() {
                if let Some(h) = pick_best(active.iter().filter(|(e, n, _)| e.origin == origin && n.ctx(e) == ctx1).map(ew)) {
                    return Some(h);
                }
                if let Some(h) = pick_best(active.iter().filter(|(e, n, _)| {
                    e.origin == origin && char_count(&e.context_prefix) == 2 && n.ctx(e).ends_with(ctx1.as_str())
                }).map(ew)) {
                    return Some(h);
                }
            }
            None
        };
        if let Some((e, _)) = tiered(Origin::Manual).or_else(|| tiered(Origin::Auto)) {
            return Some(e.clone());
        }
        if let Some((e, _)) =
            pick_best(active.iter().filter(|(e, n, _)| e.origin == Origin::Manual && n.ctx(e).is_empty()).map(ew))
        {
            return Some(e.clone());
        }
        let auto: Vec<&(&PersonalEntry, &Norm, f64)> = active.iter().filter(|(e, _, _)| e.origin == Origin::Auto).collect();
        if auto.is_empty() {
            return None;
        }
        let non_single: Vec<_> = auto.iter().copied().filter(|(e, _, _)| !is_single_syllable_zh(&e.text, e.language)).collect();
        if !non_single.is_empty() {
            let explicit: Vec<_> = non_single.iter().copied().filter(|(e, n, _)| n.ctx(e).is_empty()).collect();
            let pool = if explicit.is_empty() { &non_single } else { &explicit };
            if let Some((e, _)) = pick_best(pool.iter().map(|x| ew(x))) {
                return Some(e.clone());
            }
        }
        // Swift groups by `text` with `Dictionary(grouping:)`: canonical-equivalent strings share a group.
        let mut by_text: BTreeMap<&str, Vec<(&PersonalEntry, f64)>> = BTreeMap::new();
        for it in auto.iter().filter(|(e, _, _)| is_single_syllable_zh(&e.text, e.language)) {
            by_text.entry(it.1.text(it.0)).or_default().push(ew(it));
        }
        let mut promoted: Vec<(&PersonalEntry, f64)> = vec![];
        for group in by_text.values() {
            let total_count: i64 = group.iter().fold(0i64, |a, (e, _)| a.saturating_add(e.count));
            let max_days = group.iter().map(|(e, _)| e.distinct_days).max().unwrap_or(0);
            let distinct_last: HashSet<i64> = group.iter().map(|(e, _)| e.last_used_day).collect();
            let total_days = max_days.max(distinct_last.len() as i64);
            if total_count < SINGLE_SYLLABLE_GLOBAL_MIN_COUNT || total_days < SINGLE_SYLLABLE_GLOBAL_MIN_DAYS {
                continue;
            }
            if let Some((rep, _)) = pick_best(group.iter().copied()) {
                promoted.push((rep, group.iter().map(|(_, w)| *w).sum()));
            }
        }
        pick_best(promoted.into_iter()).map(|(e, _)| e.clone())
    }

    /// Every active entry for `keys`, best first (the `pickBest` order). Tombstoned `.auto` entries excluded.
    pub fn ranked_entries(&self, keys: &str) -> Vec<PersonalEntry> {
        let mut v: Vec<(&PersonalEntry, f64)> = self.active(keys, self.now()).into_iter().map(|(e, _, w)| (e, w)).collect();
        v.sort_by(|a, b| rank_cmp(*a, *b));
        v.into_iter().map(|(e, _)| e.clone()).collect()
    }

    /// Records an automatic selection. Memory is updated first, so the choice applies even when a write fails
    /// for an I/O reason. With `persist`, the result describes the state after `save` merged the disk file:
    /// the id of an entry that is on disk, or `BlockedByTombstone` when another handle's tombstone removed it.
    /// When another handle deleted the entry without a tombstone, this call is the newer intent: it is written
    /// as a new entry (count 1). A `WriteBlocked` or `TooLarge` failure leaves memory unchanged.
    /// A tombstone in memory blocks only after a look at the file: another handle may have removed it.
    pub fn record(
        &mut self,
        keys: &str,
        text: &str,
        preceding_text: &str,
        language: Option<Language>,
        persist: bool,
    ) -> Result<RecordResult, MemoryError> {
        self.record_with_word(keys, text, preceding_text, language, None, persist)
    }

    /// `record`, and also stores `new_word` in `words` (Swift `record(newWord:)`).
    pub fn record_with_word(
        &mut self,
        keys: &str,
        text: &str,
        preceding_text: &str,
        language: Option<Language>,
        new_word: Option<NewWord>,
        persist: bool,
    ) -> Result<RecordResult, MemoryError> {
        self.check_writable(persist)?;
        let now = self.checked_now()?;
        let word = tomb_key(keys, text);
        if self.tombstone_keys.contains(&word) {
            let refreshed = if self.write_blocked { Ok(()) } else { self.refresh() };
            if persist {
                refreshed?;
            }
            if self.tombstone_keys.contains(&word) {
                return Ok(RecordResult::BlockedByTombstone);
            }
        }
        let language = language.unwrap_or_else(|| infer_language(text));
        let use_ = NewUse::new(Origin::Auto, keys, extract_context_prefix(preceding_text), text, language, now, new_word);
        Ok(match self.apply(use_, persist)? {
            Some(i) => RecordResult::Recorded { id: self.file.entries[i].id.clone() },
            None => RecordResult::BlockedByTombstone,
        })
    }

    /// Adds or bumps a manual entry (never decays, never auto-evicted). With `persist`, the returned entry is
    /// on disk, also when another handle deleted it before this call (see `record`).
    pub fn add_manual_entry(
        &mut self,
        keys: &str,
        context_prefix: &str,
        text: &str,
        language: Language,
        persist: bool,
    ) -> Result<PersonalEntry, MemoryError> {
        self.add_manual_entry_with_word(keys, context_prefix, text, language, None, persist)
    }

    /// `add_manual_entry`, and also stores `new_word` in `words` (Swift `addManualEntry(newWord:)`).
    pub fn add_manual_entry_with_word(
        &mut self,
        keys: &str,
        context_prefix: &str,
        text: &str,
        language: Language,
        new_word: Option<NewWord>,
        persist: bool,
    ) -> Result<PersonalEntry, MemoryError> {
        self.check_writable(persist)?;
        let now = self.checked_now()?;
        let use_ = NewUse::new(Origin::Manual, keys, extract_context_prefix(context_prefix), text, language, now, new_word);
        let fallback = use_.entry.clone(); // a manual entry is never blocked, so `apply` always finds it
        Ok(self.apply(use_, persist)?.map_or(fallback, |i| self.file.entries[i].clone()))
    }

    /// Applies one use to memory and, with `persist`, to disk. Returns the index of the entry that holds it, or
    /// `None` when a tombstone written by another handle blocks it.
    fn apply(&mut self, use_: NewUse, persist: bool) -> Result<Option<usize>, MemoryError> {
        let origin = use_.entry.origin;
        let snapshot = persist.then(|| self.file.clone());
        if let Some(i) = self.find_entry(origin, &use_.nk, &use_.nctx, &use_.nt) {
            use_.bump(&mut self.file.entries[i]);
            use_.upsert_word(&mut self.file.words);
        } else {
            let e = use_.entry.clone();
            self.norms.push(Norm::of(&e, &self.tombstone_keys));
            self.entries_by_keys.entry(use_.nk.clone()).or_default().push(self.file.entries.len());
            self.file.entries.push(e);
            use_.upsert_word(&mut self.file.words);
            if origin == Origin::Auto && prune_file(&mut self.file, use_.entry.last_used_at, Some(&use_.entry.id)) {
                self.rebuild_indexes();
            }
        }
        if let Some(snapshot) = snapshot {
            let r = self.save_change(Change::Use(&use_)).map(|_| ());
            if r == Err(MemoryError::TooLarge) {
                // This use can never be written, so memory goes back to the state before the call.
                self.file = snapshot;
                self.rebuild_indexes();
            }
            r?;
        }
        if origin == Origin::Auto && self.tombstone_keys.contains(&(use_.nk.clone(), use_.nt.clone())) {
            return Ok(None);
        }
        // The merge may have kept another handle's entry for the same word, or started a new one.
        Ok(self.find_entry(origin, &use_.nk, &use_.nctx, &use_.nt))
    }

    /// Index of the entry with this origin and NFC (keys, context, text): the identity `merge` deduplicates on.
    fn find_entry(&self, origin: Origin, nk: &str, nctx: &str, nt: &str) -> Option<usize> {
        self.entries_by_keys.get(nk)?.iter().copied().find(|&i| {
            let (e, n) = (&self.file.entries[i], &self.norms[i]);
            e.origin == origin && n.ctx(e) == nctx && n.text(e) == nt
        })
    }

    /// A persistent mutation fails before it changes memory when writes are blocked.
    fn check_writable(&self, persist: bool) -> Result<(), MemoryError> {
        if persist && self.write_blocked {
            Err(MemoryError::WriteBlocked)
        } else {
            Ok(())
        }
    }

    /// Removes the entry with this id; with `add_tombstone`, also every `.auto` entry sharing `(keys, text)`.
    /// The entry on disk goes also when another handle's entry for the same word (origin, keys, context, text) has
    /// replaced the one with this id. Returns `false` when there was nothing to delete, for example because another
    /// handle had deleted it; with `add_tombstone` the tombstone is still written for a word this handle knows,
    /// which counts as `true`. The new tombstone is never the one that the cap evicts.
    /// Like every delete, this writes at once; a failed call changes nothing.
    pub fn forget(&mut self, entry_id: &str, add_tombstone: bool, tombstone_id: Option<String>) -> Result<bool, MemoryError> {
        let now = self.checked_now()?;
        let tombstone = add_tombstone.then(|| (tombstone_id.unwrap_or_else(random_uuid), now));
        self.save_change(Change::Delete(&Delete::Entry { id: entry_id, tombstone }))
    }

    /// Lets the tombstone's word be learned again. This also removes a newer tombstone for the word that another
    /// handle wrote. Returns `false` when there was none. A failed call changes nothing.
    pub fn remove_tombstone(&mut self, id: &str) -> Result<bool, MemoryError> {
        self.save_change(Change::Delete(&Delete::Tombstone { id }))
    }

    /// Clears every `.auto` entry and word on disk at the moment of the lock, also those this handle has not loaded;
    /// keeps manual entries and tombstones (Spec 010 / Spec 048 OD-3). A failed call changes nothing.
    pub fn clear_auto_entries(&mut self) -> Result<(), MemoryError> {
        self.save_change(Change::Delete(&Delete::Auto)).map(|_| ())
    }

    /// Clears everything (entries, words, tombstones) on disk at the moment of the lock. A failed call changes
    /// nothing, so it cannot delete anything later. It does not lift a write block.
    pub fn reset_all(&mut self) -> Result<(), MemoryError> {
        self.save_change(Change::Delete(&Delete::All)).map(|_| ())
    }

    pub fn entry_count(&self) -> usize {
        self.file.entries.len()
    }

    pub fn auto_entry_count(&self) -> usize {
        self.file.entries.iter().filter(|e| e.origin == Origin::Auto).count()
    }

    /// Newest first, then uuid string (Swift `listEntries`).
    pub fn list_entries(&self) -> Vec<PersonalEntry> {
        let mut v = self.file.entries.clone();
        v.sort_by(|a, b| b.last_used_at.total_cmp(&a.last_used_at).then_with(|| a.id.cmp(&b.id)));
        v
    }

    pub fn list_tombstones(&self) -> Vec<PersonalTombstone> {
        let mut v = self.file.tombstones.clone();
        v.sort_by(|a, b| b.created_at.total_cmp(&a.created_at).then_with(|| a.id.cmp(&b.id)));
        v
    }

    pub fn words(&self) -> &[Word] {
        &self.file.words
    }

    /// The JSON `save` writes (pretty, sorted keys). Fails instead of writing `null` for a non-finite time.
    pub fn export_json(&self) -> Result<String, MemoryError> {
        encode(&self.file)
    }

    /// Writes the state under an exclusive lock on the parent directory. If the file changed since this handle
    /// last loaded or wrote it, the disk state is merged in first (see `merge`); an unreadable disk file is
    /// never overwritten. Atomic replace: new 0600 temp file (O_CREAT|O_EXCL), fsync, rename over `path`.
    /// Output over `MAX_FILE_BYTES` (trailing newline included) fails with `TooLarge` before any temp file or
    /// missing parent directory is created, so a saved file always reopens. On any failure the in-memory state
    /// is not merged.
    pub fn save(&mut self) -> Result<(), MemoryError> {
        self.save_change(Change::None).map(|_| ())
    }

    /// `save` for one call. A `Change::Use` survives another handle's plain delete (see `NewUse::reapply`); a
    /// `Change::Delete` runs on the merged state. Returns `false`, without a write, when there was nothing to
    /// delete. Memory changes only after the rename, or to take in the disk state.
    fn save_change(&mut self, change: Change) -> Result<bool, MemoryError> {
        if self.write_blocked {
            return Err(MemoryError::WriteBlocked);
        }
        let now = self.checked_now()?;
        if !file_is_valid(&self.file) {
            return Err(MemoryError::InvalidTimestamp);
        }
        let dir = self.dir().to_path_buf();
        if !dir.exists() {
            // Too large, or nothing to delete: stop before the directory exists.
            let gone = Disk { file: Some(FileV2::default()), sig: None, changed: self.base.disk.is_some() };
            let (state, body) = self.output(&gone, now, change)?;
            if body.is_none() {
                return Ok(self.nothing_to_delete(state, &gone));
            }
            crate::platform::create_private_dir(&dir).map_err(io_err)?;
        }
        let _lock = lock_dir(&dir, true)?;
        sweep_orphans(&dir);
        let disk = self.read_disk(now, matches!(change, Change::Delete(_)))?;
        let (state, body) = self.output(&disk, now, change)?;
        let Some(body) = body else { return Ok(self.nothing_to_delete(state, &disk)) };
        crate::userdict::replace_file(&dir, &self.path, body.as_bytes()).map_err(io_err)?;
        if let Some(f) = state {
            self.file = f;
            self.rebuild_indexes();
        }
        self.base = Base::of(&self.file, Some(disk_sig(body.as_bytes())));
        Ok(true)
    }

    /// Ends a delete that found nothing. Memory takes in the disk state, so it shows no word that is gone.
    fn nothing_to_delete(&mut self, state: Option<FileV2>, disk: &Disk) -> bool {
        if let (Some(f), Some(theirs)) = (state, disk.changed()) {
            self.adopt(f, Base::of(theirs, disk.sig));
        }
        false
    }

    /// The state to keep, if it is not `self.file`, and the bytes to write, if there is something to write.
    fn output(&self, disk: &Disk, now: f64, change: Change) -> Result<(Option<FileV2>, Option<String>), MemoryError> {
        let mut state = disk.changed().map(|t| merge(&self.base, &self.file, t));
        let mut keep = None;
        match (change, &mut state) {
            (Change::Delete(d), s) => {
                let f = s.get_or_insert_with(|| self.file.clone());
                if !d.apply(f, &self.file, disk.file.as_ref().unwrap_or(&self.file)) {
                    return Ok((state, None));
                }
            }
            (Change::Use(u), Some(f)) => keep = u.reapply(f),
            _ => {}
        }
        if let (Some(f), true) = (&mut state, disk.changed) {
            prune_file(f, now, keep.as_deref());
        }
        let body = encode(state.as_ref().unwrap_or(&self.file))? + "\n";
        if body.len() as u64 > MAX_FILE_BYTES {
            return Err(MemoryError::TooLarge);
        }
        Ok((state, Some(body)))
    }

    fn block_on_unreadable(&mut self, e: MemoryError) -> MemoryError {
        if matches!(e, MemoryError::Corrupt | MemoryError::UnsupportedVersion { .. } | MemoryError::TooLarge) {
            self.write_blocked = true;
        }
        e
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    fn temp_path(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("taipo-pm-{}-{}-{}", tag, std::process::id(), random_uuid()));
        d.join("user.json")
    }

    /// What is in the directory of `p`, without the lock file that Windows keeps there.
    fn files(p: &Path) -> Vec<String> {
        let list = fs::read_dir(p.parent().unwrap()).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap());
        list.filter(|n| cfg!(unix) || n != crate::platform::LOCK_FILE).collect()
    }

    const T0: f64 = 1_765_000_000.0;

    #[test]
    fn sha256_matches_known_vector() {
        let h = sha256(b"abc");
        assert_eq!(h[..4], [0xba, 0x78, 0x16, 0xbf]);
        assert_eq!(h[28..], [0xf2, 0x00, 0x15, 0xad]);
    }

    #[test]
    fn graphemes_and_context() {
        assert_eq!(char_count("你好"), 2);
        assert_eq!(char_count("👍🏽"), 1);
        assert_eq!(char_count("🇹🇼"), 1);
        assert_eq!(char_count("e\u{301}"), 1);
        assert_eq!(normalize_context("我想吃飯"), ("吃飯".into(), "飯".into()));
        assert_eq!(normalize_context("a飯"), ("".into(), "飯".into()));
        assert_eq!(normalize_context("飯1"), ("".into(), "".into()));
        assert_eq!(normalize_context(""), ("".into(), "".into()));
    }

    #[test]
    fn record_lookup_and_atomic_0600_write() {
        let p = temp_path("rec");
        let mut m = PersonalMemory::open(p.clone()).unwrap();
        m.set_now(Some(T0)).unwrap();
        m.record("su3cl3", "你好", "", None, true).unwrap();
        m.record("su3cl3", "妳好", "", None, true).unwrap();
        m.record("su3cl3", "妳好", "", None, true).unwrap();
        assert_eq!(m.best_match("su3cl3", "").unwrap().text, "妳好");
        #[cfg(unix)]
        assert_eq!(fs::metadata(&p).unwrap().permissions().mode() & 0o777, 0o600);
        let m2 = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(m2.entry_count(), 2);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn tombstone_blocks_auto_and_clear_keeps_manual() {
        let p = temp_path("tomb");
        let mut m = PersonalMemory::open(p.clone()).unwrap();
        m.set_now(Some(T0)).unwrap();
        let RecordResult::Recorded { id } = m.record("k", "字詞", "", None, true).unwrap() else { panic!() };
        assert!(m.forget(&id, true, None).unwrap());
        assert_eq!(m.record("k", "字詞", "", None, true).unwrap(), RecordResult::BlockedByTombstone);
        m.add_manual_entry("k", "", "手動", Language::Zh, true).unwrap();
        m.record("k2", "自動", "", None, true).unwrap();
        m.clear_auto_entries().unwrap();
        assert_eq!(m.entry_count(), 1);
        assert_eq!(m.list_tombstones().len(), 1);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn decay_drops_old_auto_entries() {
        let p = temp_path("decay");
        let mut m = PersonalMemory::open(p.clone()).unwrap();
        m.set_now(Some(T0)).unwrap();
        m.record("k", "舊詞", "", None, false).unwrap();
        m.set_now(Some(T0 + 27.0 * 86_400.0)).unwrap();
        assert!(m.best_match("k", "").is_some(), "27 days: weight 0.26 >= 0.25 is still active");
        m.set_now(Some(T0 + 60.0 * 86_400.0)).unwrap();
        assert!(m.best_match("k", "").is_none());
    }

    #[test]
    fn corrupt_and_unknown_versions_fail_without_touching_the_file() {
        let p = temp_path("bad");
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, "{\"version\": 9}").unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).err(), Some(MemoryError::UnsupportedVersion { version: 9 }));
        fs::write(&p, "{not json").unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).err(), Some(MemoryError::Corrupt));
        assert_eq!(fs::read_to_string(&p).unwrap(), "{not json");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn v1_choices_migrate_with_deterministic_ids() {
        let p = temp_path("v1");
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, r#"{"version":1,"choices":{"su3":"你"},"words":[{"text":"台語","language":"zh","keys":"x"}]}"#).unwrap();
        let a = PersonalMemory::open(p.clone()).unwrap();
        let b = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(a.list_entries()[0].id, b.list_entries()[0].id);
        assert_eq!(a.list_entries()[0].id, deterministic_migration_uuid("choice", "su3", "你"));
        assert_eq!(a.words().len(), 1);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn manual_context_beats_auto_global() {
        let p = temp_path("ctx");
        let mut m = PersonalMemory::open(p).unwrap();
        m.set_now(Some(T0)).unwrap();
        for _ in 0..5 {
            m.record("k", "全域", "", None, false).unwrap();
        }
        m.add_manual_entry("k", "吃飯", "情境", Language::Zh, false).unwrap();
        assert_eq!(m.best_match("k", "我要吃飯").unwrap().text, "情境");
        assert_eq!(m.best_match("k", "").unwrap().text, "全域");
        assert_eq!(m.ranked_entries("k")[0].text, "情境", "manual weight is infinite");
    }

    fn write(p: &Path, body: &[u8]) {
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, body).unwrap();
    }

    fn open_at(p: &Path, now: f64) -> PersonalMemory {
        let mut m = PersonalMemory::open(p.to_path_buf()).unwrap();
        m.set_now(Some(now)).unwrap();
        m
    }

    fn recorded_id(r: RecordResult) -> String {
        match r {
            RecordResult::Recorded { id } => id,
            RecordResult::BlockedByTombstone => panic!("blocked"),
        }
    }

    // Regression tests from the Gate-2 audit (Spec 062 UF12–UF15).

    #[test]
    fn uf12_non_finite_clock_is_rejected_before_any_change_or_write() {
        let p = temp_path("nan");
        let mut m = open_at(&p, T0);
        m.record("k", "字", "", None, true).unwrap();
        let before = fs::read(&p).unwrap();
        for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            assert_eq!(m.set_now(Some(bad)), Err(MemoryError::InvalidTimestamp));
            assert_eq!(m.now(), T0, "clock unchanged");
        }
        // The clock stayed finite, so recording still works and the file reopens with real numbers.
        m.record("k", "字", "", None, true).unwrap();
        let m2 = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(m2.list_entries()[0].count, 2);
        assert!(!fs::read_to_string(&p).unwrap().contains("null"));
        assert_ne!(before, fs::read(&p).unwrap());
        // A non-finite value that reached memory anyway is never serialized.
        m.file.entries[0].last_used_at = f64::NAN;
        let on_disk = fs::read(&p).unwrap();
        assert_eq!(m.export_json(), Err(MemoryError::InvalidTimestamp));
        assert_eq!(m.save(), Err(MemoryError::InvalidTimestamp));
        assert_eq!(fs::read(&p).unwrap(), on_disk, "file untouched");
        assert!(PersonalMemory::open(p.clone()).is_ok());
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_stale_handle_save_keeps_a_forget_from_another_handle() {
        let p = temp_path("stale");
        let mut a = open_at(&p, T0);
        let id = recorded_id(a.record("k", "秘密", "", None, true).unwrap());
        let mut b = open_at(&p, T0 + 1.0);
        assert_eq!(b.entry_count(), 1);
        assert!(a.forget(&id, true, None).unwrap());
        b.save().unwrap();
        let r = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!((r.entry_count(), r.list_tombstones().len()), (0, 1), "forgotten entry stays forgotten");
        // B learns that the entry is gone and that it is tombstoned.
        assert_eq!(b.entry_count(), 0);
        assert_eq!(b.record("k", "秘密", "", None, false).unwrap(), RecordResult::BlockedByTombstone);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_stale_handle_that_bumped_the_entry_still_loses_to_the_tombstone() {
        let p = temp_path("stale2");
        let mut a = open_at(&p, T0);
        let id = recorded_id(a.record("k", "秘密", "", None, true).unwrap());
        let mut b = open_at(&p, T0 + 5.0);
        assert!(a.forget(&id, true, None).unwrap());
        b.record("k", "秘密", "", None, false).unwrap(); // B still sees the entry and bumps it
        b.record("k2", "新詞", "", None, true).unwrap();
        let r = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(r.list_tombstones().len(), 1);
        assert_eq!(r.list_entries().iter().map(|e| e.text.as_str()).collect::<Vec<_>>(), vec!["新詞"]);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_merge_keeps_deletions_removals_and_additions_from_both_handles() {
        let p = temp_path("merge");
        let mut a = open_at(&p, T0);
        let x = recorded_id(a.record("x", "甲", "", None, false).unwrap());
        let y = recorded_id(a.record("y", "乙", "", None, false).unwrap());
        let z = recorded_id(a.record("z", "丙", "", None, false).unwrap());
        a.forget(&z, true, None).unwrap();
        let tomb = a.list_tombstones()[0].id.clone();
        let mut b = open_at(&p, T0 + 10.0);
        // A: forget x without a tombstone, remove the tombstone, add w.
        assert!(a.forget(&x, false, None).unwrap());
        assert!(a.remove_tombstone(&tomb).unwrap());
        a.record("w", "丁", "", None, true).unwrap();
        // B: bump y, add v, then save from stale state.
        b.record("y", "乙", "", None, false).unwrap();
        b.record("v", "戊", "", None, true).unwrap();
        let r = PersonalMemory::open(p.clone()).unwrap();
        let mut texts: Vec<_> = r.list_entries().into_iter().map(|e| e.text).collect();
        texts.sort();
        assert_eq!(texts, vec!["丁", "乙", "戊"]);
        assert!(r.list_tombstones().is_empty(), "A removed the tombstone");
        assert_eq!(r.list_entries().iter().find(|e| e.id == y).unwrap().count, 2, "B's bump kept");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_two_handles_on_two_threads_lose_no_write() {
        let p = temp_path("threads");
        PersonalMemory::open(p.clone()).unwrap().save().unwrap();
        let spawn = |tag: &'static str, p: PathBuf| {
            std::thread::spawn(move || {
                let mut m = open_at(&p, T0);
                for i in 0..200 {
                    m.record(&format!("{tag}{i}"), "字詞", "", None, true).unwrap();
                }
            })
        };
        let (h1, h2) = (spawn("a", p.clone()), spawn("b", p.clone()));
        h1.join().unwrap();
        h2.join().unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().entry_count(), 400);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_two_handles_learning_the_same_word_keep_one_entry() {
        let p = temp_path("dup");
        PersonalMemory::open(p.clone()).unwrap().save().unwrap();
        let mut a = open_at(&p, T0);
        let mut b = open_at(&p, T0 + 5.0);
        a.record("k", "同詞", "吃飯", None, true).unwrap();
        b.record("k", "同詞", "吃飯", None, false).unwrap();
        b.record("k", "同詞", "吃飯", None, true).unwrap();
        let r = PersonalMemory::open(p.clone()).unwrap();
        let e = r.list_entries();
        assert_eq!(e.len(), 1, "one entry per (keys, context, text, origin)");
        assert_eq!((e[0].count, e[0].last_used_at), (2, T0 + 5.0), "the later entry is kept");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_failed_reload_blocks_every_save_and_keeps_a_newer_file_byte_for_byte() {
        let p = temp_path("v3");
        let mut m = open_at(&p, T0);
        m.record("k", "字", "", None, true).unwrap();
        let v3 = br#"{"version":3,"entries":[],"future":"x"}"#;
        fs::write(&p, v3).unwrap();
        assert_eq!(m.reload(), Err(MemoryError::UnsupportedVersion { version: 3 }));
        assert!(m.is_write_blocked());
        assert_eq!(m.save(), Err(MemoryError::WriteBlocked));
        assert_eq!(m.record("k", "字", "", None, true), Err(MemoryError::WriteBlocked));
        assert_eq!(m.reset_all(), Err(MemoryError::WriteBlocked), "reset_all does not lift the block");
        let id = m.list_entries()[0].id.clone();
        assert_eq!(m.forget(&id, true, None), Err(MemoryError::WriteBlocked));
        assert_eq!(m.clear_auto_entries(), Err(MemoryError::WriteBlocked));
        assert_eq!(m.add_manual_entry("k", "", "手", Language::Zh, true), Err(MemoryError::WriteBlocked));
        // A blocked persistent call changes neither the disk nor what this handle reads.
        assert_eq!((m.entry_count(), m.list_entries()[0].count, m.list_tombstones().len()), (1, 1, 0));
        assert_eq!(m.list_entries()[0].text, "字");
        assert_eq!(fs::read(&p).unwrap(), v3);
        // Only a successful reload lifts the block.
        fs::write(&p, br#"{"version":2,"entries":[],"words":[],"tombstones":[]}"#).unwrap();
        m.reload().unwrap();
        m.record("k", "字", "", None, true).unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().entry_count(), 1);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_save_refuses_to_overwrite_a_file_it_cannot_read() {
        let p = temp_path("ext");
        let mut m = open_at(&p, T0);
        m.record("k", "字", "", None, true).unwrap();
        for (body, err) in [
            (&b"{\"version\":3}"[..], MemoryError::UnsupportedVersion { version: 3 }),
            (&b"{broken"[..], MemoryError::Corrupt),
        ] {
            fs::write(&p, body).unwrap();
            assert_eq!(m.save(), Err(err));
            assert_eq!(m.save(), Err(MemoryError::WriteBlocked));
            assert_eq!(fs::read(&p).unwrap(), body);
            fs::remove_file(&p).unwrap();
            m.reload().unwrap();
            m.record("k", "字", "", None, true).unwrap();
        }
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_reset_all_wins_over_another_handles_entries() {
        let p = temp_path("reset");
        let mut a = open_at(&p, T0);
        a.record("k", "甲", "", None, true).unwrap();
        let mut b = open_at(&p, T0);
        a.record("k", "乙", "", None, true).unwrap();
        b.reset_all().unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().entry_count(), 0);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf14_canonically_equivalent_text_cannot_bypass_a_tombstone() {
        let p = temp_path("nfc");
        let mut m = open_at(&p, T0);
        let id = recorded_id(m.record("k", "\u{e9}", "", None, true).unwrap());
        assert!(m.forget(&id, true, None).unwrap());
        assert_eq!(m.record("k", "e\u{301}", "", None, true).unwrap(), RecordResult::BlockedByTombstone);
        assert_eq!((m.entry_count(), m.list_tombstones().len()), (0, 1));
        // The same after a reload.
        let mut r = open_at(&p, T0);
        assert_eq!(r.record("k", "e\u{301}", "", None, false).unwrap(), RecordResult::BlockedByTombstone);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf14_lookup_grouping_and_forget_use_canonical_equivalence_and_keep_the_original() {
        let mut m = PersonalMemory::open(temp_path("nfc2")).unwrap();
        m.set_now(Some(T0)).unwrap();
        m.record("caf\u{e9}", "Caf\u{e9}", "", None, false).unwrap();
        m.record("cafe\u{301}", "Cafe\u{301}", "", None, false).unwrap();
        assert_eq!(m.entry_count(), 1, "NFD record bumps the NFC entry");
        let e = m.best_match("cafe\u{301}", "").unwrap();
        assert_eq!((e.text.as_str(), e.count), ("Caf\u{e9}", 2), "original string kept");
        // Context prefix: the compatibility ideograph U+F900 is canonically equivalent to U+8C48.
        m.add_manual_entry("j", "\u{F900}", "情境", Language::Zh, false).unwrap();
        m.add_manual_entry("j", "", "全域", Language::Zh, false).unwrap();
        assert_eq!(m.best_match("j", "我\u{8C48}").unwrap().text, "情境");
        assert_eq!(m.best_match("j", "我").unwrap().text, "全域");
        // Forget with tombstone purges every equivalent auto entry and word.
        let e = m.best_match("caf\u{e9}", "").unwrap();
        m.forget(&e.id, true, None).unwrap();
        assert!(m.best_match("cafe\u{301}", "").is_none());
    }

    #[test]
    fn uf15_invalid_utf8_anywhere_is_corrupt_and_left_untouched() {
        let p = temp_path("utf8");
        let mut body = br#"{"version":2,"entries":[],"words":[],"tombstones":[],"foo":"x"}"#.to_vec();
        let i = body.iter().position(|&b| b == b'x').unwrap();
        body[i] = 0xFF;
        write(&p, &body);
        assert_eq!(PersonalMemory::open(p.clone()).err(), Some(MemoryError::Corrupt));
        assert_eq!(fs::read(&p).unwrap(), body);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf15_oversized_file_is_rejected_without_reading_it() {
        let p = temp_path("big");
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        let f = fs::File::create(&p).unwrap();
        f.set_len(MAX_FILE_BYTES + 1).unwrap(); // sparse
        drop(f);
        assert_eq!(PersonalMemory::open(p.clone()).err(), Some(MemoryError::TooLarge));
        assert_eq!(fs::metadata(&p).unwrap().len(), MAX_FILE_BYTES + 1);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf15_context_tail_matches_the_whole_string_and_skips_huge_contexts_fast() {
        let samples = [
            "", "飯", "吃飯", "我想吃飯", "a飯", "飯1", "👍🏽飯", "🇹🇼吃飯", "e\u{301}飯", "飯\u{FE00}", "我想吃飯".repeat(40).as_str().to_owned().leak(),
            "x".repeat(100).leak(),
        ];
        for s in samples {
            let g = graphemes(s);
            let full = match g.last() {
                Some(last) if is_cjk_ideograph(last) => {
                    if g.len() >= 2 && is_cjk_ideograph(g[g.len() - 2]) {
                        (format!("{}{}", g[g.len() - 2], last), last.to_string())
                    } else {
                        (String::new(), last.to_string())
                    }
                }
                _ => (String::new(), String::new()),
            };
            assert_eq!(normalize_context(s), full, "{s}");
        }
        let mut m = PersonalMemory::open(temp_path("ctx-big")).unwrap();
        m.set_now(Some(T0)).unwrap();
        m.record("k", "詞", "吃飯", None, false).unwrap();
        let huge = format!("{}吃飯", "a".repeat(4_000_000));
        let start = std::time::Instant::now();
        for _ in 0..100 {
            assert_eq!(m.best_match("k", &huge).unwrap().text, "詞");
        }
        assert!(start.elapsed() < std::time::Duration::from_millis(500), "{:?}", start.elapsed());
    }

    #[test]
    fn uf15_count_overflow_saturates_and_negative_counts_are_corrupt() {
        let p = temp_path("count");
        let mut m = open_at(&p, T0);
        m.record("k", "字詞", "", None, true).unwrap();
        let body = fs::read_to_string(&p).unwrap().replace("\"count\": 1", &format!("\"count\": {}", i64::MAX));
        fs::write(&p, &body).unwrap();
        let mut m = open_at(&p, T0 + 86_400.0);
        m.record("k", "字詞", "", None, true).unwrap();
        let m = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(m.list_entries()[0].count, i64::MAX);
        assert_eq!(m.best_match("k", "").unwrap().text, "字詞");
        fs::write(&p, body.replace(&i64::MAX.to_string(), "-1")).unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).err(), Some(MemoryError::Corrupt));
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    // Regression tests from the Gate-2 Round-2 audit (Spec 062 UF17, UF18).

    #[test]
    fn uf17_persistent_record_and_manual_add_return_the_entry_that_survived_the_merge() {
        for (first, second) in [(200.0, 100.0), (100.0, 200.0)] {
            for manual in [false, true] {
                let p = temp_path("survivor");
                let mut h1 = open_at(&p, first);
                let mut h2 = open_at(&p, second);
                let learn = |m: &mut PersonalMemory| {
                    if manual {
                        m.add_manual_entry("k", "", "word", Language::En, true).unwrap().id
                    } else {
                        recorded_id(m.record("k", "word", "", None, true).unwrap())
                    }
                };
                learn(&mut h1);
                let id = learn(&mut h2);
                let on_disk = PersonalMemory::open(p.clone()).unwrap().list_entries();
                assert_eq!(on_disk.len(), 1, "{first} {second} manual={manual}");
                assert_eq!(on_disk[0].id, id, "the returned id is the one on disk ({first} {second} manual={manual})");
                assert_eq!(on_disk[0].last_used_at, 200.0, "the later entry wins");
                assert!(h2.forget(&id, true, None).unwrap(), "{first} {second} manual={manual}");
                let r = PersonalMemory::open(p.clone()).unwrap();
                assert_eq!((r.entry_count(), r.list_tombstones().len()), (0, 1), "{first} {second} manual={manual}");
                let _ = fs::remove_dir_all(p.parent().unwrap());
            }
        }
    }

    #[test]
    fn uf17_stale_persistent_record_reports_a_tombstone_written_by_another_handle() {
        for b_saw_entry in [true, false] {
            let p = temp_path("stale-tomb");
            let mut a = open_at(&p, 200.0);
            let mut b = open_at(&p, 100.0); // opened before A learned the word
            let id = recorded_id(a.record("k", "word", "", None, true).unwrap());
            if b_saw_entry {
                b.reload().unwrap();
            }
            assert!(a.forget(&id, true, None).unwrap());
            assert_eq!(b.record("k", "word", "", None, true).unwrap(), RecordResult::BlockedByTombstone, "saw={b_saw_entry}");
            let r = PersonalMemory::open(p.clone()).unwrap();
            assert_eq!((r.entry_count(), r.list_tombstones().len()), (0, 1), "saw={b_saw_entry}");
            assert_eq!(b.entry_count(), 0);
            let _ = fs::remove_dir_all(p.parent().unwrap());
        }
    }

    #[test]
    fn uf18_save_over_16_mib_fails_before_writing_and_keeps_the_file_and_memory() {
        let p = temp_path("save-big");
        let mut m = open_at(&p, T0);
        m.record("k", "prior", "", None, true).unwrap();
        let before = fs::read(&p).unwrap();
        let huge = "a".repeat(MAX_FILE_BYTES as usize);
        assert_eq!(m.record("big", &huge, "", None, true), Err(MemoryError::TooLarge));
        assert_eq!(m.add_manual_entry("big", "", &huge, Language::En, true), Err(MemoryError::TooLarge));
        assert_eq!(fs::read(&p).unwrap(), before, "file untouched");
        assert_eq!(files(&p), ["user.json"], "no temp file left");
        assert_eq!(m.entry_count(), 1, "the rejected entry is rolled back");
        assert!(m.best_match("big", "").is_none());
        assert!(!m.is_write_blocked());
        let r = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(r.list_entries().iter().map(|e| e.text.as_str()).collect::<Vec<_>>(), vec!["prior"]);
        m.record("k2", "next", "", None, true).unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().entry_count(), 2, "later saves still work");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf18_compact_file_under_16_mib_that_grows_when_pretty_printed_is_not_rewritten() {
        let p = temp_path("pretty-big");
        let entry = |text: &str| {
            format!(
                r#"{{"version":2,"entries":[{{"id":"00000000-0000-4000-8000-000000000001","keys":"k","contextPrefix":"","text":"{text}","language":"en","origin":"auto","count":1,"createdAt":{T0},"lastUsedAt":{T0},"distinctDays":1,"lastUsedDay":{}}}],"words":[],"tombstones":[]}}"#,
                utc_day(T0)
            )
        };
        let target = 16_777_211usize;
        let body = entry(&"a".repeat(target - entry("").len()));
        assert_eq!(body.len(), target);
        write(&p, body.as_bytes());
        let mut m = open_at(&p, T0);
        assert_eq!(m.entry_count(), 1);
        assert!(m.export_json().unwrap().len() + 1 > MAX_FILE_BYTES as usize, "pretty output is over the limit");
        assert_eq!(m.save(), Err(MemoryError::TooLarge));
        assert_eq!(fs::read(&p).unwrap(), body.as_bytes(), "file untouched byte for byte");
        assert_eq!(files(&p), ["user.json"], "no temp file left");
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().entry_count(), 1, "still reopens");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    // A plain delete (no tombstone) by another handle does not drop the next persistent write (UF17, UF18).

    #[test]
    fn uf17_persistent_write_after_another_handles_plain_delete_returns_an_entry_on_disk() {
        for how in ["forget", "clear_auto", "reset_all"] {
            for manual in [false, true] {
                let tag = format!("{how} manual={manual}");
                let p = temp_path("plain-delete");
                let mut a = open_at(&p, 200.0);
                let learn = |m: &mut PersonalMemory| {
                    if manual {
                        m.add_manual_entry("k", "", "word", Language::En, true).unwrap().id
                    } else {
                        recorded_id(m.record("k", "word", "", None, true).unwrap())
                    }
                };
                let x = learn(&mut a);
                let mut b = open_at(&p, 300.0); // B has seen X
                match how {
                    "forget" => assert!(a.forget(&x, false, None).unwrap()),
                    "clear_auto" => a.clear_auto_entries().unwrap(),
                    _ => a.reset_all().unwrap(),
                }
                let kept_by_a = how == "clear_auto" && manual; // clearing automatic entries keeps manual ones
                assert_eq!(a.entry_count(), usize::from(kept_by_a), "{tag}");
                let id = learn(&mut b);
                let disk = PersonalMemory::open(p.clone()).unwrap().list_entries();
                assert_eq!(disk.iter().map(|e| &e.id).collect::<Vec<_>>(), vec![&id], "{tag}: the returned id is on disk");
                assert_eq!(disk[0].count, if kept_by_a { 2 } else { 1 }, "{tag}: a deleted history does not come back");
                assert_eq!(b.list_entries(), disk, "{tag}: memory equals disk");
                assert!(b.forget(&id, true, None).unwrap(), "{tag}");
                let r = PersonalMemory::open(p.clone()).unwrap();
                assert_eq!((r.entry_count(), r.list_tombstones().len()), (0, 1), "{tag}");
                let _ = fs::remove_dir_all(p.parent().unwrap());
            }
        }
    }

    fn word_of(text: &str) -> NewWord {
        NewWord { text: text.into(), language: Language::En, keys: "k".into() }
    }

    #[test]
    fn uf17_only_the_written_word_comes_back_and_its_new_word_with_it() {
        let p = temp_path("only-one");
        let mut a = open_at(&p, 200.0);
        for t in ["word", "other"] {
            a.record_with_word("k", t, "", None, Some(word_of(t)), true).unwrap();
        }
        let mut b = open_at(&p, 300.0);
        assert_eq!((b.entry_count(), b.words().len()), (2, 2));
        a.clear_auto_entries().unwrap();
        b.record_with_word("k", "word", "", None, Some(word_of("word")), true).unwrap();
        let r = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(r.list_entries().iter().map(|e| e.text.as_str()).collect::<Vec<_>>(), vec!["word"]);
        assert_eq!(r.words().iter().map(|w| (w.text.as_str(), w.last_used_at)).collect::<Vec<_>>(), vec![("word", Some(300.0))]);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf17_a_full_dictionary_still_returns_a_live_entry() {
        // 2,000 entries of count 3 outweigh a new entry of count 1; the new one still stays.
        let p = temp_path("full");
        let mut seed = open_at(&p, T0);
        for _ in 0..3 {
            for i in 0..MAX_AUTO_ENTRIES {
                seed.record("k", &format!("w{i}"), "", None, false).unwrap();
            }
        }
        seed.save().unwrap();
        for stale in [false, true] {
            let mut b = open_at(&p, T0 + 1.0);
            if stale {
                open_at(&p, T0 + 2.0).record("k", "from-a", "", None, true).unwrap();
            }
            let id = recorded_id(b.record("k", &format!("new-{stale}"), "", None, true).unwrap());
            let r = PersonalMemory::open(p.clone()).unwrap();
            assert_eq!(r.auto_entry_count(), MAX_AUTO_ENTRIES, "stale={stale}");
            assert!(r.list_entries().iter().any(|e| e.id == id), "stale={stale}");
        }
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf17_an_oversized_write_after_a_plain_delete_rolls_back() {
        let p = temp_path("reapply-big");
        let huge = "a".repeat(MAX_FILE_BYTES as usize);
        let mut a = open_at(&p, 200.0);
        let x = recorded_id(a.record("k", "word", "", None, true).unwrap());
        let mut b = open_at(&p, 300.0);
        assert!(a.forget(&x, false, None).unwrap());
        let before = fs::read(&p).unwrap();
        assert_eq!(b.record("big", &huge, "", None, true), Err(MemoryError::TooLarge));
        assert_eq!(fs::read(&p).unwrap(), before);
        assert_eq!(b.list_entries().iter().map(|e| (e.id.clone(), e.count)).collect::<Vec<_>>(), vec![(x, 1)], "memory as before the call");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf18_oversized_first_write_does_not_leave_an_empty_directory() {
        let p = temp_path("no-dir");
        let huge = "a".repeat(MAX_FILE_BYTES as usize);
        let mut m = open_at(&p, T0);
        assert_eq!(m.record("big", &huge, "", None, true), Err(MemoryError::TooLarge));
        assert_eq!(m.add_manual_entry("big", "", &huge, Language::En, true), Err(MemoryError::TooLarge));
        assert!(!p.parent().unwrap().exists());
        m.record("k", "word", "", None, true).unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().entry_count(), 1);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf19_a_held_lock_times_out_instead_of_hanging() {
        let p = temp_path("lock");
        let mut m = open_at(&p, T0);
        m.record("k", "word", "", None, true).unwrap();
        let held = lock_dir(p.parent().unwrap(), true).unwrap();
        let start = Instant::now();
        assert_eq!(m.record("k", "word", "", None, true), Err(MemoryError::Io { kind: "TimedOut".into() }));
        assert!(start.elapsed() >= LOCK_TIMEOUT && start.elapsed() < LOCK_TIMEOUT * 3, "{:?}", start.elapsed());
        assert_eq!(m.list_entries()[0].count, 2, "the choice still applies in memory");
        drop(held);
        m.record("k", "word", "", None, true).unwrap();
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().list_entries()[0].count, 3);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf19_a_left_over_lock_file_never_blocks() {
        // Windows locks this file. Unix ignores it.
        let p = temp_path("lock-file");
        let lock = p.with_file_name(crate::platform::LOCK_FILE);
        write(&lock, b"pid 4294967295 {broken");
        let start = Instant::now();
        let mut m = open_at(&p, T0);
        m.record("k", "word", "", None, true).unwrap();
        m.reset_all().unwrap();
        assert!(start.elapsed() < LOCK_TIMEOUT, "{:?}", start.elapsed());
        assert_eq!(fs::read(&lock).unwrap(), b"pid 4294967295 {broken", "neither swept nor written to");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf13_a_save_replaces_a_file_that_a_reader_has_open() {
        let p = temp_path("open-reader");
        let mut m = open_at(&p, T0);
        m.record("k", "one", "", None, true).unwrap();
        let before = fs::read(&p).unwrap();
        let mut reader = fs::File::open(&p).unwrap();
        m.record("k", "two", "", None, true).unwrap();
        let mut seen = Vec::new();
        reader.read_to_end(&mut seen).unwrap();
        assert_eq!(seen, before, "the reader keeps the complete old file");
        drop(reader);
        assert_eq!(texts(&p), ["one", "two"]);
        assert_eq!(files(&p), ["user.json"], "no temp file left");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    /// Another program has user.json open and does not share it: a short time is waited out, a long one is an error.
    #[cfg(windows)]
    #[test]
    fn uf13_windows_a_file_that_is_not_shared_is_waited_for_and_then_reported() {
        use std::os::windows::fs::OpenOptionsExt;
        let p = temp_path("not-shared");
        let mut m = open_at(&p, T0);
        m.record("k", "one", "", None, true).unwrap();
        // 1 = others may read, but neither write nor replace (a rename needs delete access).
        let hold = |share: u32| fs::OpenOptions::new().read(true).share_mode(share).open(&p).unwrap();
        for share in [0, 1] {
            let held = hold(share);
            std::thread::scope(|s| {
                s.spawn(move || {
                    std::thread::sleep(Duration::from_millis(100));
                    drop(held);
                });
                m.record("k", "one", "", None, true).unwrap();
            });
        }
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().list_entries()[0].count, 3);
        let before = fs::read(&p).unwrap();
        let held = hold(1);
        let start = Instant::now();
        assert!(matches!(m.save(), Err(MemoryError::Io { .. })));
        assert!(start.elapsed() < LOCK_TIMEOUT, "{:?}", start.elapsed());
        assert_eq!(fs::read(&p).unwrap(), before);
        assert_eq!(files(&p), ["user.json"], "no temp file left");
        drop(held);
        m.save().unwrap();
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    // Concurrency fixes found with docs/formal/personal-memory (UF30-UF35). More of them, with traces, are in
    // tests/personal_memory_tla_trace.rs.

    fn texts(p: &Path) -> Vec<String> {
        let mut v: Vec<_> = PersonalMemory::open(p.into()).unwrap().list_entries().into_iter().map(|e| e.text).collect();
        v.sort();
        v
    }

    #[test]
    fn uf30_only_dead_writers_temp_files_are_swept() {
        let p = temp_path("sweep");
        let mut m = open_at(&p, T0);
        m.record("k", "word", "", None, true).unwrap();
        let dir = p.parent().unwrap();
        let orphan = dir.join(".user.json.0123456789abcdef.tmp");
        let others = [".user.json.ABCDEF0123456789.tmp", ".user.json.0123.tmp", "user.json.pre-rust.bak", ".user.json.x.tmp"];
        others.iter().for_each(|n| fs::write(dir.join(n), b"keep").unwrap());
        #[cfg(unix)]
        std::os::unix::fs::symlink(dir.join("user.json"), dir.join(".user.json.00000000000000aa.tmp")).unwrap();
        // The old staging name (`.user.json.<pid>.tmp`), planted as a second name of another file.
        let (victim, planted) = (dir.join("victim.txt"), dir.join(format!(".user.json.{}.tmp", std::process::id())));
        fs::write(&victim, b"keep me").unwrap();
        fs::hard_link(&victim, &planted).unwrap();
        type Call = fn(&mut PersonalMemory, &Path);
        let calls: [Call; 6] = [
            |_, p| drop(PersonalMemory::open(p.into()).unwrap()),
            |m, _| m.reload().unwrap(),
            |m, _| m.save().unwrap(),
            |m, _| drop(m.record("k", "word", "", None, true).unwrap()),
            |m, _| assert!(!m.forget("no such id", false, None).unwrap()),
            |m, _| m.reset_all().unwrap(),
        ];
        for (i, call) in calls.iter().enumerate() {
            fs::write(&orphan, b"secret").unwrap();
            // While someone holds the lock, the file may belong to a live writer.
            let held = lock_dir(dir, true).unwrap();
            assert!(PersonalMemory::open(p.clone()).is_err());
            assert!(orphan.exists(), "call {i}");
            drop(held);
            call(&mut m, &p);
            assert!(!orphan.exists(), "call {i}");
            assert_eq!((fs::read(&victim).unwrap(), fs::read(&planted).unwrap()), (b"keep me".to_vec(), b"keep me".to_vec()), "call {i}");
        }
        fs::write(&victim, b"changed").unwrap();
        assert_eq!(fs::read(&planted).unwrap(), b"changed", "still the same file");
        assert!(others.iter().all(|n| dir.join(n).exists()));
        #[cfg(unix)]
        assert!(dir.join(".user.json.00000000000000aa.tmp").symlink_metadata().is_ok(), "a link is not ours");
        // An unreadable file does not stop the sweep.
        fs::write(&p, b"{broken").unwrap();
        fs::write(&orphan, b"secret").unwrap();
        assert!(m.reload().is_err());
        assert!(!orphan.exists());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn uf30_a_live_writers_temp_file_is_never_swept() {
        // A swept live temp file would make the writer's rename fail. These handles call without a pause, so on a
        // busy machine one of them can wait `LOCK_TIMEOUT` in vain (UF19). Only `TimedOut` is tried again, and all
        // three threads share the limit, so a lock that nobody gets makes the test fail and not hang.
        // With 60 threads on 2 CPUs, 121 runs needed at most 2 retries each.
        const MAX_RETRIES: usize = 10;
        let retries = std::sync::atomic::AtomicUsize::new(0);
        let timed_out = |e: &MemoryError| {
            let again = matches!(e, MemoryError::Io { kind } if kind == "TimedOut");
            if again {
                let n = retries.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
                assert!(n <= MAX_RETRIES, "TimedOut {n} times: gave up after {MAX_RETRIES} retries");
            }
            again
        };
        let p = temp_path("live-temp");
        PersonalMemory::open(p.clone()).unwrap().save().unwrap();
        std::thread::scope(|s| {
            let handles = ["a", "b"].map(|tag| (tag, open_at(&p, T0)));
            let writers = handles.map(|(tag, mut m)| {
                s.spawn(move || {
                    for i in 0..150 {
                        // A `record` that timed out stays in memory, so only the save is left to do.
                        let mut r = m.record(&format!("{tag}{i}"), "word", "", None, true).map(drop);
                        while r.as_ref().is_err_and(timed_out) {
                            r = m.save();
                        }
                        r.unwrap();
                    }
                })
            });
            while !writers.iter().all(|w| w.is_finished()) {
                match PersonalMemory::open(p.clone()) {
                    Err(e) if timed_out(&e) => {}
                    r => drop(r.unwrap()),
                }
            }
        });
        assert_eq!(PersonalMemory::open(p.clone()).unwrap().entry_count(), 300);
        assert_eq!(files(&p), ["user.json"]);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf30_a_reload_does_not_hold_the_lock_while_it_decodes() {
        // Waiters poll. If back-to-back reloads held the lock while they decode, a writer would time out.
        let p = temp_path("reload-lock");
        let mut m = open_at(&p, T0);
        (0..1_500).for_each(|i| drop(m.record(&format!("k{i}"), "word", "", None, false).unwrap()));
        m.save().unwrap();
        let dir = p.parent().unwrap();
        let (mut free, mut looks) = (0, 0);
        std::thread::scope(|s| {
            let reader = s.spawn(|| (0..40).for_each(|_| m.reload().unwrap()));
            while !reader.is_finished() {
                looks += 1;
                if crate::platform::open_lock(dir).unwrap().try_lock().is_ok() {
                    free += 1; // the handle is closed again, so the lock is free
                }
                std::thread::sleep(Duration::from_millis(1));
            }
        });
        assert!(looks >= 20 && free * 2 > looks, "the lock was free in {free} of {looks} looks");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf31_a_reset_or_clear_is_on_disk_when_it_returns_and_deletes_nothing_later() {
        for reset in [true, false] {
            let p = temp_path("reset-at-once");
            let mut a = open_at(&p, T0);
            for t in ["old", "used-again"] {
                a.record_with_word("k", t, "", None, Some(word_of(t)), true).unwrap();
            }
            let mut b = open_at(&p, T0 + 1.0);
            b.record("k", "unsaved", "", None, false).unwrap();
            if reset { b.reset_all().unwrap() } else { b.clear_auto_entries().unwrap() }
            assert_eq!((b.entry_count(), b.words().len(), texts(&p).len(), disk_words(&p).len()), (0, 0, 0, 0));
            a.set_now(Some(T0 + 2.0)).unwrap();
            a.record_with_word("k", "used-again", "", None, Some(word_of("used-again")), true).unwrap();
            a.record("k", "new", "", None, true).unwrap();
            b.record("k", "mine", "", None, true).unwrap();
            b.save().unwrap();
            assert_eq!(texts(&p), ["mine", "new", "used-again"], "reset={reset}");
            assert_eq!(disk_words(&p), [("used-again".to_string(), Origin::Auto)], "reset={reset}");
            let _ = fs::remove_dir_all(p.parent().unwrap());
        }
    }

    #[test]
    fn uf32_a_failed_delete_changes_neither_memory_nor_disk() {
        let p = temp_path("failed-delete");
        let mut m = open_at(&p, T0);
        let gone = recorded_id(m.record("k", "gone", "", None, true).unwrap());
        m.forget(&gone, true, None).unwrap();
        let id = recorded_id(m.record_with_word("k", "word", "", None, Some(word_of("word")), true).unwrap());
        m.add_manual_entry("k", "", "manual", Language::En, true).unwrap();
        let tomb = m.list_tombstones()[0].id.clone();
        let state = |m: &PersonalMemory| (m.export_json().unwrap(), m.best_match("k", "").map(|e| e.id));
        let (before, disk) = (state(&m), fs::read(&p).unwrap());
        let held = lock_dir(p.parent().unwrap(), true).unwrap();
        let timed_out = || MemoryError::Io { kind: "TimedOut".into() };
        assert_eq!(m.reset_all(), Err(timed_out()));
        assert_eq!(m.clear_auto_entries(), Err(timed_out()));
        assert_eq!(m.forget(&id, false, None), Err(timed_out()));
        assert_eq!(m.forget(&id, true, None), Err(timed_out()));
        assert_eq!(m.remove_tombstone(&tomb), Err(timed_out()));
        drop(held);
        assert_eq!(state(&m), before);
        m.save().unwrap();
        assert_eq!(fs::read(&p).unwrap(), disk, "nothing is left to delete later");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf33_deletes_match_the_word_and_report_what_was_there() {
        let p = temp_path("rotated");
        let mut a = open_at(&p, T0);
        let ctx = recorded_id(a.record("k", "\u{e9}", "\u{4e00}", None, true).unwrap());
        a.record("k", "\u{e9}", "", None, true).unwrap();
        a.add_manual_entry("k", "", "\u{e9}", Language::En, true).unwrap();
        let mut b = open_at(&p, T0 + 1.0);
        // B replaces the entry with context U+4E00 by one with another id and spelling.
        b.forget(&ctx, false, None).unwrap();
        let new = recorded_id(b.record("k", "e\u{301}", "\u{4e00}", None, true).unwrap());
        assert_ne!(new, ctx);
        assert!(a.forget(&ctx, false, None).unwrap());
        let left: Vec<_> = PersonalMemory::open(p.clone()).unwrap().list_entries().into_iter().map(|e| (e.origin, e.context_prefix)).collect();
        assert_eq!(left.len(), 2, "other context and other origin stay: {left:?}");
        assert!(left.iter().all(|(_, c)| c.is_empty()));
        // Already gone on disk: false, no write, and memory follows.
        let before = fs::read(&p).unwrap();
        assert!(!b.forget(&new, false, None).unwrap());
        assert_eq!(b.entry_count(), 2);
        assert_eq!(fs::read(&p).unwrap(), before);
        // An id this handle has not loaded is looked up on disk.
        let late = recorded_id(a.record("k", "late", "", None, true).unwrap());
        assert!(b.forget(&late, true, None).unwrap());
        let tomb = b.list_tombstones()[0].id.clone();
        assert!(a.remove_tombstone(&tomb).unwrap());
        assert!(!b.remove_tombstone(&tomb).unwrap(), "already gone");
        assert!(b.list_tombstones().is_empty());
        // So is one that this handle has dropped from memory, as `prune_file` does.
        let id = recorded_id(a.record("k", "pruned", "", None, true).unwrap());
        a.file.entries.retain(|e| e.id != id);
        a.rebuild_indexes();
        assert!(a.forget(&id, true, None).unwrap());
        assert_eq!(a.record("k", "pruned", "", None, true).unwrap(), RecordResult::BlockedByTombstone);
        // Unsaved entries count as there.
        let id = recorded_id(b.record("k", "unsaved", "", None, false).unwrap());
        assert!(b.forget(&id, false, None).unwrap());
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf33_a_delete_of_nothing_creates_no_file() {
        let p = temp_path("nothing");
        let mut m = open_at(&p, T0);
        assert!(!m.forget("no such id", true, None).unwrap());
        assert!(!m.remove_tombstone("no such id").unwrap());
        assert!(!p.parent().unwrap().exists());
        // The whole directory went away: nothing to delete, and memory follows.
        let id = recorded_id(m.record("k", "word", "", None, true).unwrap());
        fs::remove_dir_all(p.parent().unwrap()).unwrap();
        assert!(!m.forget(&id, false, None).unwrap());
        assert_eq!(m.entry_count(), 0);
        assert!(!p.parent().unwrap().exists());
    }

    #[test]
    fn uf34_a_blocked_learn_looks_at_the_file_and_keeps_unsaved_changes() {
        let p = temp_path("stale-block");
        let mut a = open_at(&p, T0);
        let id = recorded_id(a.record("k", "word", "", None, true).unwrap());
        a.forget(&id, true, None).unwrap();
        let tomb = a.list_tombstones()[0].id.clone();
        for persist in [true, false] {
            let mut b = open_at(&p, T0 + 1.0);
            b.record("k", "unsaved", "", None, false).unwrap();
            assert_eq!(b.record("k", "word", "", None, persist).unwrap(), RecordResult::BlockedByTombstone);
            let before = fs::read(&p).unwrap();
            a.remove_tombstone(&tomb).unwrap();
            // The look needs no lock, so a writer that holds it does not delay a learn in memory.
            let held = lock_dir(p.parent().unwrap(), true).unwrap();
            let start = Instant::now();
            assert!(matches!(b.record("k", "word", "", None, false).unwrap(), RecordResult::Recorded { .. }));
            assert!(start.elapsed() < LOCK_TIMEOUT / 2);
            drop(held);
            assert_eq!(b.entry_count(), 2, "the unsaved entry is still there");
            b.save().unwrap();
            assert_eq!(texts(&p), ["unsaved", "word"]);
            fs::write(&p, before).unwrap();
            a.reload().unwrap();
        }
        // This handle's own tombstone blocks, also when the file is the one it wrote.
        let mut c = open_at(&p, T0 + 2.0);
        let id = recorded_id(c.record("k", "mine", "", None, true).unwrap());
        c.forget(&id, true, None).unwrap();
        assert_eq!(c.record("k", "mine", "", None, true).unwrap(), RecordResult::BlockedByTombstone);
        // A newer file: the learn fails with the reason and the file is left alone.
        fs::write(&p, b"{\"version\":3}").unwrap();
        assert_eq!(c.record("k", "mine", "", None, false).unwrap(), RecordResult::BlockedByTombstone);
        let mut d = c;
        d.write_blocked = false;
        assert_eq!(d.record("k", "mine", "", None, true), Err(MemoryError::UnsupportedVersion { version: 3 }));
        assert!(d.is_write_blocked());
        assert_eq!(fs::read(&p).unwrap(), b"{\"version\":3}");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf35_clear_auto_covers_unloaded_entries_and_words_only() {
        let p = temp_path("clear-all");
        let (mut a, mut b) = (open_at(&p, T0), open_at(&p, T0));
        let id = recorded_id(a.record("k", "never", "", None, true).unwrap());
        a.forget(&id, true, None).unwrap();
        a.record_with_word("k", "auto", "", None, Some(word_of("auto")), true).unwrap();
        a.add_manual_entry_with_word("k", "", "manual", Language::En, Some(word_of("manual")), true).unwrap();
        b.record("k", "unsaved", "", None, false).unwrap();
        b.clear_auto_entries().unwrap();
        let r = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(r.words().iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), ["manual"]);
        assert_eq!((texts(&p), r.list_tombstones().len()), (vec!["manual".to_string()], 1));
        // A learn after the clear is newer and stays.
        a.record("k", "auto", "", None, true).unwrap();
        b.save().unwrap();
        assert_eq!(texts(&p), ["auto", "manual"]);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    fn disk_words(p: &Path) -> Vec<(String, Origin)> {
        PersonalMemory::open(p.into()).unwrap().words().iter().map(|w| (w.text.clone(), w.origin.unwrap())).collect()
    }

    #[test]
    fn uf35_clear_auto_keeps_a_manual_word_that_this_handle_learned_automatically() {
        let p = temp_path("clear-manual-word");
        let (mut a, mut b) = (open_at(&p, 200.0), open_at(&p, 100.0));
        b.record_with_word("k", "x", "", Some(Language::En), Some(word_of("x")), false).unwrap();
        a.add_manual_entry_with_word("k", "", "x", Language::En, Some(word_of("x")), true).unwrap();
        b.clear_auto_entries().unwrap();
        let r = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(r.list_entries().iter().map(|e| e.origin).collect::<Vec<_>>(), [Origin::Manual]);
        assert_eq!(disk_words(&p), [("x".to_string(), Origin::Manual)]);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf35_words_that_differ_only_in_language_are_two_words() {
        let p = temp_path("word-language");
        let (mut a, mut b) = (open_at(&p, 200.0), open_at(&p, 100.0));
        let zh = NewWord { language: Language::Zh, ..word_of("x") };
        b.record_with_word("k", "x", "", Some(Language::Zh), Some(zh), false).unwrap();
        a.add_manual_entry_with_word("k", "", "x", Language::En, Some(word_of("x")), true).unwrap();
        b.save().unwrap();
        assert_eq!(disk_words(&p).len(), 2);
        b.clear_auto_entries().unwrap();
        let r = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(r.words().iter().map(|w| (w.language, w.origin)).collect::<Vec<_>>(), [(Language::En, Some(Origin::Manual))]);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    /// Every order of 3 calls by two handles whose clocks disagree, on one word: once someone has added it by
    /// hand, no learn, clear, forget or save may take the manual word away (only `reset_all` may).
    #[test]
    fn uf35_no_order_of_calls_loses_a_manual_word() {
        // TAIPO_PM_DEPTH=4 also runs the forgets, and 4 calls (a few minutes; put TMPDIR on a RAM disk).
        let deeper: Option<u32> = std::env::var("TAIPO_PM_DEPTH").ok().and_then(|v| v.parse().ok());
        let depth = deeper.unwrap_or(3);
        let ops: &[usize] = if deeper.is_some() { &[0, 1, 2, 3, 4, 6, 8, 10] } else { &[0, 1, 2, 3, 4, 10] };
        let p = temp_path("manual-word-orders");
        let run = |h: &mut PersonalMemory, op: usize| -> bool {
            let w = || Some(word_of("x"));
            let persist = op % 2 == 0;
            match op / 2 {
                0 => drop(h.record_with_word("k", "x", "", None, w(), persist).unwrap()),
                1 => drop(h.add_manual_entry_with_word("k", "", "x", Language::En, w(), persist).unwrap()),
                2 => h.clear_auto_entries().unwrap(),
                3 | 4 => {
                    let id = h.list_entries().into_iter().find(|e| e.origin == Origin::Auto).map(|e| e.id);
                    if let Some(id) = id {
                        h.forget(&id, op / 2 == 4, None).unwrap();
                    }
                }
                _ => h.save().unwrap(),
            }
            op / 2 == 1
        };
        for learned_before in [false, true] {
            for n in 0..(2 * ops.len()).pow(depth) {
                let _ = fs::remove_file(&p);
                if learned_before {
                    open_at(&p, 50.0).record_with_word("k", "x", "", None, Some(word_of("x")), true).unwrap();
                }
                let mut handles = [open_at(&p, 100.0), open_at(&p, 200.0)];
                let (mut left, mut manual, mut calls) = (n, false, vec![]);
                for _ in 0..depth {
                    let (who, op) = (left % 2, ops[left / 2 % ops.len()]);
                    left /= 2 * ops.len();
                    calls.push((who, op));
                    manual |= run(&mut handles[who], op);
                }
                for h in &mut handles {
                    h.save().unwrap();
                }
                let kept = disk_words(&p) == [("x".to_string(), Origin::Manual)];
                assert!(kept || !manual, "learned_before={learned_before} calls={calls:?}");
            }
        }
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    /// `n` tombstones for words `w0..`, all at the handle's clock, added to the file at once.
    fn fill_tombstones(m: &mut PersonalMemory, n: usize) {
        let now = m.now();
        m.file.tombstones.extend((0..n).map(|i| PersonalTombstone { id: random_uuid(), keys: "k".into(), text: format!("w{i}"), created_at: now }));
        fs::create_dir_all(m.dir()).unwrap();
        fs::write(&m.path, encode(&m.file).unwrap()).unwrap();
        m.reload().unwrap();
    }

    #[test]
    fn uf37_a_new_tombstone_survives_the_cap_when_its_clock_is_behind() {
        for add_later in [false, true] {
            let p = temp_path("tomb-cap");
            let mut a = open_at(&p, 200.0);
            fill_tombstones(&mut a, MAX_TOMBSTONES);
            let x = recorded_id(a.record("k", "x", "", None, true).unwrap());
            let mut b = open_at(&p, 100.0);
            a.forget(&x, false, None).unwrap();
            assert!(b.forget(&x, true, None).unwrap());
            if add_later {
                // The next tombstones evict older ones first, also when this clock stays behind.
                for t in ["y", "z"] {
                    let id = recorded_id(b.record("k", t, "", None, true).unwrap());
                    assert!(b.forget(&id, true, None).unwrap());
                }
            }
            let mut r = PersonalMemory::open(p.clone()).unwrap();
            assert_eq!(r.list_tombstones().len(), MAX_TOMBSTONES);
            assert_eq!(r.record("k", "x", "", None, true).unwrap(), RecordResult::BlockedByTombstone, "add_later={add_later}");
            let _ = fs::remove_dir_all(p.parent().unwrap());
        }
    }

    #[test]
    fn uf37_new_tombstones_at_the_cap_do_not_evict_each_other() {
        // One below the cap on disk, so the first one fits with its early time.
        let p = temp_path("tomb-cap-three");
        fill_tombstones(&mut open_at(&p, 200.0), MAX_TOMBSTONES - 1);
        let mut b = open_at(&p, 100.0);
        for t in ["x", "y", "z"] {
            let id = recorded_id(b.record("k", t, "", None, false).unwrap());
            assert!(b.forget(&id, true, None).unwrap());
        }
        let mut r = PersonalMemory::open(p.clone()).unwrap();
        assert_eq!(r.list_tombstones().len(), MAX_TOMBSTONES);
        for t in ["x", "y", "z"] {
            assert_eq!(r.record("k", t, "", None, true).unwrap(), RecordResult::BlockedByTombstone, "{t}");
        }
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    fn assert_blocked(p: &Path, words: &[&str]) {
        let mut r = PersonalMemory::open(p.into()).unwrap();
        assert!(r.list_tombstones().len() <= MAX_TOMBSTONES);
        for t in words {
            assert_eq!(r.record("k", t, "", None, true).unwrap(), RecordResult::BlockedByTombstone, "{t}");
        }
    }

    fn forget_new(m: &mut PersonalMemory, text: &str) {
        let id = recorded_id(m.record("k", text, "", None, true).unwrap());
        assert!(m.forget(&id, true, None).unwrap());
    }

    /// A and then B, whose clock is behind, forget "x" at the cap; B then forgets `later`.
    fn two_handles_forget_one_word(later: &[&str]) {
        let p = temp_path("tomb-cap-twice");
        let mut a = open_at(&p, 200.0);
        fill_tombstones(&mut a, MAX_TOMBSTONES);
        let x = recorded_id(a.record("k", "x", "", None, true).unwrap());
        let mut b = open_at(&p, 100.0);
        assert!(a.forget(&x, true, None).unwrap());
        let time = |p: &Path| PersonalMemory::open(p.into()).unwrap().list_tombstones().iter().find(|t| t.text == "x").unwrap().created_at;
        let before = time(&p);
        assert!(b.forget(&x, true, None).unwrap());
        b.save().unwrap();
        let after = time(&p);
        for t in later {
            forget_new(&mut b, t);
        }
        assert_blocked(&p, &[&["x"], later].concat());
        assert!(after >= before, "{after} < {before}");
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf37_two_handles_forget_one_word_then_another() {
        two_handles_forget_one_word(&["y"]);
    }

    #[test]
    fn uf37_two_handles_forget_one_word_then_two_others() {
        two_handles_forget_one_word(&["y", "z"]);
    }

    #[test]
    fn uf37_forgetting_the_oldest_word_again_at_the_cap_makes_it_the_newest() {
        for later in [&["y"][..], &["y", "z"]] {
            let p = temp_path("tomb-cap-again");
            forget_new(&mut open_at(&p, 50.0), "x");
            fill_tombstones(&mut open_at(&p, 200.0), MAX_TOMBSTONES - 1);
            let mut b = open_at(&p, 100.0);
            let manual = b.add_manual_entry("k", "", "x", Language::En, true).unwrap();
            assert!(b.forget(&manual.id, true, None).unwrap());
            for t in later {
                forget_new(&mut b, t);
            }
            assert_blocked(&p, &[&["x"], later].concat());
            let _ = fs::remove_dir_all(p.parent().unwrap());
        }
    }

    #[test]
    fn uf37_a_replaced_tombstone_keeps_the_latest_time_of_all_spellings() {
        let p = temp_path("tomb-time");
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        let tomb = |n: u8, text: &str, t: f64| PersonalTombstone { id: format!("00000000-0000-4000-8000-{n:012}"), keys: "k".into(), text: text.into(), created_at: t };
        let file = FileV2 { tombstones: vec![tomb(1, "\u{e9}", 300.0), tomb(2, "e\u{301}", 250.0)], ..FileV2::default() };
        for (now, want) in [(100.0, 300.0), (400.0, 400.0)] {
            fs::write(&p, encode(&file).unwrap()).unwrap();
            let mut m = open_at(&p, now);
            let manual = m.add_manual_entry("k", "", "e\u{301}", Language::En, true).unwrap();
            assert!(m.forget(&manual.id, true, None).unwrap());
            let times: Vec<_> = PersonalMemory::open(p.clone()).unwrap().list_tombstones().iter().map(|t| t.created_at).collect();
            assert_eq!(times, [want], "now={now}");
        }
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    /// At these times `t + 1.0 == t`, or no later finite time exists.
    #[test]
    fn uf37_new_tombstones_at_the_cap_stay_when_one_second_is_below_the_f64_step() {
        const TWO_53: f64 = 9_007_199_254_740_992.0;
        assert_eq!(TWO_53 + 1.0, TWO_53);
        let (first, second) = ("00000000-0000-4000-8000-000000000000", "00000000-0000-4000-8000-000000000001");
        for latest in [TWO_53, -TWO_53 * 4.0, 1e300, f64::MAX.next_down(), f64::MAX] {
            let p = temp_path("tomb-cap-f64");
            let mut m = open_at(&p, latest);
            fill_tombstones(&mut m, MAX_TOMBSTONES);
            // The smallest ids: on equal times these two are the first to go.
            for (text, id) in [("x", first), ("y", second)] {
                let e = recorded_id(m.record("k", text, "", None, true).unwrap());
                assert!(m.forget(&e, true, Some(id.into())).unwrap());
            }
            let tombs = PersonalMemory::open(p.clone()).unwrap().list_tombstones();
            assert_eq!(tombs.len(), MAX_TOMBSTONES, "{latest:e}");
            let time = |text: &str| tombs.iter().find(|t| t.text == text).map(|t| t.created_at);
            let (x, y) = (time("x"), time("y"));
            assert!(x.is_some() && x < y, "{latest:e}: {x:?} {y:?}");
            assert!(tombs.iter().all(|t| t.text == "x" || t.text == "y" || Some(t.created_at) < x), "{latest:e}");
            assert_blocked(&p, &["x", "y"]);
            let _ = fs::remove_dir_all(p.parent().unwrap());
        }
    }

    /// A file with these times, oldest first, then one `forget` at clock 100. Returns the times before and after,
    /// without the new tombstone, which must be the latest one at `f64::MAX`.
    fn forget_at_f64_max(times: &[f64]) -> (Vec<(String, f64)>, Vec<(String, f64)>) {
        let p = temp_path("tomb-cap-f64-max");
        let mut m = open_at(&p, 100.0);
        fill_tombstones(&mut m, times.len());
        for (i, (t, time)) in m.file.tombstones.iter_mut().zip(times).enumerate() {
            (t.id, t.created_at) = (format!("00000000-0000-4000-8000-{:012}", i + 1), *time);
        }
        fs::write(&p, encode(&m.file).unwrap()).unwrap();
        m.reload().unwrap();
        let sorted = |m: &PersonalMemory| {
            let mut v = m.list_tombstones();
            v.sort_by(oldest_first);
            v.into_iter().map(|t| (t.text, t.created_at)).collect::<Vec<_>>()
        };
        let before = sorted(&m);
        let id = recorded_id(m.record("k", "x", "", None, true).unwrap());
        // The smallest id: on equal times it would be the first to go.
        assert_eq!(m.forget(&id, true, Some("00000000-0000-4000-8000-000000000000".into())), Ok(true));
        let mut after = sorted(&PersonalMemory::open(p.clone()).unwrap());
        assert_eq!(after.pop(), Some(("x".to_string(), f64::MAX)));
        assert_blocked(&p, &["x"]);
        let _ = fs::remove_dir_all(p.parent().unwrap());
        (before, after)
    }

    #[test]
    fn uf37_making_room_at_f64_max_never_writes_an_infinite_time() {
        for low in [3, 4] {
            let mut times = vec![-f64::MAX; low];
            times.resize(MAX_TOMBSTONES, f64::MAX);
            let (before, after) = forget_at_f64_max(&times);
            let names = |v: &[(String, f64)]| v.iter().map(|t| t.0.clone()).collect::<Vec<_>>();
            assert_eq!(names(&after), names(&before[1..]), "low={low}: only the oldest goes, the order stays");
            assert_eq!(after[..low - 1], before[1..low], "low={low}");
            assert!(after[low - 1..].windows(2).all(|w| w[0].1 < w[1].1) && after[MAX_TOMBSTONES - 2].1 < f64::MAX, "low={low}");
        }
    }

    #[test]
    fn uf37_making_room_at_f64_max_moves_only_the_times_that_collide() {
        let (max1, max2, max3) = (f64::MAX.next_down(), f64::MAX.next_down().next_down(), f64::MAX.next_down().next_down().next_down());
        for (top, want) in [
            (&[f64::MAX][..], &[max1][..]),
            (&[max1, max1, f64::MAX], &[max3, max2, max1]),
            // A gap below the top stops the move.
            (&[max3, max3, f64::MAX], &[max3, max3, max1]),
        ] {
            // At 500 the oldest of the others goes; at 499 all of them stay.
            for total in [MAX_TOMBSTONES, MAX_TOMBSTONES - 1] {
                let low = total - top.len();
                let (before, after) = forget_at_f64_max(&[&vec![101.0; low][..], top].concat());
                let evicted = total + 1 - MAX_TOMBSTONES;
                let kept = low - evicted;
                assert_eq!(after[..kept], before[evicted..low], "every 101.0 stays");
                assert_eq!(after[kept..].iter().map(|t| t.1).collect::<Vec<_>>(), want);
                assert!(after.iter().map(|t| &t.0).eq(before[evicted..].iter().map(|t| &t.0)), "the order stays");
            }
        }
    }

    #[test]
    fn uf38_a_tombstone_written_again_under_its_id_survives_every_other_handle() {
        for again_at in [300.0, 200.0, 150.0] {
            for reset in [false, true] {
                let p = temp_path("reused-id-clock");
                let mut a = open_at(&p, 200.0);
                let x = recorded_id(a.record("k", "x", "", None, true).unwrap());
                a.forget(&x, true, Some(TID.into())).unwrap();
                let mut b = open_at(&p, 200.0);
                if reset {
                    b.reset_all().unwrap();
                }
                a.set_now(Some(again_at)).unwrap();
                let manual = a.add_manual_entry("k", "", "x", Language::En, true).unwrap();
                a.forget(&manual.id, true, Some(TID.into())).unwrap();
                b.save().unwrap();
                assert_blocked(&p, &["x"]);
                let want = if reset { again_at } else { again_at.max(200.0) };
                assert_eq!(saved_time(&p, "x"), Some(want), "reset={reset}");
                let _ = fs::remove_dir_all(p.parent().unwrap());
            }
        }
    }

    #[test]
    fn uf37_equal_times_do_not_evict_the_new_tombstone() {
        // Random ids: without the rule, the new one is the smallest of 501 only sometimes, so give it the smallest.
        let p = temp_path("tomb-cap-tie");
        let mut m = open_at(&p, 200.0);
        fill_tombstones(&mut m, MAX_TOMBSTONES);
        let id = recorded_id(m.record("k", "x", "", None, true).unwrap());
        assert!(m.forget(&id, true, Some("00000000-0000-4000-8000-000000000000".into())).unwrap());
        assert_eq!(m.record("k", "x", "", None, true).unwrap(), RecordResult::BlockedByTombstone);
        assert_eq!(m.list_tombstones().len(), MAX_TOMBSTONES);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf38_one_id_on_two_tombstones_loses_neither() {
        let p = temp_path("shared-tombstone-id");
        let (mut a, mut b) = (open_at(&p, 100.0), open_at(&p, 100.0));
        for (m, text) in [(&mut a, "x"), (&mut b, "y")] {
            let id = recorded_id(m.record("k", text, "", None, false).unwrap());
            m.forget(&id, true, Some(TID.into())).unwrap();
        }
        a.save().unwrap();
        b.save().unwrap();
        let mut texts: Vec<_> = PersonalMemory::open(p.clone()).unwrap().list_tombstones().into_iter().map(|t| t.text).collect();
        texts.sort();
        assert_eq!(texts, ["x", "y"]);
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    #[test]
    fn uf39_times_read_back_exactly_so_an_unchanged_record_is_never_a_change() {
        let p = temp_path("float-times");
        for i in 0..300 {
            let _ = fs::remove_file(&p);
            let now = T0 + f64::from(i) * 12_345.678_912_3;
            let mut a = open_at(&p, now);
            let x = recorded_id(a.record("k", "never", "", None, true).unwrap());
            a.forget(&x, true, None).unwrap();
            a.record("k", "old", "", None, true).unwrap();
            let other = PersonalMemory::open(p.clone()).unwrap();
            assert_eq!(other.list_tombstones()[0].created_at.to_bits(), now.to_bits(), "{now}");
            // `a` hashed the computed times, `other` those it read from the file.
            assert_eq!(a.base.entries, other.base.entries, "{now}");
        }
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }

    const TID: &str = "AAAAAAAA-0000-4000-8000-000000000001";

    fn saved_time(p: &Path, text: &str) -> Option<f64> {
        PersonalMemory::open(p.into()).unwrap().list_tombstones().iter().find(|t| t.text == text).map(|t| t.created_at)
    }

    /// Every order of 2 (TAIPO_PM_DEPTH: more) calls by two handles whose clocks disagree, on one word. Each delete is
    /// on disk when it returns, and what it promised holds through every later call, until one that may undo it.
    #[test]
    fn uf40_every_delete_is_complete_on_disk_and_stays_through_any_order_of_calls() {
        const OPS: usize = 12;
        let p = temp_path("delete-orders");
        let depth: u32 = std::env::var("TAIPO_PM_DEPTH").ok().and_then(|v| v.parse().ok()).unwrap_or(2);
        for start in 0..3 {
            for n in 0..(2 * OPS).pow(depth) {
                let _ = fs::remove_file(&p);
                let w = || Some(word_of("x"));
                let mut ids: Vec<String> = vec![];
                if start > 0 {
                    let mut m = open_at(&p, 150.0);
                    ids.push(m.add_manual_entry_with_word("k", "", "x", Language::En, w(), true).unwrap().id);
                    if start == 2 {
                        m.forget(&ids[0], true, Some(TID.into())).unwrap();
                    }
                }
                let mut handles = [open_at(&p, 100.0), open_at(&p, 200.0)];
                let mut never = saved_time(&p, "x"); // the time of the "never learn" that must be on disk
                let (mut left, mut calls) = (n, vec![]);
                for _ in 0..depth {
                    let (who, op) = (left % 2, left / 2 % OPS);
                    left /= 2 * OPS;
                    calls.push((who, op));
                    let before = PersonalMemory::open(p.clone()).unwrap();
                    let h = &mut handles[who];
                    // An id this handle knows; else one that only another handle has seen.
                    let known = h.list_entries().iter().min_by_key(|e| e.origin as u8).map(|e| e.id.clone()).or_else(|| ids.last().cloned()).unwrap_or_else(|| TID.into());
                    let mut hit = None;
                    match op {
                        0 | 1 => {
                            if let RecordResult::Recorded { id } = h.record_with_word("k", "x", "", None, w(), op == 0).unwrap() {
                                ids.push(id);
                            }
                        }
                        2 | 3 => ids.push(h.add_manual_entry_with_word("k", "", "x", Language::En, w(), op == 2).unwrap().id),
                        4 => h.reset_all().unwrap(),
                        5 => h.clear_auto_entries().unwrap(),
                        6 => hit = Some(h.forget(&known, false, None).unwrap()),
                        7 => hit = Some(h.forget(&known, true, None).unwrap()),
                        8 => hit = Some(h.forget(&known, true, Some(TID.into())).unwrap()),
                        9 => {
                            let t = h.list_tombstones().first().or(before.list_tombstones().first()).map_or(TID.to_string(), |t| t.id.clone());
                            hit = Some(h.remove_tombstone(&t).unwrap());
                        }
                        10 => h.reload().unwrap(),
                        _ => h.save().unwrap(),
                    }
                    let memory = h.export_json().unwrap();
                    let after = PersonalMemory::open(p.clone()).unwrap();
                    let what = format!("start={start} calls={calls:?}");
                    let manual = |m: &PersonalMemory| m.list_entries().into_iter().filter(|e| e.origin == Origin::Manual).collect::<Vec<_>>();
                    match op {
                        4 => {
                            assert_eq!(after.file, FileV2::default(), "{what}");
                            never = None;
                        }
                        5 => {
                            assert_eq!(after.auto_entry_count(), 0, "{what}");
                            assert!(after.words().iter().all(is_manual), "{what}");
                            assert!(manual(&before).iter().all(|e| manual(&after).iter().any(|x| same_text(&x.text, &e.text))), "{what}");
                        }
                        7 | 8 if hit == Some(true) => {
                            let time = saved_time(&p, "x");
                            assert!(time.is_some() && time >= never && time >= Some([100.0, 200.0][who]), "{what}: {never:?} -> {time:?}");
                            never = time;
                        }
                        9 if hit == Some(true) => never = None,
                        9 => assert!(after.list_tombstones().is_empty(), "{what}"),
                        _ => {}
                    }
                    if hit == Some(false) {
                        assert_eq!(after.file, before.file, "{what}");
                    }
                    if (4..=9).contains(&op) && hit != Some(false) {
                        assert_eq!(memory, after.export_json().unwrap(), "{what}");
                    }
                    assert_eq!(saved_time(&p, "x"), never, "{what}");
                    assert!(never.is_none() || after.auto_entry_count() == 0, "{what}");
                }
            }
        }
        let _ = fs::remove_dir_all(p.parent().unwrap());
    }
}
