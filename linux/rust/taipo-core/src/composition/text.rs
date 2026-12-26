//! Text and key splitting, key alignment and letter case (Spec 078 第 2 節衍生規則、第 5 節).

use std::cmp::Reverse;
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::sync::Arc;

use crate::personal_memory::same_text;

pub const TONE_KEYS: &[char] = &['3', '4', '6', '7', ' '];
pub const MAX_TSV_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_TSV_KEY_SCALARS: usize = 16;
pub const MAX_HOMOPHONES_PER_KEY: usize = 256;
pub const MAX_READINGS_PER_CHAR: usize = 32;
pub const MAX_ALIGN_TRANSITIONS_PER_REPLY: usize = 200_000;
pub const MAX_ALIGN_EDIT_CELLS_PER_REPLY: usize = 2_000_000;

pub fn is_tone(c: char) -> bool {
    TONE_KEYS.contains(&c)
}

/// A single-syllable key string: only the last key is a tone key.
pub fn is_single_syllable(keys: &str) -> bool {
    let n = keys.chars().count();
    n > 0 && keys.chars().enumerate().all(|(i, c)| is_tone(c) == (i + 1 == n))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum GrainKind {
    Zh,
    En,
    Digit,
    Punct,
    /// An undecoded unit: its text is the raw keys.
    Raw,
    /// Protected digits, the whole draft or a long number in it (Spec 078 外殼 3): decoded, verbatim.
    Verbatim,
}

impl GrainKind {
    pub fn decoded(self) -> bool {
        self != GrainKind::Raw
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Grain {
    pub text: String,
    pub start: usize,
    pub end: usize,
    pub kind: GrainKind,
    pub chosen: bool,
    pub margin: Option<f32>,
    pub aligned: bool,
}

/// Error from `Lexicon::parse_zh_checked`. Never contains TSV content, keys or text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LexiconParseError {
    TooLarge,
    MalformedRow,
    KeyTooLong,
    TooManyHomophones,
    TooManyReadings,
}

impl fmt::Display for LexiconParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            LexiconParseError::TooLarge => f.write_str("lexicon tsv exceeds maximum size"),
            LexiconParseError::MalformedRow => f.write_str("malformed lexicon tsv row"),
            LexiconParseError::KeyTooLong => f.write_str("lexicon key exceeds maximum length"),
            LexiconParseError::TooManyHomophones => f.write_str("lexicon homophones per key limit exceeded"),
            LexiconParseError::TooManyReadings => f.write_str("lexicon readings per character limit exceeded"),
        }
    }
}

impl std::error::Error for LexiconParseError {}

/// Lexicon backing a `CompositionCore`: parsed TSV (exact scalar `==`) or bundled Apple Zhuyin table (NFC `same_text`).
#[derive(Clone, Debug)]
pub enum LexiconSource {
    Parsed(Arc<Lexicon>),
    Bundled,
}

impl LexiconSource {
    pub fn is_bundled(&self) -> bool {
        matches!(self, LexiconSource::Bundled)
    }

    pub fn text_eq(&self, a: &str, b: &str) -> bool {
        match self {
            LexiconSource::Parsed(_) => a == b,
            LexiconSource::Bundled => same_text(a, b),
        }
    }

    pub fn homophones(&self, keys: &str) -> Vec<String> {
        match self {
            LexiconSource::Parsed(lex) => lex.homophones(keys).to_vec(),
            LexiconSource::Bundled => crate::zhuyin_lexicon::homophones(keys).map(|(c, _)| c.to_string()).collect(),
        }
    }
}

#[derive(Clone, Copy)]
enum LexRef<'a> {
    Parsed(&'a Lexicon),
    Bundled,
}

impl<'a> LexRef<'a> {
    fn from_source(src: &'a LexiconSource) -> Self {
        match src {
            LexiconSource::Parsed(lex) => LexRef::Parsed(lex.as_ref()),
            LexiconSource::Bundled => LexRef::Bundled,
        }
    }
}

/// Lexicon view the core needs: exact single-syllable homophones and per-character readings.
#[derive(Default, Debug)]
pub struct Lexicon {
    homophones: HashMap<String, Vec<String>>,
    readings: HashMap<char, Vec<String>>,
}

