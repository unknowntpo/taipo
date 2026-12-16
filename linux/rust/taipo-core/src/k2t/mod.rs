//! Pure-Rust Key2Text v4.2: Transformer encoder + KV-cache step decoder over a TPK1 pack.
//! Decoding semantics are a line-by-line port of `linux/src/taipo_linux/k2t.py` (Greedy, Beam with
//! length penalty, top-k log-prob with ties on the lowest id, output filter and keystroke rerank).
//! No ONNX Runtime, no HF tokenizers.

pub mod kernels;
pub mod pack;
pub mod pool;

use crate::text;
use kernels::{dot_f32, gelu_tanh, has_avx2, matmul, rms_norm, softmax, Act};
use pack::{Mat, Pack};
use pool::Pool;
use std::collections::HashMap;
use std::io;
use std::path::Path;
use std::sync::Mutex;

pub const ENC_LEN: usize = 160;
pub const CACHE_LEN: usize = 96;
pub const LP_ALPHA: f64 = 1.2;
const BOS: u32 = 1;
const EOS: u32 = 2;
const BANNED: [usize; 4] = [0, 1, 3, 4];

#[derive(Debug)]
pub enum Error {
    Cancelled,
    Key(String),
    Io(io::Error),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        match self {
            Error::Cancelled => write!(f, "cancelled"),
            Error::Key(s) => write!(f, "{s}"),
            Error::Io(e) => write!(f, "{e}"),
        }
    }
}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

struct EncLayer {
    n1: Vec<f32>,
    n2: Vec<f32>,
    q: Mat,
    k: Mat,
    v: Mat,
    o: Mat,
    f1: Mat,
    f2: Mat,
}

struct DecLayer {
    n1: Vec<f32>,
    n2: Vec<f32>,
    n3: Vec<f32>,
    q: Mat,
    k: Mat,
    v: Mat,
    o: Mat,
    cq: Mat,
    co: Mat,
    f1: Mat,
    f2: Mat,
}

/// Encoder output: cross K/V per decoder layer, each [L × D].
pub struct Mem {
    pub l: usize,
    pub ck: Vec<Vec<f32>>,
    pub cv: Vec<Vec<f32>>,
}

/// Self-attention cache of one beam lane: per layer, K and V rows appended per step.
#[derive(Clone)]
struct Lane {
    k: Vec<Vec<f32>>,
    v: Vec<Vec<f32>>,
}

pub struct Model {
    _pack: Pack,
    pool: Pool,
    lock: Mutex<()>,
    d: usize,
    h: usize,
    dh: usize,
    pub vocab: usize,
    pub quant: String,
    key_emb: Vec<f32>,
    conv1: Mat,
    conv1_b: Vec<f32>,
    conv2: Mat,
    conv2_b: Vec<f32>,
    enc_pe: Vec<f32>,
    enc: Vec<EncLayer>,
    enc_final: Vec<f32>,
    ck: Vec<Mat>,
    cv: Vec<Mat>,
    tok_emb: Mat,
    dec_pe: Vec<f32>,
    dec: Vec<DecLayer>,
    dec_final: Vec<f32>,
    lm: Mat,
    voc_off: Vec<u32>,
    voc_bytes: Vec<u8>,
    char_to_id: HashMap<char, u32>,
    key_bos: u32,
    key_eos: u32,
    domain: Option<u32>,
}

fn bad(msg: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg.into())
}

