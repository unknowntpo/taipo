//! Spec 070: the Rust runner of `contracts/shared-primitives-golden/*.json`. The expectations come from the Swift
//! code (`Tests/TaipoKey2TextTests/SharedPrimitivesGoldenTests.swift` reads and writes the same files).

use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::Path;
use taipo_core::guards::is_protected_digits;
use taipo_core::k2t::beam::{argmax_masked, beam_search, topk_logprob};
use taipo_core::k2t::bytelevel::{pretokenize, BpeEncoder, Decoder};
use taipo_core::k2t::keytok::{self, KeyError};
use taipo_core::k2t::scoring::{self, Piece, Segment};

fn load(name: &str) -> Value {
    let p = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../contracts/shared-primitives-golden").join(name);
    serde_json::from_str(&std::fs::read_to_string(&p).unwrap_or_else(|e| panic!("{p:?}: {e}"))).unwrap()
}

/// Exact, except that numbers may differ in the last bits: `pow`, `exp` and `log` depend on the math library.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => {
            let (x, y) = (x.as_f64().unwrap(), y.as_f64().unwrap());
            x == y || (x - y).abs() <= 1e-12 * x.abs().max(y.abs()).max(1.0)
        }
        (Value::Array(x), Value::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(p, q)| same(p, q)),
        (Value::Object(x), Value::Object(y)) => x.len() == y.len() && x.iter().all(|(k, v)| y.get(k).is_some_and(|w| same(v, w))),
        _ => a == b,
    }
}

type Runner<'a> = (&'a str, Box<dyn Fn(&Value) -> Value + 'a>);

/// Every array of cases in the file needs a runner.
fn check(root: &Value, runners: &[Runner]) -> usize {
    let sections: Vec<&String> =
        root.as_object().unwrap().iter().filter(|(_, v)| v.as_array().is_some_and(|a| a.first().is_some_and(Value::is_object))).map(|(k, _)| k).collect();
    assert_eq!(sections.len(), runners.len(), "{sections:?}");
    let mut n = 0;
    for (name, run) in runners {
        for (i, c) in root[*name].as_array().unwrap().iter().enumerate() {
            let got = run(c);
            assert!(same(&got, &c["expect"]), "{name}[{i}] got {got} want {}", c["expect"]);
            n += 1;
        }
    }
    n
}

fn s(v: &Value) -> &str {
    v.as_str().unwrap()
}

fn f32s(v: &Value) -> Vec<f32> {
    let one = |v: &Value| match v.as_str() {
        Some("nan") => f32::NAN,
        Some("inf") => f32::INFINITY,
        Some("-inf") => f32::NEG_INFINITY,
        _ => v.as_f64().unwrap() as f32,
    };
    v.as_array().unwrap().iter().map(one).collect()
}

/// JSON has no infinity or NaN.
fn number(v: f64) -> Value {
    if v.is_finite() {
        json!(v)
    } else if v.is_nan() {
        json!("nan")
    } else {
        json!(if v < 0.0 { "-inf" } else { "inf" })
    }
}

fn scored<T: serde::Serialize>(v: Vec<(T, f64)>) -> Value {
    v.into_iter().map(|(x, score)| json!([x, number(score)])).collect()
}

fn strings(v: &Value) -> Vec<&str> {
    v.as_array().unwrap().iter().map(s).collect()
}

#[test]
fn digit_guard() {
    let n = check(&load("digit-guard.json"), &[("protected", Box::new(|c| json!(is_protected_digits(s(&c["keys"])))))]);
    assert!(n > 250, "{n}");
}

