//! Long numbers next to other keys (Spec 078 第 4 節 外殼 3): which keys stay as typed, and which answers may stand
//! next to them. The rules for the keys around a number are those of `Composer::retyped_slots`.

use unicode_normalization::{char::is_combining_mark, UnicodeNormalization};

use crate::guards::{
    digit_count, is_only_numbers, is_syllable, number_spans, reads_as_zhuyin, without_separator,
    LONG_NUMBER, LONG_ZERO_NUMBER, TONES,
};

/// Marks that may stand between the digit groups of one phone number. All but the brackets are Zhuyin keys too.
const SEPARATORS: &[u8] = b" .-()/,";
/// The keys that are Zhuyin besides letters and digits, and the space of a first tone.
const ZHUYIN_MARKS: &[char] = &[' ', '-', ';', ',', '.', '/'];
/// Most digits of a phone number with a country code (ITU-T E.164), and of one after `+1`, which has just that many.
const MAX_PHONE_DIGITS: usize = 15;
const NANP_DIGITS: usize = 11;
/// Most digits of the code that a call abroad starts with in place of the `+` (`002`, `009`, `00`).
const MAX_PREFIX_DIGITS: usize = 3;
/// Fewest digits of a whole number with its area code.
const WHOLE_PHONE_DIGITS: usize = 9;

/// Key ranges that stay as typed and never reach the model: every long number, with the spaces and marks that only
/// separate it from the other keys. A shorter number (`100m06` 100元, `300dj94` 300塊) goes to the model with the
/// keys around it: alone, `dj94` reads as 快.
///
/// Numbers with only separators between them (`0912 345 678`) count as one number.
pub fn number_ranges(keys: &[char]) -> Vec<(usize, usize)> {
    let s: String = keys.iter().collect();
    let mut groups = long_numbers(&s);
    if !groups.is_empty() && grouped_phones(&s).is_empty() && is_only_numbers(&s) {
        return vec![(0, keys.len())];
    }
    let mut at = 0;
    for g in &mut groups {
        let before = &s[at..g.0];
        g.0 = at + if has_words(before) { without_separator(before).len() } else { 0 };
        g.1 += s[g.1..].bytes().take_while(|&c| c == b' ').count();
        at = g.1;
    }
    let index = |byte: usize| if s.is_ascii() { byte } else { s[..byte].chars().count() };
    groups.into_iter().map(|(from, to)| (index(from), index(to))).collect()
}

fn has_words(s: &str) -> bool {
    s.chars().any(char::is_alphanumeric)
}

/// Byte ranges of the long numbers in `s`. Grouped phone numbers come first: a group of two digits, or one that can
/// be Zhuyin (`184` in `0912 345 184`), is no number for `number_spans`.
fn long_numbers(s: &str) -> Vec<(usize, usize)> {
    if digit_count(s) < LONG_ZERO_NUMBER {
        return Vec::new();
    }
    let mut spans: Vec<(usize, usize)> = Vec::new();
    let mut at = 0;
    for (from, to) in grouped_phones(s).into_iter().chain([(s.len(), s.len())]) {
        spans.extend(number_spans(&s[at..from]).into_iter().map(|(a, b)| (at + a, at + b)));
        if from < to {
            spans.push((from, to));
        }
        at = to;
    }
    let mut groups = joined(s, spans);
    groups.retain(|&(from, to)| {
        let long = if s[from..].trim_start_matches('(').starts_with('0') { LONG_ZERO_NUMBER } else { LONG_NUMBER };
        digit_count(&s[from..to]) >= long
    });
    for i in 0..groups.len() {
        let next = groups.get(i + 1).map_or(s.len(), |g| g.0);
        groups[i].1 = extension(s, groups[i].1).min(next);
    }
    joined(s, groups)
}

/// `spans`, those with only separators between them as one. The result is in order, and no two of them touch.
fn joined(s: &str, spans: Vec<(usize, usize)>) -> Vec<(usize, usize)> {
    let mut out: Vec<(usize, usize)> = Vec::new();
    for (from, to) in spans {
        match out.last_mut() {
            Some(g) if !has_words(&s[g.1..from]) => g.1 = to,
            _ => out.push((from, to)),
        }
    }
    out
}

/// The end of the extension behind a number that ends at `s[end]` (`-4`, `#123`), else `end`. As in `number_spans` it
/// is every digit and hyphen that follows, also when they could be Zhuyin (`-4` ㄦˋ).
fn extension(s: &str, end: usize) -> usize {
    let b = &s.as_bytes()[end..];
    if !matches!(b.first(), Some(b'-' | b'#')) || !b.get(1).is_some_and(u8::is_ascii_digit) {
        return end;
    }
    end + 1 + b[1..].iter().take_while(|c| c.is_ascii_digit() || **c == b'-').count()
}

/// The digits of one phone number: their byte positions, separators skipped.
fn phone_digits(b: &[u8], from: usize) -> Vec<usize> {
    let mut out = Vec::new();
    for (i, c) in b.iter().enumerate().skip(from) {
        if c.is_ascii_digit() {
            out.push(i);
        } else if !SEPARATORS.contains(c) {
            break;
        }
    }
    out
}

/// The end of the digit group that holds `s[from]`, and whether the digits from `from` to there are Zhuyin.
fn group_rest(s: &str, from: usize) -> (usize, bool) {
    let b = s.as_bytes();
    let end = b[from..].iter().position(|c| !c.is_ascii_digit()).map_or(b.len(), |n| from + n);
    (end, reads_as_zhuyin(&s[from..end], b.get(end).copied()))
}

