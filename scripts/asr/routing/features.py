# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy==2.5.5", "onnxruntime==1.32.0", "kaldi-native-fbank==1.23.3"]
# ///
"""Two-stage routing simulation (future Spec 034): SenseVoice sentence-confidence features.

Usage: uv run --offline scripts/asr/routing/features.py EVALDIR OUT_JSONL
EVALDIR holds sentences.tsv and <id>.wav (see scripts/asr/ctc_bias/make_sets.py). Same front end and
decoder as Spec 032 Stage A round 2 (kaldi-native-fbank, greedy from frame 4). Only decode-time information:
- tok_post_min / tok_post_mean / tok_post_p10: posterior (softmax) of each emitted token, taken as the
  highest probability of that token over the frames of its argmax run;
- frame_entropy_mean: mean softmax entropy (nats) over frames 4..T+3;
- ascii_share: emitted tokens that contain an ASCII letter / emitted tokens;
- n_tokens, n_frames, audio_s.
Writes numbers only (no text), plus a SHA-256 of the greedy token ids for a consistency check.
"""
from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ctc_bias"))
import decoder as D  # noqa: E402
import frontend as F  # noqa: E402


def features(logits: np.ndarray, syms: list[str]) -> dict:
    lp = D.log_softmax(logits[D.TAG_FRAMES:].astype(np.float64))
    p = np.exp(lp)
    am = lp.argmax(-1)
    ent = -(p * lp).sum(-1)
    posts, ids, prev, best = [], [], -1, 0.0
    for t, a in enumerate(am):
        a = int(a)
        if a != prev:
            if prev not in (-1, D.BLANK):
                posts.append(best)
            best = 0.0
        if a != D.BLANK:
            best = max(best, float(p[t, a]))
            if a != prev:
                ids.append(a)
        prev = a
    if prev not in (-1, D.BLANK):
        posts.append(best)
    assert ids == D.greedy_frame4(logits)
    ascii_tok = sum(any(c.isascii() and c.isalpha() for c in syms[i]) for i in ids)
    n = len(ids)
    return {
        "tok_post_min": min(posts) if posts else 1.0,
        "tok_post_mean": float(np.mean(posts)) if posts else 1.0,
        "tok_post_p10": float(np.percentile(posts, 10)) if posts else 1.0,
        "frame_entropy_mean": float(ent.mean()) if len(ent) else 0.0,
        "ascii_share": ascii_tok / n if n else 0.0,
        "n_tokens": n,
        "n_frames": int(lp.shape[0]),
        "ids_sha": hashlib.sha256(json.dumps(ids).encode()).hexdigest()[:16],
    }


def main() -> None:
    evaldir, out = Path(sys.argv[1]), Path(sys.argv[2])
    ids = [ln.split("\t", 1)[0] for ln in (evaldir / "sentences.tsv").read_text(encoding="utf-8").splitlines() if ln]
    sv, syms = F.SenseVoice(threads=4, fbank="knf"), F.load_tokens()
    with out.open("w") as f:
        for uid in ids:
            s = F.read_wav(evaldir / f"{uid}.wav")
            row = {"id": uid, "audio_s": len(s) / F.SAMPLE_RATE, **features(sv.logits(s), syms)}
            f.write(json.dumps(row) + "\n")
    print(f"{evaldir.name}: {len(ids)} sentences -> features")


if __name__ == "__main__":
    main()
