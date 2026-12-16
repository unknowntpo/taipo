#!/usr/bin/env python3
"""Convert the Key2Text v4.2 fp32 ONNX pair into a TPK1 weight pack for the pure-Rust runtime.

    taipo-models k2t pack                     (installed; writes next to the Key2Text models)
    python -m taipo_linux.k2t_pack <model_dir> <out.tpk> [--quant int8|int8_lmfp32|q4] [--verify]

<model_dir> holds fp32/{key_encoder,decoder_step}.onnx, key_tokenizer.json and output_tokenizer.json.
Needs numpy and onnx (`taipo-bootstrap --pack`); --verify also needs onnxruntime. The pack is a
build artifact: it is written next to the models and is never committed to git.

TPK1 layout: b"TPK1", u32 LE header length, UTF-8 JSON header, zero padding to 64 bytes, then
64-byte aligned little-endian blobs. Header: {"format", "quant", "dims", "keytok", "tensors":
{name: {"dtype", "shape", "offset", "nbytes"}}}. dtypes: f32, i8 (per-row symmetric, `<name>.scale`
f32 [rows]), q4 (32-wide groups along the input, `<name>.scale` f32 [rows, cols/32]; byte j of a
group holds element j in the low nibble and element j+16 in the high nibble, value = nibble - 8),
u32, u8. Matrix weights are stored as [out, in] rows (the ONNX MatMul weights are [in, out]).

--verify runs a numpy forward pass (fp32 and dequantized) and compares it with ONNX Runtime fp32.
"""
from __future__ import annotations

import argparse
import json
import struct
import sys
from pathlib import Path

import numpy as np

D, H, DH, NL = 384, 6, 64, 6
ALIGN = 64


# ---------------------------------------------------------------- ONNX extraction
def _load(path: Path):
    import onnx
    from onnx import numpy_helper
    g = onnx.load(str(path)).graph
    init = {i.name: numpy_helper.to_array(i) for i in g.initializer}
    mats, pe = [], None
    for n in g.node:
        if n.op_type == "MatMul":
            w = [init[x] for x in n.input if x in init]
            if w:
                mats.append(w[0].astype(np.float32))
        elif n.op_type == "Constant":
            t = numpy_helper.to_array(n.attribute[0].t)
            if t.shape == (160, D):
                assert pe is None, "two positional tables"
                pe = t.astype(np.float32)
    assert pe is not None
    return init, mats, pe


def extract(model_dir: Path) -> dict[str, np.ndarray]:
    """fp32 tensors by role. Matrices stay [in, out] here (x @ W)."""
    t: dict[str, np.ndarray] = {}
    init, mats, pe = _load(model_dir / "fp32" / "key_encoder.onnx")
    assert len(mats) == NL * 6 + 2 * NL, len(mats)
    t["enc.key_emb"] = init["enc.key_emb.weight"]
    t["enc.conv1.w"], t["enc.conv1.b"] = init["enc.conv1.weight"], init["enc.conv1.bias"]
    t["enc.conv2.w"], t["enc.conv2.b"] = init["enc.conv2.weight"], init["enc.conv2.bias"]
    t["enc.pe"] = pe
    for l in range(NL):
        t[f"enc.{l}.norm1"] = init[f"enc.layers.{l}.norm1.weight"]
        t[f"enc.{l}.norm2"] = init[f"enc.layers.{l}.norm2.weight"]
        for j, r in enumerate(("q", "k", "v", "o", "f1", "f2")):
            t[f"enc.{l}.{r}"] = mats[l * 6 + j]
    t["enc.final_norm"] = init["enc.final_norm.weight"]
    for i in range(NL):
        t[f"enc.ck{i}"] = mats[NL * 6 + i]
        t[f"enc.cv{i}"] = mats[NL * 6 + NL + i]

    init, mats, pe = _load(model_dir / "fp32" / "decoder_step.onnx")
    assert len(mats) == NL * 8 + 1, len(mats)
    t["dec.token_emb"] = init["dec.token_emb.weight"]
    t["dec.pe"] = pe
    for l in range(NL):
        for j in (1, 2, 3):
            t[f"dec.{l}.norm{j}"] = init[f"dec.layers.{l}.norm{j}.weight"]
        for j, r in enumerate(("q", "k", "v", "o", "cq", "co", "f1", "f2")):
            t[f"dec.{l}.{r}"] = mats[l * 8 + j]
    t["dec.final_norm"] = init["dec.final_norm.weight"]
    t["dec.lm_head"] = mats[NL * 8]
    for k, v in t.items():
        assert v.dtype == np.float32, k
    return t


# ---------------------------------------------------------------- numpy reference (verify only)
def _rms(x, w):
    return x / np.sqrt((x * x).mean(-1, keepdims=True) + 1e-6) * w


