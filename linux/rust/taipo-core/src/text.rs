//! Key2Text pre/post-processing, byte-for-byte port of `k2t.py` (itself a port of Sources/TaipoKey2Text).
//! Fixtures: `tests/fixtures/k2t_text.json`.

use std::collections::{HashMap, HashSet};

pub const WORD_BONUS: f64 = 0.8;

fn alnum(b: u8) -> bool {
    b.is_ascii_digit() || b.is_ascii_uppercase() || b.is_ascii_lowercase()
}
fn letter(b: u8) -> bool {
    b.is_ascii_alphabetic()
}
fn joiner(b: u8) -> bool {
    matches!(b, b'-' | b'.' | b'_')
}

fn scan_end(bs: &[u8], start: usize) -> usize {
    let mut end = start + 1;
    while end < bs.len() {
        if alnum(bs[end]) {
            end += 1;
        } else if joiner(bs[end]) && end + 1 < bs.len() && alnum(bs[end + 1]) {
            end += 2;
        } else {
            break;
        }
    }
    end
}

fn lower(bs: &[u8]) -> String {
    String::from_utf8_lossy(&bs.iter().map(|b| b.to_ascii_lowercase()).collect::<Vec<u8>>()).into_owned()
}

const INIT: &[u8] = b"125qazwsxedcrfvtgbyhn";
const MED: &[u8] = b"ujm";
const FIN_FILTER: &[u8] = b"890ikolp-";
const FIN_NORM: &[u8] = b"890ik,ol.p;/-";
const TONE: &[u8] = b"3467";

fn valid_syllable_body(body: &[u8]) -> bool {
    if !(1..=3).contains(&body.len()) {
        return false;
    }
    let mut i = 0;
    let (mut ini, mut med, mut fin) = (None, None, None);
    if i < body.len() && INIT.contains(&body[i]) {
        ini = Some(body[i]);
        i += 1;
    }
    if i < body.len() && MED.contains(&body[i]) {
        med = Some(body[i]);
        i += 1;
    }
    if i < body.len() && FIN_NORM.contains(&body[i]) {
        fin = Some(body[i]);
        i += 1;
    }
    if i != body.len() {
        return false;
    }
    if let (Some(x), None, None) = (ini, med, fin) {
        return b"5tgbyhn".contains(&x);
    }
    if let Some(x) = ini {
        if b"rfv".contains(&x) {
            let non_letter_final = matches!(fin, Some(f) if !f.is_ascii_lowercase());
            if !non_letter_final && !matches!(med, Some(b'u') | Some(b'm')) {
                return false;
            }
        }
    }
    if fin == Some(b'-') && (ini.is_some() || med.is_some()) {
        return false;
    }
    true
}

fn ends_with_tone_token(out: &[u8]) -> bool {
    let end = out.len();
    let mut start = end;
    while start > 0 && out[start - 1] != b' ' {
        start -= 1;
    }
    let tok = &out[start..end];
    if tok.len() < 2 || tok.iter().all(|b| b.is_ascii_digit()) || tok.iter().any(|b| b.is_ascii_uppercase()) {
        return false;
    }
    if tok.len() <= 4 && (tok == b"mp3" || tok == b"mp4") {
        return false;
    }
    let mut seg = 0;
    for (i, b) in tok.iter().enumerate() {
        if TONE.contains(b) {
            if !valid_syllable_body(&tok[seg..i]) {
                return false;
            }
            seg = i + 1;
        }
    }
    seg == tok.len()
}

pub fn strip_redundant_tone_spaces(keys: &str) -> String {
    let bs = keys.as_bytes();
    if bs.len() < 3 || !bs.contains(&b' ') {
        return keys.to_string();
    }
    let mut out: Vec<u8> = Vec::with_capacity(bs.len());
    let mut i = 0;
    let mut changed = false;
    while i < bs.len() {
        let b = bs[i];
        if b == b' ' && out.last().map_or(false, |l| TONE.contains(l)) {
            let mut j = i + 1;
            while j < bs.len() && bs[j] == b' ' {
                j += 1;
            }
            if j < bs.len() && alnum(bs[j]) && ends_with_tone_token(&out) {
                changed = true;
                i = j;
                continue;
            }
        }
        out.push(b);
        i += 1;
    }
    if changed {
        String::from_utf8_lossy(&out).into_owned()
    } else {
        keys.to_string()
    }
}

pub(crate) fn is_han(c: char) -> bool {
    matches!(c as u32, 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0x20000..=0x2FFFF)
}

fn is_cjk(c: char) -> bool {
    ('\u{4E00}'..='\u{9FFF}').contains(&c)
}

pub fn collapse_inter_cjk_spaces(text: &str) -> String {
    if !text.contains(' ') {
        return text.to_string();
    }
    let t: Vec<char> = text.chars().collect();
    let mut out: Vec<char> = Vec::with_capacity(t.len());
    let mut i = 0;
    while i < t.len() {
        if t[i] == ' ' && out.last().map_or(false, |c| is_cjk(*c)) {
            let mut j = i;
            while j < t.len() && t[j] == ' ' {
                j += 1;
            }
            if j < t.len() && is_cjk(t[j]) {
                i = j;
                continue;
            }
        }
        out.push(t[i]);
        i += 1;
    }
    out.into_iter().collect()
}

