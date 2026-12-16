"""taipo-voice-helper as a real child process with a stub `pw-record` on PATH (audit 7817da1 P0-1).

The helper must never leave a recorder running: not on EOF, idle exit, SIGTERM, SIGKILL (Linux,
PR_SET_PDEATHSIG) or a missed stop (the 25 s cap, shortened here). The stub recorder writes its pid
and logs the signals it gets; the recognizer is a fake, everything else is the real helper code.
"""
import json
import os
import signal
import subprocess
import sys
import textwrap
import time
from pathlib import Path

import pytest

SRC = Path(__file__).resolve().parent.parent / "src"

RECORDER = """#!/bin/sh
echo $$ > "$TAIPO_TEST_DIR/rec.pid"
trap 'echo INT >> "$TAIPO_TEST_DIR/rec.sig"; exit 0' INT
trap 'echo TERM >> "$TAIPO_TEST_DIR/rec.sig"; exit 0' TERM
while :; do sleep 0.05; done
"""

# audit 2fb331d P0-1: a recorder that ignores SIGINT and SIGTERM. Only SIGKILL ends it.
STUBBORN = """#!/bin/sh
echo $$ > "$TAIPO_TEST_DIR/rec.pid"
trap 'echo INT >> "$TAIPO_TEST_DIR/rec.sig"' INT
trap 'echo TERM >> "$TAIPO_TEST_DIR/rec.sig"' TERM
while :; do sleep 0.05; done
"""

WRAPPER = textwrap.dedent("""
    import sys
    sys.path.insert(0, {src!r})
    from taipo_linux import voice, voice_helper
    class Rec:
        def ready(self): return True
        def load(self): return self
        def transcribe(self, s, rate=16000): return "語音"
    def recorder():
        try:
            return voice.Recorder(max_seconds={cap})
        except TypeError:  # pre-cap Recorder (red run on the old code)
            return voice.Recorder()
    def factory():
        return voice.VoiceService(Rec(), recorder(), post=lambda fn, *a: fn(*a), postprocess=lambda t: t)
    sys.exit(voice_helper.run(svc_factory=factory, idle={idle}))
""")


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    # A zombie still "exists"; ask ps for its state when available.
    try:
        st = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        return bool(st) and not st.startswith("Z")
    except OSError:
        return True


def wait(pred, secs=5.0):
    t0 = time.time()
    while time.time() - t0 < secs:
        if pred():
            return True
        time.sleep(0.02)
    return False


@pytest.fixture
def helper(tmp_path, monkeypatch):
    bin_ = tmp_path / "bin"
    bin_.mkdir()
    rec = bin_ / "pw-record"
    rec.write_text(RECORDER)
    rec.chmod(0o755)
    run = tmp_path / "run"
    run.mkdir()
    env = dict(os.environ, PATH=f"{bin_}:{os.environ['PATH']}", TAIPO_TEST_DIR=str(tmp_path),
               XDG_RUNTIME_DIR=str(run))
    procs = []

    def start(cap=25, idle=30, stubborn=False):
        rec.write_text(STUBBORN if stubborn else RECORDER)
        p = subprocess.Popen([sys.executable, "-c", WRAPPER.format(src=str(SRC), cap=cap, idle=idle)],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env, text=True, bufsize=1)
        procs.append(p)
        return p

    def send(p, cmd, rid):
        p.stdin.write(json.dumps({"cmd": cmd, "id": rid}) + "\n")
        p.stdin.flush()

    def recorder_pid():
        assert wait(lambda: (tmp_path / "rec.pid").exists(), 10), "recorder never started"
        return int((tmp_path / "rec.pid").read_text())

    def wavs():
        return list(run.glob("taipo-voice-*.wav"))

    yield start, send, recorder_pid, wavs, tmp_path
    for p in procs:
        if p.poll() is None:
            p.kill()
        p.wait()
    if (tmp_path / "rec.pid").exists():
        try:
            os.kill(int((tmp_path / "rec.pid").read_text()), signal.SIGKILL)
        except (ProcessLookupError, ValueError):
            pass


def test_eof_while_recording_ends_recorder(helper):
    start, send, recorder_pid, wavs, _ = helper
    p = start()
    send(p, "start", 1)
    pid = recorder_pid()
    p.stdin.close()
    assert p.wait(timeout=10) == 0
    assert wait(lambda: not alive(pid)), "recorder outlived the helper (EOF)"
    assert wavs() == []


def test_idle_exit_while_recording_ends_recorder(helper):
    start, send, recorder_pid, wavs, _ = helper
    p = start(idle=0.5)
    send(p, "start", 1)
    pid = recorder_pid()
    assert p.wait(timeout=10) == 0
    assert wait(lambda: not alive(pid)), "recorder outlived the helper (idle)"
    assert wavs() == []


