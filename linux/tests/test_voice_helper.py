"""taipo-voice-helper protocol (the native core's voice subprocess)."""
import io
import json
import os
import threading
import time

from taipo_linux import voice_helper


class FakeSvc:
    def __init__(self, text="語音結果", ok=True, boom=False):
        self.text, self.ok, self.boom = text, ok, boom
        self.calls = []

    def available(self): return self.ok
    def preload(self): self.calls.append("preload")

    def start(self):
        self.calls.append("start")
        return self.ok

    def stop(self, done):
        self.calls.append("stop")
        if self.boom:
            raise RuntimeError("x")
        threading.Thread(target=lambda: (time.sleep(0.05), done(self.text))).start()

    def cancel(self): self.calls.append("cancel")


def drive(cmds, svc, idle=5.0):
    r, w = os.pipe()
    out = io.StringIO()
    old = voice_helper.sys.stdout
    voice_helper.sys.stdout = out
    try:
        os.write(w, "".join(json.dumps({"cmd": c, "id": i}) + "\n" for c, i in cmds).encode())  # one chunk
        os.close(w)
        t0 = time.time()
        rc = voice_helper.run(fd=r, svc_factory=lambda: svc, idle=idle)
        time.sleep(0.15)  # let the transcription thread finish
        return rc, [json.loads(x) for x in out.getvalue().splitlines()], time.time() - t0
    finally:
        voice_helper.sys.stdout = old
        os.close(r)


def test_one_text_line_per_stop_even_when_batched():
    svc = FakeSvc()
    rc, out, took = drive([("start", 1), ("stop", 1), ("start", 2), ("cancel", 2)], svc)
    # start 2 arrives while 1 is still transcribing: one request in flight at a time.
    assert rc == 0 and out == [{"id": 2, "error": "busy"}, {"id": 1, "text": "語音結果"}]
    assert svc.calls == ["preload", "start", "stop", "cancel"]  # cancel 2 ignored; exit cleanup
    assert took < 2  # EOF ends the helper; batched lines are not stranded


def test_stop_failure_still_answers_empty_text():
    rc, out, _ = drive([("start", 1), ("stop", 1)], FakeSvc(boom=True))
    assert out == [{"id": 1, "text": ""}]


def test_unavailable_start_reports_error():
    rc, out, _ = drive([("start", 3)], FakeSvc(ok=False))
    assert out == [{"id": 3, "error": "unavailable"}]


def test_stale_ids_are_answered_and_ignored():
    svc = FakeSvc()
    rc, out, _ = drive([("start", 1), ("cancel", 9), ("stop", 2), ("stop", 1)], svc)
    assert out == [{"id": 2, "text": ""}, {"id": 1, "text": "語音結果"}]
    assert svc.calls == ["preload", "start", "stop", "cancel"]  # cancel 9 ignored; exit cleanup


def test_idle_exit():
    r, w = os.pipe()
    t0 = time.time()
    assert voice_helper.run(fd=r, svc_factory=FakeSvc, idle=0.2) == 0
    assert time.time() - t0 < 1.5
    os.close(r)
    os.close(w)


def test_commands_without_an_id_are_refused():
    # audit 2fb331d P0-2: an engine from before request ids routes a reply to whichever session
    # started last. The helper never records for it and never sends it text.
    r, w = os.pipe()
    out = io.StringIO()
    old = voice_helper.sys.stdout
    voice_helper.sys.stdout = out
    svc = FakeSvc()
    try:
        os.write(w, b'{"cmd": "start"}\n{"cmd": "start", "id": "1"}\n{"cmd": "start", "id": true}\n'
                    b'{"cmd": "cancel"}\n{"cmd": "stop"}\n{"cmd": "start", "id": 5}\n')
        os.close(w)
        rc = voice_helper.run(fd=r, svc_factory=lambda: svc, idle=5.0)
        time.sleep(0.15)
    finally:
        voice_helper.sys.stdout = old
        os.close(r)
    assert [json.loads(x) for x in out.getvalue().splitlines()] == [{"error": "id required"}] * 4
    assert "start" not in svc.calls and "stop" not in svc.calls
    # After an id-less stop the helper exits (the old core then gives that stop "" at once).
    assert rc == 2
