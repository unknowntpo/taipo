//! Raw keys to encoder ids (Spec 070; the Swift side is `Sources/TaipoKey2Text/KeyTokenizer.swift`).

use std::collections::HashMap;
use std::hash::{BuildHasher, Hash};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyError {
    /// The sentence does not fit the encoder. It is never truncated. Carries the key count.
    TooMany(usize),
    Unsupported,
}

/// True when `char` counting below equals Swift `Character` counting. Swift treats a combining sequence or a
/// CR LF pair as one key, so a Swift caller keeps its own path for every other input.
pub fn is_char_per_key(keys: &str) -> bool {
    keys.is_ascii() && !keys.contains("\r\n")
}

/// `<bos>` + optional platform id + one id per key + `<eos>`, at most `enc_len` ids.
/// The length is checked before the keys, as in Swift.
pub fn encode<T: Copy, S: BuildHasher>(
    char_to_id: &HashMap<char, T, S>,
    bos: T,
    eos: T,
    domain: Option<T>,
    keys: &str,
    enc_len: usize,
) -> Result<Vec<T>, KeyError>
where
    char: Hash,
{
    let n = keys.chars().count();
    let total = n + 2 + usize::from(domain.is_some());
    if total > enc_len {
        return Err(KeyError::TooMany(n));
    }
    let mut ids = Vec::with_capacity(total);
    ids.push(bos);
    ids.extend(domain);
    for c in keys.chars() {
        ids.push(*char_to_id.get(&c).ok_or(KeyError::Unsupported)?);
    }
    ids.push(eos);
    Ok(ids)
}

pub const SOFT_SLOTS: usize = 3;

/// Top-3 soft key as `(ids, probabilities)`. `candidates` holds `(id, probability)`, with `None` for a key the
/// tokenizer does not know. No probability goes to `pad`; with no usable candidate the result is one-hot `fallback`.
pub fn encode_soft_key(candidates: &[(Option<i32>, f32)], fallback: i32, pad: i32) -> ([i32; SOFT_SLOTS], [f32; SOFT_SLOTS]) {
    let mut ids = [pad; SOFT_SLOTS];
    let mut raw = [0f64; SOFT_SLOTS];
    let mut n = 0;
    for &(id, p) in candidates {
        if let (true, Some(id), true) = (n < SOFT_SLOTS, id, p.is_finite() && p > 0.0) {
            ids[n] = id;
            raw[n] = p as f64;
            n += 1;
        }
    }
    let total = raw[..n].iter().fold(0.0, |a, b| a + b);
    if n == 0 {
        return ([fallback, pad, pad], [1.0, 0.0, 0.0]);
    }
    (ids, raw.map(|p| (p / total) as f32))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table() -> HashMap<char, i32> {
        (32u8..127).map(|b| (b as char, b as i32 - 28)).collect()
    }

    #[test]
    fn frames_the_keys_and_keeps_case() {
        // su3cl3 (ㄋㄧˇ ㄏㄠˇ, 你好)
        let t = table();
        assert_eq!(encode(&t, 1, 2, None, "su3", 160), Ok(vec![1, 87, 89, 23, 2]));
        assert_eq!(encode(&t, 1, 2, Some(100), "", 160), Ok(vec![1, 100, 2]));
        assert_ne!(encode(&t, 1, 2, None, "a", 160), encode(&t, 1, 2, None, "A", 160));
    }

    #[test]
    fn length_limit_counts_the_frame_and_comes_first() {
        let t = table();
        assert!(encode(&t, 1, 2, None, &"a".repeat(158), 160).is_ok());
        assert_eq!(encode(&t, 1, 2, None, &"a".repeat(159), 160), Err(KeyError::TooMany(159)));
        assert!(encode(&t, 1, 2, Some(100), &"a".repeat(157), 160).is_ok());
        assert_eq!(encode(&t, 1, 2, Some(100), &"a".repeat(158), 160), Err(KeyError::TooMany(158)));
        assert_eq!(encode(&t, 1, 2, None, "", 0), Err(KeyError::TooMany(0)));
        assert_eq!(encode(&t, 1, 2, None, "ㄅㄅ", 3), Err(KeyError::TooMany(2)));
    }

    #[test]
    fn unknown_keys_are_an_error_not_unk() {
        for k in ["\t", "\0", "ㄅ", "é", "😀", "a\nb"] {
            assert_eq!(encode(&table(), 1, 2, None, k, 160), Err(KeyError::Unsupported), "{k:?}");
        }
    }

    #[test]
    fn char_counting_domain() {
        assert!(is_char_per_key("") && is_char_per_key("a\n\rb"));
        assert!(!is_char_per_key("a\r\nb") && !is_char_per_key("e\u{301}"));
    }

    #[test]
    fn soft_key_drops_unusable_mass() {
        assert_eq!(encode_soft_key(&[(Some(7), 0.5), (None, 0.25), (Some(8), 0.5)], 9, 0), ([7, 8, 0], [0.5, 0.5, 0.0]));
        for bad in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY, 0.0, -1.0] {
            assert_eq!(encode_soft_key(&[(Some(7), bad)], 9, 5), ([9, 5, 5], [1.0, 0.0, 0.0]));
        }
        assert_eq!(encode_soft_key(&[], 9, 5), ([9, 5, 5], [1.0, 0.0, 0.0]));
        // Four usable candidates: only the first three count.
        assert_eq!(encode_soft_key(&[(Some(1), 1.0), (Some(2), 1.0), (Some(3), 2.0), (Some(4), 4.0)], 9, 0), ([1, 2, 3], [0.25, 0.25, 0.5]));
    }
}