impl Model {
    /// `domain`: "mac" (default for the Linux build, as in k2t.py), "ios" or "none".
    pub fn open(path: &Path, threads: usize, domain: &str) -> io::Result<Model> {
        let p = Pack::open(path)?;
        let dims = &p.meta["dims"];
        let g = |k: &str| dims[k].as_u64().map(|v| v as usize).ok_or_else(|| bad(format!("dims.{k}")));
        let (d, h, dh, nel, ndl, vocab) = (g("d")?, g("heads")?, g("head_dim")?, g("enc_layers")?, g("dec_layers")?, g("vocab")?);
        // Dims are checked before any tensor is looked up or any loop runs over them.
        if d == 0 || d % 32 != 0 || h.checked_mul(dh) != Some(d) || nel > 64 || ndl > 64 {
            return Err(bad("pack shape check failed: dims"));
        }
        // The decoder starts at BOS (1), stops at EOS (2) and masks ids 0..=4: all must be real rows.
        let min_vocab = BANNED.iter().copied().chain([BOS as usize, EOS as usize]).max().unwrap() + 2;
        if vocab < min_vocab || vocab > u32::MAX as usize {
            return Err(bad("pack shape check failed: vocab"));
        }
        let f = |n: &str| p.f32s(n).map(|s| s.to_vec());
        let mut enc = Vec::new();
        for l in 0..nel {
            let m = |r: &str| p.mat(&format!("enc.{l}.{r}"));
            enc.push(EncLayer {
                n1: f(&format!("enc.{l}.norm1"))?,
                n2: f(&format!("enc.{l}.norm2"))?,
                q: m("q")?,
                k: m("k")?,
                v: m("v")?,
                o: m("o")?,
                f1: m("f1")?,
                f2: m("f2")?,
            });
        }
        let mut dec = Vec::new();
        for l in 0..ndl {
            let m = |r: &str| p.mat(&format!("dec.{l}.{r}"));
            dec.push(DecLayer {
                n1: f(&format!("dec.{l}.norm1"))?,
                n2: f(&format!("dec.{l}.norm2"))?,
                n3: f(&format!("dec.{l}.norm3"))?,
                q: m("q")?,
                k: m("k")?,
                v: m("v")?,
                o: m("o")?,
                cq: m("cq")?,
                co: m("co")?,
                f1: m("f1")?,
                f2: m("f2")?,
            });
        }
        let kt = &p.meta["keytok"];
        let mut char_to_id = HashMap::new();
        for (k, v) in kt["char_to_id"].as_object().ok_or_else(|| bad("keytok"))? {
            let mut cs = k.chars();
            match (cs.next(), cs.next(), v.as_u64().and_then(|v| u32::try_from(v).ok())) {
                (Some(c), None, Some(id)) => {
                    char_to_id.insert(c, id);
                }
                _ => return Err(bad(format!("keytok: bad entry {k:?}"))),
            }
        }
        let sp = &kt["special_ids"];
        let sid = |k: &str| sp[k].as_u64().and_then(|v| u32::try_from(v).ok());
        let domain = match domain {
            "none" => None,
            other => sid(other),
        };
        let m = Model {
            pool: Pool::new(threads),
            lock: Mutex::new(()),
            d,
            h,
            dh,
            vocab,
            quant: p.meta["quant"].as_str().unwrap_or("").to_string(),
            key_emb: f("enc.key_emb")?,
            conv1: p.mat("enc.conv1.w")?,
            conv1_b: f("enc.conv1.b")?,
            conv2: p.mat("enc.conv2.w")?,
            conv2_b: f("enc.conv2.b")?,
            enc_pe: f("enc.pe")?,
            enc,
            enc_final: f("enc.final_norm")?,
            ck: (0..ndl).map(|i| p.mat(&format!("enc.ck{i}"))).collect::<io::Result<_>>()?,
            cv: (0..ndl).map(|i| p.mat(&format!("enc.cv{i}"))).collect::<io::Result<_>>()?,
            tok_emb: p.mat("dec.token_emb")?,
            dec_pe: f("dec.pe")?,
            dec,
            dec_final: f("dec.final_norm")?,
            lm: p.mat("dec.lm_head")?,
            voc_off: p.u32s("vocab.offsets")?.to_vec(),
            voc_bytes: p.bytes("vocab.bytes")?.to_vec(),
            char_to_id,
            key_bos: sid("bos").unwrap_or(1),
            key_eos: sid("eos").unwrap_or(2),
            domain,
            _pack: p,
        };
        m.validate().map_err(bad)?;
        Ok(m)
    }