pub fn restore_ascii_spaces(text: &str, keys: &str) -> String {
    let kb = keys.as_bytes();
    if text.is_empty() || !kb.contains(&b' ') {
        return text.to_string();
    }
    let mut runs: Vec<Vec<String>> = Vec::new();
    let mut cur: Vec<String> = Vec::new();
    let mut unspaced: HashSet<String> = HashSet::new();
    let mut i = 0;
    while i < kb.len() {
        let b = kb[i];
        if alnum(b) {
            let end = scan_end(kb, i);
            let tok = lower(&kb[i..end]);
            unspaced.insert(tok.clone());
            cur.push(tok);
            i = end;
        } else if b == b' ' {
            while i < kb.len() && kb[i] == b' ' {
                i += 1;
            }
        } else {
            if cur.len() >= 2 {
                runs.push(std::mem::take(&mut cur));
            }
            cur.clear();
            i += 1;
        }
    }
    if cur.len() >= 2 {
        runs.push(cur);
    }
    if runs.is_empty() {
        return text.to_string();
    }
    let mut splits: HashMap<String, Option<Vec<usize>>> = HashMap::new();
    let mut valid: i64 = 0;
    for run in &runs {
        let has_letter: Vec<bool> = run.iter().map(|w| w.bytes().any(letter)).collect();
        for s in 0..run.len() {
            if !has_letter[s] {
                continue;
            }
            let mut joined = run[s].clone();
            let mut lengths = vec![run[s].len()];
            for e in (s + 1)..run.len().min(s + 6) {
                if !has_letter[e] {
                    break;
                }
                joined.push_str(&run[e]);
                lengths.push(run[e].len());
                if joined.len() < 4 || unspaced.contains(&joined) {
                    continue;
                }
                match splits.get(&joined) {
                    Some(ex) => {
                        if let Some(exv) = ex {
                            if *exv != lengths {
                                splits.insert(joined.clone(), None);
                                valid -= 1;
                            }
                        }
                    }
                    None => {
                        splits.insert(joined.clone(), Some(lengths.clone()));
                        valid += 1;
                    }
                }
            }
        }
    }
    if valid <= 0 {
        return text.to_string();
    }
    let tb = text.as_bytes();
    let mut out: Vec<u8> = Vec::new();
    let mut changed = false;
    let mut i = 0;
    while i < tb.len() {
        if alnum(tb[i]) {
            let end = scan_end(tb, i);
            let low = lower(&tb[i..end]);
            if let Some(Some(lens)) = splits.get(&low) {
                if !changed {
                    out.extend_from_slice(&tb[..i]);
                    changed = true;
                }
                let mut ci = i;
                for (k, ln) in lens.iter().enumerate() {
                    if k > 0 {
                        out.push(b' ');
                    }
                    out.extend_from_slice(&tb[ci..ci + ln]);
                    ci += ln;
                }
            } else if changed {
                out.extend_from_slice(&tb[i..end]);
            }
            i = end;
        } else {
            if changed {
                out.push(tb[i]);
            }
            i += 1;
        }
    }
    if changed {
        String::from_utf8_lossy(&out).into_owned()
    } else {
        text.to_string()
    }
}

pub fn output_filter(text: &str, keys: &str) -> String {
    let mut out = text.trim().to_string();
    if !keys.starts_with('-') && out.starts_with("- ") {
        out = out[2..].trim().to_string();
    }
    let out = restore_ascii_spaces(&out, keys);
    collapse_inter_cjk_spaces(&out)
}

pub fn tone1_syllable(low: &str) -> bool {
    let bs = low.as_bytes();
    if !(1..=3).contains(&bs.len()) {
        return false;
    }
    let mut i = 0;
    if i < bs.len() && INIT.contains(&bs[i]) {
        i += 1;
    }
    if i < bs.len() && MED.contains(&bs[i]) {
        i += 1;
    }
    if i < bs.len() && FIN_FILTER.contains(&bs[i]) {
        i += 1;
    }
    i == bs.len()
}

fn key_word_counts(keys: &str) -> HashMap<String, usize> {
    let bs = keys.as_bytes();
    let mut counts = HashMap::new();
    let mut i = 0;
    while i < bs.len() {
        if alnum(bs[i]) {
            let end = scan_end(bs, i);
            if end - i >= 2 && bs[i..end].iter().any(|b| letter(*b)) {
                let low = lower(&bs[i..end]);
                if !tone1_syllable(&low) {
                    *counts.entry(low).or_insert(0) += 1;
                }
            }
            i = end;
        } else {
            i += 1;
        }
    }
    counts
}

fn matched(text: &str, target: &HashMap<String, usize>) -> usize {
    let mut rem = target.clone();
    let bs = text.as_bytes();
    let mut n = 0;
    let mut i = 0;
    while i < bs.len() {
        if alnum(bs[i]) {
            let end = scan_end(bs, i);
            let low = lower(&bs[i..end]);
            if let Some(c) = rem.get_mut(&low) {
                if *c > 0 {
                    *c -= 1;
                    n += 1;
                }
            }
            i = end;
        } else {
            i += 1;
        }
    }
    n
}

pub fn rerank_by_keystroke_coverage(cands: Vec<(String, f64)>, keys: &str) -> Vec<(String, f64)> {
    if cands.len() <= 1 {
        return cands;
    }
    let words = key_word_counts(keys);
    if words.is_empty() {
        return cands;
    }
    let mut ranked: Vec<(usize, String, f64)> = cands
        .into_iter()
        .enumerate()
        .map(|(i, (t, s))| {
            let m = matched(&t, &words) as f64;
            (i, t, s + WORD_BONUS * m)
        })
        .collect();
    ranked.sort_by(|a, b| b.2.partial_cmp(&a.2).unwrap_or(std::cmp::Ordering::Equal).then(a.0.cmp(&b.0)));
    ranked.into_iter().map(|(_, t, s)| (t, s)).collect()
}