def _gelu(x):
    return 0.5 * x * (1.0 + np.tanh(0.7978845834732056 * (x + 0.044715 * x ** 3)))


def _softmax(x):
    e = np.exp(x - x.max(-1, keepdims=True))
    return e / e.sum(-1, keepdims=True)


def _conv(x, w, b):  # x [L, Cin], w [Cout, Cin, K], same padding
    k = w.shape[2]
    p = k // 2
    xp = np.pad(x, ((p, p), (0, 0)))
    out = np.zeros((x.shape[0], w.shape[0]), np.float32)
    for j in range(k):
        out += xp[j:j + x.shape[0]] @ w[:, :, j].T
    return out + b


def ref_encode(t, ids):
    L = len(ids)
    x = t["enc.key_emb"][ids] * np.float32(np.sqrt(D))
    xc = _conv(_gelu(_conv(x, t["enc.conv1.w"], t["enc.conv1.b"])), t["enc.conv2.w"], t["enc.conv2.b"])
    x = x + xc + t["enc.pe"][:L]
    for l in range(NL):
        h = _rms(x, t[f"enc.{l}.norm1"])
        q, k, v = (h @ t[f"enc.{l}.{r}"] for r in "qkv")
        q, k, v = (a.reshape(L, H, DH).transpose(1, 0, 2) for a in (q, k, v))
        p = _softmax(q @ k.transpose(0, 2, 1) / 8.0)
        x = x + (p @ v).transpose(1, 0, 2).reshape(L, D) @ t[f"enc.{l}.o"]
        x = x + _gelu(_rms(x, t[f"enc.{l}.norm2"]) @ t[f"enc.{l}.f1"]) @ t[f"enc.{l}.f2"]
    mem = _rms(x, t["enc.final_norm"])
    ck = [mem @ t[f"enc.ck{i}"] for i in range(NL)]
    cv = [mem @ t[f"enc.cv{i}"] for i in range(NL)]
    return ck, cv


def ref_step(t, tok, pos, cache, ck, cv):
    """One lane. cache: list of (K [T,D], V [T,D]) per layer, updated in place."""
    x = t["dec.token_emb"][tok] * np.float32(np.sqrt(D)) + t["dec.pe"][pos]
    for l in range(NL):
        h = _rms(x, t[f"dec.{l}.norm1"])
        q, k, v = (h @ t[f"dec.{l}.{r}"] for r in "qkv")
        K, V = cache[l]
        K, V = np.vstack([K, k[None]]), np.vstack([V, v[None]])
        cache[l] = (K, V)
        att = np.zeros(D, np.float32)
        for hh in range(H):
            s = slice(hh * DH, (hh + 1) * DH)
            p = _softmax(K[:, s] @ q[s] * 0.125)
            att[s] = p @ V[:, s]
        x = x + att @ t[f"dec.{l}.o"]
        cq = _rms(x, t[f"dec.{l}.norm2"]) @ t[f"dec.{l}.cq"]
        att = np.zeros(D, np.float32)
        for hh in range(H):
            s = slice(hh * DH, (hh + 1) * DH)
            p = _softmax(ck[l][:, s] @ cq[s] * 0.125)
            att[s] = p @ cv[l][:, s]
        x = x + att @ t[f"dec.{l}.co"]
        x = x + _gelu(_rms(x, t[f"dec.{l}.norm3"]) @ t[f"dec.{l}.f1"]) @ t[f"dec.{l}.f2"]
    return _rms(x, t["dec.final_norm"]) @ t["dec.lm_head"]


# ---------------------------------------------------------------- quantization
def q8_rows(w_out_in: np.ndarray):
    s = np.abs(w_out_in).max(1) / 127.0
    s[s == 0] = 1.0
    q = np.clip(np.rint(w_out_in / s[:, None]), -127, 127).astype(np.int8)
    return q, s.astype(np.float32)