    /// Every shape the kernels index, so a damaged pack is rejected at open (raw-key fallback)
    /// instead of crashing the input-method process later.
    fn validate(&self) -> Result<(), String> {
        let (d, v) = (self.d, self.vocab);
        let ok = |c: bool, what: &str| if c { Ok(()) } else { Err(format!("pack shape check failed: {what}")) };
        ok(d > 0 && self.h.checked_mul(self.dh) == Some(d) && d % 32 == 0, "d")?;
        let key_rows = self.key_emb.len() / d;
        ok(self.key_emb.len() % d == 0 && self.char_to_id.values().chain([&self.key_bos, &self.key_eos]).chain(self.domain.iter()).all(|&i| (i as usize) < key_rows), "key_emb")?;
        ok(ENC_LEN.checked_mul(d).is_some_and(|n| self.enc_pe.len() >= n) && CACHE_LEN.checked_mul(d).is_some_and(|n| self.dec_pe.len() >= n), "pe")?;
        ok([BOS as usize, EOS as usize].into_iter().chain(BANNED).all(|i| i < v), "special ids < vocab")?;
        ok(self.conv1.rows == d && self.conv1.cols % d == 0 && self.conv1_b.len() == d, "conv1")?;
        ok(self.conv2.rows == d && self.conv2.cols % d == 0 && self.conv2_b.len() == d, "conv2")?;
        let sq = |m: &Mat| m.rows == d && m.cols == d;
        for l in &self.enc {
            ok(l.n1.len() == d && l.n2.len() == d && [&l.q, &l.k, &l.v, &l.o].iter().all(|m| sq(m)), "enc layer")?;
            ok(l.f1.cols == d && l.f2.rows == d && l.f2.cols == l.f1.rows && l.f1.rows > 0, "enc ffn")?;
        }
        ok(self.ck.len() == self.dec.len() && self.cv.len() == self.dec.len() && self.ck.iter().chain(&self.cv).all(sq), "cross kv")?;
        for l in &self.dec {
            ok([&l.n1, &l.n2, &l.n3].iter().all(|n| n.len() == d), "dec norms")?;
            ok([&l.q, &l.k, &l.v, &l.o, &l.cq, &l.co].iter().all(|m| sq(m)), "dec attn")?;
            ok(l.f1.cols == d && l.f2.rows == d && l.f2.cols == l.f1.rows && l.f1.rows > 0, "dec ffn")?;
        }
        ok(self.enc_final.len() == d && self.dec_final.len() == d, "final norms")?;
        ok(self.tok_emb.rows == v && self.tok_emb.cols == d && self.lm.rows == v && self.lm.cols == d, "vocab")?;
        ok(self.voc_off.len() == v + 1 && self.voc_off.windows(2).all(|w| w[0] <= w[1]) && *self.voc_off.last().unwrap() as usize <= self.voc_bytes.len(), "vocab table")?;
        Ok(())
    }

    pub fn threads(&self) -> usize {
        self.pool.threads()
    }

