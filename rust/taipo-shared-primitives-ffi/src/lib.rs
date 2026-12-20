//! C ABI over the shared primitives of taipo-core (Spec 070). Strings are UTF-8 pointer + length, so a NUL key is
//! kept. A panic or an invalid argument becomes the documented failure value and never crosses the boundary.
//! Nothing here logs keys or text.
//!
//! Safety contract for every function: a non-null pointer is valid for its length. A null input with a length other
//! than 0, and a null output that would be written, are failures. A null input of length 0 is empty.

use serde_json::{json, Value};
use std::collections::HashMap;
use taipo_core::guards;
use taipo_core::k2t::beam::{argmax_masked, beam_search, topk_logprob};
use taipo_core::k2t::bytelevel::{pretokenize, BpeEncoder, Decoder};
use taipo_core::k2t::{keytok, scoring};

/// The answer is outside what Rust decides (or the call failed): the caller uses its own implementation.
const NOT_HANDLED: i64 = -1;

fn guard<T>(failure: T, f: impl FnOnce() -> Option<T>) -> T {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).ok().flatten().unwrap_or(failure)
}

unsafe fn slice<'a, T>(p: *const T, n: usize) -> Option<&'a [T]> {
    if n == 0 {
        return Some(&[]);
    }
    // `from_raw_parts` allows at most `isize::MAX` bytes.
    let fits = n.checked_mul(size_of::<T>()).is_some_and(|b| b <= isize::MAX as usize);
    (fits && !p.is_null()).then(|| std::slice::from_raw_parts(p, n))
}

/// Copies `v` to `out`, which holds `cap` items. Writes nothing and returns `None` when it does not fit.
unsafe fn write<T: Copy>(v: &[T], out: *mut T, cap: usize) -> Option<i64> {
    if v.len() > cap || (out.is_null() && !v.is_empty()) {
        return None;
    }
    if !v.is_empty() {
        std::ptr::copy_nonoverlapping(v.as_ptr(), out, v.len());
    }
    Some(v.len() as i64)
}

unsafe fn text<'a>(p: *const u8, n: usize) -> Option<&'a str> {
    std::str::from_utf8(slice(p, n)?).ok()
}

/// Hands bytes to the caller, who releases them with `tsp_bytes_free`. Functions that return them give null on failure.
unsafe fn bytes(v: impl Into<Vec<u8>>, out_len: *mut usize) -> Option<*mut u8> {
    if out_len.is_null() {
        return None;
    }
    let b: Box<[u8]> = v.into().into_boxed_slice();
    out_len.write(b.len());
    Some(Box::into_raw(b) as *mut u8)
}

#[no_mangle]
pub unsafe extern "C" fn tsp_bytes_free(data: *mut u8, len: usize) {
    if !data.is_null() {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(data, len)));
    }
}

// ---------------------------------------------------------------- digit guard

/// 1 = protected, 0 = not protected, -1 = not handled.
#[no_mangle]
pub unsafe extern "C" fn tsp_is_protected_digits(keys: *const u8, len: usize) -> i32 {
    guard(-1, || Some(guards::is_protected_digits(text(keys, len)?) as i32))
}

// ---------------------------------------------------------------- key codec

/// `table[b]` is the encoder id of ASCII key `b`, or a value outside `i32` when the key is unknown. `domain` is
/// also outside `i32` when absent. Writes at most `cap` ids and returns their count, or -1 for input Swift must
/// decide: a rejected sentence, or keys that are not one scalar each.
#[no_mangle]
pub unsafe extern "C" fn tsp_encode_keys(
    table: *const i64,
    bos: i32,
    eos: i32,
    domain: i64,
    keys: *const u8,
    len: usize,
    enc_len: i64,
    out: *mut i32,
    cap: usize,
) -> i64 {
    guard(NOT_HANDLED, || {
        let keys = text(keys, len).filter(|k| keytok::is_char_per_key(k))?;
        let map: HashMap<char, i32> =
            slice(table, 128)?.iter().enumerate().filter_map(|(b, &id)| Some((b as u8 as char, i32::try_from(id).ok()?))).collect();
        let ids = keytok::encode(&map, bos, eos, i32::try_from(domain).ok(), keys, usize::try_from(enc_len).unwrap_or(0)).ok()?;
        write(&ids, out, cap)
    })
}