def test_sigterm_while_recording_ends_recorder(helper):
    start, send, recorder_pid, wavs, _ = helper
    p = start()
    send(p, "start", 1)
    pid = recorder_pid()
    p.send_signal(signal.SIGTERM)
    p.wait(timeout=10)
    assert wait(lambda: not alive(pid)), "recorder outlived the helper (SIGTERM)"
    assert wavs() == []


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="PR_SET_PDEATHSIG is Linux-only")
def test_sigkill_of_helper_ends_recorder(helper):
    start, send, recorder_pid, _, _ = helper
    p = start()
    send(p, "start", 1)
    pid = recorder_pid()
    p.kill()
    p.wait(timeout=10)
    assert wait(lambda: not alive(pid)), "recorder outlived a SIGKILLed helper"


def test_cap_ends_recording_without_stop_and_stop_still_answers(helper):
    start, send, recorder_pid, wavs, tmp = helper
    p = start(cap=0.6)
    send(p, "start", 7)
    pid = recorder_pid()
    assert wait(lambda: not alive(pid), 3), "recording ran past the cap"
    assert (tmp / "rec.sig").read_text().split() == ["INT"]
    send(p, "stop", 7)
    assert json.loads(p.stdout.readline()) == {"id": 7, "text": ""}
    p.stdin.close()
    assert p.wait(timeout=10) == 0
    assert wavs() == []


def test_ids_busy_and_unknown_stop(helper):
    start, send, recorder_pid, _, _ = helper
    p = start()
    send(p, "start", 1)
    recorder_pid()
    send(p, "start", 2)  # one recording at a time
    assert json.loads(p.stdout.readline()) == {"id": 2, "error": "busy"}
    send(p, "stop", 9)  # never started: still exactly one reply for that id
    assert json.loads(p.stdout.readline()) == {"id": 9, "text": ""}
    send(p, "cancel", 1)
    p.stdin.close()
    assert p.wait(timeout=10) == 0


def _end_seconds():
    sys.path.insert(0, str(SRC))
    from taipo_linux import voice
    return voice.END_SECONDS


def test_cap_kills_a_recorder_that_ignores_int_and_term(helper):
    start, send, recorder_pid, wavs, tmp = helper
    p = start(cap=1.0, stubborn=True)  # long enough for the stub to set its traps first
    send(p, "start", 3)
    pid = recorder_pid()
    assert wait(lambda: not alive(pid), 1.0 + _end_seconds() + 1.5), "stubborn recorder ran past the cap"
    assert (tmp / "rec.sig").read_text().split() == ["INT", "TERM"]  # then SIGKILL
    send(p, "stop", 3)
    assert json.loads(p.stdout.readline()) == {"id": 3, "text": ""}
    p.stdin.close()
    assert p.wait(timeout=10) == 0
    assert wavs() == []


def test_eof_ends_a_recorder_that_ignores_int_and_term(helper):
    start, send, recorder_pid, wavs, _ = helper
    p = start(stubborn=True)
    send(p, "start", 1)
    pid = recorder_pid()
    t0 = time.time()
    p.stdin.close()
    assert p.wait(timeout=10) == 0
    # The core waits HELPER_EXIT_GRACE (3 s) after EOF before SIGTERM: the helper must be done by then.
    assert time.time() - t0 < 3.0
    assert not alive(pid), "stubborn recorder outlived the helper (EOF)"
    assert wavs() == []


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="PR_SET_PDEATHSIG is Linux-only")
def test_sigkill_of_helper_ends_a_recorder_that_ignores_int_and_term(helper):
    start, send, recorder_pid, _, _ = helper
    p = start(stubborn=True)
    send(p, "start", 1)
    pid = recorder_pid()
    p.kill()
    p.wait(timeout=10)
    assert wait(lambda: not alive(pid), 1.0), "stubborn recorder outlived a SIGKILLed helper"


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="PR_SET_PDEATHSIG is Linux-only")
def test_recorder_never_runs_when_its_parent_is_already_gone(tmp_path):
    # The child compares getppid() with the pid read before fork; a mismatch (re-parented after the
    # helper died) exits 127 before exec. Simulated by passing a pid that is not the parent.
    sys.path.insert(0, str(SRC))
    import functools
    from taipo_linux import voice
    marker = tmp_path / "ran"
    p = subprocess.Popen(["sh", "-c", f"touch {marker}"],
                         preexec_fn=functools.partial(voice._die_with_parent, os.getpid() + 1_000_000))
    assert p.wait(timeout=5) == 127
    assert not marker.exists()
    ok = subprocess.Popen(["sh", "-c", f"touch {marker}"],
                          preexec_fn=functools.partial(voice._die_with_parent, os.getpid()))
    assert ok.wait(timeout=5) == 0 and marker.exists()