impl Lexicon {
    /// `zh.tsv` rows `keys<TAB>text<TAB>freq`. Single-character rows on single-syllable keys, frequency 0 included.
    pub fn parse_zh(tsv: &str) -> Self {
        let mut rows: HashMap<String, Vec<(Reverse<i64>, usize, String)>> = HashMap::new();
        let mut readings: HashMap<char, Vec<String>> = HashMap::new();
        let mut reading_seen: HashMap<char, HashSet<String>> = HashMap::new();
        for (i, line) in tsv.lines().enumerate() {
            let mut p = line.split('\t');
            let (Some(k), Some(t), Some(f)) = (p.next(), p.next(), p.next()) else { continue };
            let Ok(freq) = f.trim_end_matches('\r').trim().parse::<i64>() else { continue };
            let mut chars = t.chars();
            let (Some(c), None) = (chars.next(), chars.next()) else { continue };
            if !is_single_syllable(k) {
                continue;
            }
            rows.entry(k.to_string()).or_default().push((Reverse(freq), i, t.to_string()));
            if reading_seen.entry(c).or_default().insert(k.to_string()) {
                readings.entry(c).or_default().push(k.to_string());
            }
        }
        let homophones = rows
            .into_iter()
            .map(|(k, mut v)| {
                v.sort();
                let mut seen: HashSet<String> = HashSet::with_capacity(v.len());
                let mut out: Vec<String> = Vec::with_capacity(v.len());
                for (_, _, t) in v {
                    if seen.insert(t.clone()) {
                        out.push(t);
                    }
                }
                (k, out)
            })
            .collect();
        Lexicon { homophones, readings }
    }

    /// Strict bounded parser for untrusted/FFI `zh.tsv` input. Rejects oversize inputs, malformed rows,
    /// missing/non-integer/negative/`i64::MIN` frequencies, keys > `MAX_TSV_KEY_SCALARS`,
    /// homophones > `MAX_HOMOPHONES_PER_KEY`, or readings > `MAX_READINGS_PER_CHAR`.
    pub fn parse_zh_checked(tsv: &str) -> Result<Self, LexiconParseError> {
        if tsv.len() > MAX_TSV_BYTES {
            return Err(LexiconParseError::TooLarge);
        }
        let mut rows: HashMap<String, HashMap<String, (Reverse<i64>, usize)>> = HashMap::new();
        let mut readings: HashMap<char, Vec<String>> = HashMap::new();
        let mut reading_seen: HashMap<char, HashSet<String>> = HashMap::new();
        for (i, raw_line) in tsv.lines().enumerate() {
            let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
            if line.is_empty() {
                continue;
            }
            let mut p = line.split('\t');
            let (Some(k), Some(t), Some(f), None) = (p.next(), p.next(), p.next(), p.next()) else {
                return Err(LexiconParseError::MalformedRow);
            };
            if k.is_empty() || t.is_empty() {
                return Err(LexiconParseError::MalformedRow);
            }
            let freq = f.trim().parse::<i64>().map_err(|_| LexiconParseError::MalformedRow)?;
            if freq < 0 {
                return Err(LexiconParseError::MalformedRow);
            }
            if k.chars().count() > MAX_TSV_KEY_SCALARS {
                return Err(LexiconParseError::KeyTooLong);
            }
            let mut chars = t.chars();
            let (Some(c), None) = (chars.next(), chars.next()) else { continue };
            if !is_single_syllable(k) {
                continue;
            }
            let key_map = rows.entry(k.to_string()).or_default();
            if let Some(best) = key_map.get_mut(t) {
                let cand = (Reverse(freq), i);
                if cand < *best {
                    *best = cand;
                }
            } else {
                if key_map.len() >= MAX_HOMOPHONES_PER_KEY {
                    return Err(LexiconParseError::TooManyHomophones);
                }
                key_map.insert(t.to_string(), (Reverse(freq), i));
            }
            let r_seen = reading_seen.entry(c).or_default();
            if !r_seen.contains(k) {
                if r_seen.len() >= MAX_READINGS_PER_CHAR {
                    return Err(LexiconParseError::TooManyReadings);
                }
                r_seen.insert(k.to_string());
                readings.entry(c).or_default().push(k.to_string());
            }
        }
        let homophones = rows
            .into_iter()
            .map(|(k, map)| {
                let mut v: Vec<(Reverse<i64>, usize, String)> =
                    map.into_iter().map(|(t, (rev, i))| (rev, i, t)).collect();
                v.sort();
                let out = v.into_iter().map(|(_, _, t)| t).collect();
                (k, out)
            })
            .collect();
        Ok(Lexicon { homophones, readings })
    }

