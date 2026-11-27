"""Spec 032 Stage A: CTC decoders for SenseVoice logits [T+4, V] (Behavior 5).

- `greedy_compat`: greedy over every frame, then drop the first 4 output tokens (sherpa-onnx v2.0.3 behavior).
- `greedy_frame4`: greedy from frame 4 (0-based); frames 0-3 are the language/emotion/event/ITN tags.
- `bias_decode`: empty trie -> `greedy_frame4` (beam not run). Otherwise CTC prefix beam search with
  per-frame log-softmax, top-k candidates plus trie continuation tokens, and the trie bonus rule:
  +lambda per trie token; leaving the trie before a word ends takes back that word's bonus; a finished
  word keeps its bonus and the trie state returns to the root (or stays on the node when longer words
  continue from it; the finished part is then kept). At the end, an unfinished word's bonus is taken back.
- Root continuation pruning (Stage A choice, reported): a word-initial token outside the top-k is only
  tried when logp + lambda >= the k-th best logp of that frame.
- Margin gate (round 2, optional): a token only advances the trie (and earns lambda) when its logp is within
  `margin` of the frame's best logp; otherwise it counts as a non-trie token (so a partial word is taken
  back). Trie continuation candidates outside the margin are not expanded. margin=inf disables the gate.
- `force_beam=True` with an empty trie runs the same beam with lambda = 0 (`beam-nobias`).
Not a script; imported by run.py and test_decoder.py.
"""
from __future__ import annotations

import math

import numpy as np

BLANK = 0
TAG_FRAMES = 4
NEG_INF = float("-inf")


def _collapse(argmax) -> list[int]:
    out, prev = [], -1
    for a in argmax:
        a = int(a)
        if a != prev and a != BLANK:
            out.append(a)
        prev = a
    return out


def greedy_compat(logits: np.ndarray) -> list[int]:
    return _collapse(logits.argmax(-1))[TAG_FRAMES:]


def greedy_frame4(logits: np.ndarray) -> list[int]:
    return _collapse(logits[TAG_FRAMES:].argmax(-1))


def log_softmax(x: np.ndarray) -> np.ndarray:
    m = x.max(axis=-1, keepdims=True)
    return x - (m + np.log(np.exp(x - m).sum(axis=-1, keepdims=True)))


class Trie:
    """Token-id trie. Node 0 is the root."""

    def __init__(self, sequences: list[list[int]] = ()):
        self.children: list[dict[int, int]] = [{}]
        self.terminal: list[bool] = [False]
        for seq in sequences:
            self.add(seq)

    def add(self, seq: list[int]) -> None:
        if not seq:
            return
        node = 0
        for tok in seq:
            nxt = self.children[node].get(tok)
            if nxt is None:
                nxt = len(self.children)
                self.children[node][tok] = nxt
                self.children.append({})
                self.terminal.append(False)
            node = nxt
        self.terminal[node] = True

    @property
    def empty(self) -> bool:
        return not self.children[0]


def _lse(a: float, b: float) -> float:
    if a == NEG_INF:
        return b
    if b == NEG_INF:
        return a
    m = a if a > b else b
    return m + math.log1p(math.exp(-abs(a - b)))


def _advance(trie: Trie, lam: float, node: int, partial: float, bias: float, tok: int, gated: bool = True):
    """Trie state after appending `tok`: returns (node, partial, bias). gated=False: tok may not enter the trie."""
    child = trie.children[node].get(tok) if gated else None
    if child is None and node != 0:
        bias -= partial          # left the trie mid-word: take back this word's bonus
        partial = 0.0
        node = 0
        child = trie.children[0].get(tok) if gated else None
    if child is None:
        return 0, 0.0, bias
    bias += lam
    partial += lam
    if trie.terminal[child]:
        partial = 0.0            # word finished: keep its bonus
        if not trie.children[child]:
            return 0, 0.0, bias
    return child, partial, bias


def bias_decode(logits: np.ndarray, trie: Trie, lam: float, beam: int, topk: int = 16,
                force_beam: bool = False, margin: float = math.inf) -> list[int]:
    if trie.empty and not force_beam:
        return greedy_frame4(logits)
    if trie.empty:
        lam = 0.0
    lp_all = log_softmax(logits[TAG_FRAMES:].astype(np.float64))
    root_tokens = np.array(sorted(trie.children[0]), dtype=np.int64)
    # prefix -> [p_blank, p_nonblank, node, partial, bias]
    beams: dict[tuple, list] = {(): [0.0, NEG_INF, 0, 0.0, 0.0]}
    for lp in lp_all:
        top = np.argpartition(-lp, topk)[:topk]
        kth = float(lp[top].min())
        floor = float(lp.max()) - margin
        cand_common = {int(t) for t in top if t != BLANK}
        if root_tokens.size:
            keep = root_tokens[(lp[root_tokens] + lam >= kth) & (lp[root_tokens] >= floor)]
            cand_common.update(int(t) for t in keep)
        nxt: dict[tuple, list] = {}

        def entry(prefix, state):
            e = nxt.get(prefix)
            if e is None:
                e = [NEG_INF, NEG_INF, state[0], state[1], state[2]]
                nxt[prefix] = e
            return e

        blank_lp = float(lp[BLANK])
        for prefix, (pb, pnb, node, partial, bias) in beams.items():
            total = _lse(pb, pnb)
            e = entry(prefix, (node, partial, bias))
            e[0] = _lse(e[0], total + blank_lp)
            last = prefix[-1] if prefix else None
            if last is not None:
                e[1] = _lse(e[1], pnb + float(lp[last]))
            cands = set(cand_common)
            if node != 0:
                cands.update(t for t in trie.children[node] if lp[t] >= floor)
            for c in cands:
                if c == BLANK:
                    continue
                p = float(lp[c])
                new = prefix + (c,)
                ne = nxt.get(new)
                if ne is None:
                    ne = entry(new, _advance(trie, lam, node, partial, bias, c, p >= floor))
                ne[1] = _lse(ne[1], (pb if c == last else total) + p)
        ranked = sorted(nxt.items(), key=lambda kv: _lse(kv[1][0], kv[1][1]) + kv[1][4], reverse=True)
        beams = dict(ranked[:beam])
    best = max(beams.items(), key=lambda kv: _lse(kv[1][0], kv[1][1]) + kv[1][4] - kv[1][3])
    return list(best[0])


def tokens_to_text(ids: list[int], syms: list[str]) -> str:
    return "".join(syms[i] for i in ids).replace("▁", " ").strip()
