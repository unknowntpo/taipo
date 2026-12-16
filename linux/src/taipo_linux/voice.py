"""Opt-in offline voice: PipeWire/PulseAudio recorder + sherpa-onnx Qwen3-ASR recognizer.

Nothing here runs unless `voice_enabled` is true in config (default false) AND the model has been
downloaded and verified. `sherpa_onnx` is imported lazily, so the engine starts and types normally
when the package or the model is missing. Recognition runs on a worker thread; the result returns
through `post` (GLib.idle_add in the engine) and the engine commits it with `commit_text`.
"""
from __future__ import annotations

import array
import functools
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import wave
from pathlib import Path
from typing import Callable

from . import voice_models

SAMPLE_RATE = 16000
MAX_SECONDS = 25  # Qwen3-ASR max_total_len 512: a 30 s clip already loses text on the N150 test clip
MIN_SECONDS = 0.3


# ---------------------------------------------------------------- recorder
def recorder_command(path: Path, which=shutil.which) -> list[str] | None:
    """pw-record (PipeWire) preferred, parecord (PulseAudio) as fallback. 16 kHz mono s16 WAV."""
    if which("pw-record"):
        return ["pw-record", "--rate", str(SAMPLE_RATE), "--channels", "1", "--format", "s16", str(path)]
    if which("parecord"):
        return ["parecord", f"--rate={SAMPLE_RATE}", "--channels=1", "--format=s16le",
                "--file-format=wav", str(path)]
    return None


PR_SET_PDEATHSIG = 1


def _load_prctl():
    """libc prctl, resolved once at import (never inside the forked child: no imports there)."""
    if not sys.platform.startswith("linux"):
        return None
    try:
        import ctypes
        f = ctypes.CDLL(None, use_errno=True).prctl
        f.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong]
        f.restype = ctypes.c_int
        return f
    except (OSError, AttributeError):
        return None


_PRCTL = _load_prctl()
_SIGKILL = int(signal.SIGKILL)


def _die_with_parent(parent_pid: int) -> None:
    """preexec_fn (Linux): the recorder gets SIGKILL, which it cannot catch or ignore, when the
    helper that started it dies, even by SIGKILL. `parent_pid` is the helper's pid, read before
    fork: if the helper already died (the child was re-parented) or prctl fails, the recorder never
    starts. Only pre-resolved calls run here, no imports or allocation-heavy work."""
    if _PRCTL is None or _PRCTL(PR_SET_PDEATHSIG, _SIGKILL, 0, 0, 0) != 0:
        os._exit(127)
    if os.getppid() != parent_pid:
        os._exit(127)


WAV_PREFIX = "taipo-voice-"


def sweep_stale_wavs(max_age: float = MAX_SECONDS + 60) -> None:
    """Remove our temp WAVs left by a helper that was killed (SIGKILL cannot run cleanup)."""
    d = Path(os.environ.get("XDG_RUNTIME_DIR") or tempfile.gettempdir())
    now = time.time()
    try:
        for f in d.glob(WAV_PREFIX + "*.wav"):
            try:
                st = f.lstat()
                if st.st_uid == os.getuid() and now - st.st_mtime > max_age:
                    f.unlink()
            except OSError:
                pass
    except OSError:
        pass