/// Byte ranges of the phone numbers in `s` that separators cut into groups, with the leading `+` and the brackets of
/// the area code, in order and apart from each other. Digits and hyphens alone (`02-2345-6789`) are left to
/// `number_spans`, but not behind another number: that one may have been cut for them.
fn grouped_phones(s: &str) -> Vec<(usize, usize)> {
    let b = s.as_bytes();
    // Where the number ends that starts at each key, if the keys before it belong to another one.
    let mut starts: Vec<Option<usize>> = vec![None; b.len() + 1];
    for p in (0..b.len()).rev() {
        starts[p] = phone_end(s, p, p, &starts);
    }
    let mut out = Vec::new();
    let mut p = 0;
    let mut floor = 0; // The end of the last number: no key before it belongs to the next one.
    while p < b.len() {
        let Some(mut end) = phone_end(s, p, floor, &starts) else {
            p += 1;
            continue;
        };
        let follows = floor > 0 && b[floor..p].iter().all(|c| SEPARATORS.contains(c));
        if follows || !b[p..end].iter().all(|&c| c.is_ascii_digit() || c == b'-') {
            let mut from = p;
            while b[p].is_ascii_digit() && is_glued(b, from, floor) {
                from -= 1;
            }
            let closes_inside = b[p..end].iter().find(|c| b"()".contains(c)) == Some(&b')');
            if from > floor && b[from - 1] == b'(' && (closes_inside || b.get(end) == Some(&b')')) {
                from -= 1;
                end += usize::from(!closes_inside);
            }
            out.push((from, end));
        }
        (p, floor) = (end, end);
    }
    out
}

/// The digit before `b[p]` ends no syllable: it belongs to the number at `b[p]`. The keys before `floor` do not count.
fn is_glued(b: &[u8], p: usize, floor: usize) -> bool {
    p > floor && b[p - 1].is_ascii_digit() && !TONES.contains(&b[p - 1])
}

/// Where the phone number that starts at `s[p]` ends: a whole one, or one with a leading 0 that is still being typed.
/// `floor`: where the number before it ends. `starts`: the ends of the numbers after `p`.
fn phone_end(s: &str, p: usize, floor: usize, starts: &[Option<usize>]) -> Option<usize> {
    let b = s.as_bytes();
    let next = b.get(p + 1).filter(|c| c.is_ascii_digit());
    match (b[p], next) {
        (b'+', _) => {
            let d = phone_digits(b, p + 1);
            let most = if d.first().is_some_and(|&i| b[i] == b'1') { NANP_DIGITS } else { MAX_PHONE_DIGITS };
            taiwan_abroad(s, &d, starts).or_else(|| foreign(s, &d, most, starts))
        }
        (b'8', _) if s[p..].starts_with("886") && !is_glued(b, p, floor) => taiwan_abroad(s, &phone_digits(b, p), starts),
        (b'0', Some(b'0')) if !is_glued(b, p, floor) => {
            foreign(s, &phone_digits(b, p), MAX_PREFIX_DIGITS + MAX_PHONE_DIGITS, starts).or_else(|| unfinished(s, p, floor))
        }
        (b'0', Some(b'1'..=b'9')) if !ends_syllable(b, p, floor) => {
            national(s, &phone_digits(b, p), 0, is_glued(b, p, floor), starts)
                .filter(|&end| !is_zhuyin(&b[p..end]))
                .or_else(|| unfinished(s, p, floor))
        }
        _ => None,
    }
}

/// The `0` at `b[p]` is the ㄢ of a syllable that began before it: `204` 淡, `j04` 萬.
fn ends_syllable(b: &[u8], p: usize, floor: usize) -> bool {
    let from = b[floor..p].iter().rposition(|c| *c == b' ' || TONES.contains(c)).map_or(floor, |i| floor + i + 1);
    TONES.contains(&b[p + 1]) && is_syllable(&b[from..p], true)
}

/// Every key of `b` is a toned Zhuyin syllable; only the last one may miss its tone. A space after a toned syllable is
/// no first tone, so it is a separator.
fn is_zhuyin(b: &[u8]) -> bool {
    let mut from = 0;
    for (i, c) in b.iter().enumerate() {
        if *c == b' ' || TONES.contains(c) {
            if !is_syllable(&b[from..i], false) {
                return false;
            }
            from = i + 1;
        }
    }
    from == b.len() || is_syllable(&b[from..], false)
}

/// The end of a Taiwanese number whose digits after the leading 0 (`zero` = 0: it is `d[0]`; 1: it is not typed)
/// start the list `d`: 10 digits for mobile (09), 02 and 080, else 9 or 10. An end between two groups comes first;
/// inside a group, what follows must be another number (`starts`) or Zhuyin (`0912 345 678184184`), else the whole group
/// is the number. `exact`: only an end between groups (`2024 09 12 34 56 78` does not start at `024`).
fn national(s: &str, d: &[usize], zero: usize, exact: bool, starts: &[Option<usize>]) -> Option<usize> {
    let b = s.as_bytes();
    let at = |n: usize| d.get(n - zero).map(|&i| b[i]);
    let lengths: &[usize] = match (at(1)?, at(2)) {
        (b'2' | b'9', _) | (b'8', Some(b'0')) => &[10],
        _ => &[9, 10],
    };
    let ends: Vec<usize> = lengths.iter().filter_map(|n| d.get(n - 1 - zero)).map(|i| i + 1).collect();
    // `5k4` after `037 123 456`: only the area codes 04 and 049 have numbers of 10 digits, and their last group is
    // never longer than 4.
    let holds_initial = |e: usize| {
        let group = b[..e].iter().rev().take_while(|c| c.is_ascii_digit()).count();
        e != ends[0] && b.get(e).is_some_and(u8::is_ascii_alphabetic) && (at(1) != Some(b'4') || group > 4) && group_rest(s, ends[0]).1
    };
    let between = ends.iter().find(|&&e| !b.get(e).is_some_and(u8::is_ascii_digit) && !holds_initial(e));
    if exact || between.is_some() {
        return between.copied();
    }
    let number = ends.iter().find(|&&e| starts[e].is_some());
    let cut = number.or_else(|| ends.iter().find(|&&e| group_rest(s, e).1));
    cut.copied().or_else(|| Some(group_rest(s, *ends.first()?).0))
}