/// `ids[i]` is outside `i32` for an unknown key. Writes 3 ids and 3 probabilities. 1 = done, 0 = failed.
#[no_mangle]
pub unsafe extern "C" fn tsp_encode_soft_key(ids: *const i64, probs: *const f32, n: usize, fallback: i32, pad: i32, out_ids: *mut i32, out_probs: *mut f32) -> i32 {
    guard(0, || {
        let c: Vec<_> = slice(ids, n)?.iter().map(|&i| i32::try_from(i).ok()).zip(slice(probs, n)?.iter().copied()).collect();
        let (i, p) = keytok::encode_soft_key(&c, fallback, pad);
        if out_ids.is_null() || out_probs.is_null() {
            return None;
        }
        write(&i, out_ids, 3)?;
        write(&p, out_probs, 3)?;
        Some(1)
    })
}

/// `json`: array of token strings, `null` for special tokens. Null on failure.
#[no_mangle]
pub unsafe extern "C" fn tsp_decoder_new(json: *const u8, len: usize) -> *mut Decoder {
    guard(std::ptr::null_mut(), || {
        let tokens: Vec<Option<String>> = serde_json::from_slice(slice(json, len)?).ok()?;
        Some(Box::into_raw(Box::new(Decoder::new(&tokens))))
    })
}

#[no_mangle]
pub unsafe extern "C" fn tsp_decoder_decode(d: *const Decoder, ids: *const i64, n: usize, out_len: *mut usize) -> *mut u8 {
    guard(std::ptr::null_mut(), || bytes(d.as_ref()?.decode(slice(ids, n)?), out_len))
}

#[no_mangle]
pub unsafe extern "C" fn tsp_decoder_free(d: *mut Decoder) {
    if !d.is_null() {
        drop(Box::from_raw(d));
    }
}

/// `json`: `{"vocab": {token: id}, "merges": [[left, right], …]}`. Null on failure.
#[no_mangle]
pub unsafe extern "C" fn tsp_bpe_new(json: *const u8, len: usize) -> *mut BpeEncoder {
    guard(std::ptr::null_mut(), || {
        let mut v: Value = serde_json::from_slice(slice(json, len)?).ok()?;
        let vocab: HashMap<String, i64> = serde_json::from_value(v["vocab"].take()).ok()?;
        let merges: Vec<(String, String)> = serde_json::from_value(v["merges"].take()).ok()?;
        Some(Box::into_raw(Box::new(BpeEncoder::new(&vocab, &merges))))
    })
}

/// Writes at most `cap` ids and returns their count. -2 = the text has no encoding, -1 = failed.
/// A text never has more ids than UTF-8 bytes.
#[no_mangle]
pub unsafe extern "C" fn tsp_bpe_encode(e: *const BpeEncoder, s: *const u8, len: usize, out: *mut i64, cap: usize) -> i64 {
    guard(NOT_HANDLED, || {
        let Some(ids) = e.as_ref()?.encode(text(s, len)?) else { return Some(-2) };
        write(&ids, out, cap)
    })
}

#[no_mangle]
pub unsafe extern "C" fn tsp_bpe_free(e: *mut BpeEncoder) {
    if !e.is_null() {
        drop(Box::from_raw(e));
    }
}

/// The pieces as a JSON array of strings. For parity tests.
#[no_mangle]
pub unsafe extern "C" fn tsp_pretokenize(s: *const u8, len: usize, out_len: *mut usize) -> *mut u8 {
    guard(std::ptr::null_mut(), || bytes(serde_json::to_vec(&pretokenize(text(s, len)?)).ok()?, out_len))
}

// ---------------------------------------------------------------- candidate scoring

/// Writes at most `k` ids and log-probabilities, best first, and returns their count; -1 = failed.
#[no_mangle]
pub unsafe extern "C" fn tsp_topk(logits: *const f32, n: usize, k: usize, out_ids: *mut i64, out_lps: *mut f64) -> i64 {
    guard(NOT_HANDLED, || {
        let (ids, lps): (Vec<i64>, Vec<f64>) = topk_logprob(slice(logits, n)?, k).into_iter().map(|(id, lp)| (id as i64, lp)).unzip();
        if !ids.is_empty() && (out_ids.is_null() || out_lps.is_null()) {
            return None;
        }
        write(&ids, out_ids, k)?;
        write(&lps, out_lps, k)
    })
}

#[no_mangle]
pub unsafe extern "C" fn tsp_argmax(logits: *const f32, n: usize) -> i64 {
    guard(NOT_HANDLED, || Some(argmax_masked(slice(logits, n)?) as i64))
}

