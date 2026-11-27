"""Spec 032 Stage A: SenseVoice front end (WAV -> fbank -> LFR -> CMVN -> ORT logits).

Behavior 4. numpy re-implementation of the kaldi-native-fbank options sherpa-onnx v2.0.3 uses for
SenseVoice (dither 0, hamming, snip_edges, 80 mel bins, low 20 Hz, high = Nyquist, preemph 0.97,
remove DC, power spectrum, log floor FLT_EPSILON) as `fbank_numpy`, and `fbank_knf`, which calls
kaldi-native-fbank 1.23.3 (the library sherpa-onnx uses; approved for Stage A round 2 on 2026-11-24 because it
is already in the uv cache). Round 2 uses `fbank_knf` (default); round 1 used `fbank_numpy`.
Not a script; imported by run.py.
"""
from __future__ import annotations

import wave
from pathlib import Path

import numpy as np

SAMPLE_RATE = 16000
FRAME_LEN = 400   # 25 ms
FRAME_SHIFT = 160  # 10 ms
FFT_LEN = 512
NUM_MEL = 80
LOW_FREQ = 20.0
PREEMPH = 0.97
FLT_EPSILON = float(np.finfo(np.float32).eps)

MODEL_DIR = (Path.home() / "Library" / "Application Support" / "Taipo" / "models"
             / "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09")


def read_wav(path: Path) -> np.ndarray:
    """16 kHz mono int16 PCM -> float64 in int16 units (sherpa-onnx scales by 32768 when normalize_samples=0)."""
    with wave.open(str(path), "rb") as w:
        if w.getframerate() != SAMPLE_RATE or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise ValueError(f"{path.name}: need 16 kHz mono 16-bit PCM")
        raw = w.readframes(w.getnframes())
    return np.frombuffer(raw, dtype="<i2").astype(np.float64)


def _mel(f):
    return 1127.0 * np.log(1.0 + np.asarray(f, dtype=np.float64) / 700.0)


def _mel_banks() -> np.ndarray:
    n_fft_bins = FFT_LEN // 2
    nyquist = SAMPLE_RATE / 2
    mel_low, mel_high = _mel(LOW_FREQ), _mel(nyquist)
    delta = (mel_high - mel_low) / (NUM_MEL + 1)
    mels = _mel(np.arange(n_fft_bins) * (SAMPLE_RATE / FFT_LEN))
    w = np.zeros((NUM_MEL, n_fft_bins + 1))
    for b in range(NUM_MEL):
        left, center, right = mel_low + b * delta, mel_low + (b + 1) * delta, mel_low + (b + 2) * delta
        up = (mels > left) & (mels <= center)
        down = (mels > center) & (mels < right)
        w[b, :n_fft_bins][up] = (mels[up] - left) / (center - left)
        w[b, :n_fft_bins][down] = (right - mels[down]) / (right - center)
    return w


_BANKS = _mel_banks()
_WINDOW = 0.54 - 0.46 * np.cos(2 * np.pi * np.arange(FRAME_LEN) / (FRAME_LEN - 1))


def fbank_numpy(samples: np.ndarray) -> np.ndarray:
    n = len(samples)
    if n < FRAME_LEN:
        return np.zeros((0, NUM_MEL), np.float32)
    t = 1 + (n - FRAME_LEN) // FRAME_SHIFT
    idx = np.arange(t)[:, None] * FRAME_SHIFT + np.arange(FRAME_LEN)[None, :]
    x = samples[idx]
    x = x - x.mean(axis=1, keepdims=True)
    x = np.concatenate([x[:, :1] * (1 - PREEMPH), x[:, 1:] - PREEMPH * x[:, :-1]], axis=1)
    x = x * _WINDOW
    spec = np.fft.rfft(x, n=FFT_LEN, axis=1)
    power = spec.real ** 2 + spec.imag ** 2
    energy = power @ _BANKS.T
    return np.log(np.maximum(energy, FLT_EPSILON)).astype(np.float32)


def fbank_knf(samples: np.ndarray) -> np.ndarray:
    import kaldi_native_fbank as knf
    o = knf.FbankOptions()
    o.frame_opts.dither = 0
    o.frame_opts.samp_freq = SAMPLE_RATE
    o.frame_opts.window_type = "hamming"
    o.frame_opts.snip_edges = True
    o.mel_opts.num_bins = NUM_MEL
    o.mel_opts.high_freq = 0
    f = knf.OnlineFbank(o)
    f.accept_waveform(SAMPLE_RATE, samples.astype(np.float32).tolist())
    f.input_finished()
    if f.num_frames_ready == 0:
        return np.zeros((0, NUM_MEL), np.float32)
    return np.stack([f.get_frame(i) for i in range(f.num_frames_ready)]).astype(np.float32)


FBANKS = {"knf": fbank_knf, "numpy": fbank_numpy}


class SenseVoice:
    """One ORT session; `logits(samples)` returns float32 [T+4, vocab]."""

    def __init__(self, model_dir: Path = MODEL_DIR, threads: int = 4, fbank: str = "knf"):
        self.fbank = FBANKS[fbank]
        import onnxruntime as ort
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        self.sess = ort.InferenceSession(str(model_dir / "model.int8.onnx"), so,
                                         providers=["CPUExecutionProvider"])
        meta = self.sess.get_modelmeta().custom_metadata_map
        self.lfr_m, self.lfr_n = int(meta["lfr_window_size"]), int(meta["lfr_window_shift"])
        self.neg_mean = np.array([float(v) for v in meta["neg_mean"].split(",")], np.float32)
        self.inv_std = np.array([float(v) for v in meta["inv_stddev"].split(",")], np.float32)
        if int(meta["normalize_samples"]) != 0:
            raise ValueError("expected normalize_samples=0")
        self.lang_id, self.tn_id = int(meta["lang_zh"]), int(meta["with_itn"])
        self.ort_version = ort.__version__

    def lfr(self, x: np.ndarray) -> np.ndarray:
        # sherpa-onnx v2.0.3 lfr.cc: left-pad (m-1)/2 copies of frame 0, right-pad with the last frame,
        # ceil(T/n) output frames.
        t = x.shape[0]
        out_t = 1 + (t - 1) // self.lfr_n
        left = (self.lfr_m - 1) // 2
        idx = np.clip(np.arange(out_t)[:, None] * self.lfr_n - left + np.arange(self.lfr_m)[None, :], 0, t - 1)
        return x[idx].reshape(out_t, -1)

    def features(self, samples: np.ndarray) -> np.ndarray:
        return ((self.lfr(self.fbank(samples)) + self.neg_mean) * self.inv_std).astype(np.float32)

    def logits(self, samples: np.ndarray) -> np.ndarray:
        feat = self.features(samples)
        out = self.sess.run(None, {
            "x": feat[None], "x_length": np.array([feat.shape[0]], np.int32),
            "language": np.array([self.lang_id], np.int32),
            "text_norm": np.array([self.tn_id], np.int32)})[0][0]
        if out.shape[0] != feat.shape[0] + 4:
            raise ValueError("unexpected logits frame count")
        if not np.all(np.isfinite(out)):
            raise ValueError("non-finite logits")
        return out


def load_tokens(model_dir: Path = MODEL_DIR) -> list[str]:
    syms: dict[int, str] = {}
    for line in open(model_dir / "tokens.txt", encoding="utf-8"):
        sym, idx = line.rstrip("\n").rsplit(" ", 1)
        syms[int(idx)] = sym
    return [syms[i] for i in range(len(syms))]