/// `886` and a Taiwanese number, with or without its leading 0.
fn taiwan_abroad(s: &str, d: &[usize], starts: &[Option<usize>]) -> Option<usize> {
    let b = s.as_bytes();
    if !d.iter().take(3).map(|&i| b[i]).eq(*b"886") {
        return None;
    }
    let rest = &d[3..];
    let zero = usize::from(rest.first().is_some_and(|&i| b[i] != b'0'));
    national(s, rest, zero, false, starts)
}

/// Where the last number ends of those that start at `b[p]` and follow each other with only separators between them.
fn numbers_end(b: &[u8], p: usize, starts: &[Option<usize>]) -> usize {
    let mut end = p;
    let mut next = p;
    while let Some(e) = starts[next] {
        end = e;
        next = e + b[e..].iter().take_while(|c| SEPARATORS.contains(c)).count();
    }
    end
}

/// Another country's number: every group up to `most` digits, also one that can be Zhuyin (`+81 90 1234 0304`), as its
/// length is not known. A group that goes on after `most` digits holds the start of another number, or Zhuyin.
fn foreign(s: &str, d: &[usize], most: usize, starts: &[Option<usize>]) -> Option<usize> {
    let b = s.as_bytes();
    let mut n = 0;
    let mut end = 0;
    while let Some(&from) = d.get(n) {
        let (to, _) = group_rest(s, from);
        if n + (to - from) > most {
            let whole = |i: usize| starts[d[i]].is_some_and(|e| digit_count(&s[d[i]..e]) >= WHOLE_PHONE_DIGITS);
            // The start that keeps the most keys in numbers; the last one of equals. `002 39 06 123 4567 84` goes on
            // further than the `06 123 4567` in it.
            let keeps = |i: &usize| numbers_end(b, d[*i], starts);
            if let Some(i) = (LONG_NUMBER..=most.min(d.len() - 1)).filter(|&i| whole(i)).max_by_key(keeps) {
                return Some(d[i - 1] + 1);
            }
            // 10 digits can be all of the number, so the group is no part of it. Else the number ends in the group.
            if n < 10 {
                end = (from + 1..=from + most - n).rev().find(|&e| group_rest(s, e).1).unwrap_or(to);
                n = most;
            }
            break;
        }
        n += to - from;
        end = to;
    }
    (n >= LONG_NUMBER).then_some(end)
}

/// A number that starts with 0 and is still being typed, or is a date: at least 4 digits in 2 groups. `09` can be no
/// syllable, `04` 暗 can: it needs the brackets of an area code. A group that can be Zhuyin ends it, unless the groups
/// have two digits each.
fn unfinished(s: &str, p: usize, floor: usize) -> Option<usize> {
    let b = s.as_bytes();
    let before = |n: usize| p.checked_sub(n).filter(|&i| i >= floor).map(|i| b[i]);
    let decimal = before(1).is_some_and(|c| b".,-/:".contains(&c)) && before(2).is_some_and(|c| c.is_ascii_digit());
    if TONES.contains(&b[p + 1]) && before(1) != Some(b'(') || decimal || is_glued(b, p, floor) {
        return None;
    }
    let d = phone_digits(b, p);
    let (mut end, _) = group_rest(s, p);
    let (mut n, mut last, mut groups) = (end - p, end - p, 1);
    while let Some(&from) = d.get(n) {
        let (to, zhuyin) = group_rest(s, from);
        let len = to - from;
        if zhuyin && !(len == 2 && last == 2) || b[end..from].iter().any(|c| b"/,".contains(c)) {
            break;
        }
        (n, last, groups, end) = (n + len, len, groups + 1, to);
    }
    (groups > 1 && n >= LONG_ZERO_NUMBER).then_some(end)
}

/// The keys hold a long number, or could: also a phone number that reads as Zhuyin, one without its area code
/// (`2345 6184`), and one with other marks between its groups (`09:12:34:56:78`), which are no separators for
/// `number_ranges`. Such a draft is never learned. A plain run of digits is `has_phone_number`'s.
pub fn may_hold_grouped_number(keys: &str) -> bool {
    let keys = plain(keys);
    !long_numbers(&keys).is_empty()
        || digit_runs(&keys).enumerate().any(|(i, run)| {
            // A tone after a letter (`ji3 184184`) is no digit of a number.
            let run = run.strip_prefix(|c: char| i > 0 && TONES.iter().any(|&t| c == char::from(t))).unwrap_or(run);
            could_be_phone(run) || could_be_number(run)
        })
}

/// `run` has a whole phone number in groups, also when all of it can be Zhuyin.
fn could_be_phone(run: &str) -> bool {
    run.match_indices('0').any(|(p, _)| {
        let last = run[p..].char_indices().filter(|c| c.1.is_numeric()).nth(WHOLE_PHONE_DIGITS - 1);
        matches!(run.as_bytes().get(p + 1), Some(b'1'..=b'9'))
            && last.is_some_and(|(e, _)| run[p..p + e].chars().any(|c| !c.is_numeric() && c != '-'))
    })
}

/// `run` has digits in groups, as many as a long number has, that are not all Zhuyin syllables.
fn could_be_number(run: &str) -> bool {
    let grouped = run.trim_matches(|c: char| !c.is_numeric()).chars().any(|c| !c.is_numeric());
    let zhuyin = |keys: &str| is_zhuyin(keys.trim().as_bytes());
    grouped && digits(run).chars().count() >= LONG_NUMBER && !run.split(|c: char| !c.is_ascii_digit() && !ZHUYIN_MARKS.contains(&c)).all(zhuyin)
}

