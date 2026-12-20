//! GPT-2 byte-level output text: decoder and BPE encoder (Spec 070; the Swift side is `ByteLevelDecoder.swift` and
//! `ByteLevelBPEEncoder.swift` in `Sources/TaipoKey2Text`).

use super::categories::{LETTERS, NUMBERS};
use std::collections::HashMap;

/// GPT-2 `bytes_to_unicode`: printable bytes map to themselves, the other 68 bytes to U+0100 and up.
pub fn byte_to_char(byte: u8) -> char {
    let n = match byte {
        0x21..=0x7E | 0xA1..=0xAC | 0xAE..=0xFF => byte as u32,
        0x00..=0x20 => 0x100 + byte as u32,
        0x7F..=0xA0 => 0x121 + (byte as u32 - 0x7F),
        0xAD => 0x143,
    };
    char::from_u32(n).unwrap_or('\u{FFFD}')
}

pub fn char_to_byte(c: char) -> Option<u8> {
    let v = c as u32;
    match v {
        0x21..=0x7E | 0xA1..=0xAC | 0xAE..=0xFF => Some(v as u8),
        0x100..=0x120 => Some((v - 0x100) as u8),
        0x121..=0x142 => Some((v - 0x121 + 0x7F) as u8),
        0x143 => Some(0xAD),
        _ => None,
    }
}

/// The bytes of one vocabulary token. A scalar outside the byte alphabet keeps its UTF-8 bytes.
pub fn token_bytes(token: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(token.len());
    for c in token.chars() {
        match char_to_byte(c) {
            Some(b) => out.push(b),
            None => out.extend_from_slice(c.encode_utf8(&mut [0; 4]).as_bytes()),
        }
    }
    out
}

