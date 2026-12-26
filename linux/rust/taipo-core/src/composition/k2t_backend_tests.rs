//! `K2tInferenceBackend` over a synthetic TPK1 pack: real `k2t` forward passes, no trained weights.

use std::cell::Cell;
use std::sync::atomic::AtomicUsize;
use std::sync::mpsc;

use serde_json::{json, Map, Value};

use super::*;
use crate::composition::{
    CompositionCore, DisplayState, Driver, Effect, Hint, InputEvent, Lexicon, NoMemory, Purpose, Settings, Touch,
};

/// Width of the synthetic model: slots 0..16 hold the key id, slots 16.. the position.
const D: usize = 64;
const POS: usize = 16;
const VOCAB: usize = 10;
const KEYS: [char; 5] = ['j', 'i', '3', 'c', 'l']; // ids 5..=9
const DRAFT: &str = "ji3cl3";

/// A `rows` × `D` matrix that is zero except for the given cells.
fn mat(rows: usize, cells: impl IntoIterator<Item = (usize, usize, f32)>) -> Vec<f32> {
    let mut m = vec![0f32; rows * D];
    for (r, c, v) in cells {
        m[r * D + c] = v;
    }
    m
}

/// One decoder layer whose cross attention at output step n reads key n; `lm_head` maps that key to tokens:
/// `i` → 我 (then 握), `l` → 好 (then 號), the other keys → an empty token, the end of the keys → EOS.
fn pack(wo: &str) -> Vec<u8> {
    let (mut tensors, mut data) = (Map::new(), Vec::<u8>::new());
    let mut add = |name: &str, dtype: &str, shape: &[usize], bytes: &[u8]| {
        data.resize(data.len().next_multiple_of(64), 0);
        tensors.insert(name.into(), json!({"dtype": dtype, "shape": shape, "offset": data.len(), "nbytes": bytes.len()}));
        data.extend(bytes);
    };
    let bytes = |v: &[f32]| v.iter().flat_map(|x| x.to_le_bytes()).collect::<Vec<u8>>();
    let ids = |v: f32| (0..POS).map(move |i| (i, i, v));
    let places = |shift: usize, v: f32| (0..D - POS - shift).map(move |p| (p, POS + p + shift, v));
    for (name, rows, m) in [
        ("enc.key_emb", POS, mat(POS, ids(1.0))),
        ("enc.conv1.w", D, mat(D, [])),
        ("enc.conv2.w", D, mat(D, [])),
        ("enc.pe", 160, mat(160, places(0, 8.0))),
        ("enc.ck0", D, mat(D, (POS..D).map(|i| (i, i, 1.0)))),
        ("enc.cv0", D, mat(D, ids(1.0))),
        ("dec.token_emb", VOCAB, mat(VOCAB, [])),
        ("dec.pe", 96, mat(96, places(1, 8.0))), // step 0 reads encoder position 1, the key after <bos>
        ("dec.0.q", D, mat(D, [])),
        ("dec.0.k", D, mat(D, [])),
        ("dec.0.v", D, mat(D, [])),
        ("dec.0.o", D, mat(D, [])),
        ("dec.0.cq", D, mat(D, (POS..D).map(|i| (i, i, 4.0)))),
        ("dec.0.co", D, mat(D, ids(1.0))),
        ("dec.0.f1", D, mat(D, [])),
        ("dec.0.f2", D, mat(D, [])),
        (
            "dec.lm_head",
            VOCAB,
            mat(VOCAB, [(2, 2, 3.0), (5, 5, 3.0), (5, 7, 3.0), (5, 8, 3.0), (6, 6, 3.0), (7, 6, 2.8), (8, 9, 3.0), (9, 9, 2.9)]),
        ),
    ] {
        add(name, "f32", &[rows, D], &bytes(&m));
    }
    for name in ["enc.conv1.b", "enc.conv2.b"] {
        add(name, "f32", &[D], &bytes(&[0.0; D]));
    }
    for name in ["enc.final_norm", "dec.final_norm", "dec.0.norm1", "dec.0.norm2", "dec.0.norm3"] {
        add(name, "f32", &[D], &bytes(&[1.0; D]));
    }
    let (mut text, mut offsets) = (String::new(), 0u32.to_le_bytes().to_vec());
    for piece in ["", "", "", "", "", "", wo, "握", "好", "號"] {
        text.push_str(piece);
        offsets.extend((text.len() as u32).to_le_bytes());
    }
    add("vocab.offsets", "u32", &[VOCAB + 1], &offsets);
    add("vocab.bytes", "u8", &[text.len()], text.as_bytes());
    let char_to_id: Map<String, Value> = KEYS.iter().zip(5..).map(|(c, id)| (c.to_string(), json!(id))).collect();
    let mut head = serde_json::to_vec(&json!({
        "quant": "f32",
        "dims": {"d": D, "heads": 1, "head_dim": D, "enc_layers": 0, "dec_layers": 1, "vocab": VOCAB},
        "keytok": {"char_to_id": char_to_id, "special_ids": {"bos": 1, "eos": 2}},
        "tensors": tensors,
    }))
    .unwrap();
    head.resize((8 + head.len()).next_multiple_of(64) - 8, b' ');
    [b"TPK1".as_slice(), &(head.len() as u32).to_le_bytes(), &head, &data].concat()
}