/// `text` holds a phone number or another long number, however it is written: full-width digits, and any spaces, marks
/// or invisible characters between the digits. Unlike keys, digits in a text are never Zhuyin.
pub fn text_holds_long_number(text: &str) -> bool {
    !numbers_in_text(text).is_empty()
}

/// The digits of each long number in `text`. No digits are left out because they could be Zhuyin (`0304` ㄢˇㄢˋ): text is
/// what the keys became. `long_numbers` only adds the short start of a phone number in groups (`09 12`, `02-2345`).
fn numbers_in_text(text: &str) -> Vec<String> {
    let text = plain(text);
    let started = long_numbers(&text).into_iter().map(|(from, to)| digits(&text[from..to]));
    let grouped = digit_runs(&text).map(digits).filter(|n| n.chars().count() >= LONG_NUMBER);
    let together = text.split(|c: char| !c.is_numeric()).filter(|n| n.starts_with(is_zero) && n.chars().count() >= LONG_ZERO_NUMBER);
    started.chain(grouped).chain(together.map(String::from)).collect()
}

/// A digit 0 of any script (`٠`, `०`), or another sign for 0 (`〇`).
fn is_zero(c: char) -> bool {
    DECIMAL_ZEROS.contains(&c) || OTHER_ZEROS.contains(&c)
}

/// The 0 of every script: all characters of Unicode 16.0 with the category Nd and the value 0. The std library has no
/// digit values, and the character before a 0 can be a number too (`\u{11065}`, `\u{116d9}`).
#[rustfmt::skip]
const DECIMAL_ZEROS: [char; 76] = [
    '\u{30}', '\u{660}', '\u{6f0}', '\u{7c0}', '\u{966}', '\u{9e6}', '\u{a66}', '\u{ae6}', '\u{b66}', '\u{be6}',
    '\u{c66}', '\u{ce6}', '\u{d66}', '\u{de6}', '\u{e50}', '\u{ed0}', '\u{f20}', '\u{1040}', '\u{1090}', '\u{17e0}',
    '\u{1810}', '\u{1946}', '\u{19d0}', '\u{1a80}', '\u{1a90}', '\u{1b50}', '\u{1bb0}', '\u{1c40}', '\u{1c50}',
    '\u{a620}', '\u{a8d0}', '\u{a900}', '\u{a9d0}', '\u{a9f0}', '\u{aa50}', '\u{abf0}', '\u{ff10}', '\u{104a0}',
    '\u{10d30}', '\u{10d40}', '\u{11066}', '\u{110f0}', '\u{11136}', '\u{111d0}', '\u{112f0}', '\u{11450}',
    '\u{114d0}', '\u{11650}', '\u{116c0}', '\u{116d0}', '\u{116da}', '\u{11730}', '\u{118e0}', '\u{11950}',
    '\u{11bf0}', '\u{11c50}', '\u{11d50}', '\u{11da0}', '\u{11f50}', '\u{16130}', '\u{16a60}', '\u{16ac0}',
    '\u{16b50}', '\u{16d70}', '\u{1ccf0}', '\u{1d7ce}', '\u{1d7d8}', '\u{1d7e2}', '\u{1d7ec}', '\u{1d7f6}',
    '\u{1e140}', '\u{1e2f0}', '\u{1e4f0}', '\u{1e5f1}', '\u{1e950}', '\u{1fbf0}',
];

/// The other characters of Unicode 16.0 with the value 0 that NFKC leaves as they are (categories Nl and No).
#[rustfmt::skip]
const OTHER_ZEROS: [char; 11] = [
    '\u{c78}', '\u{17f0}', '\u{24ff}', '\u{3007}', '\u{a6ef}', '\u{1018a}', '\u{16e80}', '\u{1d2c0}', '\u{1d2e0}',
    '\u{1f10b}', '\u{1f10c}',
];

/// The pieces of `s` between its letters and words: digits, with the marks and spaces between them.
fn digit_runs(s: &str) -> impl Iterator<Item = &str> {
    s.split(|c: char| c.is_alphanumeric() && !c.is_numeric())
}

fn digits(s: &str) -> String {
    s.chars().filter(|c| c.is_numeric()).collect()
}

/// `text` with one form for each digit and hyphen, and without the characters that do not count.
fn plain(text: &str) -> String {
    text.nfkc()
        .filter(|&c| !is_ignored(c))
        .map(|c| if matches!(c, '\u{2010}'..='\u{2015}' | '\u{2212}') { '-' } else { c })
        .collect()
}

/// Characters that separate no digits: those a reader does not see, and the combining marks. `is_alphanumeric` takes some
/// marks (U+0345) for letters. A mark on a letter does not matter: the letter still separates.
fn is_ignored(c: char) -> bool {
    is_invisible(c) || is_combining_mark(c)
}

/// Characters a reader does not see (Unicode Default_Ignorable_Code_Point, controls and the blank Braille pattern).
fn is_invisible(c: char) -> bool {
    c.is_control() && !c.is_whitespace()
        || matches!(c, '\u{AD}' | '\u{34F}' | '\u{61C}' | '\u{115F}' | '\u{1160}' | '\u{17B4}' | '\u{17B5}'
            | '\u{180B}'..='\u{180F}' | '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{206F}'
            | '\u{2800}' | '\u{3164}' | '\u{FE00}'..='\u{FE0F}' | '\u{FEFF}' | '\u{FFA0}' | '\u{FFF0}'..='\u{FFFB}'
            | '\u{1BCA0}'..='\u{1BCA3}' | '\u{1D173}'..='\u{1D17A}' | '\u{E0000}'..='\u{E0FFF}')
}