    pub fn simd(&self) -> &'static str {
        if kernels::has_vnni() {
            "avx2+avx-vnni (int8); avx2 (q4, f32)"
        } else if has_avx2() {
            "avx2"
        } else {
            "scalar"
        }
    }

    // ------------------------------------------------------------ tokenizers
    pub fn encode_keys(&self, keys: &str) -> Result<Vec<u32>, Error> {
        let norm = text::strip_redundant_tone_spaces(keys);
        let prefix = if self.domain.is_some() { 2 } else { 1 };
        let n = norm.chars().count();
        if n > ENC_LEN - prefix - 1 {
            return Err(Error::Key(format!("tooManyKeys({n})")));
        }
        let mut ids = vec![self.key_bos];
        ids.extend(self.domain);
        for c in norm.chars() {
            ids.push(*self.char_to_id.get(&c).ok_or_else(|| Error::Key("unsupportedKey".into()))?);
        }
        ids.push(self.key_eos);
        Ok(ids)
    }

    pub fn decode_text(&self, ids: &[u32]) -> String {
        let mut b = Vec::new();
        for &i in ids {
            let i = i as usize;
            if i < self.vocab {
                b.extend_from_slice(&self.voc_bytes[self.voc_off[i] as usize..self.voc_off[i + 1] as usize]);
            }
        }
        String::from_utf8_lossy(&b).into_owned()
    }

    // ------------------------------------------------------------ network
    fn mm(&self, w: &Mat, act: &mut Act, out: &mut Vec<f32>) {
        out.clear();
        out.resize(act.n * w.rows, 0.0);
        matmul(&self.pool, w, act, out);
    }

    pub fn encode(&self, ids: &[u32]) -> Mem {
        let (d, l) = (self.d, ids.len());
        let scale = (d as f32).sqrt();
        let mut x = vec![0f32; l * d];
        for (t, &id) in ids.iter().enumerate() {
            let e = &self.key_emb[id as usize * d..(id as usize + 1) * d];
            for (o, v) in x[t * d..(t + 1) * d].iter_mut().zip(e) {
                *o = v * scale;
            }
        }
        let mut c1 = Vec::new();
        let col = unfold(&x, l, d, self.conv1.cols / d);
        self.mm(&self.conv1, &mut Act::new(&col, self.conv1.cols), &mut c1);
        add_bias(&mut c1, &self.conv1_b);
        gelu_tanh(&mut c1);
        let col = unfold(&c1, l, d, self.conv2.cols / d);
        let mut c2 = Vec::new();
        self.mm(&self.conv2, &mut Act::new(&col, self.conv2.cols), &mut c2);
        add_bias(&mut c2, &self.conv2_b);
        for i in 0..l * d {
            x[i] += c2[i] + self.enc_pe[i];
        }

        let mut h = vec![0f32; l * d];
        let (mut q, mut k, mut v, mut o, mut f) = (Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new());
        let mut att = vec![0f32; l * d];
        let mut sc = vec![0f32; l];
        let avx2 = has_avx2();
        for ly in &self.enc {
            rms_norm(&x, &ly.n1, &mut h);
            {
                let mut a = Act::new(&h, d);
                self.mm(&ly.q, &mut a, &mut q);
                self.mm(&ly.k, &mut a, &mut k);
                self.mm(&ly.v, &mut a, &mut v);
            }
            let inv = 1.0 / (self.dh as f32).sqrt();
            for hh in 0..self.h {
                let s = hh * self.dh;
                for i in 0..l {
                    let qi = &q[i * d + s..i * d + s + self.dh];
                    for j in 0..l {
                        sc[j] = dot_f32(qi, &k[j * d + s..j * d + s + self.dh], avx2) * inv;
                    }
                    softmax(&mut sc[..l]);
                    let out = &mut att[i * d + s..i * d + s + self.dh];
                    out.fill(0.0);
                    for j in 0..l {
                        let p = sc[j];
                        for (o2, vv) in out.iter_mut().zip(&v[j * d + s..j * d + s + self.dh]) {
                            *o2 += p * vv;
                        }
                    }
                }
            }
            self.mm(&ly.o, &mut Act::new(&att, d), &mut o);
            add_into(&mut x, &o);
            rms_norm(&x, &ly.n2, &mut h);
            self.mm(&ly.f1, &mut Act::new(&h, d), &mut f);
            gelu_tanh(&mut f);
            self.mm(&ly.f2, &mut Act::new(&f, ly.f2.cols), &mut o);
            add_into(&mut x, &o);
        }
        rms_norm(&x, &self.enc_final, &mut h);
        let mut a = Act::new(&h, d);
        let mut ck = Vec::new();
        let mut cv = Vec::new();
        for w in &self.ck {
            let mut out = Vec::new();
            self.mm(w, &mut a, &mut out);
            ck.push(out);
        }
        for w in &self.cv {
            let mut out = Vec::new();
            self.mm(w, &mut a, &mut out);
            cv.push(out);
        }
        Mem { l, ck, cv }
    }

    fn new_lane(&self) -> Lane {
        Lane { k: vec![Vec::new(); self.dec.len()], v: vec![Vec::new(); self.dec.len()] }
    }

    /// One decoder step for `toks.len()` lanes at position `pos`. Returns logits [B × V].
    fn step(&self, toks: &[u32], pos: usize, lanes: &mut [Lane], mem: &Mem) -> Vec<f32> {
        let (d, b) = (self.d, toks.len());
        let scale = (d as f32).sqrt();
        let mut x = vec![0f32; b * d];
        let pe = &self.dec_pe[pos * d..(pos + 1) * d];
        for (bi, &t) in toks.iter().enumerate() {
            let row = &mut x[bi * d..(bi + 1) * d];
            self.tok_emb.row_to_f32(t as usize, row);
            for (o, p) in row.iter_mut().zip(pe) {
                *o = *o * scale + p;
            }
        }
        let avx2 = has_avx2();
        let inv = 1.0 / (self.dh as f32).sqrt();
        let mut h = vec![0f32; b * d];
        let (mut q, mut k, mut v, mut o, mut f) = (Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new());
        let mut att = vec![0f32; b * d];
        let mut sc = Vec::new();
        for (li, ly) in self.dec.iter().enumerate() {
            rms_norm(&x, &ly.n1, &mut h);
            {
                let mut a = Act::new(&h, d);
                self.mm(&ly.q, &mut a, &mut q);
                self.mm(&ly.k, &mut a, &mut k);
                self.mm(&ly.v, &mut a, &mut v);
            }
            for bi in 0..b {
                let ln = &mut lanes[bi];
                ln.k[li].extend_from_slice(&k[bi * d..(bi + 1) * d]);
                ln.v[li].extend_from_slice(&v[bi * d..(bi + 1) * d]);
                let (kk, vv) = (&ln.k[li], &ln.v[li]);
                attend(&q[bi * d..(bi + 1) * d], kk, vv, kk.len() / d, d, self.dh, inv, &mut sc, &mut att[bi * d..(bi + 1) * d], avx2);
            }
            self.mm(&ly.o, &mut Act::new(&att, d), &mut o);
            add_into(&mut x, &o);
            rms_norm(&x, &ly.n2, &mut h);
            self.mm(&ly.cq, &mut Act::new(&h, d), &mut q);
            for bi in 0..b {
                attend(&q[bi * d..(bi + 1) * d], &mem.ck[li], &mem.cv[li], mem.l, d, self.dh, inv, &mut sc, &mut att[bi * d..(bi + 1) * d], avx2);
            }
            self.mm(&ly.co, &mut Act::new(&att, d), &mut o);
            add_into(&mut x, &o);
            rms_norm(&x, &ly.n3, &mut h);
            self.mm(&ly.f1, &mut Act::new(&h, d), &mut f);
            gelu_tanh(&mut f);
            self.mm(&ly.f2, &mut Act::new(&f, ly.f2.cols), &mut o);
            add_into(&mut x, &o);
        }
        rms_norm(&x, &self.dec_final, &mut h);
        let mut logits = Vec::new();
        self.mm(&self.lm, &mut Act::new(&h, d), &mut logits);
        logits
    }

    // ------------------------------------------------------------ search
    pub fn greedy_ids(&self, keys: &str, cancel: &dyn Fn() -> bool) -> Result<Vec<u32>, Error> {
        let ids = self.encode_keys(keys)?;
        let mem = self.encode(&ids);
        let mut lanes = vec![self.new_lane()];
        let (mut tok, mut out) = (BOS, Vec::new());
        for pos in 0..CACHE_LEN {
            if cancel() {
                return Err(Error::Cancelled);
            }
            let lg = self.step(&[tok], pos, &mut lanes, &mem);
            let nxt = argmax_masked(&lg) as u32;
            if nxt == EOS {
                break;
            }
            out.push(nxt);
            tok = nxt;
        }
        Ok(out)
    }

    pub fn beam_ids(&self, keys: &str, beam: usize, alpha: f64, cancel: &dyn Fn() -> bool) -> Result<Vec<(Vec<u32>, f64)>, Error> {
        let ids = self.encode_keys(keys)?;
        let mem = self.encode(&ids);
        let mut lanes = vec![self.new_lane()];
        let mut active: Vec<(Vec<u32>, f64, usize)> = vec![(Vec::new(), 0.0, 0)];
        let mut completed: Vec<(Vec<u32>, f64)> = Vec::new();
        let expand_k = beam * 2;
        for pos in 0..CACHE_LEN {
            if cancel() {
                return Err(Error::Cancelled);
            }
            if active.is_empty() {
                break;
            }
            // pk[:, lanes]: move a lane when it is used once, clone when a parent has several children.
            let mut uses = vec![0usize; lanes.len()];
            for a in &active {
                uses[a.2] += 1;
            }
            let mut src: Vec<Option<Lane>> = lanes.into_iter().map(Some).collect();
            let mut step_lanes = Vec::with_capacity(active.len());
            for a in &active {
                uses[a.2] -= 1;
                step_lanes.push(if uses[a.2] == 0 { src[a.2].take().unwrap() } else { src[a.2].clone().unwrap() });
            }
            let toks: Vec<u32> = active.iter().map(|a| *a.0.last().unwrap_or(&BOS)).collect();
            let lg = self.step(&toks, pos, &mut step_lanes, &mem);
            struct Exp {
                tokens: Vec<u32>,
                ns: f64,
                nsc: f64,
                fin: bool,
                bi: usize,
            }
            let mut exps: Vec<Exp> = Vec::new();
            for (bi, (tokens, s, _)) in active.iter().enumerate() {
                for (tid, lp) in topk_logprob(&lg[bi * self.vocab..(bi + 1) * self.vocab], expand_k) {
                    let ns = s + lp;
                    let nsc = norm_score(ns, tokens.len() + 1, alpha);
                    if tid == EOS {
                        exps.push(Exp { tokens: tokens.clone(), ns, nsc, fin: true, bi: 0 });
                    } else {
                        let mut t = tokens.clone();
                        t.push(tid);
                        exps.push(Exp { tokens: t, ns, nsc, fin: false, bi });
                    }
                }
            }
            exps.sort_by(|a, b| {
                b.ns.partial_cmp(&a.ns)
                    .unwrap_or(std::cmp::Ordering::Equal)
                    .then((!a.fin).cmp(&!b.fin))
                    .then(a.tokens.cmp(&b.tokens))
            });
            let mut nxt = Vec::new();
            for (rank, e) in exps.into_iter().take(beam * 2).enumerate() {
                if e.fin {
                    if rank < beam {
                        completed.push((e.tokens, e.nsc));
                    }
                } else if nxt.len() < beam {
                    nxt.push((e.tokens, e.ns, e.bi));
                }
            }
            lanes = step_lanes;
            active = nxt;
            if completed.len() >= beam {
                sort_completed(&mut completed);
                completed.truncate(beam);
                if let Some(best) = active.first() {
                    let hh = norm_score(best.1, (best.0.len() + 1).max(pos + 2), alpha);
                    if hh <= completed[beam - 1].1 {
                        break;
                    }
                } else {
                    break;
                }
            }
        }
        if completed.len() < beam {
            for (tokens, s, _) in active {
                let sc = norm_score(s, tokens.len(), alpha);
                completed.push((tokens, sc));
            }
        }
        sort_completed(&mut completed);
        Ok(completed)
    }

    pub fn convert(&self, keys: &str, cancel: &dyn Fn() -> bool) -> Result<String, Error> {
        let _g = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let ids = self.greedy_ids(keys, cancel)?;
        Ok(text::output_filter(&self.decode_text(&ids), keys))
    }

    pub fn convert_topk(&self, keys: &str, beam: usize, cancel: &dyn Fn() -> bool) -> Result<Vec<(String, f64)>, Error> {
        let beams = {
            let _g = self.lock.lock().unwrap_or_else(|e| e.into_inner());
            if beam <= 1 {
                let t = text::output_filter(&self.decode_text(&self.greedy_ids(keys, cancel)?), keys);
                return Ok(if t.is_empty() { vec![] } else { vec![(t, 0.0)] });
            }
            self.beam_ids(keys, beam, LP_ALPHA, cancel)?
        };
        let mut res: Vec<(String, f64)> = Vec::new();
        for (ids, sc) in beams {
            let t = text::output_filter(&self.decode_text(&ids), keys);
            if t.is_empty() || res.iter().any(|r| r.0 == t) {
                continue;
            }
            res.push((t, sc as f32 as f64));
        }
        if res.len() > 1 {
            res = text::rerank_by_keystroke_coverage(res, keys);
        }
        res.truncate(beam);
        Ok(res)
    }
}

