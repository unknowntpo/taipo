"""Opt-in voice: recorder, recognizer wrapper, service, model manager. Mocked by default; the real
Qwen3-ASR check runs only when TAIPO_VOICE_MODEL_DIR and TAIPO_VOICE_WAV are set."""
import hashlib
import io
import math
import os
import signal
import threading
from pathlib import Path

import pytest

from taipo_linux import voice, voice_models
from taipo_linux.voice_models import ModelFile


# ------------------------------------------------------------------ recorder
def test_recorder_prefers_pipewire_then_pulse():
    p = Path("/run/x.wav")
    assert voice.recorder_command(p, lambda n: "/usr/bin/" + n)[0] == "pw-record"
    assert voice.recorder_command(p, lambda n: "/usr/bin/parecord" if n == "parecord" else None)[0] == "parecord"
    assert voice.recorder_command(p, lambda n: None) is None


class FakeProc:
    def __init__(self, cmd, **kw):
        self.path, self.signals, self.killed = Path(cmd[-1]), [], False

    def send_signal(self, s):
        self.signals.append(s)
        voice.write_wav(self.path, [math.sin(i / 10) * 0.5 for i in range(16000)])

    def wait(self, timeout=None):
        return 0

    def kill(self):
        self.killed = True


def test_recorder_sigint_stop_reads_wav_and_cleans_up():
    procs = []
    r = voice.Recorder(popen=lambda cmd, **kw: procs.append(FakeProc(cmd)) or procs[-1], which=lambda n: "/x/" + n)
    assert r.start()
    path = r.path
    assert str(path).startswith(os.environ["XDG_RUNTIME_DIR"])
    samples, rate = r.stop()
    assert procs[0].signals == [signal.SIGINT] and rate == 16000 and len(samples) == 16000
    assert not path.exists()


def test_recorder_cancel_kills_and_removes():
    procs = []
    r = voice.Recorder(popen=lambda cmd, **kw: procs.append(FakeProc(cmd)) or procs[-1], which=lambda n: "/x/" + n)
    r.start()
    path = r.path
    r.cancel()
    assert procs[0].signals == [signal.SIGTERM] and not path.exists()


def test_recorder_without_tools_fails_cleanly():
    r = voice.Recorder(which=lambda n: None)
    assert not r.available() and r.start() is False


def test_wav_roundtrip_keeps_rate(tmp_path):
    voice.write_wav(tmp_path / "a.wav", [0.0, 0.5, -0.5], rate=44100)
    s, rate = voice.read_wav(tmp_path / "a.wav")
    assert rate == 44100 and len(s) == 3 and abs(s[1] - 0.5) < 1e-3
    assert voice.read_wav(tmp_path / "missing.wav") == ([], 16000)


# ------------------------------------------------------------------ recognizer
class FakeStream:
    def __init__(self):
        self.result = type("R", (), {"text": " 你好 "})()

    def accept_waveform(self, rate, samples):
        self.rate, self.n = rate, len(samples)


class FakeRec:
    def create_stream(self):
        return FakeStream()

    def decode_stream(self, s):
        pass


def _ready_dir(tmp_path):
    d = tmp_path / voice_models.MODEL_ID
    for f in voice_models.FILES:
        p = d / f.rel
        p.parent.mkdir(parents=True, exist_ok=True)
        with p.open("wb") as fh:
            fh.truncate(f.size)  # sparse file with the right size
    (d / voice_models.VERIFIED).write_text(voice_models.fingerprint(), encoding="utf-8")
    return d


def test_recognizer_cuda_falls_back_to_cpu(tmp_path):
    tried = []

    def loader(p):
        tried.append(p)
        if p == "cuda":
            raise RuntimeError("no CUDA provider")
        return FakeRec()
    r = voice.Recognizer(_ready_dir(tmp_path), provider="cuda", loader=loader)
    assert r.ready()
    assert r.transcribe([0.0] * 16000) == "你好"
    assert tried == ["cuda", "cpu"] and r.used_provider == "cpu"


def test_recognizer_not_ready_without_model(tmp_path):
    r = voice.Recognizer(tmp_path / "none", loader=lambda p: FakeRec())
    assert not r.ready()


def test_recognizer_load_failure_raises_runtime_error(tmp_path):
    r = voice.Recognizer(tmp_path, loader=lambda p: (_ for _ in ()).throw(OSError("bad")))
    with pytest.raises(RuntimeError):
        r.load()


def test_missing_sherpa_is_not_ready(tmp_path, monkeypatch):
    monkeypatch.setattr(voice, "sherpa_available", lambda: False)
    r = voice.Recognizer(_ready_dir(tmp_path))
    assert not r.ready()


# ------------------------------------------------------------------ service
class FakeRecorder:
    def __init__(self, n=16000):
        self.n, self.started, self.cancelled = n, 0, 0

    def available(self): return True
    def start(self):
        self.started += 1
        return True

    def stop(self): return [0.1] * self.n, 16000
    def cancel(self): self.cancelled += 1


def _service(tmp_path, n=16000, text_fn=None, post=None):
    class R:
        def ready(self): return True
        def transcribe(self, s, rate=16000): return text_fn(s) if text_fn else "简体软件"
    return voice.VoiceService(R(), FakeRecorder(n), post=post, postprocess=lambda t: t.replace("简体软件", "簡體軟體"))


def test_service_transcribes_on_worker_and_posts(tmp_path):
    got, ev = [], threading.Event()
    svc = _service(tmp_path)
    assert svc.available() and svc.start()
    svc.stop(lambda t: (got.append(t), ev.set()))
    assert ev.wait(5) and got == ["簡體軟體"]