def q4_rows(w_out_in: np.ndarray):
    r, c = w_out_in.shape
    assert c % 32 == 0
    g = w_out_in.reshape(r, c // 32, 32)
    s = np.abs(g).max(2) / 7.0
    s[s == 0] = 1.0
    q = (np.clip(np.rint(g / s[:, :, None]), -8, 7).astype(np.int16) + 8).astype(np.uint8)
    packed = (q[:, :, :16] | (q[:, :, 16:] << 4)).astype(np.uint8).reshape(r, c // 2)
    return packed, s.astype(np.float32)


def dq8(q, s):
    return q.astype(np.float32) * s[:, None]


def dq4(packed, s):
    r = packed.shape[0]
    p = packed.reshape(r, -1, 16)
    lo, hi = (p & 15).astype(np.int16) - 8, (p >> 4).astype(np.int16) - 8
    return (np.concatenate([lo, hi], 2).astype(np.float32) * s[:, :, None]).reshape(r, -1)


def unfold_conv(w):  # [Cout, Cin, K] -> [Cout, K*Cin], column = j*Cin + i
    return np.ascontiguousarray(w.transpose(0, 2, 1).reshape(w.shape[0], -1))


MATRIX = ("q", "k", "v", "o", "f1", "f2", "cq", "co")


def build(t: dict, quant: str) -> tuple[dict[str, np.ndarray], dict[str, str], dict[str, np.ndarray]]:
    """Returns (blobs, dtype per logical tensor, dequantized fp32 view in [in, out] for verify)."""
    blobs, kinds, deq = {}, {}, dict(t)

    def mat(name, w_out_in, kind):
        if kind == "f32":
            blobs[name] = np.ascontiguousarray(w_out_in, np.float32)
            back = w_out_in
        elif kind == "i8":
            q, s = q8_rows(w_out_in)
            blobs[name], blobs[name + ".scale"] = q, s
            back = dq8(q, s)
        else:
            q, s = q4_rows(w_out_in)
            blobs[name], blobs[name + ".scale"] = q, s
            back = dq4(q, s)
        kinds[name] = kind
        return back

    wkind = "q4" if quant == "q4" else "i8"
    for name, a in t.items():
        if name.endswith((".norm1", ".norm2", ".norm3", "final_norm", ".pe", ".b")) or name == "enc.key_emb":
            blobs[name], kinds[name] = np.ascontiguousarray(a, np.float32), "f32"
        elif name in ("enc.conv1.w", "enc.conv2.w"):
            back = mat(name, unfold_conv(a), "i8")
            k = a.shape[2]
            deq[name] = back.reshape(a.shape[0], k, a.shape[1]).transpose(0, 2, 1)
        elif name == "dec.token_emb":
            deq[name] = mat(name, a, "i8")  # rows are already per token
        elif name == "dec.lm_head":
            kind = "f32" if quant == "int8_lmfp32" else wkind
            deq[name] = mat(name, a.T.copy(), kind).T
        elif name.split(".")[-1] in MATRIX or name.startswith(("enc.ck", "enc.cv")):
            deq[name] = mat(name, a.T.copy(), wkind).T
        else:
            raise SystemExit(f"unclassified tensor {name}")
    return blobs, kinds, deq


# ---------------------------------------------------------------- tokenizers
def bytes_to_unicode() -> dict[int, str]:
    bs = list(range(ord("!"), ord("~") + 1)) + list(range(ord("¡"), ord("¬") + 1)) + list(range(ord("®"), ord("ÿ") + 1))
    cs = bs[:]
    n = 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + n)
            n += 1
    return dict(zip(bs, map(chr, cs)))


def vocab_blobs(model_dir: Path):
    d = json.loads((model_dir / "output_tokenizer.json").read_text(encoding="utf-8"))
    assert d["decoder"]["type"] == "ByteLevel", d["decoder"]
    inv = {c: b for b, c in bytes_to_unicode().items()}
    vocab = d["model"]["vocab"]
    n = max(vocab.values()) + 1
    toks = [b""] * n
    special = {a["id"] for a in d.get("added_tokens", []) if a.get("special")}
    for s, i in vocab.items():
        if i in special:
            continue
        toks[i] = bytes(inv[c] for c in s)
    offs = np.zeros(n + 1, np.uint32)
    offs[1:] = np.cumsum([len(x) for x in toks])
    return {"vocab.offsets": offs, "vocab.bytes": np.frombuffer(b"".join(toks), np.uint8).copy()}, n


def write_pack(out: Path, blobs: dict, kinds: dict, meta: dict) -> None:
    order = list(blobs)
    tensors, off = {}, 0
    for k in order:
        a = blobs[k]
        dt = {np.float32: "f32", np.int8: "i8", np.uint8: "u8", np.uint32: "u32"}[a.dtype.type]
        if kinds.get(k) == "q4":
            dt = "q4"
        off = (off + ALIGN - 1) // ALIGN * ALIGN
        tensors[k] = {"dtype": dt, "shape": list(a.shape), "offset": off, "nbytes": int(a.nbytes)}
        off += a.nbytes
    meta = dict(meta, tensors=tensors)
    # Offsets are relative to the data start, so the header size does not feed back into them.
    hdr = json.dumps(meta, ensure_ascii=False, sort_keys=True).encode()
    start = (8 + len(hdr) + ALIGN - 1) // ALIGN * ALIGN
    tmp = out.with_suffix(out.suffix + ".tmp")
    with tmp.open("wb") as f:
        f.write(b"TPK1" + struct.pack("<I", len(hdr)) + hdr)
        f.write(b"\0" * (start - 8 - len(hdr)))
        pos = 0
        for k in order:
            o = tensors[k]["offset"]
            f.write(b"\0" * (o - pos))
            f.write(np.ascontiguousarray(blobs[k]).tobytes())
            pos = o + blobs[k].nbytes
    tmp.replace(out)


# ---------------------------------------------------------------- verify
def verify(model_dir: Path, t: dict, deq: dict, keyids: list[list[int]]) -> None:
    import onnxruntime as ort
    so = ort.SessionOptions()
    so.intra_op_num_threads = 2
    enc = ort.InferenceSession(str(model_dir / "fp32" / "key_encoder.onnx"), so, providers=["CPUExecutionProvider"])
    dec = ort.InferenceSession(str(model_dir / "fp32" / "decoder_step.onnx"), so, providers=["CPUExecutionProvider"])
    for ids in keyids:
        ck_o, cv_o = enc.run(None, {"key_ids": np.array([ids], np.int64)})
        for label, w in (("fp32", t), ("quant", deq)):
            ck, cv = ref_encode(w, np.array(ids))
            err = max(float(np.abs(ck[i] - ck_o[i, 0].transpose(1, 0, 2).reshape(len(ids), D)).max()) for i in range(NL))
            # greedy, 8 steps, ORT drives the tokens; compare logits each step
            pk = np.zeros((6, 1, 6, 0, 64), np.float32)
            pv = pk.copy()
            cache = [(np.zeros((0, D), np.float32), np.zeros((0, D), np.float32)) for _ in range(NL)]
            ckr = [ck_o[i, 0].transpose(1, 0, 2).reshape(len(ids), D) for i in range(NL)]
            cvr = [cv_o[i, 0].transpose(1, 0, 2).reshape(len(ids), D) for i in range(NL)]
            tok, lerr, agree = 1, 0.0, 0
            for pos in range(8):
                lg, pk, pv = dec.run(None, {"token_id": np.array([[tok]], np.int64), "pos": np.array([pos], np.int64),
                                            "past_k": pk, "past_v": pv, "cross_k": ck_o, "cross_v": cv_o})
                mine = ref_step(w, tok, pos, cache, ckr, cvr)
                lerr = max(lerr, float(np.abs(mine - lg[0]).max()))
                nxt = int(np.argmax(lg[0]))
                agree += int(nxt == int(np.argmax(mine)))
                if nxt == 2:
                    break
                tok = nxt
            print(f"verify {label:5s} L={len(ids):3d} cross_k max|Δ|={err:.2e} logits max|Δ|={lerr:.2e} argmax agree={agree}/{pos + 1}")


def convert(model_dir: Path, out: Path, quant: str = "int8") -> Path:
    t = extract(model_dir)
    blobs, kinds, _ = build(t, quant)
    vb, vocab_n = vocab_blobs(model_dir)
    blobs.update(vb)
    kt = json.loads((model_dir / "key_tokenizer.json").read_text(encoding="utf-8"))
    meta = {"format": 1, "quant": quant,
            "dims": {"d": D, "heads": H, "head_dim": DH, "enc_layers": NL, "dec_layers": NL, "vocab": vocab_n,
                     "ffn": int(t["enc.0.f1"].shape[1]), "pe_len": int(t["enc.pe"].shape[0])},
            "keytok": {"char_to_id": kt["char_to_id"], "special_ids": kt["special_ids"]}}
    write_pack(out, blobs, kinds, meta)
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("model_dir", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--quant", choices=("int8", "int8_lmfp32", "q4"), default="int8")
    ap.add_argument("--verify", action="store_true")
    a = ap.parse_args()
    t = extract(a.model_dir)
    blobs, kinds, deq = build(t, a.quant)
    vb, vocab_n = vocab_blobs(a.model_dir)
    blobs.update(vb)
    kt = json.loads((a.model_dir / "key_tokenizer.json").read_text(encoding="utf-8"))
    meta = {"format": 1, "quant": a.quant,
            "dims": {"d": D, "heads": H, "head_dim": DH, "enc_layers": NL, "dec_layers": NL, "vocab": vocab_n,
                     "ffn": int(t["enc.0.f1"].shape[1]), "pe_len": int(t["enc.pe"].shape[0])},
            "keytok": {"char_to_id": kt["char_to_id"], "special_ids": kt["special_ids"]}}
    write_pack(a.out, blobs, kinds, meta)
    print(f"wrote {a.out} ({a.out.stat().st_size / 1e6:.1f} MB, quant={a.quant})")
    if a.verify:
        c2i, sp = kt["char_to_id"], kt["special_ids"]
        probes = ["su3cl3", "ji3m/4 npm 5j; wl4ru04", "hi", "1qaz2wsx3edc4rfv5tgb6yhn7ujm8ik,9ol.0p;/-"]
        verify(a.model_dir, t, deq, [[sp["bos"], sp["mac"]] + [c2i[c] for c in p] + [sp["eos"]] for p in probes])


if __name__ == "__main__":
    sys.exit(main())