    pub fn homophones(&self, keys: &str) -> &[String] {
        self.homophones.get(keys).map(|v| v.as_slice()).unwrap_or(&[])
    }

    pub fn readings(&self, c: char) -> &[String] {
        self.readings.get(&c).map(|v| v.as_slice()).unwrap_or(&[])
    }

    pub fn key_count(&self) -> usize {
        self.homophones.len()
    }

    pub fn row_count(&self) -> usize {
        self.homophones.values().map(Vec::len).sum()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UnitKind {
    Syllable,
    Word,
}

/// Splits keys into units: a run ending in a tone key is a Zhuyin syllable, a trailing run without one a word.
/// Keys alone cannot show where an English word in the middle ends (`ji3Abcdefghao6`: the run `Abcdefghao6`
/// ends in a tone key), so such a run is one unit here and `align` cuts it by edit distance with no length
/// limit on the English piece.
pub fn split_units(keys: &[char]) -> Vec<(usize, usize, UnitKind)> {
    let mut out = Vec::new();
    let mut start = 0;
    for (i, &c) in keys.iter().enumerate() {
        if is_tone(c) {
            out.push((start, i + 1, UnitKind::Syllable));
            start = i + 1;
        }
    }
    if start < keys.len() {
        out.push((start, keys.len(), UnitKind::Word));
    }
    out
}

fn is_han(c: char) -> bool {
    matches!(c as u32, 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0x20000..=0x2FFFF)
}

/// Splits text into grains: one per Han character, one per ASCII letter run, one per digit run, one per other mark.
pub fn split_text(text: &str) -> Vec<(String, GrainKind)> {
    let mut out: Vec<(String, GrainKind)> = Vec::new();
    for c in text.chars() {
        let kind = if is_han(c) {
            GrainKind::Zh
        } else if c.is_ascii_alphabetic() {
            GrainKind::En
        } else if c.is_ascii_digit() {
            GrainKind::Digit
        } else {
            GrainKind::Punct
        };
        match out.last_mut() {
            Some((s, k)) if *k == kind && matches!(kind, GrainKind::En | GrainKind::Digit) => s.push(c),
            _ => out.push((c.to_string(), kind)),
        }
    }
    out
}

fn compatible(kind: GrainKind, unit: UnitKind) -> bool {
    match kind {
        GrainKind::Zh => unit == UnitKind::Syllable,
        GrainKind::En => unit == UnitKind::Word,
        _ => true,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AlignBudgetExceeded;

/// Dual-counter budget for one `DecodeReply` alignment pass: caps DP transitions and edit-distance cells
/// independently so neither many short transitions nor few large edit-distance tables can stall the UI thread.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AlignBudget {
    pub transitions: usize,
    pub edit_cells: usize,
}

impl Default for AlignBudget {
    fn default() -> Self {
        AlignBudget {
            transitions: MAX_ALIGN_TRANSITIONS_PER_REPLY,
            edit_cells: MAX_ALIGN_EDIT_CELLS_PER_REPLY,
        }
    }
}

impl AlignBudget {
    pub fn new(transitions: usize, edit_cells: usize) -> Self {
        AlignBudget { transitions, edit_cells }
    }

    pub fn consume_transition(&mut self) -> Result<(), AlignBudgetExceeded> {
        if self.transitions == 0 {
            return Err(AlignBudgetExceeded);
        }
        self.transitions -= 1;
        Ok(())
    }

    pub fn consume_edit_cells(&mut self, a_len: usize, b_len: usize) -> Result<(), AlignBudgetExceeded> {
        let cost = a_len.saturating_mul(b_len).max(1);
        if self.edit_cells < cost {
            self.edit_cells = 0;
            return Err(AlignBudgetExceeded);
        }
        self.edit_cells -= cost;
        Ok(())
    }
}

pub fn edit_distance(a: &[char], b: &[char]) -> usize {
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    for (i, ca) in a.iter().enumerate() {
        let mut cur = vec![i + 1; b.len() + 1];
        for (j, cb) in b.iter().enumerate() {
            cur[j + 1] = (prev[j] + usize::from(ca != cb)).min(prev[j + 1] + 1).min(cur[j] + 1);
        }
        prev = cur;
    }
    prev[b.len()]
}

pub fn edit_distance_bounded(
    a: &[char],
    b: &[char],
    budget: &mut AlignBudget,
) -> Result<usize, AlignBudgetExceeded> {
    budget.consume_edit_cells(a.len(), b.len())?;
    Ok(edit_distance(a, b))
}

fn piece_cost_bounded(
    lex: LexRef<'_>,
    text: &str,
    kind: GrainKind,
    keys: &[char],
    budget: &mut AlignBudget,
) -> Result<usize, AlignBudgetExceeded> {
    match kind {
        GrainKind::Zh => {
            let c = text.chars().next().unwrap_or(' ');
            let mut best: Option<usize> = None;
            match lex {
                LexRef::Parsed(l) => {
                    for r in l.readings(c) {
                        let rc: Vec<char> = r.chars().collect();
                        let d = edit_distance_bounded(&rc, keys, budget)?;
                        best = Some(best.map_or(d, |b| b.min(d)));
                    }
                }
                LexRef::Bundled => {
                    for r in crate::zhuyin_lexicon::readings(c) {
                        let rc: Vec<char> = r.chars().collect();
                        let d = edit_distance_bounded(&rc, keys, budget)?;
                        best = Some(best.map_or(d, |b| b.min(d)));
                    }
                }
            }
            Ok(best.unwrap_or(keys.len() + 1))
        }
        _ => {
            let a: Vec<char> = text.to_lowercase().chars().collect();
            let b: Vec<char> = keys.iter().flat_map(|c| c.to_lowercase()).collect();
            edit_distance_bounded(&a, &b, budget)
        }
    }
}

/// Most keys one Zhuyin syllable takes (initial, medial, final, tone); punctuation is capped at 4;
/// English and digit runs allow up to `piece_len + 8` keys (clamped to remaining keys).
const MAX_SYLLABLE_SPAN: usize = 8;
const MAX_PUNCT_SPAN: usize = 4;
const MAX_WORD_EXTRA_SPAN: usize = 8;
const UNIQUE_LEAD: usize = 2;

fn align_impl(
    lex: LexRef<'_>,
    text: &str,
    keys: &[char],
    offset: usize,
    budget: &mut AlignBudget,
) -> Result<Vec<Grain>, AlignBudgetExceeded> {
    let pieces = split_text(text);
    let units = split_units(keys);
    let grain = |(t, k): &(String, GrainKind), s: usize, e: usize, aligned: bool| Grain {
        text: t.clone(),
        start: s + offset,
        end: e + offset,
        kind: *k,
        chosen: false,
        margin: None,
        aligned,
    };
    if pieces.len() == units.len() && pieces.iter().zip(&units).all(|(p, u)| compatible(p.1, u.2)) {
        return Ok(pieces.iter().zip(&units).map(|(p, u)| grain(p, u.0, u.1, true)).collect());
    }
    let (n, m) = (pieces.len(), keys.len());
    if n == 0 {
        return Ok(Vec::new());
    }
    // dp[i][j]: the two best (cost, previous j, previous rank) for the first i pieces over the first j keys.
    type Cell = Vec<(usize, usize, usize)>;
    let mut dp: Vec<Vec<Cell>> = vec![vec![Vec::new(); m + 1]; n + 1];
    dp[0][0].push((0, 0, 0));
    for i in 0..n {
        let piece_len = pieces[i].0.chars().count();
        for j in 0..=m {
            if dp[i][j].is_empty() {
                continue;
            }
            let span = match pieces[i].1 {
                GrainKind::Zh => MAX_SYLLABLE_SPAN.min(m - j),
                GrainKind::Punct => MAX_PUNCT_SPAN.min(m - j),
                GrainKind::En | GrainKind::Digit => piece_len.saturating_add(MAX_WORD_EXTRA_SPAN).min(m - j),
                GrainKind::Raw | GrainKind::Verbatim => m - j,
            };
            for len in 0..=span {
                budget.consume_transition()?;
                let c = piece_cost_bounded(lex, &pieces[i].0, pieces[i].1, &keys[j..j + len], budget)?;
                for r in 0..dp[i][j].len() {
                    let cost = dp[i][j][r].0 + c;
                    let cell = &mut dp[i + 1][j + len];
                    cell.push((cost, j, r));
                    cell.sort();
                    cell.truncate(2);
                }
            }
        }
    }
    let end = &dp[n][m];
    if end.is_empty() {
        // No split fits: the last piece takes every key, so ranges stay contiguous.
        return Ok(pieces
            .iter()
            .enumerate()
            .map(|(i, p)| if i + 1 == n { grain(p, 0, m, false) } else { grain(p, 0, 0, false) })
            .collect());
    }
    let aligned = end.len() < 2 || end[1].0 >= end[0].0 + UNIQUE_LEAD;
    let mut cuts = vec![m; n + 1];
    let (mut j, mut r) = (m, 0);
    for i in (1..=n).rev() {
        let (_, pj, pr) = dp[i][j][r];
        cuts[i] = j;
        j = pj;
        r = pr;
    }
    cuts[0] = 0;
    Ok(pieces.iter().enumerate().map(|(i, p)| grain(p, cuts[i], cuts[i + 1], aligned)).collect())
}

/// Bounded alignment sharing `budget` across all rows in one decode reply.
pub fn align_with_budget(
    lex: &LexiconSource,
    text: &str,
    keys: &[char],
    offset: usize,
    budget: &mut AlignBudget,
) -> Result<Vec<Grain>, AlignBudgetExceeded> {
    align_impl(LexRef::from_source(lex), text, keys, offset, budget)
}

/// Aligns `text` to `keys` (ranges relative to `keys`, shifted by `offset`). Equal unit counts with matching
/// kinds align one to one; otherwise a minimum edit-distance split, aligned only when unique and ahead by 2.
pub fn align(lex: &Lexicon, text: &str, keys: &[char], offset: usize) -> Vec<Grain> {
    let mut unlimited = AlignBudget::new(usize::MAX, usize::MAX);
    align_impl(LexRef::Parsed(lex), text, keys, offset, &mut unlimited).expect("unlimited budget")
}

/// A number that stays as typed.
pub fn verbatim_grain(keys: &[char], start: usize, end: usize) -> Grain {
    Grain {
        text: keys[start..end].iter().collect(),
        start,
        end,
        kind: GrainKind::Verbatim,
        chosen: false,
        margin: None,
        aligned: true,
    }
}

/// Grains for undecoded keys `keys[from..]`: one raw grain per unit, one verbatim grain per range of `numbers`.
pub fn raw_grains(keys: &[char], from: usize, numbers: &[(usize, usize)]) -> Vec<Grain> {
    let mut out = Vec::new();
    let mut at = from;
    let end = (keys.len(), keys.len());
    for &(start, stop) in numbers.iter().filter(|n| n.0 >= from).chain([&end]) {
        out.extend(split_units(&keys[at..start]).into_iter().map(|(s, e, _)| Grain {
            text: keys[at + s..at + e].iter().collect(),
            start: at + s,
            end: at + e,
            kind: GrainKind::Raw,
            chosen: false,
            margin: None,
            aligned: false,
        }));
        if start < stop {
            out.push(verbatim_grain(keys, start, stop));
        }
        at = stop;
    }
    out
}

/// Spec 078 CA1: an English grain that differs from its keys only in letter case takes the typed spelling.
pub fn keep_typed_case(grains: &mut [Grain], keys: &[char]) {
    for g in grains.iter_mut().filter(|g| g.kind == GrainKind::En && g.end <= keys.len()) {
        let typed: String = keys[g.start..g.end].iter().collect();
        if typed != g.text && typed.to_lowercase() == g.text.to_lowercase() {
            g.text = typed;
        }
    }
}

pub fn joined(grains: &[Grain]) -> String {
    grains.iter().map(|g| g.text.as_str()).collect()
}

/// Spec 078 CA3: all-upper and capitalized rows of an all-lowercase English part; Chinese parts unchanged.
pub fn case_variants(grains: &[Grain]) -> Vec<String> {
    let en: Vec<&Grain> = grains.iter().filter(|g| g.kind == GrainKind::En).collect();
    if en.is_empty() || !en.iter().all(|g| g.text.chars().all(|c| c.is_ascii_lowercase())) {
        return Vec::new();
    }
    let map = |f: &dyn Fn(&str) -> String| -> String {
        grains.iter().map(|g| if g.kind == GrainKind::En { f(&g.text) } else { g.text.clone() }).collect()
    };
    let upper = map(&|s| s.to_ascii_uppercase());
    let capital = map(&|s| {
        let mut c = s.chars();
        c.next().map(|f| f.to_ascii_uppercase().to_string() + c.as_str()).unwrap_or_default()
    });
    vec![upper, capital]
}
