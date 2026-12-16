//! Malformed TPK1 packs (audit 7817da1 P1-2): every damaged or hostile pack must give a clean Err
//! from Pack::open / Model::open. No panic, no unaligned typed slice, no out-of-range read.

use serde_json::{json, Map, Value};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use taipo_core::k2t::pack::Pack;
use taipo_core::k2t::Model;

const D: usize = 32;

struct Builder {
    tensors: Map<String, Value>,
    data: Vec<u8>,
}

impl Builder {
    fn new() -> Builder {
        Builder { tensors: Map::new(), data: Vec::new() }
    }
    fn add(&mut self, name: &str, dtype: &str, shape: &[usize], bytes: Vec<u8>) {
        while self.data.len() % 64 != 0 {
            self.data.push(0);
        }
        let off = self.data.len();
        self.tensors.insert(name.into(), json!({"dtype": dtype, "shape": shape, "offset": off, "nbytes": bytes.len()}));
        self.data.extend(bytes);
    }
    fn f32(&mut self, name: &str, shape: &[usize]) {
        let n: usize = shape.iter().product();
        let v: Vec<u8> = (0..n).flat_map(|i| ((i % 7) as f32 * 0.01).to_le_bytes()).collect();
        self.add(name, "f32", shape, v);
    }
    fn bytes(&self, meta: Value) -> Vec<u8> {
        let mut m = meta;
        m["tensors"] = Value::Object(self.tensors.clone());
        let h = serde_json::to_vec(&m).unwrap();
        let mut out = b"TPK1".to_vec();
        out.extend((h.len() as u32).to_le_bytes());
        out.extend(&h);
        while out.len() % 64 != 0 {
            out.push(b' ');
        }
        out.extend(&self.data);
        out
    }
}

/// A tiny but complete model pack: d=32, one head, no layers, `vocab` tokens.
fn model(vocab: usize, special: Value) -> Vec<u8> {
    model_dims(vocab, special, json!({}))
}

fn model_dims(vocab: usize, special: Value, patch: Value) -> Vec<u8> {
    let mut b = Builder::new();
    b.f32("enc.key_emb", &[8, D]);
    b.f32("enc.conv1.w", &[D, D]);
    b.f32("enc.conv1.b", &[D]);
    b.f32("enc.conv2.w", &[D, D]);
    b.f32("enc.conv2.b", &[D]);
    b.f32("enc.pe", &[160, D]);
    b.f32("enc.final_norm", &[D]);
    b.f32("dec.token_emb", &[vocab, D]);
    b.f32("dec.pe", &[96, D]);
    b.f32("dec.final_norm", &[D]);
    b.f32("dec.lm_head", &[vocab, D]);
    let offs: Vec<u8> = (0..=vocab as u32).flat_map(|i| i.to_le_bytes()).collect();
    b.add("vocab.offsets", "u32", &[vocab + 1], offs);
    b.add("vocab.bytes", "u8", &[vocab], vec![b'a'; vocab]);
    let mut dims = json!({"d": D, "heads": 1, "head_dim": D, "enc_layers": 0, "dec_layers": 0, "vocab": vocab});
    for (k, v) in patch.as_object().unwrap() {
        dims[k] = v.clone();
    }
    b.bytes(json!({
        "quant": "f32",
        "dims": dims,
        "keytok": {"char_to_id": {"a": 5, "b": 6}, "special_ids": special},
    }))
}

fn specials() -> Value {
    json!({"bos": 1, "eos": 2, "mac": 3, "ios": 4})
}

fn write(dir: &Path, name: &str, b: &[u8]) -> PathBuf {
    let p = dir.join(name);
    std::fs::write(&p, b).unwrap();
    p
}

