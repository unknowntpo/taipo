"""Taipo IBus engine. Inference runs on one worker thread; results return to the GLib main loop with
GLib.idle_add, so key handling never waits on the model except the bounded 200 ms Enter commit-wait
(Spec 043 FK3). Settings are re-read from config.json on focus-in (taipo-settings writes it)."""
from __future__ import annotations

import argparse
import os
import sys
import threading
from dataclasses import dataclass, field
from pathlib import Path

import gi

gi.require_version("IBus", "1.0")
from gi.repository import GLib, GObject, IBus  # noqa: E402

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from taipo_linux import __version__, config, hardware, paths  # noqa: E402
from taipo_linux.composer import Composer  # noqa: E402
from taipo_linux.k2t import Cancelled, Key2Text  # noqa: E402
from taipo_linux.lexicon import Homophones  # noqa: E402
from taipo_linux.userdict import UserDict  # noqa: E402

COMPONENT = "org.freedesktop.IBus.Taipo"
SECURE_PURPOSES = {int(IBus.InputPurpose.PASSWORD), int(IBus.InputPurpose.PIN)}


def post(fn, *a):
    GLib.idle_add(lambda: (fn(*a), False)[1])


@dataclass
class Job:
    gen: int
    keys: str
    beam: int
    done: object = None
    event: threading.Event = field(default_factory=threading.Event)
    result: list[str] | None = None


class ThreadBackend:
    """Single worker. A newer job cancels the in-flight one at the next decoder step (Spec 046 FB3)."""

    def __init__(self, model: Key2Text, post=post):
        self.model = model
        self.post = post
        self.cv = threading.Condition()
        self.pending: Job | None = None
        self.inflight: Job | None = None
        threading.Thread(target=self._loop, daemon=True, name="taipo-k2t").start()

    def _loop(self):
        while True:
            with self.cv:
                while self.pending is None:
                    self.cv.wait()
                job, self.pending = self.pending, None
                self.inflight = job
            try:
                cands = self.model.convert_topk(job.keys, job.beam, cancel=lambda: self.pending is not None)
                job.result = [c.text for c in cands]
            except Cancelled:
                job.result = None
            except Exception as e:  # never kill the worker; the IME falls back to raw keys
                print("taipo: inference error:", type(e).__name__, file=sys.stderr)
                job.result = None
            job.event.set()
            if job.result is not None and job.done is not None:
                self.post(job.done, job.gen, job.keys, job.result)
            with self.cv:
                self.inflight = None

    def _submit(self, job: Job):
        with self.cv:
            self.pending = job
            self.cv.notify()

    def request(self, gen, keys, beam, done):
        self._submit(Job(gen, keys, beam, done))

    def convert_sync(self, gen, keys, timeout_ms):
        with self.cv:
            cur = self.inflight
        if cur is not None and cur.gen == gen and cur.keys == keys:
            if cur.event.wait(timeout_ms / 1000) and cur.result:
                return cur.result[0]
            return None
        job = Job(gen, keys, 1)
        self._submit(job)
        if job.event.wait(timeout_ms / 1000) and job.result:
            return job.result[0]
        return None

    def schedule(self, ms, fn):
        return GLib.timeout_add(ms, lambda: (fn(), False)[1])

    def cancel_schedule(self, handle):
        try:
            GLib.source_remove(handle)
        except Exception:
            pass


class NullModel:
    """Used when the Key2Text weights are missing: no model rows, so learned entries, homophones and
    the raw keys still work and Enter commits the raw keys (fail-open)."""

    def convert(self, keys, cancel=lambda: False):
        return ""

    def convert_topk(self, keys, beam=4, cancel=lambda: False):
        return []


class Shared:
    """Process-wide state shared by every engine instance: model, lexicon, dictionary, config."""

    def __init__(self):
        self.watcher = config.Watcher()
        self.cfg = self.watcher.cfg
        self.variant = None
        self.backend: ThreadBackend | None = None
        self.homophones = Homophones(paths.lexicon_file())
        self.userdict = UserDict()
        self.voice = None
        self.refresh(force=True)

    def _load_model(self):
        try:
            model = Key2Text(paths.k2t_model_dir(), variant=self.cfg.variant, threads=2, domain="mac")
            model.convert("su3cl3")  # warm-up
        except Exception as e:
            print(f"taipo: Key2Text unavailable ({type(e).__name__}); raw keys only", file=sys.stderr, flush=True)
            model = NullModel()
        if self.backend is None:
            self.backend = ThreadBackend(model)
        else:
            with self.backend.cv:
                self.backend.model = model
        self.variant = self.cfg.variant

    def _voice_service(self):
        from taipo_linux import voice
        hw = hardware.detect()
        provider = hw.provider if self.cfg.voice_provider == "auto" else self.cfg.voice_provider
        rec = voice.Recognizer(provider=provider, threads=hw.threads)
        return voice.VoiceService(rec, post=post)

    def refresh(self, force=False):
        new = self.watcher.poll(force=force)
        if new is not None:
            self.cfg = new
        if self.backend is None or self.variant != self.cfg.variant:
            self._load_model()
        self.userdict.maybe_reload()
        if self.cfg.voice_enabled and self.voice is None:
            try:
                self.voice = self._voice_service()
                if self.voice.available():
                    self.voice.preload()
            except Exception as e:  # voice is optional: never block typing
                print("taipo: voice unavailable:", type(e).__name__, file=sys.stderr)
                self.voice = None
        elif not self.cfg.voice_enabled:
            self.voice = None
        return self.cfg


