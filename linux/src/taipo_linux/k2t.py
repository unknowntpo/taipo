"""Key2Text v4.2 inference on ONNX Runtime: a Python port of Sources/TaipoKey2Text.

Ported pieces (Swift source -> here):
- KeyTokenizer.encode (+ domain token after <bos>)        -> KeyTokenizer
- Key2TextInputNormalizer.stripRedundantToneSpaces          -> strip_redundant_tone_spaces
- Key2TextArgmax.best / topK (banned 0,1,3,4)               -> _best / _topk_logprob
- decodeIDs (greedy) / decodeBeamIDsBatched + advanceBeamStep + finalizeBeams -> Key2Text.greedy_ids / beam_ids
- Key2TextOutputFilter.apply / restoreASCIISpaces / collapseInterCJKSpaces / rerankByKeystrokeCoverage
- ByteLevelDecoder (HF tokenizers, skip special tokens)
"""
from __future__ import annotations

import json
import math
import threading
from dataclasses import dataclass
from pathlib import Path

import numpy as np

PAD, BOS, EOS = 0, 1, 2
DOMAIN_IDS = {"none": None, "mac": 100, "ios": 101}
LP_ALPHA = 1.2
WORD_BONUS = 0.8
ENC_LEN = 160
CACHE_LEN = 96


class Cancelled(Exception):
    pass


class KeyError_(Exception):
    pass


# ---------------------------------------------------------------- tokenizer
class KeyTokenizer:
    def __init__(self, path: Path):
        d = json.loads(Path(path).read_text(encoding="utf-8"))
        self.char_to_id = {str(k): int(v) for k, v in d["char_to_id"].items()}
        sp = d["special_ids"]
        self.bos, self.eos = int(sp["bos"]), int(sp["eos"])
        self.domain = {k: int(sp[k]) for k in ("mac", "ios") if k in sp}

    def encode(self, keys: str, domain: str = "mac", enc_len: int = ENC_LEN) -> list[int]:
        dom = self.domain.get(domain) if domain != "none" else None
        prefix = 1 if dom is None else 2
        if len(keys) > enc_len - prefix - 1:
            raise KeyError_(f"tooManyKeys({len(keys)})")
        ids = [self.bos] + ([dom] if dom is not None else [])
        for ch in keys:
            if ch not in self.char_to_id:
                raise KeyError_("unsupportedKey")
            ids.append(self.char_to_id[ch])
        ids.append(self.eos)
        return ids


# ---------------------------------------------------------------- byte helpers
def _alnum(b: int) -> bool:
    return 0x30 <= b <= 0x39 or 0x41 <= b <= 0x5A or 0x61 <= b <= 0x7A


def _letter(b: int) -> bool:
    return 0x41 <= b <= 0x5A or 0x61 <= b <= 0x7A


def _joiner(b: int) -> bool:
    return b in (0x2D, 0x2E, 0x5F)


def _scan_end(bs: bytes, start: int) -> int:
    end = start + 1
    while end < len(bs):
        if _alnum(bs[end]):
            end += 1
        elif _joiner(bs[end]) and end + 1 < len(bs) and _alnum(bs[end + 1]):
            end += 2
        else:
            break
    return end


def _lower(bs: bytes) -> str:
    return bytes(b + 32 if 0x41 <= b <= 0x5A else b for b in bs).decode("utf-8", "replace")


_INIT = set(b"125qazwsxedcrfvtgbyhn")
_MED = set(b"ujm")
_FIN_FILTER = set(b"890iko lp-".replace(b" ", b""))
_FIN_NORM = set(b"890ik,ol.p;/-")
_TONE = set(b"3467")


# ---------------------------------------------------------------- input normalizer
def _valid_syllable_body(body: bytes) -> bool:
    if not 1 <= len(body) <= 3:
        return False
    i = 0
    ini = med = fin = None
    if i < len(body) and body[i] in _INIT:
        ini = body[i]; i += 1
    if i < len(body) and body[i] in _MED:
        med = body[i]; i += 1
    if i < len(body) and body[i] in _FIN_NORM:
        fin = body[i]; i += 1
    if i != len(body):
        return False
    if ini is not None and med is None and fin is None:
        return ini in set(b"5tgbyhn")
    if ini is not None and ini in set(b"rfv"):
        non_letter_final = fin is not None and not (0x61 <= fin <= 0x7A)
        if not non_letter_final and med not in (0x75, 0x6D):
            return False
    if fin == 0x2D and (ini is not None or med is not None):
        return False
    return True


