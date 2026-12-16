"""Fake desktop tools for the setup tests. They go first on PATH, so no test can reach the real
gsettings, ibus, gdbus, fcitx5-remote, sudo or apt-get, and the owner's live desktop is never changed."""
from __future__ import annotations

import json
import os
import socketserver
import stat
import sys
import threading
from functools import partial
from http.server import SimpleHTTPRequestHandler
from pathlib import Path

GSETTINGS = r'''
import json, os, sys
state, log = os.environ["FAKE_GSETTINGS_STATE"], os.environ["FAKE_LOG"]
a = sys.argv[1:]
open(log, "a").write(json.dumps(["gsettings"] + a) + "\n")
if a[:2] == ["list-keys", "org.gnome.desktop.input-sources"]:
    print("current\nmru-sources\nper-window\nshow-all-sources\nsources\nxkb-options"); sys.exit(0)
if a[:3] == ["get", "org.gnome.desktop.input-sources", "sources"]:
    if os.environ.get("FAKE_GSETTINGS_FAIL_GET"):
        print("Cannot connect to dconf", file=sys.stderr); sys.exit(1)
    print(open(state).read().strip() if os.path.exists(state) else "@a(ss) []"); sys.exit(0)
if a[:3] == ["set", "org.gnome.desktop.input-sources", "sources"]:
    # FAKE_GSETTINGS_SET_PLAN: one word per successive set ("ok", "mangle" = store a different
    # list, "fail" = exit 1 and store nothing).
    plan = [w for w in os.environ.get("FAKE_GSETTINGS_SET_PLAN", "").split(",") if w]
    n = int(open(state + ".sets").read()) if os.path.exists(state + ".sets") else 0
    open(state + ".sets", "w").write(str(n + 1))
    step = plan[n] if n < len(plan) else "ok"
    if step == "fail":
        print("dconf write failed", file=sys.stderr); sys.exit(1)
    open(state, "w").write(("[('xkb', 'mangled')]" if step == "mangle" else a[3]) + "\n"); sys.exit(0)
print("No such schema", file=sys.stderr); sys.exit(1)
'''

LOGGER = r'''
import json, os, sys
name = os.path.basename(sys.argv[0])
open(os.environ["FAKE_LOG"], "a").write(json.dumps([name] + sys.argv[1:] +
    ["DBUS=" + os.environ.get("DBUS_SESSION_BUS_ADDRESS", "")]) + "\n")
if name == "gdbus":
    # A running Fcitx5's controller. State: FAKE_GDBUS_STATE (JSON group/layout/items); no file = no
    # Fcitx5 on the bus. FAKE_GDBUS_DROP=taipo: Set ignores that input method, like a Fcitx5 that
    # started before the addon was installed. Unknown methods fail, as on the real bus.
    a = sys.argv[1:]
    iface, m = a[a.index("--method") + 1].rsplit(".", 1)
    args = a[a.index("--method") + 2:]
    sp = os.environ.get("FAKE_GDBUS_STATE", "")
    if iface != "org.fcitx.Fcitx.Controller1" or a[a.index("--dest") + 1] != "org.fcitx.Fcitx5" \
            or a[a.index("--object-path") + 1] != "/controller" or not sp or not os.path.exists(sp):
        sys.exit(1)
    st = json.load(open(sp))
    # One group (group/layout/items) or several: "groups": {name: {"layout": .., "items": [..]}}.
    groups = st.get("groups") or {st["group"]: {"layout": st["layout"], "items": st["items"]}}
    q = lambda v: "'" + v + "'"
    if m == "CurrentInputMethodGroup":
        print(f"({q(st['group'])},)")
    elif m == "InputMethodGroups" and not args:
        print("([" + ", ".join(q(g) for g in groups) + "],)")
    elif m == "InputMethodGroupInfo" and len(args) == 1 and args[0] in groups:
        g = groups[args[0]]
        print(f"({q(g['layout'])}, [" + ", ".join(f"({q(n)}, {q(l)})" for n, l in g["items"]) + "])")
    elif m == "SetInputMethodGroupInfo" and len(args) == 3 and args[0] in groups:
        import re
        drop = os.environ.get("FAKE_GDBUS_DROP")
        items = [[n, l] for n, l in re.findall(r"\('([^']*)', '([^']*)'\)", args[2]) if n != drop]
        if "groups" in st:
            st["groups"][args[0]]["items"] = items
        else:
            st["items"] = items
        json.dump(st, open(sp, "w"))
        print("()")
    elif m == "Save" and not args:
        if os.environ.get("FAKE_GDBUS_SAVE_FAIL"):
            sys.exit(1)
        print("()")
    else:
        sys.exit(1)
    sys.exit(0)
sys.exit(int(os.environ.get("FAKE_EXIT_" + name.replace("-", "_"), "0")))
'''