/// The side of the answer that a number stands on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NumberSide {
    Before,
    After,
}

/// `text`, an answer for `keys`, puts digits next to the number on that side which the user did not type there: the
/// model reads `u4` as `74` or `以4`. Marks and characters that do not count between them do not help (`74.`, `以4)`), and a
/// new `-` or `+` changes the number as well. Digits typed as part of a word (`h264`) may stay. `spaced`: a typed
/// separator stands between the keys and the number.
pub fn adds_digits(text: &str, keys: &str, side: NumberSide, spaced: bool) -> bool {
    let from_number = |t: &str| -> (Vec<char>, Vec<char>) {
        let mut v: Vec<char> = t.chars().filter(|&c| !is_ignored(c)).collect();
        if side == NumberSide::After {
            v.reverse();
        }
        let rest = v.split_off(v.iter().position(|c| c.is_alphanumeric()).unwrap_or(v.len()));
        (v, rest)
    };
    let ((marks, text), (typed_marks, keys)) = (from_number(text), from_number(keys));
    let sign = |marks: &[char]| marks.iter().any(|c| matches!(c, '-' | '+' | '－' | '＋' | '\u{2010}'..='\u{2015}' | '\u{2212}'));
    if sign(&marks) && !sign(&typed_marks) {
        return true;
    }
    let n = text.iter().take_while(|c| c.is_numeric() || **c == '-').count();
    if n == 0 {
        return false;
    }
    if keys.get(..n) != Some(&text[..n]) || marks.is_empty() && !typed_marks.is_empty() {
        return true;
    }
    match (text.get(n), keys.get(n)) {
        (None, None) => !spaced && typed_marks.is_empty(),
        (Some(t), Some(k)) => !t.eq_ignore_ascii_case(k),
        _ => true,
    }
}