/// Runs the real Beam loop over a fixed table: `logits[position][last token][next token]`. For parity tests: it
/// covers ranking, ties, length penalty and early stopping without a network.
/// Returns JSON `[[ids, score bits], …]`; the bits are a decimal string, because JSON has no infinity.
/// Null on failure, including a `beam` whose double does not fit in `usize`.
#[no_mangle]
pub unsafe extern "C" fn tsp_beam_table(logits: *const f32, steps: usize, vocab: usize, beam: usize, alpha: f64, out_len: *mut usize) -> *mut u8 {
    guard(std::ptr::null_mut(), || {
        let candidates = beam.checked_mul(2)?;
        let table = slice(logits, steps.checked_mul(vocab)?.checked_mul(vocab)?)?;
        let beams = beam_search::<()>(beam, alpha, steps, |active, pos| {
            let row = |t: u32| table.get((pos * vocab + t as usize) * vocab..).and_then(|r| r.get(..vocab)).unwrap_or(&[]);
            Ok(active.iter().map(|h| topk_logprob(row(h.last_token()), candidates)).collect())
        })
        .ok()?;
        let v: Vec<Value> = beams.iter().map(|(ids, s)| json!([ids, s.to_bits().to_string()])).collect();
        bytes(serde_json::to_vec(&v).ok()?, out_len)
    })
}

// ---------------------------------------------------------------- evaluation text scoring

#[no_mangle]
pub unsafe extern "C" fn tsp_loose_compact(s: *const u8, len: usize, out_len: *mut usize) -> *mut u8 {
    guard(std::ptr::null_mut(), || bytes(scoring::loose_compact(text(s, len)?), out_len))
}

#[no_mangle]
pub unsafe extern "C" fn tsp_strict_normalize(nfc: *const u8, len: usize, case_sensitive: bool, out_len: *mut usize) -> *mut u8 {
    guard(std::ptr::null_mut(), || bytes(scoring::strict_normalize(text(nfc, len)?, case_sensitive), out_len))
}

/// `json`: array of NFC English segment texts. Returns `intact << 32 | total`, or -1.
#[no_mangle]
pub unsafe extern "C" fn tsp_count_english(json: *const u8, json_len: usize, got_nfc: *const u8, len: usize, case_sensitive: bool) -> i64 {
    guard(NOT_HANDLED, || {
        let english: Vec<String> = serde_json::from_slice(slice(json, json_len)?).ok()?;
        let refs: Vec<&str> = english.iter().map(String::as_str).collect();
        let (intact, total) = scoring::count_english_intact(&refs, text(got_nfc, len)?, case_sensitive);
        Some((intact as i64) << 32 | total as i64)
    })
}