def _script(path: Path, body: str) -> None:
    path.write_text(f"#!{sys.executable}\n{body}", encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def make_fake_bin(tmp: Path) -> dict:
    """Returns the env additions: PATH with the fakes first, their state/log files, a fake /proc and a
    session bus socket path under the test's own XDG_RUNTIME_DIR."""
    b = tmp / "fakebin"
    b.mkdir(exist_ok=True)
    _script(b / "gsettings", GSETTINGS)
    for n in ("ibus", "gdbus", "fcitx5-remote", "sudo", "apt-get"):
        _script(b / n, LOGGER)
    proc = tmp / "fakeproc"
    proc.mkdir(exist_ok=True)
    return {"PATH": f"{b}{os.pathsep}{os.environ.get('PATH', '')}",
            "FAKE_GSETTINGS_STATE": str(tmp / "gsettings-sources"), "FAKE_LOG": str(tmp / "fake.log"),
            "TAIPO_PROC": str(proc)}


def set_running(env: dict, *names: str) -> None:
    proc = Path(env["TAIPO_PROC"])
    for i, n in enumerate(names, start=100):
        (proc / str(i)).mkdir(exist_ok=True)
        (proc / str(i) / "comm").write_text(n + "\n")


def log(env: dict) -> list[list[str]]:
    p = Path(env["FAKE_LOG"])
    return [json.loads(x) for x in p.read_text().splitlines()] if p.exists() else []


def tiny_pack_bytes(vocab: int = 8, special=None, dims=None, patch=None, payload: bytes = b"", offsets=None) -> bytes:
    """A tiny but complete TPK1 model pack (d=32, one head, no layers): it passes the same checks
    the native core runs at open. Not real weights. `patch(tensors)` edits tensor metadata."""
    import struct
    d = 32
    tensors, data = {}, bytearray()

    def add(name, dtype, shape, raw):
        while len(data) % 64:
            data.append(0)
        tensors[name] = {"dtype": dtype, "shape": list(shape), "offset": len(data), "nbytes": len(raw)}
        data.extend(raw)

    def f32(name, shape):
        n = 1
        for x in shape:
            n *= x
        add(name, "f32", shape, struct.pack(f"<{n}f", *((i % 7) * 0.01 for i in range(n))))

    for name, shape in (("enc.key_emb", (8, d)), ("enc.conv1.w", (d, d)), ("enc.conv1.b", (d,)),
                        ("enc.conv2.w", (d, d)), ("enc.conv2.b", (d,)), ("enc.pe", (160, d)),
                        ("enc.final_norm", (d,)), ("dec.token_emb", (vocab, d)), ("dec.pe", (96, d)),
                        ("dec.final_norm", (d,)), ("dec.lm_head", (vocab, d))):
        f32(name, shape)
    offs = list(range(vocab + 1)) if offsets is None else offsets
    add("vocab.offsets", "u32", (vocab + 1,), struct.pack(f"<{vocab + 1}I", *offs))
    add("vocab.bytes", "u8", (vocab,), b"a" * vocab)
    if patch:
        patch(tensors)
    meta = {"quant": "f32", "test": True,
            "dims": dict({"d": d, "heads": 1, "head_dim": d, "enc_layers": 0, "dec_layers": 0, "vocab": vocab},
                         **(dims or {})),
            "keytok": {"char_to_id": {"a": 5, "b": 6},
                       "special_ids": special if special is not None else {"bos": 1, "eos": 2, "mac": 3, "ios": 4}},
            "tensors": tensors}
    head = json.dumps(meta, sort_keys=True).encode()
    out = bytearray(b"TPK1" + len(head).to_bytes(4, "little") + head)
    while len(out) % 64:
        out += b" "
    return bytes(out + data + payload)


def dummy_pack(path: Path, payload: bytes = b"\0" * 4096) -> Path:
    """A tiny valid TPK1 pack (see tiny_pack_bytes). `payload` only changes the bytes and the hash."""
    path.write_bytes(tiny_pack_bytes(payload=payload))
    return path


class Server:
    """Local HTTP server for download tests (127.0.0.1, a random port, one directory)."""

    def __init__(self, directory: Path, redirects: dict | None = None):
        handler = partial(_Quiet, directory=str(directory))
        _Quiet.redirects = redirects or {}
        self.httpd = socketserver.TCPServer(("127.0.0.1", 0), handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self.t = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.t.start()
        return self

    def __exit__(self, *exc):
        self.httpd.shutdown()
        self.httpd.server_close()


class _Quiet(SimpleHTTPRequestHandler):
    redirects: dict = {}

    def log_message(self, *args):
        pass

    def do_GET(self):
        to = self.redirects.get(self.path)
        if to:
            self.send_response(302)
            self.send_header("Location", to)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        super().do_GET()
