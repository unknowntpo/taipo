"""Voice helper process for the native engines (IBus and Fcitx5 on libtaipo_core).

The recognizer needs about 2.6 GB on the N150, so it never lives in the input-method process. The
core spawns this helper on the first hold-to-talk and talks JSON lines. Every request has an id:

    stdin  {"cmd": "start"|"stop"|"cancel", "id": N}
    stdout {"id": N, "text": "..."}            exactly one line per "stop" ("" when nothing was
                                               recognized, or N is not the current recording)
           {"id": N, "error": "busy"|"unavailable"}   a "start" that did not start
           {"error": "id required"}            a command without an integer id: never recorded,
                                               never answered with text; after such a stop the
                                               helper exits (an engine from before request ids
                                               must be restarted after an update)

One recording at a time. The model loads in the background while the first utterance is recorded.
The helper exits on EOF (voice turned off, IME gone), SIGTERM/SIGINT/SIGHUP, or after IDLE_SECONDS
without a command; every exit path stops and reaps the recorder and deletes its temp WAV first.
A recording also ends by itself after voice.MAX_SECONDS.
"""
from __future__ import annotations

import json
import os
import select
import signal
import sys
import threading
import time
from pathlib import Path

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from taipo_linux import config, hardware, voice  # noqa: E402

IDLE_SECONDS = 300
_out = threading.Lock()


def emit(obj: dict) -> None:
    with _out:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()


def make_service() -> voice.VoiceService:
    cfg = config.load()
    hw = hardware.detect()
    provider = hw.provider if cfg.voice_provider == "auto" else cfg.voice_provider
    rec = voice.Recognizer(provider=provider, threads=hw.threads)
    return voice.VoiceService(rec, post=lambda fn, *a: fn(*a))


def lines(fd: int, idle: float, busy: threading.Event):
    """Command lines from `fd`; ends on EOF or after `idle` seconds without input while not busy.
    Raw reads with our own buffer, so a second line already read is never stranded behind select()."""
    buf = b""
    while True:
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            yield line
        ready, _, _ = select.select([fd], [], [], idle)
        if not ready:
            if busy.is_set():
                continue
            return
        chunk = os.read(fd, 4096)
        if not chunk:
            return
        buf += chunk


def reply(rid, **kw) -> None:
    emit({"id": rid, **kw})


def request_id(msg: dict):
    """The integer request id, or None. A core from before request ids sends none; its replies
    would go to whichever session started last, so such commands are refused, not served."""
    rid = msg.get("id")
    return rid if isinstance(rid, int) and not isinstance(rid, bool) and rid >= 0 else None


def _exit_on_signal(signum, frame):
    raise SystemExit(128 + signum)


def run(fd: int | None = None, svc_factory=make_service, idle: float = IDLE_SECONDS) -> int:
    svc = None
    busy = threading.Event()  # transcribing: never exit for idleness while a stop is in flight
    rec_id = None  # id of the recording in progress
    if threading.current_thread() is threading.main_thread():
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, _exit_on_signal)
    voice.sweep_stale_wavs()
    try:
        for line in lines(sys.stdin.fileno() if fd is None else fd, idle, busy):
            try:
                msg = json.loads(line)
                cmd, rid = msg.get("cmd"), request_id(msg)
            except (ValueError, AttributeError):
                continue
            if rid is None:
                if cmd in ("start", "stop"):
                    print("taipo: voice: command without a request id refused; restart the input method",
                          file=sys.stderr, flush=True)
                    emit({"error": "id required"})
                if cmd == "stop":
                    # An old core waits for text after a stop and ignores errors; when the helper
                    # exits it gives that stop "" at once instead of showing 辨識中… until idle exit.
                    return 2
                continue
            if svc is None:
                svc = svc_factory()
                if svc.available():
                    svc.preload()
            if cmd == "start":
                if rec_id is not None or busy.is_set() or getattr(svc, "busy", False):
                    reply(rid, error="busy")
                elif svc.start():
                    rec_id = rid
                else:
                    reply(rid, error="unavailable")
            elif cmd == "stop":
                if rid != rec_id or rec_id is None:
                    reply(rid, text="")
                    continue
                rec_id = None
                busy.set()

                def done(text: str, rid=rid) -> None:
                    reply(rid, text=text or "")
                    busy.clear()
                try:
                    svc.stop(done)
                except Exception as e:  # one text line per stop, always
                    print("taipo: voice:", type(e).__name__, file=sys.stderr, flush=True)
                    done("")
            elif cmd == "cancel":
                if rid == rec_id and rec_id is not None:
                    rec_id = None
                    svc.cancel()
        deadline = time.monotonic() + 60  # EOF mid-transcription: still answer the pending stop
        while busy.is_set() and time.monotonic() < deadline:
            time.sleep(0.05)
        return 0
    finally:
        # EOF, idle, signal or error: the microphone never stays open after the helper.
        if svc is not None:
            try:
                svc.cancel()
            except Exception as e:
                print("taipo: voice cleanup:", type(e).__name__, file=sys.stderr, flush=True)


if __name__ == "__main__":
    sys.exit(run())