def test_service_too_short_posts_empty(tmp_path):
    got = []
    svc = _service(tmp_path, n=100)
    svc.start()
    svc.stop(got.append)
    assert got == [""]


def test_service_recognizer_crash_never_raises(tmp_path):
    got, ev = [], threading.Event()
    svc = _service(tmp_path, text_fn=lambda s: 1 / 0)
    svc.on_error = lambda m: None
    svc.start()
    svc.stop(lambda t: (got.append(t), ev.set()))
    assert ev.wait(5) and got == [""] and not svc.busy


def test_traditional_conversion_passthrough_without_opencc(monkeypatch):
    monkeypatch.setattr(voice, "_s2twp", False)
    assert voice.to_traditional_tw("软件") == "软件"
    assert voice.to_traditional_tw("") == ""


def test_traditional_conversion_with_opencc(monkeypatch):
    pytest.importorskip("opencc")
    monkeypatch.setattr(voice, "_s2twp", None)
    assert voice.to_traditional_tw("软件和鼠标") == "軟體和滑鼠"


# ------------------------------------------------------------------ model manager
def _files(blobs):
    return tuple(ModelFile(name, hashlib.sha256(b).hexdigest(), len(b)) for name, b in blobs.items())


class Resp(io.BytesIO):
    def __init__(self, data, status):
        super().__init__(data)
        self.status = status

    def __enter__(self): return self
    def __exit__(self, *a): self.close()


def _opener(blobs, log):
    def op(url, start):
        name = url.split("/resolve/main/")[-1] if "/resolve/main/" in url else url.split("base/")[-1]
        log.append((name, start))
        return Resp(blobs[name][start:], 206 if start else 200)
    return op


def test_download_resume_verify_marker(tmp_path):
    blobs = {"a.onnx": b"A" * 3000, "tok/v.json": b"{}" * 10}
    files, log = _files(blobs), []
    d = tmp_path / voice_models.MODEL_ID
    (d / "tok").mkdir(parents=True)
    (d / "a.onnx.part").write_bytes(b"A" * 1000)  # interrupted earlier
    voice_models.download(d, files=files, base_url="base/", opener=_opener(blobs, log))
    assert ("a.onnx", 1000) in log  # resumed with Range
    assert (d / "a.onnx").read_bytes() == blobs["a.onnx"] and not (d / "a.onnx.part").exists()
    assert (d / voice_models.VERIFIED).is_file()


def test_download_bad_hash_removes_part_and_no_marker(tmp_path):
    blobs = {"a.onnx": b"A" * 100}
    files = (ModelFile("a.onnx", "0" * 64, 100),)
    d = tmp_path / voice_models.MODEL_ID
    with pytest.raises(voice_models.DownloadError):
        voice_models.download(d, files=files, base_url="base/", opener=_opener(blobs, []))
    assert not (d / "a.onnx.part").exists() and not (d / voice_models.VERIFIED).exists()


def test_download_cancel_keeps_part(tmp_path):
    blobs = {"a.onnx": b"A" * (3 << 20)}
    d = tmp_path / voice_models.MODEL_ID
    calls = []
    with pytest.raises(voice_models.Cancelled):
        voice_models.download(d, files=_files(blobs), base_url="base/", opener=_opener(blobs, []),
                              cancel=lambda: calls.append(1) or len(calls) > 1)
    assert (d / "a.onnx.part").stat().st_size == 1 << 20


def test_download_refuses_without_disk_space(tmp_path, monkeypatch):
    monkeypatch.setattr(voice_models.shutil, "disk_usage", lambda p: type("U", (), {"free": 10})())
    with pytest.raises(voice_models.DownloadError):
        voice_models.download(tmp_path / voice_models.MODEL_ID, files=_files({"a": b"x" * 100}),
                              base_url="base/", opener=_opener({"a": b"x" * 100}, []))


def test_ready_status_verify_delete(tmp_path):
    d = _ready_dir(tmp_path)
    assert voice_models.is_ready(d) and voice_models.status(d)["ready"]
    (d / voice_models.VERIFIED).write_text("old manifest\n", encoding="utf-8")
    assert not voice_models.is_ready(d)
    (d / "decoder.int8.onnx").unlink()  # keep the test fast: only hash the 44 MB file
    (d / "encoder.int8.onnx").unlink()
    bad = voice_models.verify(d)
    assert {"conv_frontend.onnx", "decoder.int8.onnx", "encoder.int8.onnx"} <= set(bad)  # zero-filled file fails SHA-256
    voice_models.delete(d)
    assert not d.exists()


def test_manifest_matches_ios_bundle():
    assert voice_models.UPSTREAM_REPO == "csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25"
    assert len(voice_models.FILES) == 6 and 0.9e9 < voice_models.TOTAL_BYTES < 1.0e9
    assert str(voice_models.model_dir()).endswith("taipo/models/qwen3-asr-0.6b-int8")


# ------------------------------------------------------------------ real model (opt-in)
@pytest.mark.skipif(not (os.environ.get("TAIPO_VOICE_MODEL_DIR") and os.environ.get("TAIPO_VOICE_WAV")),
                    reason="set TAIPO_VOICE_MODEL_DIR and TAIPO_VOICE_WAV for the real Qwen3-ASR check")
def test_real_qwen3_asr_transcription():
    pytest.importorskip("sherpa_onnx")
    samples, rate = voice.read_wav(Path(os.environ["TAIPO_VOICE_WAV"]))
    samples = samples[: 5 * rate]
    r = voice.Recognizer(Path(os.environ["TAIPO_VOICE_MODEL_DIR"]), provider="cpu", threads=4)
    assert r.ready()
    text = voice.to_traditional_tw(r.transcribe(samples, rate))
    assert "廣西壯族自治區" in text, text
