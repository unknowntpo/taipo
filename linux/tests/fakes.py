"""Test doubles for the Composer protocols."""
import time


class FakeUI:
    def __init__(self):
        self.pre, self.items, self.cursor, self.visible, self.commits, self.aux = "", [], 0, False, [], ""

    def preedit(self, t): self.pre = t
    def candidates(self, items, cursor, visible): self.items, self.cursor, self.visible = list(items), cursor, visible
    def commit(self, t): self.commits.append(t)
    def status(self, t): self.aux = t


class FakeBackend:
    """Model results come from a dict; timers fire on flush(). `calls` records every model request."""

    def __init__(self, table=None, sync=None):
        self.table, self.sync, self.timers, self.calls = table or {}, sync or {}, [], []

    def request(self, gen, keys, beam, done):
        self.calls.append(keys)
        done(gen, keys, list(self.table.get(keys, [])))

    def convert_sync(self, gen, keys, timeout_ms):
        self.calls.append(keys)
        return self.sync.get(keys)

    def schedule(self, ms, fn):
        self.timers.append(fn)
        return fn

    def cancel_schedule(self, h):
        if h in self.timers:
            self.timers.remove(h)

    def flush(self):
        ts, self.timers = self.timers, []
        for f in ts:
            f()


class SyncModelBackend(FakeBackend):
    """Real Key2Text run synchronously (for model-backed session tests)."""

    def __init__(self, model, slow_ms=0):
        super().__init__()
        self.m, self.slow_ms = model, slow_ms

    def request(self, gen, keys, beam, done):
        done(gen, keys, [c.text for c in self.m.convert_topk(keys, beam)])

    def convert_sync(self, gen, keys, timeout_ms):
        t = time.perf_counter()
        out = self.m.convert(keys)
        return out if (time.perf_counter() - t) * 1000 + self.slow_ms <= timeout_ms else None


class FakeVoice:
    def __init__(self, text="語音結果", ok=True):
        self.text, self.ok, self.started, self.stopped, self.cancelled = text, ok, 0, 0, 0

    def available(self): return self.ok
    def start(self):
        self.started += 1
        return self.ok

    def stop(self, done):
        self.stopped += 1
        done(self.text)

    def cancel(self): self.cancelled += 1


def typ(c, s):
    for ch in s:
        c.key("space" if ch == " " else ch, ch, set())