fn sort_completed(c: &mut [(Vec<u32>, f64)]) {
    c.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal).then(a.0.cmp(&b.0)));
}

pub fn norm_score(sum_lp: f64, length: usize, alpha: f64) -> f64 {
    if alpha == 0.0 {
        return sum_lp;
    }
    sum_lp / ((5.0 + length.max(1) as f64) / 6.0).powf(alpha)
}

fn argmax_masked(lg: &[f32]) -> usize {
    let mut best = (f64::NEG_INFINITY, 0usize);
    let mut first = true;
    for (i, &v) in lg.iter().enumerate() {
        let v = if BANNED.contains(&i) { f64::NEG_INFINITY } else { v as f64 };
        if first || v > best.0 {
            best = (v, i);
            first = false;
        }
    }
    best.1
}

/// `_topk_logprob`: log-softmax over entries within 20 of the max; k best by (-logit, id).
pub fn topk_logprob(lg: &[f32], k: usize) -> Vec<(u32, f64)> {
    let val = |i: usize| if BANNED.contains(&i) { f64::NEG_INFINITY } else { lg[i] as f64 };
    let m = (0..lg.len()).map(val).fold(f64::NEG_INFINITY, f64::max);
    let mut z = 0.0;
    for i in 0..lg.len() {
        let v = val(i);
        if v >= m - 20.0 {
            z += (v - m).exp();
        }
    }
    let logz = m + z.ln();
    let mut top: Vec<(f64, usize)> = Vec::with_capacity(k + 1);
    for i in 0..lg.len() {
        let v = val(i);
        if top.len() == k && !(v > top[k - 1].0) {
            continue; // ties keep the lower id already in the list
        }
        let at = top.iter().position(|&(tv, _)| v > tv).unwrap_or(top.len());
        top.insert(at, (v, i));
        top.truncate(k);
    }
    top.into_iter().map(|(v, i)| (i as u32, v - logz)).collect()
}

