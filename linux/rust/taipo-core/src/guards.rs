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

pub(crate) const TONES: &[u8] = b"3467";
/// A run of this many digits is a number even inside a word (`tel23456789`); fewer may be a name (`h264`).
pub(crate) const LONG_NUMBER: usize = 7;
/// The same for a run that starts with 0, as a phone number still being typed does (`tel02-2345`).
pub(crate) const LONG_ZERO_NUMBER: usize = 4;

pub(crate) fn digit_count(s: &str) -> usize {
    s.bytes().filter(u8::is_ascii_digit).count()
}

/// End of the toned pure-digit syllable at `s[p..]`.
fn digit_syllable(s: &str, p: usize) -> Option<usize> {
    [p + 2, p + 3].into_iter().find(|&q| s.get(p..q).is_some_and(|x| PURE_DIGIT_SYLLABLES.contains(&x) || ER.contains(&x)))
}

/// `rest`, the end of a digit run, starts a syllable that the key after the run goes on with: an
/// initial (ㄅ ㄉ ㄓ) before the key of a medial or a final, or a first-tone syllable before a space.
fn opens_syllable(rest: &str, next: Option<u8>) -> bool {
    match next {
        None => false,
        Some(b' ') => PURE_DIGIT_SYLLABLES.iter().chain(&ER).any(|x| &x[..x.len() - 1] == rest),
        Some(c) => matches!(rest, "1" | "2" | "5") && b"ujmik,ol.p;/".contains(&c.to_ascii_lowercase()),
    }
}

/// The digit run `s` is all Zhuyin, given the key after it.
pub(crate) fn reads_as_zhuyin(s: &str, next: Option<u8>) -> bool {
    let mut p = 0;
    while p < s.len() && !opens_syllable(&s[p..], next) {
        let Some(q) = digit_syllable(s, p) else { return false };
        p = q;
    }
    true
}

/// `seg` (the keys of the syllable being typed, no tone key) can be one Zhuyin syllable: initial,
/// medial, final, each at most once and in this order. `before_final`: a final still follows.
pub(crate) fn is_syllable(seg: &[u8], before_final: bool) -> bool {
    let mut rest = seg;
    for (slot, keys) in [&b"1qaz2wsxedcrfv5tgbyhn"[..], b"ujm", b"8ik,9ol.0p;/-"].into_iter().enumerate() {
        if (slot < 2 || !before_final) && rest.first().is_some_and(|c| keys.contains(&c.to_ascii_lowercase())) {
            rest = &rest[1..];
        }
    }
    rest.is_empty() && !seg.is_empty()
}

/// Where a Taiwanese phone number at `s[p..]` can end, best first: at a `-` after 9 or 10 digits
/// (`04-7234567-1`). Without one, after 10 digits for mobile (09), 02 and 080x numbers and 9 for the
/// other area codes, or at the end of the run when it has 9 or 10 digits. 04 numbers have 10 digits
/// (Taichung, 049) or 9 (Changhua, 04-7 and 04-8): 9 comes first for those and where 10 would cut a
/// syllable (`04-7234567184184`).
fn phone_ends(s: &str, p: usize) -> Vec<usize> {
    let b = s.as_bytes();
    if b[p] != b'0' || !b.get(p + 1).is_some_and(|c| (b'1'..=b'9').contains(c)) {
        return Vec::new();
    }
    let digits: Vec<usize> = (p..b.len()).filter(|&i| b[i] != b'-').take(11).collect();
    let cut: Vec<usize> = digits.iter().skip(8).take(2).map(|i| i + 1).filter(|&e| b.get(e) == Some(&b'-')).collect();
    if !cut.is_empty() {
        return cut;
    }
    if b[p + 1] == b'4' {
        let Some(&nine) = digits.get(8) else { return Vec::new() };
        let ten = digits.get(9).map(|i| i + 1);
        return if matches!(b[digits[2]], b'7' | b'8') || digit_syllable(s, nine + 1).is_some() {
            [Some(nine + 1), ten].into_iter().flatten().collect()
        } else {
            [ten, Some(nine + 1)].into_iter().flatten().collect()
        };
    }
    let usual = if matches!(b[p + 1], b'2' | b'9') || s[p..].starts_with("080") { 10 } else { 9 };
    let last = if (9..=10).contains(&digits.len()) { digits.last() } else { None };
    digits.get(usual - 1).into_iter().chain(last).map(|i| i + 1).collect()
}