#[test]
fn key_codec() {
    let root = load("key-codec.json");
    let chars: HashMap<char, i64> =
        root["char_to_id"].as_object().unwrap().iter().map(|(k, v)| (k.chars().next().unwrap(), v.as_i64().unwrap())).collect();
    let special = |k: &str| root["special_ids"][k].as_i64();
    let (bos, eos, pad) = (special("bos").unwrap(), special("eos").unwrap(), special("pad").unwrap() as i32);
    let tokens: Vec<Option<&str>> = root["tokens"].as_array().unwrap().iter().map(Value::as_str).collect();
    let vocab: HashMap<String, i64> = tokens.iter().enumerate().filter_map(|(i, t)| Some((t.as_ref()?.to_string(), i as i64))).collect();
    let merges: Vec<(String, String)> = root["merges"].as_array().unwrap().iter().map(|m| (s(&m[0]).into(), s(&m[1]).into())).collect();
    let (decoder, bpe) = (Decoder::new(&tokens), BpeEncoder::new(&vocab, &merges));
    let encode = |c: &Value| keytok::encode(&chars, bos, eos, special(s(&c["domain"])), s(&c["keys"]), c["enc_len"].as_u64().unwrap() as usize);
    let n = check(
        &root,
        &[
            (
                "encode_keys",
                Box::new(|c| match encode(c) {
                    Ok(ids) => json!(ids),
                    Err(KeyError::TooMany(n)) => json!(format!("tooManyKeys({n})")),
                    Err(KeyError::Unsupported) => json!("unsupportedKey"),
                }),
            ),
            (
                // Swift counts a combining sequence or CR LF as one key. Rust still rejects all of these, but may
                // name the other error, so the bridge leaves them to Swift.
                "encode_keys_swift_only",
                Box::new(|c| {
                    assert!(!keytok::is_char_per_key(s(&c["keys"])) && encode(c).is_err(), "{c}");
                    c["expect"].clone()
                }),
            ),
            (
                "soft_keys",
                Box::new(|c| {
                    // Swift sanitizes the raw candidates first; that step (`Key2TextSoftKey.init`) is not ported.
                    let cands = &c["expect"]["candidates"];
                    let rows: Vec<(Option<i32>, f32)> = cands
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|r| (chars.get(&s(&r[0]).chars().next().unwrap()).map(|&i| i as i32), r[1].as_f64().unwrap() as f32))
                        .collect();
                    let (ids, probs) = keytok::encode_soft_key(&rows, c["fallback_id"].as_i64().unwrap() as i32, pad);
                    json!({"candidates": cands, "ids": ids, "probs": probs})
                }),
            ),
            ("decode", Box::new(|c| json!(decoder.decode(&c["ids"].as_array().unwrap().iter().map(|v| v.as_i64().unwrap()).collect::<Vec<_>>())))),
            ("pretokenize", Box::new(|c| json!(pretokenize(s(&c["text"]))))),
            ("bpe_encode", Box::new(|c| json!(bpe.encode(s(&c["text"]))))),
        ],
    );
    assert!(n > 500, "{n}");
}

#[test]
fn candidate_scoring() {
    let n = check(
        &load("scoring.json"),
        &[
            (
                "topk",
                Box::new(|c| {
                    let lg = f32s(&c["logits"]);
                    json!({"best": argmax_masked(&lg), "top": scored(topk_logprob(&lg, c["k"].as_u64().unwrap() as usize))})
                }),
            ),
            (
                "beam",
                Box::new(|c| {
                    let num = |k: &str| c[k].as_u64().unwrap() as usize;
                    let (lg, vocab, beam) = (f32s(&c["logits"]), num("vocab"), num("beam"));
                    let got = beam_search::<()>(beam, c["alpha"].as_f64().unwrap(), num("steps"), |active, pos| {
                        Ok(active.iter().map(|h| topk_logprob(&lg[(pos * vocab + h.last_token() as usize) * vocab..][..vocab], beam * 2)).collect())
                    });
                    scored(got.unwrap())
                }),
            ),
            ("loose", Box::new(|c| json!(scoring::loose_compact(s(&c["text"]))))),
            (
                "strict",
                Box::new(|c| {
                    let nfc = s(&c["expect"]["nfc"]);
                    json!({"nfc": nfc, "cased": scoring::strict_normalize(nfc, true), "uncased": scoring::strict_normalize(nfc, false)})
                }),
            ),
            (
                "english",
                Box::new(|c| {
                    let (english, got) = (strings(&c["expect"]["english_nfc"]), s(&c["expect"]["got_nfc"]));
                    let count = |cased| scoring::count_english_intact(&english, got, cased);
                    json!({"english_nfc": english, "got_nfc": got, "cased": count(true), "uncased": count(false)})
                }),
            ),
            (
                "clauses",
                Box::new(|c| {
                    let rows = c["segments"].as_array().unwrap().iter();
                    let segments: Vec<Segment> =
                        rows.map(|r| Segment { text: s(&r[0]).into(), lang: s(&r[1]).into(), keys: s(&r[2]).into() }).collect();
                    let pieces: Vec<_> = scoring::clause_pieces(&segments)
                        .into_iter()
                        .map(|p| match p {
                            Piece::Model(k) => ("model", k),
                            Piece::Verbatim(t) => ("verbatim", t),
                        })
                        .collect();
                    json!({"direct": scoring::direct_keys(&segments), "pieces": pieces})
                }),
            ),
        ],
    );
    assert!(n > 350, "{n}");
}