def _ends_with_tone_token(out: bytearray) -> bool:
    end = len(out)
    start = end
    while start > 0 and out[start - 1] != 0x20:
        start -= 1
    tok = bytes(out[start:end])
    if len(tok) < 2:
        return False
    if all(0x30 <= b <= 0x39 for b in tok):
        return False
    if any(0x41 <= b <= 0x5A for b in tok):
        return False
    if len(tok) <= 4 and tok.decode("ascii", "replace") in ("mp3", "mp4"):
        return False
    seg = 0
    for i, b in enumerate(tok):
        if b in _TONE:
            if not _valid_syllable_body(tok[seg:i]):
                return False
            seg = i + 1
    return seg == len(tok)


def strip_redundant_tone_spaces(keys: str) -> str:
    bs = keys.encode("utf-8")
    if len(bs) < 3 or 0x20 not in bs:
        return keys
    out = bytearray()
    i = 0
    changed = False
    while i < len(bs):
        b = bs[i]
        if b == 0x20 and out and out[-1] in _TONE:
            j = i + 1
            while j < len(bs) and bs[j] == 0x20:
                j += 1
            if j < len(bs) and _alnum(bs[j]) and _ends_with_tone_token(out):
                changed = True
                i = j
                continue
        out.append(b)
        i += 1
    return out.decode("utf-8") if changed else keys


# ---------------------------------------------------------------- output filter
def collapse_inter_cjk_spaces(text: str) -> str:
    if " " not in text:
        return text
    cjk = lambda c: 0x4E00 <= ord(c) <= 0x9FFF  # noqa: E731
    out: list[str] = []
    i = 0
    while i < len(text):
        if text[i] == " " and out and cjk(out[-1]):
            j = i
            while j < len(text) and text[j] == " ":
                j += 1
            if j < len(text) and cjk(text[j]):
                i = j
                continue
        out.append(text[i])
        i += 1
    return "".join(out)


def restore_ascii_spaces(text: str, keys: str) -> str:
    kb = keys.encode("utf-8")
    if not text or 0x20 not in kb:
        return text
    runs: list[list[str]] = []
    cur: list[str] = []
    unspaced: set[str] = set()
    i = 0
    while i < len(kb):
        b = kb[i]
        if _alnum(b):
            end = _scan_end(kb, i)
            tok = _lower(kb[i:end])
            unspaced.add(tok)
            cur.append(tok)
            i = end
        elif b == 0x20:
            while i < len(kb) and kb[i] == 0x20:
                i += 1
        else:
            if len(cur) >= 2:
                runs.append(cur)
            cur = []
            i += 1
    if len(cur) >= 2:
        runs.append(cur)
    if not runs:
        return text
    splits: dict[str, list[int] | None] = {}
    valid = 0
    for run in runs:
        has_letter = [any(_letter(c) for c in w.encode()) for w in run]
        for s in range(len(run)):
            if not has_letter[s]:
                continue
            joined = run[s]
            lengths = [len(run[s].encode())]
            for e in range(s + 1, min(len(run), s + 6)):
                if not has_letter[e]:
                    break
                joined += run[e]
                lengths.append(len(run[e].encode()))
                if len(joined.encode()) < 4 or joined in unspaced:
                    continue
                if joined in splits:
                    ex = splits[joined]
                    if ex is not None and ex != lengths:
                        splits[joined] = None
                        valid -= 1
                else:
                    splits[joined] = list(lengths)
                    valid += 1
    if valid <= 0:
        return text
    tb = text.encode("utf-8")
    out = bytearray()
    changed = False
    i = 0
    while i < len(tb):
        if _alnum(tb[i]):
            end = _scan_end(tb, i)
            low = _lower(tb[i:end])
            lens = splits.get(low)
            if lens:
                if not changed:
                    out += tb[:i]
                    changed = True
                cur_i = i
                for k, ln in enumerate(lens):
                    if k:
                        out.append(0x20)
                    out += tb[cur_i:cur_i + ln]
                    cur_i += ln
            elif changed:
                out += tb[i:end]
            i = end
        else:
            if changed:
                out.append(tb[i])
            i += 1
    return out.decode("utf-8", "replace") if changed else text