fn open_bytes(bytes: &[u8]) -> io::Result<K2tInferenceBackend> {
    static N: AtomicUsize = AtomicUsize::new(0);
    let name = format!("taipo-k2t-backend-{}-{}.tpk", std::process::id(), N.fetch_add(1, Ordering::Relaxed));
    let path = std::env::temp_dir().join(name);
    std::fs::write(&path, bytes).unwrap();
    let backend = K2tInferenceBackend::open(&path, 1, "none");
    let _ = std::fs::remove_file(&path); // best effort: Windows keeps a mapped file
    backend
}

pub(crate) fn backend() -> K2tInferenceBackend {
    open_bytes(&pack("我")).expect("the synthetic pack is valid")
}

fn request(id: u64, keys: &str, beam: u8) -> DecodeRequest {
    let touches = vec![None; keys.chars().count()];
    DecodeRequest { id, purpose: Purpose::Pause, keys: keys.into(), forced_prefix: None, beam, hints: Vec::new(), touches }
}

fn rows(texts: &[&str]) -> Result<Vec<ReplyRow>, DecodeError> {
    Ok(texts.iter().map(|t| ReplyRow::plain(*t)).collect())
}

fn driver(segment_prefix: bool) -> Driver<K2tInferenceBackend> {
    let lex = Lexicon::parse_zh("ji3\t我\t900\nji3\t握\t100\ncl3\t好\t900\ncl3\t號\t100\n");
    let settings = Settings { segment_prefix, learning: false };
    Driver::new(CompositionCore::new(settings, Arc::new(lex), Box::new(NoMemory)), backend(), None)
}

fn typ(d: &mut Driver<K2tInferenceBackend>, keys: &str) -> Vec<Effect> {
    keys.chars().flat_map(|ch| d.handle(InputEvent::Key { ch, touch: None }).effects).collect()
}

fn texts(d: &DisplayState) -> Vec<&str> {
    d.candidates.iter().map(|c| c.text.as_str()).collect()
}

#[test]
fn rows_are_the_engine_rows_best_first() {
    let b = backend();
    assert_eq!(b.decode(&request(1, DRAFT, 4)), rows(&["我好", "我號", "握好", "握號"]));
    assert_eq!(b.decode(&request(2, "cl3ji3", 2)), rows(&["好我", "號我"]), "the answer follows the keys");
    assert_eq!(b.decode(&request(3, DRAFT, 1)), rows(&["我好"]), "CommitWait: greedy");
}

/// Keys → request → `k2t` → grains and rows → send, for `Pause` and for `CommitWait`.
#[test]
fn composition_core_types_decodes_and_sends() {
    let mut d = driver(false);
    typ(&mut d, DRAFT);
    let s = d.handle(InputEvent::Pause);
    assert_eq!(s.display.preedit, "我好");
    assert_eq!(texts(&s.display)[..4], ["我好", "我號", "握好", "握號"]);
    assert!(d.handle(InputEvent::Confirm).effects.contains(&Effect::Commit("我好".into())));

    typ(&mut d, DRAFT);
    let s = d.handle(InputEvent::Confirm);
    let token = s.display.send_wait.expect("the CommitWait answer is ready to send").token;
    assert_eq!(d.handle(InputEvent::SendPicked { token }).effects, vec![Effect::Commit("我好".into())]);
}

#[test]
fn unsupported_and_invalid_requests_are_errors() {
    let b = backend();
    let ok = request(1, DRAFT, 4);
    let touch = |key_probs| vec![Some(Touch { x: 1.0, y: 2.0, key_probs }); 6];
    let refused = |r: DecodeRequest, why: &str| assert_eq!(b.decode(&r), Err(failed(why)));
    for prefix in ["我", ""] {
        refused(DecodeRequest { forced_prefix: Some(prefix.into()), ..ok.clone() }, "k2t does not support forced_prefix");
    }
    refused(DecodeRequest { touches: touch(vec![('j', 0.6), ('i', 0.4)]), ..ok.clone() }, "k2t does not support touch key_probs");
    let hints = vec![Hint { keys: "ji3".into(), text: "握".into() }];
    refused(DecodeRequest { hints, ..ok.clone() }, "k2t does not support hints");
    refused(request(1, DRAFT, 0), "beam out of range");
    refused(request(1, DRAFT, 33), "beam out of range");
    refused(request(1, "jㄅ", 4), "unsupportedKey");
    refused(request(1, &"j".repeat(159), 4), "tooManyKeys(159)");

    assert!(b.decode(&request(1, &"j".repeat(158), 4)).is_ok(), "the longest input the encoder takes");
    assert_eq!(b.decode(&request(1, DRAFT, 32)).unwrap()[0].text, "我好");
    assert_eq!(b.decode(&request(1, "", 4)), rows(&[]));
    assert_eq!(b.decode(&DecodeRequest { touches: touch(Vec::new()), ..ok }).unwrap()[0].text, "我好");
}

