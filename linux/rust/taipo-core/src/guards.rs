//! Deterministic shell rules (port of `linux/src/taipo_linux/guards.py`; fixtures: `tests/fixtures/guards.json`).

const PURE_DIGIT_SYLLABLES: [&str; 35] = [
    "03", "04", "06", "103", "104", "183", "184", "186", "187", "193", "194", "196", "203", "204", "283", "284",
    "286", "293", "294", "53", "54", "56", "503", "504", "583", "584", "586", "593", "594", "596", "84", "87",
    "93", "94", "96",
];
const ER: [&str; 3] = ["-3", "-4", "-6"];
pub const MAX_AUTO_LEARN_KEYS: usize = 20;
pub const MAX_AUTO_LEARN_CHARS: usize = 6;

fn can_partition(s: &str, with_er: bool) -> bool {
    let b = s.as_bytes();
    let n = b.len();
    let mut dp = vec![false; n + 1];
    dp[0] = true;
    for i in 0..n {
        if !dp[i] {
            continue;
        }
        for ln in [2usize, 3] {
            if i + ln <= n {
                // Byte offsets: a non-ASCII key would not be a char boundary, and can never match.
                let Some(piece) = s.get(i..i + ln) else { continue };
                if PURE_DIGIT_SYLLABLES.contains(&piece) || (with_er && ER.contains(&piece)) {
                    dp[i + ln] = true;
                }
            }
        }
    }
    dp[n]
}

/// Numbers and phone numbers that cannot be split into toned pure-digit Zhuyin syllables.
pub fn is_protected_digits(keys: &str) -> bool {
    if keys.is_empty() || !keys.bytes().all(|c| c.is_ascii_digit() || c == b'-') {
        return false;
    }
    if !keys.contains('-') {
        return keys.len() >= 3 && !can_partition(keys, false);
    }
    if keys.starts_with('-') || keys.ends_with('-') {
        return false;
    }
    let groups: Vec<&str> = keys.split('-').collect();
    if groups.len() < 2 || groups.iter().any(|g| g.len() < 2) || groups.iter().map(|g| g.len()).sum::<usize>() < 4 {
        return false;
    }
    !can_partition(keys, true)
}

fn is_word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

fn is_url(s: &str) -> bool {
    // [a-z][a-z0-9+.-]*://\S+
    if let Some(idx) = s.find("://") {
        let scheme = &s[..idx];
        let rest = &s[idx + 3..];
        let mut it = scheme.chars();
        if let Some(f) = it.next() {
            if f.is_ascii_alphabetic()
                && it.all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '.' | '-'))
                && !rest.is_empty()
                && !rest.chars().any(char::is_whitespace)
            {
                return true;
            }
        }
    }
    // www\.\S+\.\S+
    if let Some(rest) = s.get(..4).filter(|p| p.eq_ignore_ascii_case("www.")).map(|_| &s[4..]) {
        let rest: Vec<char> = rest.chars().collect();
        if !rest.iter().any(|c| c.is_whitespace()) && rest.len() >= 3 {
            if rest[1..rest.len() - 1].contains(&'.') {
                return true;
            }
        }
    }
    // [\w.+-]+@[\w-]+\.[\w.-]+
    if let Some((local, domain)) = s.split_once('@') {
        if !local.is_empty() && local.chars().all(|c| is_word(c) || matches!(c, '.' | '+' | '-')) {
            if let Some((first, rest)) = domain.split_once('.') {
                if !first.is_empty()
                    && first.chars().all(|c| is_word(c) || c == '-')
                    && !rest.is_empty()
                    && rest.chars().all(|c| is_word(c) || matches!(c, '.' | '-'))
                {
                    return true;
                }
            }
        }
    }
    false
}

fn is_slash_command(s: &str) -> bool {
    let b = s.as_bytes();
    (3..=33).contains(&b.len())
        && b[0] == b'/'
        && b[1].is_ascii_alphabetic()
        && b[2..].iter().all(|c| c.is_ascii_alphabetic() || *c == b'_' || *c == b'-')
}

/// URL / e-mail / slash command: the exact keys rank #1.
pub fn is_verbatim_first(keys: &str) -> bool {
    is_url(keys) || is_slash_command(keys)
}

/// Daqian initial-consonant letter keys: no medial, final or tone key is in this set.
const INITIAL_KEYS: &[u8] = b"qazwsxedcrfvtgbyhn";

/// macOS Safeguard 3 (`CompositionSession.withMacPhysicalKeyboardPriors`, Item #232 PD-02/PD-03
/// owner ruling): 2-5 letters, all Daqian initial-consonant keys (`rex`, `zsh`, `ssh`). Such keys
/// cannot be one Zhuyin reading, so when no exact Chinese reading exists the typed token ranks #1
/// and a fast Enter commits it verbatim.
pub fn is_initial_consonant_token(keys: &str) -> bool {
    (2..=5).contains(&keys.len()) && keys.bytes().all(|c| INITIAL_KEYS.contains(&c.to_ascii_lowercase()) && c.is_ascii_alphabetic())
}

/// One ASCII token without inner spaces (ADR-005 Red Line B).
pub fn is_bare_single_token_ascii(text: &str) -> bool {
    let t = text.trim();
    if t.is_empty() {
        return !text.is_empty() && text.is_ascii();
    }
    t.chars().all(|c| c.is_ascii() && !c.is_whitespace())
}

/// <= 6 non-ASCII characters and <= 20 keys (Item #179 Safeguard 1).
pub fn is_short_auto_learnable(keys: &str, text: &str) -> bool {
    if keys.is_empty() || keys.len() > MAX_AUTO_LEARN_KEYS {
        return false;
    }
    let non_ascii = text.chars().filter(|c| !c.is_ascii()).count();
    non_ascii <= MAX_AUTO_LEARN_CHARS && text.chars().count() <= MAX_AUTO_LEARN_KEYS
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn protected_digits() {
        // 112 and 0912345678 hold no Zhuyin reading: 1 (ㄅ), 2 (ㄉ) and 0 (ㄢ) never end a syllable.
        for k in ["112", "000", "007", "2024", "0912345678", "02-2345-6789", "0912-345-678", "12-34", "00-00", "284-784"] {
            assert!(is_protected_digits(k), "{k}");
        }
    }

    #[test]
    fn zhuyin_and_other_keys_are_not_protected() {
        let zhuyin = ["184184", "28604", "284", "284-4", "193-4", "56-6"]; // 爸爸, 答案, 大, 大二, 百二, 姪兒
        // Two digits or more on each side of the hyphen: only the toned ㄦ (-3 ˇ, -4 ˋ, -6 ˊ) keeps these Zhuyin.
        let er = ["284-484", "284-384", "284-684"];
        let short = ["", "1", "18", "-", "--", "1-2", "12-3", "1-23"];
        let shape = ["-1234", "1234-", "12--34", "12-", "-3"];
        let other = ["0912 345 678", "+886912345678", "112a", "a112", "１２３", "112\0", "112\n", "٣٣٣", "12–34", "😀"];
        for k in zhuyin.iter().chain(&er).chain(&short).chain(&shape).chain(&other) {
            assert!(!is_protected_digits(k), "{k:?}");
        }
    }

    #[test]
    fn long_numbers_are_linear() {
        assert!(is_protected_digits(&"1".repeat(100_000)));
        assert!(!is_protected_digits(&"184".repeat(30_000)));
    }
}