/// Splits the digit run `s[from..]` into whole phone numbers and Zhuyin, with as many numbers as
/// possible, and returns the numbers. None when something is left over or there is no phone number.
fn split_phones(s: &str, from: usize, next: Option<u8>) -> Option<Vec<(usize, usize)>> {
    let b = s.as_bytes();
    // plan[p]: (end of the piece at p, it is a number, how many numbers s[p..] has).
    let mut plan: Vec<Option<(usize, bool, usize)>> = vec![None; s.len() + 1];
    plan[s.len()] = Some((s.len(), false, 0));
    for p in (from..s.len()).rev() {
        let ends = phone_ends(s, p);
        let phones = ends.iter().map(|&e| match b.get(e) {
            Some(b'-') => plan[e + 1].filter(|x| x.1).map(|x| (e + 1, true, x.2 + 1)), // joins the next number
            _ => plan[e].map(|x| (e, true, x.2 + 1)),
        });
        // `-` after a number, with no number behind it: an extension up to the end of the run.
        let extension = ends.iter().any(|&e| b.get(e) == Some(&b'-')).then_some((s.len(), true, 1));
        let syllable = digit_syllable(s, p).and_then(|e| plan[e].map(|x| (e, false, x.2)));
        let open = opens_syllable(&s[p..], next).then_some((s.len(), false, 0));
        // The most numbers; between equals the first one.
        plan[p] = phones.chain([extension, syllable, open]).flatten().reduce(|a, c| if c.2 > a.2 { c } else { a });
    }
    plan[from].filter(|x| x.2 > 0)?;
    let (mut out, mut p) = (Vec::new(), from);
    while p < s.len() {
        let (e, number, _) = plan[p]?;
        if number {
            out.push((p, e));
        }
        p = e;
    }
    Some(out)
}

/// Byte ranges of the numbers inside mixed `keys`: `0912345678` in `ji30912345678cl3` and in
/// `tel0912345678`, both numbers in `091234567802-2345-6789`. For each run of digits and hyphens:
/// 1. A run made of whole phone numbers and Zhuyin splits there: `0912345678184184` is the number and
///    爸爸. After a Zhuyin key the run may first give that syllable its final and tone (`ji3`). A whole
///    phone number wins over Zhuyin on the same keys (`03-4184184`): no word in `zh.tsv` has such keys.
/// 2. Any other run that is all Zhuyin (`184184`) has no number.
/// 3. Any other run is a number as a whole when it is protected or long: what cannot be told apart
///    stays as typed. Shorter digits glued to a word (`h264`) are part of the word.
pub fn number_spans(keys: &str) -> Vec<(usize, usize)> {
    let b = keys.as_bytes();
    let num = |c: u8| c.is_ascii_digit() || c == b'-';
    let mut out: Vec<(usize, usize)> = Vec::new();
    let mut i = 0;
    while i < b.len() {
        if !num(b[i]) {
            i += 1;
            continue;
        }
        let end = b[i..].iter().position(|&c| !num(c)).map_or(b.len(), |n| i + n);
        let (run, next) = (&keys[i..end], b.get(end).copied());
        let r = run.as_bytes();
        let last = out.last().map_or(0, |n| n.1);
        // Right after a number, punctuation separates (`0912.345.678`); elsewhere `; , . /` are Zhuyin keys.
        let glued = i > 0 && (b[i - 1].is_ascii_alphabetic() || b";,./".contains(&b[i - 1]) && !(last > 0 && last + 1 == i));
        let toned = |t: usize| r.get(t).is_some_and(|c| TONES.contains(c)).then_some(t + 1);
        let tone = if !glued { None } else { toned(0).or_else(|| if b"890-".contains(&r[0]) { toned(1) } else { None }) };
        // Where the digits start: at the run, or after the tone of the syllable typed before it.
        let start = if glued {
            let from = b[..i].iter().rposition(|c| *c == b' ' || TONES.contains(c)).map_or(0, |p| p + 1).max(last);
            tone.filter(|&t| is_syllable(&b[from..i], t == 2))
        } else {
            Some(0)
        };
        let zhuyin = start.is_some_and(|o| reads_as_zhuyin(&run[o..], next));
        let from = if zhuyin { [start, None, None] } else { [start, Some(0), tone] };
        if let Some(phones) = from.into_iter().flatten().find_map(|o| split_phones(run, o, next)) {
            out.extend(phones.into_iter().map(|(p, q)| (i + p, i + q)));
        } else if !zhuyin {
            let at = i + start.unwrap_or(0);
            let rest = &keys[at..end];
            let bare = rest.trim_matches('-');
            let long = if rest.starts_with('0') { LONG_ZERO_NUMBER } else { LONG_NUMBER };
            if digit_count(rest) >= long && !reads_as_zhuyin(rest, next) {
                out.push((at, end));
            } else if start.is_some() && is_protected_digits(bare) {
                let at = at + (rest.len() - rest.trim_start_matches('-').len());
                out.push((at, at + bare.len()));
            }
        }
        i = end;
    }
    out
}