_shared: Shared | None = None


def shared() -> Shared:
    global _shared
    if _shared is None:
        _shared = Shared()
    return _shared


class TaipoEngine(IBus.Engine):
    __gtype_name__ = "TaipoEngine"

    def __init__(self, **kw):
        super().__init__(**kw)
        s = shared()
        self.table = IBus.LookupTable.new(9, 0, True, True)
        self.composer = Composer(ui=self, backend=s.backend, log_path=paths.log_file(), userdict=s.userdict,
                                 homophones=s.homophones, voice=s.voice, cfg=s.cfg)
        self._apply_cfg(s.cfg)

    def _apply_cfg(self, cfg):
        self.composer.apply_config(cfg)
        self.composer.voice = shared().voice
        self.table.set_page_size(cfg.page_size)
        self.table.set_orientation(IBus.Orientation.HORIZONTAL if cfg.orientation == "horizontal"
                                   else IBus.Orientation.VERTICAL)

    # UI protocol -------------------------------------------------------
    def preedit(self, text):
        t = IBus.Text.new_from_string(text)
        if text:
            t.append_attribute(IBus.AttrType.UNDERLINE, IBus.AttrUnderline.SINGLE, 0, len(text))
        self.update_preedit_text(t, len(text), bool(text))

    def candidates(self, items, cursor, visible):
        self.table.clear()
        ps = self.table.get_page_size()
        for i, s in enumerate(items):
            self.table.append_candidate(IBus.Text.new_from_string(s))
        for i in range(min(ps, len(items))):
            self.table.set_label(i, IBus.Text.new_from_string(f"{i + 1}."))
        if items:
            self.table.set_cursor_pos(cursor)
        self.update_lookup_table(self.table, bool(items) and visible)

    def commit(self, text):
        self.commit_text(IBus.Text.new_from_string(text))

    def status(self, text):
        self.update_auxiliary_text(IBus.Text.new_from_string(text), bool(text))

    # IBus callbacks ----------------------------------------------------
    def do_process_key_event(self, keyval, keycode, state):
        if self.composer.secure:
            return False  # Red Line A: before any logging or buffering
        if os.environ.get("TAIPO_DEBUG"):
            print("taipo: key", keyval, state, flush=True)
        name = IBus.keyval_name(keyval) or ""
        u = IBus.keyval_to_unicode(keyval)
        if isinstance(u, int):
            u = chr(u) if u else ""
        ch = u if isinstance(u, str) and len(u) == 1 and " " <= u <= "~" else None
        mods = set()
        if state & IBus.ModifierType.CONTROL_MASK:
            mods.add("ctrl")
        if state & IBus.ModifierType.MOD1_MASK:
            mods.add("alt")
        if state & (IBus.ModifierType.SUPER_MASK | IBus.ModifierType.MOD4_MASK):
            mods.add("super")
        release = bool(state & IBus.ModifierType.RELEASE_MASK)
        return self.composer.key(name, ch, mods, release)

    def do_set_content_type(self, purpose, hints):
        self.composer.set_secure(int(purpose) in SECURE_PURPOSES)

    def do_focus_in(self):
        self.composer.focus_changed()
        self._apply_cfg(shared().refresh())

    def do_focus_out(self):
        self.composer.reset()

    def do_reset(self):
        self.composer.reset()

    def do_disable(self):
        self.composer.reset()


def engine_desc() -> IBus.EngineDesc:
    return IBus.EngineDesc(
        name="taipo", longname="Taipo",
        description="Taipo 大千注音＋英文混打（Key2Text, ONNX Runtime）",
        language="zh_TW", license="Apache-2.0", author="Taipo",
        icon="", layout="us", rank=0, symbol="T", setup=str(paths.install_root() / "bin" / "taipo-settings"),
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ibus", action="store_true", help="launched by ibus-daemon via component XML")
    args = ap.parse_args()
    print(f"taipo: start v{__version__} pid={os.getpid()} ibus={args.ibus}", flush=True)
    IBus.init()
    bus = IBus.Bus()
    if not bus.is_connected():
        print("taipo: cannot connect to ibus-daemon", file=sys.stderr)
        sys.exit(1)
    loop = GLib.MainLoop()
    bus.connect("disconnected", lambda *_: loop.quit())
    factory = IBus.Factory.new(bus.get_connection())
    factory.add_engine("taipo", GObject.type_from_name("TaipoEngine"))
    if args.ibus:
        bus.request_name(COMPONENT, 0)
    else:  # runtime registration (no XML, no sudo)
        comp = IBus.Component(name=COMPONENT, description="Taipo", version=__version__,
                              license="Apache-2.0", author="Taipo", homepage="https://taipo.dev",
                              command_line=str(paths.install_root() / "bin" / "ibus-engine-taipo") + " --ibus",
                              textdomain="taipo")
        comp.add_engine(engine_desc())
        bus.register_component(comp)
    shared()  # load the model before the first key
    print("taipo: engine ready", flush=True)
    loop.run()


if __name__ == "__main__":
    main()