class Recorder:
    """Records to a private temp WAV under $XDG_RUNTIME_DIR; stop() ends the process with SIGINT
    (so the WAV header is finalized) and returns float32 samples in [-1, 1]. The recording ends by
    itself after `max_seconds` (SIGINT, SIGTERM, SIGKILL from a timer, then reaped), so a missed
    stop can never keep the microphone open."""

    def __init__(self, popen=subprocess.Popen, which=shutil.which, max_seconds: float | None = None):
        self.popen, self.which = popen, which
        self.max_seconds = MAX_SECONDS if max_seconds is None else max_seconds
        self.proc = None
        self.path: Path | None = None
        self.t0 = 0.0
        self.lock = threading.Lock()
        self.cap: threading.Timer | None = None

    def available(self) -> bool:
        return recorder_command(Path("x.wav"), self.which) is not None

    def recording(self) -> bool:
        return self.proc is not None

    def start(self) -> bool:
        with self.lock:
            if self.proc is not None:
                return True
            run = os.environ.get("XDG_RUNTIME_DIR") or tempfile.gettempdir()
            fd, p = tempfile.mkstemp(prefix=WAV_PREFIX, suffix=".wav", dir=run)
            os.close(fd)
            self.path = Path(p)
            cmd = recorder_command(self.path, self.which)
            if not cmd:
                self._cleanup()
                return False
            kw = dict(stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if self.popen is subprocess.Popen and sys.platform.startswith("linux"):
                if _PRCTL is None:  # no parent-death signal: a killed helper could leave it running
                    self._cleanup()
                    return False
                parent_pid = os.getpid()  # before fork: the child checks it is still ours
                kw["preexec_fn"] = functools.partial(_die_with_parent, parent_pid)
            try:
                self.proc = self.popen(cmd, **kw)
            except OSError:
                self._cleanup()
                return False
            self.t0 = time.monotonic()
            proc = self.proc
            self.cap = threading.Timer(self.max_seconds, self._cap, args=(proc,))
            self.cap.daemon = True
            self.cap.start()
            return True

    def _cap(self, proc) -> None:
        """Recording cap: SIGINT (finalizes the WAV; stop() still reads it), then SIGTERM, then
        SIGKILL, and reap. A recorder that ignores SIGINT and SIGTERM still dies within END_SECONDS."""
        with self.lock:
            if self.proc is not proc:
                return
        _end(proc, signal.SIGINT)

    def _take(self):
        with self.lock:
            proc, self.proc = self.proc, None
            if self.cap is not None:
                self.cap.cancel()
                self.cap = None
            return proc

    def stop(self) -> tuple[list[float], int]:
        proc = self._take()
        if proc is None:
            return [], SAMPLE_RATE
        _end(proc, signal.SIGINT)
        try:
            return read_wav(self.path) if self.path else ([], SAMPLE_RATE)
        finally:
            self._cleanup()

    def cancel(self) -> None:
        proc = self._take()
        if proc is not None:
            _end(proc, signal.SIGTERM)
        self._cleanup()

    def _cleanup(self) -> None:
        if self.path:
            self.path.unlink(missing_ok=True)
            self.path = None


def _signal(proc, sig) -> None:
    try:
        poll = getattr(proc, "poll", None)
        if poll is None or poll() is None:
            proc.send_signal(sig) if sig != signal.SIGKILL else proc.kill()
    except (OSError, ValueError):
        pass


# Grace after each signal in _end. The sum (END_SECONDS) must stay below the time the core gives
# the helper to exit before it sends SIGTERM (service.rs HELPER_EXIT_GRACE), so a cancel on EOF
# always finishes its escalation; a SIGKILLed helper takes the recorder with it (PDEATHSIG).
END_STEPS = (1.0, 0.5, 1.0)
END_SECONDS = sum(END_STEPS)


def _end(proc, first) -> None:
    """`first` (SIGINT/SIGTERM), then SIGTERM, then SIGKILL; always reaps."""
    for sig, wait in zip((first, signal.SIGTERM, signal.SIGKILL), END_STEPS):
        _signal(proc, sig)
        try:
            proc.wait(timeout=wait)
            return
        except Exception:
            continue


def read_wav(path: Path) -> tuple[list[float], int]:
    """16-bit PCM WAV -> (float samples, sample rate). Mono mixdown; sherpa-onnx resamples."""
    try:
        with wave.open(str(path), "rb") as w:
            if w.getsampwidth() != 2:
                return [], SAMPLE_RATE
            ch, rate, frames = w.getnchannels(), w.getframerate(), w.readframes(w.getnframes())
    except (OSError, EOFError, wave.Error):
        return [], SAMPLE_RATE
    pcm = array.array("h")
    pcm.frombytes(frames[: len(frames) // 2 * 2])
    if sys.byteorder == "big":
        pcm.byteswap()
    if ch > 1:
        pcm = array.array("h", (int(sum(pcm[i:i + ch]) / ch) for i in range(0, len(pcm) - ch + 1, ch)))
    return [s / 32768.0 for s in pcm], rate


def write_wav(path: Path, samples, rate: int = SAMPLE_RATE) -> None:
    pcm = array.array("h", (max(-32768, min(32767, int(s * 32767))) for s in samples))
    if sys.byteorder == "big":
        pcm.byteswap()
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm.tobytes())


# ---------------------------------------------------------------- recognizer
def sherpa_available() -> bool:
    try:
        import importlib.util
        return importlib.util.find_spec("sherpa_onnx") is not None
    except (ImportError, ValueError):
        return False


class Recognizer:
    """Lazy sherpa-onnx Qwen3-ASR wrapper. Tries CUDA when asked/auto-detected, falls back to CPU."""

    def __init__(self, model_dir: Path | None = None, provider: str = "cpu", threads: int = 4, loader=None):
        self.dir = model_dir or voice_models.model_dir()
        self.provider, self.threads = provider, threads
        self.custom_loader = loader is not None
        self.loader = loader or self._sherpa_loader
        self.rec = None
        self.used_provider: str | None = None
        self.lock = threading.Lock()

    def ready(self) -> bool:
        return voice_models.is_ready(self.dir) and (self.custom_loader or sherpa_available())

    def _sherpa_loader(self, provider: str):
        import sherpa_onnx  # lazy: optional dependency
        d = self.dir
        return sherpa_onnx.OfflineRecognizer.from_qwen3_asr(
            conv_frontend=str(d / "conv_frontend.onnx"), encoder=str(d / "encoder.int8.onnx"),
            decoder=str(d / "decoder.int8.onnx"), tokenizer=str(d / "tokenizer"),
            num_threads=self.threads, provider=provider, max_total_len=512, max_new_tokens=128,
            temperature=1e-6, top_p=1.0, seed=42)

    def load(self):
        if self.rec is None:
            order = ["cuda", "cpu"] if self.provider == "cuda" else ["cpu"]
            err = None
            for p in order:
                try:
                    self.rec, self.used_provider = self.loader(p), p
                    break
                except Exception as e:  # CUDA build missing or driver mismatch: fall back
                    err = e
            if self.rec is None:
                raise RuntimeError(f"voice model failed to load: {err}")
        return self.rec

    def transcribe(self, samples, rate: int = SAMPLE_RATE) -> str:
        with self.lock:
            rec = self.load()
            s = rec.create_stream()
            s.accept_waveform(rate, samples)
            rec.decode_stream(s)
            return s.result.text.strip()


# ---------------------------------------------------------------- Traditional Chinese (Taiwan)
_s2twp = None


def to_traditional_tw(text: str) -> str:
    """OpenCC s2twp (Simplified -> Taiwan Traditional with Taiwan phrasing), as on macOS/iOS.
    Optional dependency `opencc`; without it the text is returned unchanged."""
    global _s2twp
    if not text:
        return text
    if _s2twp is None:
        try:
            import opencc  # lazy
            _s2twp = opencc.OpenCC("s2twp").convert
        except Exception:
            _s2twp = False
    return _s2twp(text) if _s2twp else text


# ---------------------------------------------------------------- service used by the composer
class VoiceService:
    """Composer `Voice` protocol: start/stop/cancel recording, transcribe off the UI thread."""

    def __init__(self, recognizer: Recognizer, recorder: Recorder | None = None, post=None, on_error=None,
                 postprocess=to_traditional_tw):
        self.recognizer = recognizer
        self.postprocess = postprocess
        self.recorder = recorder or Recorder()
        self.post = post or (lambda fn, *a: fn(*a))
        self.on_error = on_error or (lambda msg: print("taipo: voice:", msg, file=sys.stderr, flush=True))
        self.busy = False

    def available(self) -> bool:
        return self.recorder.available() and self.recognizer.ready()

    def start(self) -> bool:
        if self.busy:
            return False
        return self.recorder.start()

    def recording(self) -> bool:
        f = getattr(self.recorder, "recording", None)
        return bool(f and f())

    def stop(self, done: Callable[[str], None]) -> None:
        samples, rate = self.recorder.stop()
        if len(samples) < MIN_SECONDS * rate:
            self.post(done, "")
            return
        samples = samples[: MAX_SECONDS * rate]
        self.busy = True

        def work():
            text = ""
            try:
                text = self.postprocess(self.recognizer.transcribe(samples, rate))
            except Exception as e:  # never crash the engine
                self.on_error(type(e).__name__)
            finally:
                self.busy = False
            self.post(done, text)
        threading.Thread(target=work, daemon=True, name="taipo-voice").start()

    def cancel(self) -> None:
        self.recorder.cancel()

    def preload(self) -> None:
        """Load the model in the background so the first utterance is not slowed by loading."""
        def work():
            try:
                self.recognizer.load()
            except Exception as e:
                self.on_error(type(e).__name__)
        threading.Thread(target=work, daemon=True, name="taipo-voice-load").start()