/// `json`: `[[text, lang, keys], …]`. Returns `{"direct": keys, "pieces": [["model" | "verbatim", text], …]}`.
#[no_mangle]
pub unsafe extern "C" fn tsp_clauses(json: *const u8, len: usize, out_len: *mut usize) -> *mut u8 {
    guard(std::ptr::null_mut(), || {
        let rows: Vec<(String, String, String)> = serde_json::from_slice(slice(json, len)?).ok()?;
        let segments: Vec<_> = rows.into_iter().map(|(text, lang, keys)| scoring::Segment { text, lang, keys }).collect();
        let pieces: Vec<Value> = scoring::clause_pieces(&segments)
            .iter()
            .map(|p| match p {
                scoring::Piece::Model(k) => json!(["model", k]),
                scoring::Piece::Verbatim(t) => json!(["verbatim", t]),
            })
            .collect();
        bytes(serde_json::to_vec(&json!({"direct": scoring::direct_keys(&segments), "pieces": pieces})).ok()?, out_len)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr::{null, null_mut};

    const BAD: &[u8] = &[0xE4, 0xBD];

    unsafe fn take(p: *mut u8, n: usize) -> Vec<u8> {
        assert!(!p.is_null());
        let v = std::slice::from_raw_parts(p, n).to_vec();
        tsp_bytes_free(p, n);
        v
    }

    fn table() -> [i64; 128] {
        let mut t = [i64::MIN; 128];
        t[b'a' as usize] = 5;
        t
    }

    unsafe fn decoder() -> *mut Decoder {
        let json = br#"["a"]"#;
        tsp_decoder_new(json.as_ptr(), json.len())
    }

    unsafe fn encoder() -> *mut BpeEncoder {
        let json = br#"{"vocab": {"a": 0}, "merges": []}"#;
        tsp_bpe_new(json.as_ptr(), json.len())
    }

    #[test]
    fn null_input_with_a_length_fails() {
        unsafe {
            let mut n = 99;
            let (mut ids, mut lps) = ([0i64; 4], [0f64; 4]);
            let (mut ids32, mut probs) = ([0i32; 4], [0f32; 4]);
            assert_eq!(tsp_is_protected_digits(null(), 1), -1);
            assert_eq!(tsp_encode_keys(null(), 1, 2, i64::MIN, b"a".as_ptr(), 1, 9, ids32.as_mut_ptr(), 4), -1);
            assert_eq!(tsp_encode_keys(table().as_ptr(), 1, 2, i64::MIN, null(), 1, 9, ids32.as_mut_ptr(), 4), -1);
            assert_eq!(tsp_encode_soft_key(null(), probs.as_ptr(), 1, 9, 0, ids32.as_mut_ptr(), probs.as_mut_ptr()), 0);
            assert_eq!(tsp_encode_soft_key(ids.as_ptr(), null(), 1, 9, 0, ids32.as_mut_ptr(), probs.as_mut_ptr()), 0);
            assert!(tsp_decoder_new(null(), 1).is_null());
            assert!(tsp_bpe_new(null(), 1).is_null());
            assert!(tsp_decoder_decode(null(), ids.as_ptr(), 1, &mut n).is_null());
            assert_eq!(tsp_bpe_encode(null(), b"a".as_ptr(), 1, ids.as_mut_ptr(), 4), -1);
            let (d, e) = (decoder(), encoder());
            assert!(tsp_decoder_decode(d, null(), 1, &mut n).is_null());
            assert_eq!(tsp_bpe_encode(e, null(), 1, ids.as_mut_ptr(), 4), -1);
            tsp_decoder_free(d);
            tsp_bpe_free(e);
            assert!(tsp_pretokenize(null(), 1, &mut n).is_null());
            assert_eq!(tsp_topk(null(), 4, 4, ids.as_mut_ptr(), lps.as_mut_ptr()), -1);
            assert_eq!(tsp_argmax(null(), 4), -1);
            assert!(tsp_beam_table(null(), 1, 6, 2, 0.0, &mut n).is_null());
            assert!(tsp_loose_compact(null(), 1, &mut n).is_null());
            assert!(tsp_strict_normalize(null(), 1, true, &mut n).is_null());
            assert_eq!(tsp_count_english(null(), 1, b"a".as_ptr(), 1, true), -1);
            assert_eq!(tsp_count_english(b"[]".as_ptr(), 2, null(), 1, true), -1);
            assert!(tsp_clauses(null(), 1, &mut n).is_null());
            assert_eq!(n, 99); // a failure writes no length
        }
    }

    #[test]
    fn null_input_of_length_zero_is_empty() {
        unsafe {
            let mut n = 99;
            assert_eq!(tsp_is_protected_digits(null(), 0), 0);
            assert_eq!(take(tsp_loose_compact(null(), 0, &mut n), n), b"");
            assert_eq!(take(tsp_pretokenize(null(), 0, &mut n), n), b"[]");
            assert_eq!(tsp_argmax(null(), 0), 2); // the end-of-sentence id
            assert_eq!(tsp_topk(null(), 0, 4, null_mut(), null_mut()), 0);
            let d = decoder();
            assert_eq!(take(tsp_decoder_decode(d, null(), 0, &mut n), n), b"");
            tsp_decoder_free(d);
            tsp_bytes_free(null_mut(), 0);
            tsp_decoder_free(null_mut());
            tsp_bpe_free(null_mut());
        }
    }

    #[test]
    fn null_output_fails() {
        unsafe {
            let logits = [0f32; 36];
            let (mut ids, mut lps) = ([7i64; 4], [7f64; 4]);
            let (mut ids32, mut probs) = ([7i32; 3], [7f32; 3]);
            assert_eq!(tsp_encode_keys(table().as_ptr(), 1, 2, i64::MIN, b"a".as_ptr(), 1, 9, null_mut(), 4), -1);
            assert_eq!(tsp_encode_soft_key([5i64].as_ptr(), [1f32].as_ptr(), 1, 9, 0, null_mut(), probs.as_mut_ptr()), 0);
            assert_eq!(tsp_encode_soft_key([5i64].as_ptr(), [1f32].as_ptr(), 1, 9, 0, ids32.as_mut_ptr(), null_mut()), 0);
            assert_eq!(tsp_topk(logits.as_ptr(), 6, 4, null_mut(), lps.as_mut_ptr()), -1);
            assert_eq!(tsp_topk(logits.as_ptr(), 6, 4, ids.as_mut_ptr(), null_mut()), -1);
            assert_eq!((ids, lps, ids32, probs), ([7; 4], [7.0; 4], [7; 3], [7.0; 3])); // the other buffer is untouched
            let (d, e) = (decoder(), encoder());
            assert!(tsp_decoder_decode(d, [0i64].as_ptr(), 1, null_mut()).is_null());
            assert_eq!(tsp_bpe_encode(e, b"a".as_ptr(), 1, null_mut(), 4), -1);
            tsp_decoder_free(d);
            tsp_bpe_free(e);
            assert!(tsp_pretokenize(b"a".as_ptr(), 1, null_mut()).is_null());
            assert!(tsp_beam_table(logits.as_ptr(), 1, 6, 2, 0.0, null_mut()).is_null());
            assert!(tsp_loose_compact(b"a".as_ptr(), 1, null_mut()).is_null());
            assert!(tsp_strict_normalize(b"a".as_ptr(), 1, true, null_mut()).is_null());
            assert!(tsp_clauses(b"[]".as_ptr(), 2, null_mut()).is_null());
        }
    }

    #[test]
    fn small_capacity_fails_and_writes_nothing() {
        unsafe {
            let mut out = [7i32; 3];
            let mut encode = |cap| (tsp_encode_keys(table().as_ptr(), 1, 2, i64::MIN, b"a".as_ptr(), 1, 9, out.as_mut_ptr(), cap), out);
            assert_eq!(encode(0), (-1, [7; 3]));
            assert_eq!(encode(2), (-1, [7; 3]));
            assert_eq!(encode(3), (3, [1, 5, 2]));
            let e = encoder();
            let mut ids = [7i64; 2];
            assert_eq!(tsp_bpe_encode(e, b"aa".as_ptr(), 2, ids.as_mut_ptr(), 1), -1);
            assert_eq!(ids, [7; 2]);
            assert_eq!(tsp_bpe_encode(e, b"aa".as_ptr(), 2, ids.as_mut_ptr(), 2), 2);
            assert_eq!(ids, [0; 2]);
            assert_eq!(tsp_bpe_encode(e, b"b".as_ptr(), 1, ids.as_mut_ptr(), 2), -2);
            tsp_bpe_free(e);
        }
    }

    #[test]
    fn invalid_utf8_fails() {
        unsafe {
            let (p, len, mut n) = (BAD.as_ptr(), BAD.len(), 0);
            let (mut ids32, mut ids) = ([0i32; 8], [0i64; 8]);
            assert_eq!(tsp_is_protected_digits(p, len), -1);
            assert_eq!(tsp_encode_keys(table().as_ptr(), 1, 2, i64::MIN, p, len, 9, ids32.as_mut_ptr(), 8), -1);
            assert!(tsp_decoder_new(p, len).is_null());
            assert!(tsp_bpe_new(p, len).is_null());
            let e = encoder();
            assert_eq!(tsp_bpe_encode(e, p, len, ids.as_mut_ptr(), 8), -1);
            tsp_bpe_free(e);
            assert!(tsp_pretokenize(p, len, &mut n).is_null());
            assert!(tsp_loose_compact(p, len, &mut n).is_null());
            assert!(tsp_strict_normalize(p, len, false, &mut n).is_null());
            assert_eq!(tsp_count_english(b"[]".as_ptr(), 2, p, len, true), -1);
            assert!(tsp_clauses(p, len, &mut n).is_null());
        }
    }

    #[test]
    fn oversized_beam_and_table_fail() {
        unsafe {
            let logits = [0f32; 36];
            let mut n = 99;
            for beam in [1 << 63, usize::MAX] {
                assert!(tsp_beam_table(logits.as_ptr(), 1, 6, beam, 0.0, &mut n).is_null());
            }
            assert!(tsp_beam_table(logits.as_ptr(), usize::MAX, 6, 2, 0.0, &mut n).is_null());
            assert!(tsp_beam_table(logits.as_ptr(), 1 << 62, 1, 2, 0.0, &mut n).is_null()); // more bytes than an address space
            assert_eq!(n, 99);
            for beam in [1, 4, usize::MAX / 2] {
                let rows: Vec<Value> = serde_json::from_slice(&take(tsp_beam_table(logits.as_ptr(), 1, 6, beam, 0.0, &mut n), n)).unwrap();
                assert!(!rows.is_empty(), "beam {beam}");
            }
        }
    }
}