def output_filter(text: str, keys: str, restore_spaces: bool = True) -> str:
    out = text.strip()
    if not keys.startswith("-") and out.startswith("- "):
        out = out[2:].strip()
    if restore_spaces:
        out = restore_ascii_spaces(out, keys)
    return collapse_inter_cjk_spaces(out)


def _tone1_syllable(low: str) -> bool:
    bs = low.encode()
    if not 1 <= len(bs) <= 3:
        return False
    i = 0
    if i < len(bs) and bs[i] in _INIT:
        i += 1
    if i < len(bs) and bs[i] in _MED:
        i += 1
    if i < len(bs) and bs[i] in _FIN_FILTER:
        i += 1
    return i == len(bs)


def _key_word_counts(keys: str) -> dict[str, int]:
    bs = keys.encode()
    counts: dict[str, int] = {}
    i = 0
    while i < len(bs):
        if _alnum(bs[i]):
            end = _scan_end(bs, i)
            if end - i >= 2 and any(_letter(b) for b in bs[i:end]):
                low = _lower(bs[i:end])
                if not _tone1_syllable(low):
                    counts[low] = counts.get(low, 0) + 1
            i = end
        else:
            i += 1
    return counts


def _matched(text: str, target: dict[str, int]) -> int:
    rem = dict(target)
    bs = text.encode()
    n = 0
    i = 0
    while i < len(bs):
        if _alnum(bs[i]):
            end = _scan_end(bs, i)
            low = _lower(bs[i:end])
            if rem.get(low, 0) > 0:
                rem[low] -= 1
                n += 1
            i = end
        else:
            i += 1
    return n


def rerank_by_keystroke_coverage(cands: list[tuple[str, float]], keys: str, bonus: float = WORD_BONUS):
    if len(cands) <= 1 or bonus <= 0:
        return cands
    words = _key_word_counts(keys)
    if not words:
        return cands
    ranked = [(i, t, s + bonus * _matched(t, words)) for i, (t, s) in enumerate(cands)]
    ranked.sort(key=lambda r: (-r[2], r[0]))
    return [(t, s) for _, t, s in ranked]


# ---------------------------------------------------------------- logits helpers
def _mask_banned(logits: np.ndarray) -> np.ndarray:
    lg = logits.astype(np.float64, copy=True)
    lg[..., [0, 1, 3, 4]] = -np.inf
    return lg


def _topk_logprob(logits: np.ndarray, k: int) -> list[tuple[int, float]]:
    lg = _mask_banned(logits)
    m = lg.max()
    sel = lg[lg >= m - 20.0]
    logz = m + math.log(np.exp(sel - m).sum())
    idx = np.argpartition(-lg, k)[:k]
    # Ties keep the lowest id (stable sort on id first).
    idx = sorted(idx.tolist(), key=lambda i: (-lg[i], i))
    return [(int(i), float(lg[i] - logz)) for i in idx]


def _norm(sum_lp: float, length: int, alpha: float) -> float:
    if alpha == 0:
        return sum_lp
    return sum_lp / ((5.0 + max(1, length)) / 6.0) ** alpha


# ---------------------------------------------------------------- model
@dataclass
class Candidate:
    text: str
    score: float