/// A refused `Lock` keeps the draft and the lock; the next `Pause` asks again without a prefix and gets an answer.
#[test]
fn a_refused_prefix_falls_back_to_a_plain_decode() {
    let mut d = driver(true);
    typ(&mut d, DRAFT);
    let revision = d.handle(InputEvent::Pause).display.revision;
    let s = d.handle(InputEvent::TapSegment { revision, text: "我".into() });
    assert!(s.effects.iter().any(|f| matches!(f, Effect::Decode(r) if r.forced_prefix.as_deref() == Some("我"))));
    assert_eq!(d.log.last().unwrap().event, "DecodeFailed");
    assert_eq!((s.display.preedit.as_str(), s.display.locked), ("我好", 1));

    let s = d.handle(InputEvent::Pause);
    assert!(s.effects.iter().any(|f| matches!(f, Effect::Decode(r) if r.forced_prefix.is_none())));
    assert_eq!(d.log.last().unwrap().event, "DecodeReply");
    assert_eq!((s.display.preedit.as_str(), s.display.locked), ("我好", 1));
    assert_eq!(texts(&s.display)[..2], ["好", "號"], "tail rows after the lock");
}

/// The stop check runs before the engine, at every output token, and once more on the finished answer.
#[test]
fn a_cancel_at_any_moment_drops_the_answer() {
    let b = backend();
    let run = |stop_at: usize| {
        let polls = Cell::new(0);
        let stop = || {
            polls.set(polls.get() + 1);
            polls.get() == stop_at
        };
        (b.decode_until(&request(1, DRAFT, 4), &stop), polls.get())
    };
    let (answer, polls) = run(usize::MAX);
    assert!(answer.is_ok());
    assert_eq!(polls, 1 + (DRAFT.len() + 1) + 1, "before, one per output token with EOS, after");
    for at in 1..=polls {
        assert_eq!(run(at), (Err(failed(CANCELLED)), at));
    }
}

#[test]
fn cancel_covers_older_ids_of_this_core_only() {
    let b = backend();
    b.cancel(5);
    b.cancel(3); // a late cancel of an older request
    assert_eq!(b.decode(&request(5, DRAFT, 1)), Err(failed(CANCELLED)));
    assert_eq!(b.decode(&request(4, DRAFT, 1)), Err(failed(CANCELLED)));
    assert_eq!(b.decode(&request(6, DRAFT, 1)), rows(&["我好"]));
    let next_core = K2tInferenceBackend::new(b.model.clone());
    assert_eq!(next_core.decode(&request(1, DRAFT, 1)), rows(&["我好"]), "ids start again in a new core");
}

/// The adapter shape of a background decoder: one clone decodes on a worker thread, the input thread cancels.
#[test]
fn decodes_on_a_worker_thread_and_drops_a_cancelled_request() {
    let mut d = driver(false);
    let worker = d.backend.clone();
    let (to_worker, jobs) = mpsc::channel::<DecodeRequest>();
    let (done, answers) = mpsc::channel();
    let thread = std::thread::spawn(move || {
        for r in jobs {
            done.send(match worker.decode(&r) {
                Ok(rows) => InputEvent::DecodeReply { id: r.id, rows },
                Err(_) => InputEvent::DecodeFailed { id: r.id },
            })
            .unwrap();
        }
    });
    typ(&mut d, "ji3");
    d.hold = true;
    d.handle(InputEvent::Pause);
    let old = d.held.take().unwrap();
    for f in typ(&mut d, "cl3") {
        if let Effect::CancelDecode { id } = f {
            d.backend.cancel(id);
        }
    }
    d.hold = true;
    d.handle(InputEvent::Pause);
    let new = d.held.take().unwrap();
    to_worker.send(old.clone()).unwrap();
    to_worker.send(new).unwrap();
    drop(to_worker);
    let late = answers.recv().unwrap();
    assert_eq!(late, InputEvent::DecodeFailed { id: old.id });
    assert_eq!(d.handle(late).display.preedit, DRAFT);
    assert_eq!(d.handle(answers.recv().unwrap()).display.preedit, "我好");
    thread.join().unwrap();
}

#[test]
fn engine_failures_do_not_escape() {
    assert!(K2tInferenceBackend::open(Path::new("no-such-dir/none.tpk"), 1, "none").is_err());
    assert!(open_bytes(b"TPK1 damaged").is_err());

    let b = backend();
    let polls = Cell::new(0);
    let stop = || {
        polls.set(polls.get() + 1);
        assert!(polls.get() < 3, "synthetic panic inside the engine");
        false
    };
    assert_eq!(b.decode_until(&request(1, DRAFT, 4), &stop), Err(failed("k2t panicked")));
    assert_eq!(b.decode(&request(2, DRAFT, 1)), rows(&["我好"]), "the model still answers");

    // Two 200-scalar pieces fit in a row (512); three do not.
    let long = open_bytes(&pack(&"字".repeat(200))).unwrap();
    assert_eq!(long.decode(&request(1, "ii", 1)).unwrap()[0].text.chars().count(), 400);
    assert_eq!(long.decode(&request(1, "iii", 1)), Err(failed("row too long")));
}
