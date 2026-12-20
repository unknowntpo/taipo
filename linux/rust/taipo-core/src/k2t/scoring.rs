//! Text scoring of the Key2Text evaluation (Spec 070; the Swift side is `Sources/TaipoKey2Text/Key2TextScoring.swift`).
//! Candidate scores from logits are in `beam.rs`.
//!
//! Inputs named `nfc` must already be in Unicode NFC: Swift composes them with Foundation, and this crate takes no
//! Unicode normalization dependency.

use std::collections::HashMap;

/// Lowercases each scalar on its own, as Swift does: `Σ` is always `σ`. `str::to_lowercase` would give a final `ς`.
fn lowercase(s: &str) -> String {
    s.chars().flat_map(char::to_lowercase).collect()
}

/// Foundation `CharacterSet.whitespacesAndNewlines` also holds U+200B, which is not White_Space.
fn trim(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{200B}')
}

/// Full-width ASCII to half-width, no whitespace, lowercase.
pub fn loose_compact(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_whitespace())
        .map(|c| if ('\u{FF01}'..='\u{FF5E}').contains(&c) { (c as u32 - 0xFEE0) as u8 as char } else { c })
        .flat_map(char::to_lowercase)
        .collect()
}

/// One space is kept between two ASCII characters; all other whitespace is removed.
pub fn strict_normalize(nfc: &str, case_sensitive: bool) -> String {
    let trimmed = trim(nfc);
    let text = if case_sensitive { trimmed.to_string() } else { lowercase(trimmed) };
    let mut out = String::with_capacity(text.len());
    let mut space = false;
    for c in text.chars() {
        if c.is_whitespace() {
            space = true;
            continue;
        }
        if space && c.is_ascii() && out.chars().next_back().is_some_and(|p| p.is_ascii()) {
            out.push(' ');
        }
        space = false;
        out.push(c);
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Segment {
    pub text: String,
    pub lang: String,
    pub keys: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Piece {
    Model(String),
    Verbatim(String),
}

/// Whole-sentence keys: a space follows an English segment unless punctuation comes next.
pub fn direct_keys(segments: &[Segment]) -> String {
    let mut out = String::new();
    for (i, s) in segments.iter().enumerate() {
        out.push_str(&s.keys);
        if s.lang == "en" && segments.get(i + 1).is_some_and(|n| n.lang != "punct") {
            out.push(' ');
        }
    }
    out
}

/// Splits at punctuation only; each punctuation segment is kept as typed.
pub fn clause_pieces(segments: &[Segment]) -> Vec<Piece> {
    let mut out = Vec::new();
    for part in segments.split_inclusive(|s| s.lang == "punct") {
        let (clause, punct) = match part.split_last() {
            Some((last, head)) if last.lang == "punct" => (head, Some(last)),
            _ => (part, None),
        };
        if !clause.is_empty() {
            out.push(Piece::Model(direct_keys(clause)));
        }
        out.extend(punct.map(|p| Piece::Verbatim(p.text.clone())));
    }
    out
}

/// `[A-Za-z0-9]+(?:[-._][A-Za-z0-9]+)*`
pub fn english_tokens(text: &str) -> Vec<&str> {
    let b = text.as_bytes();
    let alnum = |i: usize| b.get(i).is_some_and(u8::is_ascii_alphanumeric);
    let mut out = Vec::new();
    let mut i = 0;
    while i < b.len() {
        if !alnum(i) {
            i += 1;
            continue;
        }
        let start = i;
        while alnum(i) || (matches!(b.get(i), Some(b'-' | b'.' | b'_')) && alnum(i + 1)) {
            i += 1;
        }
        out.push(&text[start..i]); // both ends touch an ASCII byte, so they are char boundaries
    }
    out
}

/// `(intact, total)` English segments found in the output. Each output token is used once.
/// `english_nfc` holds the text of the `en` segments.
pub fn count_english_intact(english_nfc: &[&str], got_nfc: &str, case_sensitive: bool) -> (usize, usize) {
    let fold = |s: &str| if case_sensitive { s.to_string() } else { lowercase(s) };
    let haystack = fold(got_nfc);
    let mut left: HashMap<&str, usize> = HashMap::new();
    for t in english_tokens(&haystack) {
        *left.entry(t).or_default() += 1;
    }
    let (mut intact, mut total) = (0, 0);
    for text in english_nfc.iter().map(|t| trim(t)).filter(|t| !t.is_empty()) {
        total += 1;
        if let Some(n) = left.get_mut(fold(text).as_str()).filter(|n| **n > 0) {
            *n -= 1;
            intact += 1;
        }
    }
    (intact, total)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seg(text: &str, lang: &str, keys: &str) -> Segment {
        Segment { text: text.into(), lang: lang.into(), keys: keys.into() }
    }

    #[test]
    fn loose_ignores_width_space_and_case() {
        assert_eq!(loose_compact("我 要 ＡＢｃ！\u{3000}\t"), "我要abc!");
        assert_eq!(loose_compact("ΑΣ İ"), "ασi\u{307}");
        assert_eq!(loose_compact(""), "");
    }

    #[test]
    fn strict_keeps_spaces_between_ascii_only() {
        assert_eq!(strict_normalize("  我 用  Apache \t Kafka 了 ", true), "我用Apache Kafka了");
        assert_eq!(strict_normalize("\u{200B} a\u{200B}b \u{200B}", true), "a\u{200B}b");
        assert_eq!(strict_normalize("Kafka！", false), "kafka！");
        assert_eq!(strict_normalize(" \n ", true), "");
    }

    #[test]
    fn clauses_split_at_punctuation() {
        let s = [seg("", "punct", ""), seg("Kafka", "en", "Kafka"), seg("是", "zh", "g4"), seg("，", "punct", ","), seg("ok", "en", "ok")];
        assert_eq!(direct_keys(&s[1..]), "Kafka g4,ok");
        let want = [Piece::Verbatim("".into()), Piece::Model("Kafka g4".into()), Piece::Verbatim("，".into()), Piece::Model("ok".into())];
        assert_eq!(clause_pieces(&s), want);
        assert!(clause_pieces(&[]).is_empty());
    }

    #[test]
    fn english_tokens_are_counted_once() {
        assert_eq!(english_tokens("-a.b_c--d. 中e-中f-"), ["a.b_c", "d", "e", "f"]);
        assert_eq!(count_english_intact(&["API", " API ", "api", "", "中"], "用API", true), (1, 4));
        assert_eq!(count_english_intact(&["API", "api"], "Api和aPI", false), (2, 2));
    }
}