/// `keys` are only digits, hyphens and spaces, and either all of it is numbers or it holds a whole phone
/// number: there is nothing for the model. Beyond `is_protected_digits` this holds for an extension
/// (`02-2345-6789-1`), also while it is being typed, and for `0912345678184184` with a space after it.
pub fn is_only_numbers(keys: &str) -> bool {
    if !keys.bytes().all(|c| c.is_ascii_digit() || c == b'-' || c == b' ') {
        return false;
    }
    let spans = number_spans(keys);
    let inside = |i: usize| spans.iter().any(|s| s.0 <= i && i < s.1);
    has_phone_number(keys)
        || is_protected_digits(keys)
        || !spans.is_empty() && keys.bytes().enumerate().all(|(i, c)| c == b' ' || inside(i))
}

/// A run of digits and hyphens in `keys` holds a whole phone number: 0, an area or mobile code and at
/// least 9 digits in all. Such keys are never learned, whatever else they could spell.
pub fn has_phone_number(keys: &str) -> bool {
    keys.split(|c: char| !c.is_ascii_digit() && c != '-').any(|run| {
        let area = |p: usize| matches!(run.as_bytes().get(p + 1), Some(b'1'..=b'9'));
        run.match_indices('0').any(|(p, _)| area(p) && digit_count(&run[p..]) >= 9)
    })
}

/// `keys`, which stand before a number, without the spaces that only separate them from it: the space
/// of a first tone (`ji `) stays, the one after a tone key or a word does not.
pub fn without_separator(keys: &str) -> &str {
    let t = keys.trim_end_matches(' ');
    let from = t.bytes().rposition(|c| c == b' ' || TONES.contains(&c)).map_or(0, |p| p + 1);
    if t.len() < keys.len() && is_syllable(&t.as_bytes()[from..], false) {
        &keys[..t.len() + 1]
    } else {
        t
    }
}

/// `text` holds protected digits on their own or inside a sentence (`妳0912345678`). Such a text is
/// never learned.
pub fn has_protected_digits(text: &str) -> bool {
    text.split(|c: char| !c.is_ascii_digit() && c != '-').any(|run| {
        let run = run.trim_matches('-');
        digit_count(run) >= LONG_NUMBER || is_protected_digits(run) || run.split('-').any(is_protected_digits)
    })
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