/// Joins the pieces, then decodes once, so a character split over two tokens survives. Each maximal invalid
/// part becomes one U+FFFD. `piece` returns `None` for ids that print nothing (special or out of range).
pub fn decode_pieces<'a, I: Copy>(ids: &[I], piece: impl Fn(I) -> Option<&'a [u8]>) -> String {
    let mut bytes = Vec::new();
    for &id in ids {
        bytes.extend_from_slice(piece(id).unwrap_or(&[]));
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

pub struct Decoder {
    pieces: Vec<Option<Vec<u8>>>,
}

impl Decoder {
    /// Index = token id; `None` = special token, skipped while decoding.
    pub fn new<S: AsRef<str>>(tokens: &[Option<S>]) -> Decoder {
        Decoder { pieces: tokens.iter().map(|t| t.as_ref().map(|t| token_bytes(t.as_ref()))).collect() }
    }

    pub fn decode(&self, ids: &[i64]) -> String {
        decode_pieces(ids, |id| usize::try_from(id).ok().and_then(|i| self.pieces.get(i)?.as_deref()))
    }
}

// ---------------------------------------------------------------- BPE encoder

fn in_ranges(ranges: &[(u32, u32)], c: char) -> bool {
    let v = c as u32;
    ranges.get(ranges.partition_point(|r| r.1 < v)).is_some_and(|r| r.0 <= v)
}

#[derive(PartialEq, Clone, Copy)]
enum Class {
    Space,
    Letter,
    Number,
    Other,
}

fn class(c: char) -> Class {
    if c.is_whitespace() {
        Class::Space
    } else if in_ranges(&LETTERS, c) {
        Class::Letter
    } else if in_ranges(&NUMBERS, c) {
        Class::Number
    } else {
        Class::Other
    }
}

/// `'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+` over one run.
fn split_run(run: &[char], out: &mut Vec<String>) {
    let mut i = 0;
    while i < run.len() {
        let mut end = i;
        if run[i] == '\'' {
            end = match run.get(i + 1..) {
                Some(['s' | 't' | 'm' | 'd', ..]) => i + 2,
                Some(['r' | 'v', 'e', ..] | ['l', 'l', ..]) => i + 3,
                _ => i,
            };
        }
        if end == i {
            let start = if run[i] == ' ' { i + 1 } else { i };
            let k = run.get(start).map_or(Class::Space, |&c| class(c));
            if k == Class::Space {
                end = i + run[i..].iter().take_while(|&&c| class(c) == Class::Space).count();
                // `\s+(?!\S)`: the last space of a longer run joins the word after it.
                if end < run.len() && end - i > 1 {
                    end -= 1;
                }
            } else {
                end = start + run[start..].iter().take_while(|&&c| class(c) == k).count();
            }
        }
        out.push(run[i..end].iter().collect());
        i = end;
    }
}

/// Isolates every U+4E00..=U+9FFF character, then applies the GPT-2 split to the runs between them.
pub fn pretokenize(text: &str) -> Vec<String> {
    let (mut out, mut run) = (Vec::new(), Vec::new());
    for c in text.chars() {
        if ('\u{4E00}'..='\u{9FFF}').contains(&c) {
            split_run(&run, &mut out);
            run.clear();
            out.push(c.to_string());
        } else {
            run.push(c);
        }
    }
    split_run(&run, &mut out);
    out
}

pub struct BpeEncoder {
    /// Symbol of each byte.
    bytes: [u32; 256],
    /// Vocabulary id of each symbol; `None` when only merges mention it.
    ids: Vec<Option<i64>>,
    /// `(left, right)` to `(rank, merged symbol)`.
    merges: HashMap<(u32, u32), (usize, u32)>,
}

impl BpeEncoder {
    /// A repeated merge keeps its first rank.
    pub fn new(vocab: &HashMap<String, i64>, merges: &[(String, String)]) -> BpeEncoder {
        let mut symbols: HashMap<String, u32> = HashMap::new();
        let mut ids = Vec::new();
        let mut intern = |s: String| {
            *symbols.entry(s).or_insert_with_key(|s| {
                ids.push(vocab.get(s).copied());
                (ids.len() - 1) as u32
            })
        };
        let bytes = std::array::from_fn(|b| intern(byte_to_char(b as u8).to_string()));
        let mut table = HashMap::with_capacity(merges.len());
        for (rank, (l, r)) in merges.iter().enumerate() {
            let merged = intern(format!("{l}{r}"));
            table.entry((intern(l.clone()), intern(r.clone()))).or_insert((rank, merged));
        }
        BpeEncoder { bytes, ids, merges: table }
    }

    /// `None` when `text` is empty or a piece has no vocabulary entry.
    pub fn encode(&self, text: &str) -> Option<Vec<i64>> {
        if text.is_empty() {
            return None;
        }
        let mut out = Vec::new();
        for piece in pretokenize(text) {
            let mut syms: Vec<u32> = piece.bytes().map(|b| self.bytes[b as usize]).collect();
            while let Some((_, merged, pair)) =
                syms.windows(2).filter_map(|w| self.merges.get(&(w[0], w[1])).map(|&(rank, m)| (rank, m, (w[0], w[1])))).min_by_key(|x| x.0)
            {
                let mut next = Vec::with_capacity(syms.len());
                let mut i = 0;
                while i < syms.len() {
                    if i + 1 < syms.len() && (syms[i], syms[i + 1]) == pair {
                        next.push(merged);
                        i += 2;
                    } else {
                        next.push(syms[i]);
                        i += 1;
                    }
                }
                syms = next;
            }
            for s in syms {
                out.push(self.ids[s as usize]?);
            }
        }
        Some(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn byte_table_is_a_bijection() {
        let all: std::collections::HashSet<char> = (0..=255u8).map(byte_to_char).collect();
        assert_eq!(all.len(), 256);
        assert!((0..=255u8).all(|b| char_to_byte(byte_to_char(b)) == Some(b)));
        assert_eq!((byte_to_char(b' '), byte_to_char(0x7F), byte_to_char(0xA0), byte_to_char(0xAD)), ('Ġ', 'ġ', 'ł', 'Ń'));
        assert_eq!(char::from_u32(0x144).and_then(char_to_byte), None);
    }

    #[test]
    fn split_characters_join_and_bad_utf8_is_replaced() {
        let d = Decoder::new(&[None, Some("ä½"), Some("ł"), Some("ä¸"), Some("À"), Some("中")]);
        assert_eq!(d.decode(&[1, 2]), "你"); // E4 BD + A0
        assert_eq!(d.decode(&[0, -1, 99, i64::MIN, i64::MAX]), "");
        assert_eq!(d.decode(&[3]), "\u{FFFD}"); // a cut-off character is one replacement
        assert_eq!(d.decode(&[4, 4]), "\u{FFFD}\u{FFFD}");
        assert_eq!(d.decode(&[5]), "中"); // outside the byte alphabet
        assert_eq!(d.decode(&[]), "");
    }

    #[test]
    fn pretokenizer_follows_the_gpt2_pattern() {
        let p = |s: &str| pretokenize(s);
        assert_eq!(p("我要meeting"), ["我", "要", "meeting"]);
        assert_eq!(p("it's  ok"), ["it", "'s", " ", " ok"]);
        assert_eq!(p("we'll've'x"), ["we", "'ll", "'ve", "'", "x"]);
        assert_eq!(p("a1 2!? \t\nb \n"), ["a", "1", " 2", "!?", " \t", "\n", "b", " \n"]);
        assert_eq!(p("\tab"), ["\t", "ab"]);
        assert_eq!(p("x 我"), ["x", " ", "我"]);
        // U+2167 is a number, U+0903 a mark (Other), neither is \p{L}.
        assert_eq!(p("aⅧ\u{903}"), ["a", "Ⅷ", "\u{903}"]);
        assert!(p("").is_empty());
    }

    #[test]
    fn merges_by_rank_and_reports_missing_symbols() {
        let v: HashMap<String, i64> = [("a", 1), ("b", 2), ("ab", 3), ("bab", 4)].map(|(k, v)| (k.to_string(), v)).into();
        let m = |x: &[(&str, &str)]| x.iter().map(|(l, r)| (l.to_string(), r.to_string())).collect::<Vec<_>>();
        let e = BpeEncoder::new(&v, &m(&[("a", "b"), ("b", "ab"), ("a", "b")]));
        assert_eq!(e.encode("ababb"), Some(vec![3, 3, 2]));
        assert_eq!(e.encode("bab"), Some(vec![4]));
        assert_eq!(e.encode("abc"), None);
        assert_eq!(e.encode(""), None);
        // A merge whose result is not in the vocabulary still happens, then fails.
        assert_eq!(BpeEncoder::new(&v, &m(&[("b", "b")])).encode("bb"), None);
    }
}