class Key2Text:
    def __init__(self, model_dir: str | Path, variant: str = "int8", threads: int = 2, domain: str = "mac"):
        import onnxruntime as ort
        from tokenizers import Tokenizer

        d = Path(model_dir)
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        so.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
        prov = ["CPUExecutionProvider"]
        self.enc = ort.InferenceSession(str(d / variant / "key_encoder.onnx"), so, providers=prov)
        self.dec = ort.InferenceSession(str(d / variant / "decoder_step.onnx"), so, providers=prov)
        self.keytok = KeyTokenizer(d / "key_tokenizer.json")
        self.outtok = Tokenizer.from_file(str(d / "output_tokenizer.json"))
        self.domain = domain
        self.lock = threading.Lock()  # one decode at a time per session pair

    def decode_text(self, ids: list[int]) -> str:
        return self.outtok.decode(ids, skip_special_tokens=True)

    def _encode(self, keys: str):
        norm = strip_redundant_tone_spaces(keys)
        ids = self.keytok.encode(norm, self.domain)
        ck, cv = self.enc.run(None, {"key_ids": np.array([ids], dtype=np.int64)})
        return ck, cv

    def _step(self, toks, pos, pk, pv, ck, cv):
        return self.dec.run(None, {
            "token_id": np.array(toks, dtype=np.int64).reshape(-1, 1),
            "pos": np.array([pos], dtype=np.int64),
            "past_k": pk, "past_v": pv, "cross_k": ck, "cross_v": cv,
        })

    def greedy_ids(self, keys: str, cancel=lambda: False) -> list[int]:
        ck, cv = self._encode(keys)
        H, Dh = ck.shape[2], ck.shape[4]
        pk = np.zeros((6, 1, H, 0, Dh), np.float32)
        pv = pk.copy()
        tok, out = BOS, []
        for pos in range(CACHE_LEN):
            if cancel():
                raise Cancelled()
            lg, pk, pv = self._step([tok], pos, pk, pv, ck, cv)
            nxt = int(np.argmax(_mask_banned(lg[0])))
            if nxt == EOS:
                break
            out.append(nxt)
            tok = nxt
        return out

    def beam_ids(self, keys: str, beam: int = 4, alpha: float = LP_ALPHA, cancel=lambda: False):
        ck, cv = self._encode(keys)
        H, Dh = ck.shape[2], ck.shape[4]
        pk = np.zeros((6, 1, H, 0, Dh), np.float32)
        pv = pk.copy()
        active = [([], 0.0, 0)]  # tokens, sum_lp, lane in pk/pv
        completed: list[tuple[list[int], float]] = []
        expand_k = beam * 2
        for pos in range(CACHE_LEN):
            if cancel():
                raise Cancelled()
            if not active:
                break
            lanes = [a[2] for a in active]
            lpk, lpv = pk[:, lanes], pv[:, lanes]
            toks = [a[0][-1] if a[0] else BOS for a in active]
            lg, nk, nv = self._step(toks, pos, lpk, lpv, ck, cv)
            exps = []
            for bi, (tokens, s, _) in enumerate(active):
                for tid, lp in _topk_logprob(lg[bi], expand_k):
                    ns = s + lp
                    if tid == EOS:
                        exps.append((tokens, ns, _norm(ns, len(tokens) + 1, alpha), True, None))
                    else:
                        exps.append((tokens + [tid], ns, _norm(ns, len(tokens) + 1, alpha), False, bi))
            exps.sort(key=lambda e: (-e[1], not e[3], e[0]))
            nxt = []
            for rank, (tokens, ns, nsc, fin, bi) in enumerate(exps[: beam * 2]):
                if fin:
                    if rank < beam:
                        completed.append((tokens, nsc))
                elif len(nxt) < beam:
                    nxt.append((tokens, ns, bi))
            pk, pv = nk, nv
            active = nxt
            if len(completed) >= beam:
                completed.sort(key=lambda c: (-c[1], c[0]))
                del completed[beam:]
                if active:
                    best = active[0]
                    h = _norm(best[1], max(len(best[0]) + 1, pos + 2), alpha)
                    if h <= completed[beam - 1][1]:
                        break
                else:
                    break
        if len(completed) < beam:
            for tokens, s, _ in active:
                completed.append((tokens, _norm(s, len(tokens), alpha)))
        completed.sort(key=lambda c: (-c[1], c[0]))
        return completed

    def convert(self, keys: str, cancel=lambda: False) -> str:
        with self.lock:
            return output_filter(self.decode_text(self.greedy_ids(keys, cancel)), keys)

    def convert_topk(self, keys: str, beam: int = 4, cancel=lambda: False) -> list[Candidate]:
        with self.lock:
            if beam <= 1:
                t = output_filter(self.decode_text(self.greedy_ids(keys, cancel)), keys)
                return [Candidate(t, 0.0)] if t else []
            beams = self.beam_ids(keys, beam, cancel=cancel)
        res: list[tuple[str, float]] = []
        seen = set()
        for ids, sc in beams:
            t = output_filter(self.decode_text(ids), keys)
            if not t or t in seen:
                continue
            seen.add(t)
            res.append((t, float(np.float32(sc))))
        if len(res) > 1:
            res = rerank_by_keystroke_coverage(res, keys)
        return [Candidate(t, s) for t, s in res[:beam]]