fn unfold(x: &[f32], l: usize, d: usize, k: usize) -> Vec<f32> {
    let p = k / 2;
    let mut col = vec![0f32; l * k * d];
    for t in 0..l {
        for j in 0..k {
            let src = t as isize + j as isize - p as isize;
            if src >= 0 && (src as usize) < l {
                let s = src as usize;
                col[t * k * d + j * d..t * k * d + (j + 1) * d].copy_from_slice(&x[s * d..(s + 1) * d]);
            }
        }
    }
    col
}

fn add_bias(x: &mut [f32], b: &[f32]) {
    for row in x.chunks_mut(b.len()) {
        for (v, bb) in row.iter_mut().zip(b) {
            *v += bb;
        }
    }
}

fn add_into(x: &mut [f32], y: &[f32]) {
    for (a, b) in x.iter_mut().zip(y) {
        *a += b;
    }
}

#[allow(clippy::too_many_arguments)]
fn attend(q: &[f32], k: &[f32], v: &[f32], t: usize, d: usize, dh: usize, inv: f32, sc: &mut Vec<f32>, out: &mut [f32], avx2: bool) {
    sc.resize(t, 0.0);
    for hh in 0..d / dh {
        let s = hh * dh;
        let qh = &q[s..s + dh];
        for j in 0..t {
            sc[j] = dot_f32(qh, &k[j * d + s..j * d + s + dh], avx2) * inv;
        }
        softmax(&mut sc[..t]);
        let o = &mut out[s..s + dh];
        o.fill(0.0);
        for j in 0..t {
            let p = sc[j];
            for (oo, vv) in o.iter_mut().zip(&v[j * d + s..j * d + s + dh]) {
                *oo += p * vv;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn topk_ties_keep_lowest_id_and_mask_specials() {
        let mut lg = vec![0f32; 16];
        lg[0] = 9.0; // banned
        lg[5] = 3.0;
        lg[7] = 3.0;
        lg[2] = 2.0;
        let t = topk_logprob(&lg, 3);
        assert_eq!(t.iter().map(|x| x.0).collect::<Vec<_>>(), vec![5, 7, 2]);
        assert!(t[0].1 < 0.0);
        assert_eq!(argmax_masked(&lg), 5);
    }

    #[test]
    fn length_penalty_matches_python() {
        // _norm(-1.0, 3, 1.2) = -1 / ((5+3)/6)**1.2
        assert!((norm_score(-1.0, 3, 1.2) - (-1.0 / (8.0f64 / 6.0).powf(1.2))).abs() < 1e-15);
        assert_eq!(norm_score(-2.0, 0, 0.0), -2.0);
    }
}