fn dir() -> PathBuf {
    let d = std::env::temp_dir().join(format!("taipo-pack-{}", std::process::id()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

/// Err, and no panic on the way.
fn rejects(p: &Path) -> String {
    match catch_unwind(AssertUnwindSafe(|| Model::open(p, 1, "mac"))) {
        Ok(Ok(_)) => panic!("{} was accepted", p.display()),
        Ok(Err(e)) => e.to_string(),
        Err(_) => panic!("{} panicked instead of returning Err", p.display()),
    }
}

/// Patch one tensor's metadata in an otherwise valid pack.
fn with_tensor(vocab: usize, name: &str, f: impl Fn(&mut Value)) -> Vec<u8> {
    let raw = model(vocab, specials());
    let hl = u32::from_le_bytes(raw[4..8].try_into().unwrap()) as usize;
    let mut meta: Value = serde_json::from_slice(&raw[8..8 + hl]).unwrap();
    let data_start = (8 + hl + 63) / 64 * 64;
    f(&mut meta["tensors"][name]);
    let h = serde_json::to_vec(&meta).unwrap();
    let mut out = b"TPK1".to_vec();
    out.extend((h.len() as u32).to_le_bytes());
    out.extend(&h);
    while out.len() % 64 != 0 {
        out.push(b' ');
    }
    // Keep the data section byte-identical; offsets are relative to the data start.
    out.extend(&raw[data_start..]);
    out
}

#[test]
fn tiny_valid_pack_opens() {
    let d = dir();
    let p = write(&d, "ok.tpk", &model(8, specials()));
    Model::open(&p, 1, "mac").expect("the reference tiny pack is valid");
}

#[test]
fn unaligned_offset_is_rejected() {
    let d = dir();
    let b = with_tensor(8, "enc.final_norm", |t| t["offset"] = json!(t["offset"].as_u64().unwrap() + 1));
    let e = rejects(&write(&d, "unaligned.tpk", &b));
    assert!(e.contains("align") || e.contains("range"), "{e}");
    // The same on a 256-byte pack read with Pack::open + f32s.
    let mut b = Builder::new();
    b.add("x", "f32", &[4], vec![0; 20]);
    let mut raw = b.bytes(json!({}));
    raw.resize(256, 0);
    let s = String::from_utf8_lossy(&raw).replace("\"offset\":0", "\"offset\":1");
    let p = write(&d, "unaligned256.tpk", s.as_bytes());
    let r = catch_unwind(AssertUnwindSafe(|| Pack::open(&p).and_then(|pk| pk.f32s("x").map(|v| v.len()))));
    assert!(matches!(r, Ok(Err(_))), "offset 1 f32 must be Err: {r:?}");
}

#[test]
fn huge_offset_and_sizes_are_rejected() {
    let d = dir();
    for (k, v) in [("offset", json!(u64::MAX)), ("nbytes", json!(u64::MAX)), ("offset", json!(u64::MAX - 63))] {
        let b = with_tensor(8, "enc.pe", |t| t[k] = v.clone());
        rejects(&write(&d, "huge.tpk", &b));
    }
    let b = with_tensor(8, "dec.token_emb", |t| t["shape"] = json!([u64::MAX, 2]));
    rejects(&write(&d, "shape.tpk", &b));
    // Header length past the end of a 256-byte file.
    let mut raw = vec![0u8; 256];
    raw[..4].copy_from_slice(b"TPK1");
    raw[4..8].copy_from_slice(&u32::MAX.to_le_bytes());
    rejects(&write(&d, "hl.tpk", &raw));
    // Dimensions whose products overflow usize.
    for patch in [json!({"d": 1u64 << 62, "heads": 4, "head_dim": 1u64 << 60}), json!({"heads": 1u64 << 40, "head_dim": 1u64 << 40}), json!({"d": 0, "heads": 0})] {
        rejects(&write(&d, "dims.tpk", &model_dims(8, specials(), patch)));
    }
}

#[test]
fn vocab_without_decoder_start_id_is_rejected() {
    let d = dir();
    // BOS (decoder start) is id 1 and ids 0..=4 are special: a 1-token vocab cannot decode.
    let e = rejects(&write(&d, "v1.tpk", &model(1, specials())));
    assert!(e.contains("vocab"), "{e}");
    let mut sp = specials();
    sp["eos"] = json!(4000);
    rejects(&write(&d, "eos.tpk", &model(8, sp)));
}

#[test]
fn truncated_pack_is_rejected() {
    let d = dir();
    let full = model(8, specials());
    for n in [0, 7, 8, 100, 256, full.len() / 2, full.len() - 1] {
        rejects(&write(&d, "trunc.tpk", &full[..n]));
    }
}