/// `text`, an answer for the keys between two numbers, adds no digit next to them and has no long number of its own that
/// is not in the keys (a date can be: `2024.09.12`).
/// `before`, `after`: the numbers it stands between.
pub fn keeps_numbers(text: &str, keys: &str, before: Option<&str>, after: Option<&str>) -> bool {
    let spaced = |c: Option<char>| c.is_some_and(|c| !c.is_alphanumeric());
    let typed = |number: &String| digit_runs(&plain(keys)).any(|run| digits(run).contains(number));
    numbers_in_text(text).iter().all(typed)
        && !before.is_some_and(|n| adds_digits(text, keys, NumberSide::Before, spaced(n.chars().last())))
        && !after.is_some_and(|n| adds_digits(text, keys, NumberSide::After, spaced(n.chars().next())))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ranges(keys: &str) -> Vec<String> {
        let keys: Vec<char> = keys.chars().collect();
        number_ranges(&keys).into_iter().map(|(a, b)| keys[a..b].iter().collect()).collect()
    }

    #[test]
    fn number_ranges_are_the_long_numbers() {
        for (keys, want) in [
            ("u40912345678", &["0912345678"][..]),
            ("2u04cj840912345678", &["0912345678"]),
            ("ji30912345678cl3", &["0912345678"]),
            ("0912345678cl3", &["0912345678"]),
            ("u40912", &["0912"]), // a phone number still being typed
            ("ji302-2345-6789cl30912345678u4", &["02-2345-6789", "0912345678"]),
            ("ji3 0912345678 cl3", &[" 0912345678 "]),
            ("ji 0912345678", &["0912345678"]), // ㄨㄛ, first tone: the space is its tone
            ("u40912 345 678", &["0912 345 678"]),
            ("u40912.345.678cl3", &["0912.345.678"]),
            ("ji3+886 912 345 678", &["+886 912 345 678"]),
            ("ji3 1234567", &[" 1234567"]),
            ("0912345678 ", &["0912345678 "]),
        ] {
            assert_eq!(ranges(keys), want, "{keys}");
        }
    }

    #[test]
    fn number_ranges_leave_zhuyin_words_and_short_numbers_alone() {
        for keys in ["", "184184", "284", "5k4", "28604", "u4184184", "ji3184184cl3", "ji3100m06", "300dj94", "5k42024su06", "h264cl3", "ji3 100 200", "2024 ", "su3cl3"] {
            assert_eq!(ranges(keys), Vec::<String>::new(), "{keys}");
        }
    }

    #[test]
    fn number_ranges_count_characters() {
        assert_eq!(ranges("ㄨji30912345678好"), ["0912345678"]);
    }

    #[test]
    fn adds_digits_reads_the_side_of_the_number() {
        use NumberSide::{After, Before};
        let adds = |text: &str, keys: &str, side, spaced| adds_digits(text, keys, side, spaced);
        for (text, keys) in [("74", "u4"), ("以4", "u4"), ("意7 ", "u4"), ("意-", "u4"), ("７", "u4"), ("184", "184"), ("740912345678", "u4")] {
            assert!(adds(text, keys, After, false), "{text} for {keys}");
        }
        for (text, keys) in [("意", "u4"), ("74意", "u4"), ("h264", "h264"), ("你H264", "su3h264"), ("爸爸", "184184")] {
            assert!(!adds(text, keys, After, false), "{text} for {keys}");
        }
        assert!(adds("4好", "cl3", Before, false) && adds("184", "184", Before, false));
        assert!(!adds("3C", "3c", Before, true) && !adds("好4", "cl3", Before, false));
        assert!(!adds("12", "12", After, true), "12 0912345678: typed on its own");
    }

    /// A whole phone number in groups is found before the Zhuyin rules can take one of its groups away.
    #[test]
    fn number_ranges_keep_grouped_phone_numbers_whole() {
        for number in [
            "09 12 34 56 78",
            "09.12.34.56.78",
            "09-12 34-56 78",
            "0912 34 56 78",
            "09 1234 5678",
            "0912 345 184", // 184 is ㄅㄚˋ
            "0912 284 184",
            "0912.345.184",
            "0912/345/184",
            "(02) 23 45 67 89",
            "(02)2345-6789",
            "(02 2345 6184)",
            "(0912) 345 678",
            "0912-345-184",
            "0912-345-678",
            "09-1234-5678",
            "09-12-34-56-78",
            "0912-34-56-78",
            "02 2345 6184",
            "02-2345-6184",
            "04-2345-6789",
            "03 345 6184",
            "04 723 4567", // 04 is ㄢˋ
            "(04) 2345 6789",
            "037 123 456",
            "0800 123 184",
            "+886 912 345 678",
            "+886912345678",
            "+886-912-345-184",
            "+886 2 2345 6184",
            "+886 (0)912 345 184",
            "(+886) 912 345 678",
            "886 912 345 184",
            "+1 415 555 2671",
            "+81 90 1234 5184",
            "+81 90 1234 0304", // 0304 is ㄢˇㄢˋ
            "+81 90 1234 9394",
            "+81 90 1234 0305",
            "+44 20 7946 0304",
            "+33 6 12 34 56 84",
            "002 81 90 1234 0304",
            "0081 90 1234 9394",
        ] {
            let open = ["+81 ", "+44 ", "+33 ", "00"].iter().any(|code| number.starts_with(code));
            // As one draft with `184184` this is digits only, which `is_only_numbers` keeps whole.
            let only_digits = number.bytes().all(|c| c.is_ascii_digit() || c == b'-');
            for (before, after) in [("u4", ""), ("ji3", "cl3"), ("", "cl3"), ("184184", "184184"), ("5k4", "5k4"), ("tel ", "u4")] {
                // These have no fixed length: nothing tells which digits are the number's.
                if after == "184184" && (number == "04 723 4567" || only_digits) || after.starts_with(['1', '5']) && open {
                    continue;
                }
                let keys = format!("{before}{number}{after}");
                let found = ranges(&keys);
                assert_eq!(found.iter().map(|n| n.trim()).collect::<Vec<_>>(), [number], "{keys}");
            }
        }
        assert_eq!(ranges("04 2345 6785k4"), ["04 2345 6785"]);
        for number in ["02 2345 6789", "02-2345-6789", "(02)2345-6789", "0912 345 678", "+886 2 2345 6789", "+81 90 1234 5678", "+1 415 555 2671"] {
            for extension in ["-1", "-3", "-4", "-5", "-6", "-7", "-34", "-184", "#4", "#123"] {
                let number = format!("{number}{extension}");
                assert_eq!(ranges(&format!("ji3{number}cl3")), [number.as_str()], "an extension");
                assert_eq!(ranges(&format!("u4{number}")), [number], "an extension");
            }
        }
        assert_eq!(ranges("ji302 2345 6789-0912 345 184cl3"), ["02 2345 6789-0912 345 184"], "a number, not an extension");
        // After the most digits a number can have, Zhuyin is Zhuyin again.
        for (keys, want) in [("+1 415 555 2671184184", "+1 415 555 2671"), ("+1 415 555 2671 284", "+1 415 555 2671 "), ("+65 9123 4567 184184", "+65 9123 4567 ")] {
            assert_eq!(ranges(keys), [want], "{keys}");
        }
        // Typed so far, and a date.
        for (keys, want) in [("u409 12", "09 12"), ("u409 12 3", "09 12 3"), ("u409 12 34 56", "09 12 34 56"), ("u4(02)23", "(02)23")] {
            assert_eq!(ranges(keys), [want], "{keys}");
        }
        assert_eq!(ranges("5k42024 09 12su06"), ["2024 09 12"]);
        assert_eq!(ranges("ji309 12 34 56 78cl30912 345 184u4"), ["09 12 34 56 78", "0912 345 184"]);
    }

    /// `ranges` of any keys: in order, apart, inside the keys. Returns the text in them.
    fn checked(keys: &str) -> Vec<String> {
        let chars: Vec<char> = keys.chars().collect();
        let found = number_ranges(&chars);
        let mut last = 0;
        for (i, &(from, to)) in found.iter().enumerate() {
            assert!(from < to && to <= chars.len() && (if i == 0 { from >= last } else { from > last }), "{keys:?}: {found:?}");
            last = to;
        }
        found.iter().map(|&(from, to)| chars[from..to].iter().collect()).collect()
    }

    /// The next number of a fixed sequence below `n` (xorshift).
    fn random(seed: &mut u64, n: usize) -> usize {
        *seed ^= *seed << 13;
        *seed ^= *seed >> 7;
        *seed ^= *seed << 17;
        (*seed % n as u64) as usize
    }

    /// Numbers typed one right after the other, with a second one that begins like Zhuyin (`03` ㄢˇ, `04` ㄢˋ).
    #[test]
    fn number_ranges_of_numbers_without_a_gap() {
        for keys in ["09 1234 567803 123 4567", "u409 1234 567803 123 4567", "09 1234 567804 2345 678", "09 1234 567806 123 4567"] {
            for n in 1..=keys.len() {
                checked(&keys[..n]);
            }
            assert_eq!(ranges(keys), [keys.trim_start_matches("u4")]);
        }
        let numbers = [
            "09 1234 5678", "0912 345 678", "0912.345.184", "09 1234 5675", "03 123 4567", "04 2345 678", "06 123 4567", "03 345 6184", "037 123 456",
            "02 2345 6184", "(02)2345-6789", "(04) 2345 6789", "+886 912 345 678", "+886 2 2345 6184", "+81 90 1234 0304", "+1 415 555 2671",
            "0800 123 184", "0912345678", "02-2345-6789",
        ];
        let mut seed = 232;
        // Every two of 34 ways to write a number.
        let ways = [
            &numbers[..],
            &["002 81 90 1234 0304", "009 81 90 1234 5678", "0081 90 1234 9394", "+44 20 7946 0304", "+81 90 1234 5678", "02 2345 6789-4"],
            &["+65 9123 4567", "002 39 06 123 4567 84", "002 39 06 123 4567 0304", "002 39 06 123 4567 8", "002 39 06 1234 567 84"],
            &["002 39 06 1234 567 0304", "002 39 06 1234 567 8", "002 39 02 1234 5678 84", "002 39 02 1234 5678 8"],
        ]
        .concat();
        assert_eq!(ways.len(), 34);
        for (first, second) in ways.iter().flat_map(|a| ways.iter().map(move |b| (a, b))) {
            for gap in ["", " ", "-", "/"] {
                let number = format!("{first}{gap}{second}");
                for (before, after) in [("ji3", "cl3"), ("", ""), ("u4", "")] {
                    assert_eq!(checked(&format!("{before}{number}{after}")), [number.as_str()]);
                }
            }
        }
        for round in 0..20_000 {
            let mut keys = ["", "u4", "ji3", "5k4", "tel "][random(&mut seed, 5)].to_string();
            let from = keys.len();
            let mut typed = Vec::new();
            for i in 0..2 + random(&mut seed, 3) {
                if i > 0 {
                    keys += ["", "", " ", "-", ", ", "/"][random(&mut seed, 6)];
                }
                typed.push(ways[random(&mut seed, ways.len())]);
                keys += typed[i];
            }
            let to = keys.len();
            keys += ["", "cl3", "u4"][random(&mut seed, 3)];
            for n in from + 1..if round < 1_000 { keys.len() } else { 0 } {
                checked(&keys[..n]);
            }
            assert_eq!(checked(&keys).concat().trim(), &keys[from..to], "{keys} {typed:?}");
        }
    }

    /// Two numbers from abroad in any groups, up to the most digits. The groups hold area codes (`06`) and Zhuyin (`84`).
    #[test]
    fn number_ranges_of_two_numbers_from_abroad() {
        let groups = [
            "84", "8", "184", "284", "304", "0304", "9394", "0305", "1234", "567", "5678", "12", "34", "56", "06", "02", "03", "20", "7946", "123",
            "4567", "0", "90", "100", "300", "24",
        ];
        let codes = ["+65", "+81", "+44", "+39", "002 39", "002 81", "0081", "009 44", "002-49"];
        let mut seed = 99;
        for _ in 0..20_000 {
            let mut number = String::new();
            for gap in ["", ["", " ", "-", "/", ", "][random(&mut seed, 5)]] {
                number = number + gap + codes[random(&mut seed, codes.len())];
                let mut left = MAX_PHONE_DIGITS - 2;
                while left > 4 || left > 0 && random(&mut seed, 3) > 0 {
                    let group = groups[random(&mut seed, groups.len())];
                    if group.len() <= left {
                        left -= group.len();
                        number = number + [" ", " ", "-"][random(&mut seed, 3)] + group;
                    }
                }
            }
            assert_eq!(checked(&format!("ji3{number}cl3")), [number]);
        }
    }

    /// Any keys and any text: no panic, and ranges in order.
    #[test]
    fn number_ranges_of_random_keys_are_in_order() {
        let pieces = [
            "0", "09", "03", "04", "02", "886", "+", "+886", "1234", "567803", "184", "3", "4", "5", "8", " ", " ", "-", ".", "(", ")", "/", ",", "#", ":", ";", "u4", "j", "好",
            "０", "\u{200B}",
        ];
        let mut seed = 2320;
        for _ in 0..60_000 {
            let keys: String = (0..1 + random(&mut seed, 16)).map(|_| pieces[random(&mut seed, pieces.len())]).collect();
            checked(&keys);
            may_hold_grouped_number(&keys);
            text_holds_long_number(&keys);
        }
    }

    /// The longest draft (512 keys) with nothing but digits and marks takes no time that a user could notice.
    #[test]
    fn number_ranges_of_a_long_draft_are_fast() {
        for piece in ["0", "09 ", "09 1234 567803 123 4567", "+81 90 1234 0304", "00 11 ", "(0", "012 184", "0912 345 184 ", "09:12:", "1 ", "+1"] {
            let keys: String = piece.chars().cycle().take(512).collect();
            let start = std::time::Instant::now();
            checked(&keys);
            may_hold_grouped_number(&keys);
            text_holds_long_number(&keys);
            let took = start.elapsed();
            println!("512 {piece:?}: {took:?}");
            assert!(took.as_millis() < 500, "{piece:?}: {took:?}");
        }
    }

    /// Zhuyin with the same keys stays Zhuyin.
    #[test]
    fn number_ranges_leave_zhuyin_with_spaces_and_marks_alone() {
        for keys in ["204 284 184 584", "j04 284 184 584", "0320 183184", "10 20 284 184", "2.4 184 184", "5/ 284 184", "1.02.15", "ji3 184 184 284", "204284 18 284 18 "] {
            assert_eq!(ranges(keys), Vec::<String>::new(), "{keys}");
        }
        // Such keys go to the model, but a draft that could be a phone number is not learned.
        assert!(may_hold_grouped_number("0320 183184") && !may_hold_grouped_number("03186186186"));
        assert!(!may_hold_grouped_number("184184") && !may_hold_grouped_number("5k42024su06"));
        for keys in ["2345 6184", "u42345 6184", "ji3 2345 6184cl3", "184 184 284", "2345.6184", "8712-3184"] {
            assert!(may_hold_grouped_number(keys), "{keys}");
        }
        for keys in ["09:12:34:56:78", "ji309:12:34:56:78cl3", "ji309_12_34_56_78cl3", "u4０９１２３４５６７８", "03:184:184:3", "2345:6784"] {
            assert!(may_hold_grouped_number(keys), "{keys}");
        }
        for keys in ["2.4184184", "ji3 184184", "1. 2. 184 5/ ", "ji3184184cl3", "184184!184184", "ji3!184184:284", "5k408:30u4", "2;4184184"] {
            assert!(!may_hold_grouped_number(keys), "{keys}");
        }
    }

    #[test]
    fn text_holds_long_number_however_it_is_written() {
        for text in [
            "意0912345678", "意0912 345 678", "意0912.345.678", "意09 12 34 56 78", "意(02)2345-6789", "意+886912345678",
            "09·12·34·56·78", "09。12。34。56。78", "09‧12‧34‧56‧78", "09•12•34•56•78", "09\t12\t34\t56\t78", "09:12:34:56:78", "09_12_34_56_78",
            "09|12|34|56|78", "09…12…34…56…78", "09\u{3000}12\u{3000}34\u{3000}5678", "0️⃣9️⃣1️⃣2️⃣3️⃣4️⃣5️⃣6️⃣7️⃣8️⃣", "٠٩١٢٣٤٥٦٧٨", "09 · 12 · 34 · 56 · 78", "2345·6184", "09\u{3164}12\u{3164}34\u{3164}56\u{3164}78", "12:30-13:30", "100、200、300", "2024.09.12",
            "0304", "我0304", "0304意", "０３０４意", "03184意", "030403意", "03\u{200B}04意", "ID0304", "٠٣٠٤意", "०३०४意", "۰۳۰۴意", "๐๓๐๔意", "0٣0٤意",
            "\u{11066}\u{11069}\u{11066}\u{1106a}", "\u{11066}\u{11069}\u{11066}\u{1106a}意", "\u{116da}\u{116dd}\u{116da}\u{116de}",
            "\u{116da}\u{116dd}\u{116da}\u{116de}意", "〇304意", "⓿304意",
            "0000意", "09 12", "(02)2345",
            "09\u{0345}12\u{0345}34\u{0345}56\u{0345}78意", "09·\u{0345}12·\u{0345}34·\u{0345}5678", "03\u{0345}04意", "0\u{0301}9\u{20DD}12\u{0E31}",
            "意０９１２３４５６７８", "意（０２）２３４５－６７８９", "意09\u{200B}12\u{2060}345678", "0912–345–678", "1234567", "這2024.09.12",
        ] {
            assert!(text_holds_long_number(text), "{text:?}");
        }
        for text in ["意", "這2024年", "300塊", "這2024.09", "第101頁", "h264", "一0八", "早上08:30開會", "12:30 開始", "030意", "10304意", "意١٢٣٤年", "意123٤年", "意२०२४年", "意１２３４年", "意٢٠٢٤年", "٠٣٠意", "0.5", "09e\u{0301}12e\u{0301}34e\u{0301}56", "爸爸", "3，4，5", "2024年12月24日", "他說：「好。」", ""] {
            assert!(!text_holds_long_number(text), "{text:?}");
        }
    }

    /// Every decimal digit of Unicode 16.0 (760): only the 0 of a script starts a long number of 4 digits.
    #[test]
    fn only_a_zero_starts_a_long_number_of_4_digits() {
        for zero in DECIMAL_ZEROS {
            for i in 0..10 {
                let digit = char::from_u32(zero as u32 + i).unwrap();
                assert!(digit.is_numeric());
                assert_eq!(is_zero(digit), i == 0, "{digit:?}");
                assert_eq!(text_holds_long_number(&format!("{digit}304意")), i == 0, "{digit:?}");
            }
        }
        for zero in OTHER_ZEROS {
            assert!(zero.is_numeric() && is_zero(zero) && text_holds_long_number(&format!("{zero}304意")), "{zero:?}");
        }
        assert!(!is_zero('\u{11065}') && !is_zero('一') && !is_zero('O') && !is_zero('零'));
    }

    /// Only a long number that nobody typed makes an answer wrong.
    #[test]
    fn keeps_numbers_lets_typed_digits_stay() {
        let number = Some("0912345678");
        for text in ["09·12·34·56·78意", "09:12:34:56:78意", "2345·6184意", "意0912 345 678好", "0304意", "０３０４意", "03184意", "030403意", "09\u{0345}12\u{0345}34\u{0345}56\u{0345}78意"] {
            assert!(!keeps_numbers(text, "u4", None, number), "{text}");
        }
        assert!(keeps_numbers("這2024.09.12年", "5k42024.09.12su06", None, number));
        assert!(keeps_numbers("這2024/09/12年", "5k42024.09.12su06", None, number));
        assert!(!keeps_numbers("這2024.09.13年", "5k42024.09.12su06", None, number));
    }

    #[test]
    fn adds_digits_reads_through_marks_and_invisible_characters() {
        use NumberSide::{After, Before};
        for text in ["74.", "以4)", "以4\u{200B}", "以4\u{200B}. ", "以7\u{2060}4", "4\u{FE0F}\u{20E3}", "以4\u{3164}", "以4。", "以4 」", "意+", "意 -"] {
            assert!(adds_digits(text, "u4", After, false), "{text:?}");
        }
        for text in ["7好", ".7好", "\u{200B}7好", "（7）好", "-好"] {
            assert!(adds_digits(text, "cl3", Before, false), "{text:?}");
        }
        for (text, keys) in [("意。", "u4."), ("意)", "u4)"), ("以4元", "u4"), ("h264,", "h264,"), ("意\u{200B}", "u4")] {
            assert!(!adds_digits(text, keys, After, false), "{text:?}");
        }
        assert!(adds_digits("h264", "h264,", After, false), "the typed comma is gone: the digits join");
    }
}
