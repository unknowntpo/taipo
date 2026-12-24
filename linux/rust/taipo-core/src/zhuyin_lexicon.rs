//! Bundled read-only syllables and the reverse index into the same records.

use std::collections::HashSet;
use unicode_normalization::UnicodeNormalization;

include!(concat!(env!("OUT_DIR"), "/zhuyin.rs"));

fn entries(keys: &str) -> &'static [(char, f32)] {
    SYLLABLES.binary_search_by_key(&keys, |&(key, _)| key).map_or(&[], |index| SYLLABLES[index].1)
}

/// Swift exact lookup treats canonically equivalent characters as the same candidate.
pub fn homophones(keys: &str) -> impl Iterator<Item = (char, f32)> {
    let mut seen = HashSet::new();
    entries(keys).iter().copied().filter(move |&(ch, _)| {
        seen.insert(std::iter::once(ch).nfc().next().expect("a scalar normalizes to nonempty text"))
    })
}

pub fn readings(character: char) -> impl Iterator<Item = &'static str> {
    let mut canonical = std::iter::once(character).nfc();
    let entries = match (canonical.next(), canonical.next()) {
        (Some(ch), None) => READINGS.binary_search_by_key(&ch, |&(ch, _)| ch)
            .map_or(&[][..], |index| READINGS[index].1),
        _ => &[],
    };
    entries
        .iter().map(|&index| SYLLABLES[usize::from(index)].0)
}

/// Exclusive UTF-8 end offsets. Matches Swift's tone scan, including a trailing incomplete span.
pub fn syllable_ends(keys: &str) -> Vec<usize> {
    let mut ends: Vec<_> = keys.bytes().enumerate()
        .filter_map(|(index, byte)| b" 3467".contains(&byte).then_some(index + 1))
        .collect();
    if !keys.is_empty() && ends.last() != Some(&keys.len()) {
        ends.push(keys.len());
    }
    ends
}

pub fn syllables() -> impl Iterator<Item = (&'static str, f64)> {
    SYLLABLES.iter().filter_map(|&(keys, entries)| {
        let mut cjk: Vec<_> = entries.iter().filter(|&&(ch, _)| ('\u{4e00}'..='\u{9fff}').contains(&ch)).collect();
        cjk.sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(&b.0)));
        let top = cjk.first()?.1;
        let sum: f64 = cjk.iter().map(|entry| f64::from(entry.1 - top).exp()).sum();
        Some((keys, f64::from(top) + sum.ln()))
    })
}

pub fn syllable_characters(keys: &str) -> String {
    let mut entries: Vec<_> = entries(keys).iter().filter(|&&(ch, _)| ('\u{4e00}'..='\u{9fff}').contains(&ch)).collect();
    entries.sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(&b.0)));
    entries.into_iter().map(|&(ch, _)| ch).collect()
}
