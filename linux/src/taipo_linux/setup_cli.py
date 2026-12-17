"""taipo-setup: one-command setup, status and removal for Taipo on Linux (stdlib only).

  taipo-setup detect                         distro, arch, desktop input method framework (JSON)
  taipo-setup model install [source]         put the Key2Text pack in ~/.local/share/taipo/k2t/, SHA-256 checked
  taipo-setup enable  [--framework F]        add Taipo to the desktop's input sources (GNOME) or Fcitx5 group
  taipo-setup disable [--framework F] [--purge]
  taipo-setup doctor  [--json]               engine, framework, model pack, input source, voice; one fix per problem
  taipo-setup uninstall [--purge]            disable, then print how to remove the package

Runs as the desktop user, never as root: it edits only that user's settings, and it keeps a copy of the
original input sources in ~/.config/taipo/ before the first change. External tools (gsettings, ibus,
gdbus, fcitx5-remote) are taken from PATH. The .deb postinst runs as root, so it only prints a hint.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import re
import shlex
import shutil
import tempfile
import struct
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from taipo_linux import __version__, config, paths, voice_models  # noqa: E402

FRAMEWORKS = ("ibus", "fcitx5")
ENGINE = "taipo"
GNOME_SCHEMA = "org.gnome.desktop.input-sources"
TPK_MAGIC = b"TPK1"
SYNTH_GNOME = "gnome-sources.synthesized"  # layout written by the last enable on an empty list
BACKUP_GNOME = "pre-install-input-sources.txt"
BACKUP_FCITX5 = "pre-install-fcitx5-profile"
MODEL_SOURCE = "model-source.json"
DESKTOP_ID = "dev.taipo.Settings.desktop"


class SetupError(Exception):
    """A step failed; str() is a one-line message for the user."""


def _write(path: Path, text: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    config.atomic_write(path, text, mode)


def pack_name(variant: str = "int8") -> str:
    return f"k2t-v42-{variant}.tpk"


# ---------------------------------------------------------------- commands and environment
def _run(cmd: list[str], env: dict | None = None, timeout: float = 20) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)


def _have(cmd: str) -> bool:
    return shutil.which(cmd) is not None


def session_env() -> dict:
    """Environment for desktop tools. Over ssh or from a terminal without a session bus address,
    use the user's standard bus socket ($XDG_RUNTIME_DIR/bus) so `ibus restart` reaches the desktop."""
    env = dict(os.environ)
    if not env.get("DBUS_SESSION_BUS_ADDRESS"):
        rt = env.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
        if os.path.exists(os.path.join(rt, "bus")):
            env["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={rt}/bus"
    return env


def _require_user():
    if os.geteuid() == 0:
        raise SetupError("run taipo-setup as your desktop user, without sudo: it changes only your own settings")


# ---------------------------------------------------------------- detection
def os_release(path: str | None = None) -> dict:
    p = Path(path or os.environ.get("TAIPO_OS_RELEASE") or "/etc/os-release")
    out = {}
    try:
        for line in p.read_text(encoding="utf-8").splitlines():
            k, sep, v = line.partition("=")
            if sep:
                out[k.strip()] = v.strip().strip('"')
    except OSError:
        pass
    return out


def distro_family(rel: dict) -> str:
    ids = {rel.get("ID", "")} | set(rel.get("ID_LIKE", "").split())
    if ids & {"debian", "ubuntu"}:
        return "debian"
    if ids & {"arch", "manjaro", "endeavouros"}:
        return "arch"
    if ids & {"fedora", "rhel", "centos"}:
        return "fedora"
    return "other"


def running(name: str, proc: str | None = None) -> bool:
    root = Path(proc or os.environ.get("TAIPO_PROC") or "/proc")
    try:
        for d in root.iterdir():
            if d.name.isdigit():
                try:
                    if (d / "comm").read_text().strip() == name:
                        return True
                except OSError:
                    continue
    except OSError:
        pass
    return False


def detect_framework(env: dict | None = None, proc: str | None = None) -> tuple[str, str]:
    """(framework, reason). The running daemon wins, then the IM module variables, then the desktop:
    over ssh XDG_CURRENT_DESKTOP is empty, but the daemon is still visible in /proc."""
    env = os.environ if env is None else env
    fc, ib = running("fcitx5", proc), running("ibus-daemon", proc)
    if fc != ib:
        return ("fcitx5", "fcitx5 is running") if fc else ("ibus", "ibus-daemon is running")
    for var in ("GTK_IM_MODULE", "QT_IM_MODULE", "XMODIFIERS"):
        v = env.get(var, "").lower()
        if "fcitx" in v:
            return "fcitx5", f"{var}={env[var]}"
        if "ibus" in v:
            return "ibus", f"{var}={env[var]}"
    desk = env.get("XDG_CURRENT_DESKTOP", "")
    if "KDE" in desk.upper():
        return "fcitx5", f"XDG_CURRENT_DESKTOP={desk}"
    return "ibus", f"default (XDG_CURRENT_DESKTOP={desk or 'unset'})"


def detect() -> dict:
    rel = os_release()
    fw, why = detect_framework()
    return {"distro": rel.get("ID", "unknown"), "version": rel.get("VERSION_ID", ""), "family": distro_family(rel),
            "arch": platform.machine(), "supported_arch": platform.machine() in ("x86_64", "amd64"),
            "framework": fw, "framework_reason": why, "desktop": os.environ.get("XDG_CURRENT_DESKTOP", "")}


# ---------------------------------------------------------------- model pack
def k2t_user_dir() -> Path:
    return paths.data_dir() / "k2t"


def find_pack(variant: str | None = None) -> Path | None:
    """Same order as the native core (rust/taipo-core/src/paths.rs k2t_pack)."""
    env = os.environ.get("TAIPO_K2T_PACK")
    if env:
        return Path(env)
    variant = variant or config.load().variant
    root = paths.install_root()
    for v in dict.fromkeys((variant, "int8")):
        for p in (root / "models" / pack_name(v), k2t_user_dir() / pack_name(v)):
            if p.is_file():
                return p
    return paths.system_pack()


BUNDLED_READY = "離線模型：已內建就緒"


def is_bundled(pack: Path | None) -> bool:
    """True when `pack` is the typing model the package installed (not one the user added)."""
    return pack is not None and pack.name == paths.BUNDLED_PACK and pack == paths.system_pack()


_ELEM = {"f32": 4, "u32": 4, "i32": 4, "i8": 1, "u8": 1, "q4": 1}
_K2T_BANNED = (0, 1, 2, 3, 4)  # BOS 1, EOS 2 and the masked specials must be real vocab rows
_ENC_LEN, _CACHE_LEN = 160, 96


def check_pack(path: Path) -> None:
    """The same checks the native core runs at open (k2t/pack.rs + Model::validate), before the pack
    may replace an installed one: TPK1 header, every tensor inside the file, 4-byte types aligned,
    nbytes == dtype x shape, dims consistent, special ids inside the vocab, and the shapes of the
    tensors the decoder indexes directly."""
    try:
        size = path.stat().st_size
        with open(path, "rb") as f:
            head = f.read(8)
            if len(head) < 8 or head[:4] != TPK_MAGIC:
                raise SetupError(f"{path} is not a Taipo weight pack (no TPK1 header)")
            n = int.from_bytes(head[4:8], "little")
            if n <= 0 or n > 16 << 20 or 8 + n > size:
                raise SetupError(f"{path}: damaged header")
            meta = json.loads(f.read(n))
    except OSError as e:
        raise SetupError(f"{path}: {e}") from e
    except ValueError as e:
        raise SetupError(f"{path}: damaged header ({e})") from e

    def fail(why: str):
        raise SetupError(f"{path}: damaged pack ({why})")

    def uint(x) -> bool:
        return isinstance(x, int) and not isinstance(x, bool) and 0 <= x < 1 << 63

    if not isinstance(meta, dict) or not isinstance(meta.get("tensors"), dict):
        fail("no tensors")
    start = (8 + n + 63) // 64 * 64
    shapes = {}
    for k, t in meta["tensors"].items():
        if not isinstance(t, dict) or not isinstance(t.get("dtype"), str) or t["dtype"] not in _ELEM:
            fail(f"tensor {k}: dtype")
        shape, off, nb = t.get("shape"), t.get("offset"), t.get("nbytes")
        if not (isinstance(shape, list) and all(uint(x) for x in shape) and uint(off) and uint(nb)):
            fail(f"tensor {k}: header")
        es = _ELEM[t["dtype"]]
        if start + off + nb > size:
            fail(f"tensor {k} out of range")
        if (start + off) % es or nb % es:
            fail(f"tensor {k} unaligned")
        elems = 1
        for x in shape:
            elems *= x
        if elems * es != nb:
            fail(f"tensor {k}: nbytes")
        shapes[k] = (t["dtype"], shape)
    dims = meta.get("dims")
    if not isinstance(dims, dict):
        fail("dims")
    vals = [dims.get(k) for k in ("d", "heads", "head_dim", "enc_layers", "dec_layers", "vocab")]
    if not all(uint(v) for v in vals):
        fail("dims")
    d, h, dh, nel, ndl, vocab = vals
    if d == 0 or d % 32 or h * dh != d or nel > 64 or ndl > 64:
        fail("dims")
    if vocab < max(_K2T_BANNED) + 2 or vocab > 0xFFFFFFFF:
        fail("vocab")
    kt = meta.get("keytok")
    sp = kt.get("special_ids") if isinstance(kt, dict) else None
    c2i = kt.get("char_to_id") if isinstance(kt, dict) else None
    if not isinstance(sp, dict) or not isinstance(c2i, dict) or not all(uint(v) for v in c2i.values()):
        fail("keytok")
    # One key per Unicode scalar, as k2t/mod.rs reads char_to_id.
    if not all(isinstance(k, str) and len(k) == 1 for k in c2i):
        fail("keytok: a char_to_id key is not one character")
    if not all(uint(v) for v in sp.values()):
        fail("special ids")

    def need(name, dtype=None):
        if name not in shapes:
            fail(f"missing tensor {name}")
        dt, shp = shapes[name]
        if dtype and dt not in dtype:
            fail(f"{name}: dtype {dt}")
        return shp

    def numel(shp):
        n = 1
        for x in shp:
            n *= x
        return n

    def vec(name):  # f32 vector, length = element count (Pack::f32s)
        return numel(need(name, ("f32",)))

    def mat(name):  # (rows, cols) exactly as Pack::mat, including the int8/q4 scale vectors
        shp = need(name, ("f32", "i8", "q4"))
        dt = shapes[name][0]
        if len(shp) != 2:
            fail(f"{name}: not 2-D")
        rows, cols = shp[0], shp[1] * 2 if dt == "q4" else shp[1]
        if rows == 0 or cols == 0 or (dt == "q4" and cols % 32):
            fail(f"{name}: shape {shp}")
        if dt != "f32" and vec(f"{name}.scale") != (rows if dt == "i8" else rows * (cols // 32)):
            fail(f"{name}.scale")
        return rows, cols

    def square(name):
        if mat(name) != (d, d):
            fail(f"{name}: not {d}x{d}")

    def ffn(prefix):
        f1, f2 = mat(prefix + "f1"), mat(prefix + "f2")
        if not (f1[1] == d and f2[0] == d and f2[1] == f1[0] and f1[0] > 0):
            fail(f"{prefix}ffn")

    # Every tensor Model::open loads and every shape Model::validate checks (k2t/mod.rs).
    key_n = vec("enc.key_emb")
    key_rows = key_n // d if key_n % d == 0 else 0
    ids = list(c2i.values()) + [sp.get("bos", 1), sp.get("eos", 2)] + ([sp["mac"]] if "mac" in sp else [])  # engine domain
    if not key_rows or any(i >= key_rows for i in ids):
        fail("key_emb")
    for l in range(nel):
        if vec(f"enc.{l}.norm1") != d or vec(f"enc.{l}.norm2") != d:
            fail(f"enc.{l} norms")
        for r in ("q", "k", "v", "o"):
            square(f"enc.{l}.{r}")
        ffn(f"enc.{l}.")
    for l in range(ndl):
        if any(vec(f"dec.{l}.norm{i}") != d for i in (1, 2, 3)):
            fail(f"dec.{l} norms")
        for r in ("q", "k", "v", "o", "cq", "co"):
            square(f"dec.{l}.{r}")
        ffn(f"dec.{l}.")
        square(f"enc.ck{l}")
        square(f"enc.cv{l}")
    for nm in ("enc.conv1", "enc.conv2"):
        rows, cols = mat(nm + ".w")
        if rows != d or cols % d or vec(nm + ".b") != d:
            fail(nm)
    if vec("enc.pe") < _ENC_LEN * d or vec("dec.pe") < _CACHE_LEN * d:
        fail("pe")
    if vec("enc.final_norm") != d or vec("dec.final_norm") != d:
        fail("final norms")
    if mat("dec.token_emb") != (vocab, d) or mat("dec.lm_head") != (vocab, d):
        fail("vocab")
    if numel(need("vocab.offsets", ("u32",))) != vocab + 1:
        fail("vocab table")
    need("vocab.bytes")
    nbytes = meta["tensors"]["vocab.bytes"]["nbytes"]
    try:
        with open(path, "rb") as f:
            f.seek(start + meta["tensors"]["vocab.offsets"]["offset"])
            raw = f.read(4 * (vocab + 1))
    except OSError as e:
        raise SetupError(f"{path}: {e}") from e
    if len(raw) != 4 * (vocab + 1):
        fail("vocab table")
    offs = struct.unpack(f"<{vocab + 1}I", raw)
    prev = 0
    for o in offs:  # monotonic, last entry inside vocab.bytes
        if o < prev:
            fail("vocab table")
        prev = o
    if prev > nbytes:
        fail("vocab table")


def _native_validate(path: Path) -> str | None:
    """libtaipo_core's own open-time validation (taipo_k2t_validate), when the library is installed.
    Returns the error text, "" when the pack is valid, or None when the library is not available."""
    env = os.environ.get("TAIPO_CORE_LIB")
    lib_path = Path(env) if env else paths.install_root() / "lib" / "libtaipo_core.so"
    if not lib_path.is_file():
        return None
    try:
        import ctypes
        lib = ctypes.CDLL(str(lib_path))
        fn = lib.taipo_k2t_validate
    except (OSError, AttributeError):
        return None
    fn.argtypes, fn.restype = [ctypes.c_char_p], ctypes.c_void_p
    lib.taipo_string_free.argtypes, lib.taipo_string_free.restype = [ctypes.c_void_p], None
    err = fn(os.fsencode(path))
    if not err:
        return ""
    try:
        return ctypes.string_at(err).decode("utf-8", "replace")
    finally:
        lib.taipo_string_free(err)


def validate_pack(path: Path) -> None:
    """The Python checks (always), then the native core's own validator when it is installed: a
    pack is accepted only when both agree, so setup never installs a pack the engine refuses."""
    check_pack(path)
    err = _native_validate(path)
    if err:
        raise SetupError(f"{path}: damaged pack ({err})")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


_SUMS_LINE = re.compile(r"([0-9a-fA-F]{64}) [ *]([A-Za-z0-9][A-Za-z0-9._+~-]*)")


def parse_sums(text: str) -> dict[str, str]:
    """`sha256sum` output, read as strictly as install.sh check_sums: every non-empty line is
    '<hex>  <name>' or '<hex> *<name>', a name is a plain file name (no directory), and no name or
    hash appears twice. Anything else is refused, never skipped."""
    out: dict[str, str] = {}
    seen: dict[str, str] = {}
    for n, line in enumerate(text.splitlines(), 1):
        if not line:
            continue
        m = _SUMS_LINE.fullmatch(line)
        if not m:
            raise SetupError(f"SHA256SUMS: line {n} is malformed")
        h, name = m.group(1).lower(), m.group(2)
        if name in out:
            raise SetupError(f"SHA256SUMS: {name} is listed twice")
        if h in seen:
            raise SetupError(f"SHA256SUMS: {seen[h]} and {name} have the same SHA-256")
        out[name], seen[h] = h, name
    return out


_LOCAL_HOSTS = ("127.0.0.1", "localhost", "::1")


def _check_url(url: str, *, https_only: bool = False) -> None:
    """https, file, or plain http to this machine only (tests, a local mirror). The authority must
    be a bare host[:port]: no userinfo (`http://localhost@evil.example/`), backslash or control
    characters, which different URL parsers read differently."""
    if any(c in url for c in "\\\t\r\n ") or any(ord(c) < 32 or ord(c) == 127 for c in url):
        raise SetupError(f"refusing {url!r}: bad characters")
    try:
        u = urllib.parse.urlsplit(url)
        host = u.hostname
        u.port  # noqa: B018  (raises ValueError on a bad port)
    except ValueError as e:
        raise SetupError(f"refusing {url!r}: {e}") from e
    if "@" in u.netloc:
        raise SetupError(f"refusing {url}: credentials in URL")
    scheme = u.scheme.lower()
    if scheme == "https" and host:
        return
    if https_only:
        raise SetupError(f"refusing {url}: use https")
    if scheme == "file" and not u.netloc:
        return
    if scheme == "http" and host in _LOCAL_HOSTS:
        return
    raise SetupError(f"refusing {url}: use https")


class _SafeRedirect(urllib.request.HTTPRedirectHandler):
    """Follow a redirect only to a URL that passes _check_url, and never from https to http."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        newurl = urllib.parse.urljoin(req.full_url, newurl)
        try:
            # Scheme names are case-insensitive: HTTPS://x is https too and may not go to http.
            _check_url(newurl, https_only=urllib.parse.urlsplit(req.full_url).scheme.lower() == "https")
        except SetupError as e:
            raise SetupError(f"refusing redirect from {req.full_url} to {newurl}: {e}") from None
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _open_url(url: str, timeout: float):
    _check_url(url)
    return urllib.request.build_opener(_SafeRedirect).open(url, timeout=timeout)


def _fetch_text(url: str) -> str:
    with _open_url(url, timeout=30) as r:
        return r.read(1 << 20).decode("utf-8")


Progress = Callable[[int, int], None]


def _download(url: str, f, progress: Progress | None) -> None:
    _check_url(url)
    with _open_url(url, timeout=60) as r:
        total = int(r.headers.get("Content-Length") or 0)
        done = 0
        while chunk := r.read(1 << 20):
            f.write(chunk)
            done += len(chunk)
            if progress:
                progress(done, total)
        f.flush()
        os.fsync(f.fileno())


def install_model(*, url: str | None = None, sha256: str | None = None, model_path: str | None = None,
                  local_dir: str | None = None, variant: str = "int8", progress: Progress | None = None) -> Path:
    """Copy or download one pack to ~/.local/share/taipo/k2t/. The bytes go to a new, exclusively
    created temp file in that directory (O_EXCL, random name, so a planted symlink is never written
    through) and are renamed only after the SHA-256 and the full pack check, so a bad download never
    replaces a good pack. A download needs a known SHA-256: --sha256, or a SHA256SUMS file next to the URL."""
    name = pack_name(variant)
    if local_dir:
        d = Path(local_dir)
        sums = parse_sums((d / "SHA256SUMS").read_text(encoding="utf-8")) if (d / "SHA256SUMS").is_file() else {}
        model_path = str(d / name)
        sha256 = sha256 or sums.get(name)
        if not sha256:
            raise SetupError(f"{d}/SHA256SUMS has no entry for {name}")
    if not (url or model_path):
        url = os.environ.get("TAIPO_MODEL_URL") or saved_model_source().get("url")
        sha256 = sha256 or saved_model_source().get("sha256")
    if not (url or model_path):
        raise SetupError("no model source: pass --model-path FILE.tpk, --local-dir DIR or --url URL "
                         "(or set TAIPO_MODEL_URL)")
    if url and not sha256:
        sums_url = urllib.parse.urljoin(url, "SHA256SUMS")
        try:
            sha256 = parse_sums(_fetch_text(sums_url)).get(os.path.basename(urllib.parse.urlparse(url).path))
        except OSError as e:
            raise SetupError(f"cannot read {sums_url}: {e}") from e
        if not sha256:
            raise SetupError(f"{sums_url} has no entry for this file; pass --sha256")
    out_dir = k2t_user_dir()
    out_dir.mkdir(parents=True, exist_ok=True)
    dest = out_dir / name
    if not url and not Path(model_path).is_file():
        raise SetupError(f"{model_path} not found")
    fd, tmp = tempfile.mkstemp(dir=out_dir, prefix=f".{name}.", suffix=".part")
    part = Path(tmp)
    try:
        with os.fdopen(fd, "wb") as f:
            if url:
                try:
                    _download(url, f, progress)
                except OSError as e:
                    raise SetupError(f"download failed: {e}") from e
            else:
                with open(model_path, "rb") as src:
                    shutil.copyfileobj(src, f, 1 << 20)
                f.flush()
                os.fsync(f.fileno())
        if sha256:
            got = sha256_file(part)
            if got != sha256.lower():
                raise SetupError(f"SHA-256 mismatch for {name}: expected {sha256.lower()[:16]}…, got {got[:16]}…")
        validate_pack(part)
        os.chmod(part, 0o644)
        os.replace(part, dest)
    finally:
        part.unlink(missing_ok=True)
    if url:
        save_model_source(url, sha256)
    return dest


def saved_model_source() -> dict:
    try:
        return json.loads((paths.config_dir() / MODEL_SOURCE).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def save_model_source(url: str, sha256: str | None) -> None:
    _write(paths.config_dir() / MODEL_SOURCE, json.dumps({"url": url, "sha256": sha256}) + "\n")


def model_url_known() -> bool:
    return bool(os.environ.get("TAIPO_MODEL_URL") or saved_model_source().get("url"))


# ---------------------------------------------------------------- GNOME input sources (IBus)
def _glib():
    """GLib from PyGObject when installed (the desktop always has it); None means the strict
    fallback parser below. Tests switch it off to cover both paths."""
    if _GLIB_OFF:
        return None
    try:
        from gi.repository import GLib
        return GLib
    except Exception:
        return None


_GLIB_OFF = False
_ESC = {"a": "\a", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t", "v": "\v", "\\": "\\", "'": "'", '"': '"'}


class _VariantText:
    """Strict reader for the GVariant text that gsettings and gdbus print, limited to what Taipo
    reads: tuples, arrays and strings (single or double quoted, with GLib's escapes), and an
    optional `@type` annotation. Anything else is an error: the caller must not guess."""

    def __init__(self, text: str):
        self.s, self.i = text, 0

    def fail(self, why: str):
        raise ValueError(f"{why} at {self.i} in {self.s[:200]!r}")

    def ws(self):
        while self.i < len(self.s) and self.s[self.i] in " \t\r\n":
            self.i += 1

    def parse(self):
        v = self.value()
        self.ws()
        if self.i != len(self.s):
            self.fail("trailing text")
        return v

    def value(self):
        self.ws()
        if self.i >= len(self.s):
            self.fail("unexpected end")
        c = self.s[self.i]
        if c == "@":
            while self.i < len(self.s) and self.s[self.i] not in " \t\r\n":
                self.i += 1
            return self.value()
        if c in "'\"":
            return self.string()
        if c in "[(":
            close = "]" if c == "[" else ")"
            self.i += 1
            out = []
            self.ws()
            if self.s.startswith(close, self.i):
                self.i += 1
                return out if c == "[" else tuple(out)
            while True:
                out.append(self.value())
                self.ws()
                if self.s.startswith(",", self.i):
                    self.i += 1
                    self.ws()
                    if c == "(" and self.s.startswith(")", self.i):  # one-element tuple "(x,)"
                        self.i += 1
                        return tuple(out)
                    continue
                if self.s.startswith(close, self.i):
                    self.i += 1
                    return out if c == "[" else tuple(out)
                self.fail("expected , or " + close)
        self.fail(f"unsupported value {c!r}")

    def string(self):
        q = self.s[self.i]
        self.i += 1
        out = []
        while True:
            if self.i >= len(self.s):
                self.fail("unterminated string")
            c = self.s[self.i]
            self.i += 1
            if c == q:
                return "".join(out)
            if c != "\\":
                out.append(c)
                continue
            if self.i >= len(self.s):
                self.fail("dangling escape")
            e = self.s[self.i]
            self.i += 1
            if e in _ESC:
                out.append(_ESC[e])
            elif e in "uU":
                n = 4 if e == "u" else 8
                h = self.s[self.i:self.i + n]
                if len(h) != n or any(x not in "0123456789abcdefABCDEF" for x in h):
                    self.fail("bad unicode escape")
                out.append(chr(int(h, 16)))
                self.i += n
            else:
                self.fail(f"unknown escape \\{e}")


def parse_variant(text: str, vtype: str):
    """GVariant text -> Python (lists, tuples, str). GLib.Variant.parse when available."""
    GLib = _glib()
    if GLib is not None:
        try:
            return GLib.Variant.parse(GLib.VariantType.new(vtype), text.strip(), None, None).unpack()
        except Exception as e:
            raise ValueError(str(e)) from e
    return _VariantText(text.strip()).parse()


def _pairs(v) -> list[tuple[str, str]]:
    if not isinstance(v, list) or not all(isinstance(p, (tuple, list)) and len(p) == 2
                                          and all(isinstance(x, str) for x in p) for p in v):
        raise ValueError("not an a(ss) list")
    return [(a, b) for a, b in v]


def parse_sources(text: str) -> list[tuple[str, str]]:
    """GVariant a(ss) text from `gsettings get`, including the empty form `@a(ss) []`. Raises
    SetupError on anything it cannot read exactly, so no entry is ever silently dropped."""
    try:
        return _pairs(parse_variant(text, "a(ss)"))
    except ValueError as e:
        raise SetupError(f"cannot read the input sources ({e}); nothing was changed") from e


def _q(s: str) -> str:
    out = []
    for c in s:
        if c in "\\'":
            out.append("\\" + c)
        elif c == "\t":
            out.append("\\t")
        elif c == "\n":
            out.append("\\n")
        elif c == "\r":
            out.append("\\r")
        elif ord(c) < 32 or ord(c) == 127:
            out.append(f"\\u{ord(c):04x}")
        else:
            out.append(c)
    return "'" + "".join(out) + "'"


def format_sources(items: list[tuple[str, str]]) -> str:
    GLib = _glib()
    if GLib is not None:
        return GLib.Variant("a(ss)", [tuple(x) for x in items]).print_(False)
    return "[" + ", ".join(f"({_q(a)}, {_q(b)})" for a, b in items) + "]"


def system_xkb_layout() -> str:
    """First layout from /etc/default/keyboard (what GNOME shows when the list is empty), as 'us' or 'us+intl'."""
    try:
        txt = Path(os.environ.get("TAIPO_KEYBOARD_DEFAULTS", "/etc/default/keyboard")).read_text()
    except OSError:
        return "us"
    kv = dict(re.findall(r'^\s*(XKBLAYOUT|XKBVARIANT)\s*=\s*"?([^"\n]*)"?', txt, re.M))
    layout = (kv.get("XKBLAYOUT") or "us").split(",")[0] or "us"
    variant = (kv.get("XKBVARIANT") or "").split(",")[0]
    return f"{layout}+{variant}" if variant else layout


def gnome_available(env: dict) -> bool:
    if not _have("gsettings"):
        return False
    r = _run(["gsettings", "list-keys", GNOME_SCHEMA], env)
    return r.returncode == 0 and "sources" in r.stdout.split()


def gnome_get(env: dict) -> list[tuple[str, str]]:
    r = _run(["gsettings", "get", GNOME_SCHEMA, "sources"], env)
    if r.returncode != 0:
        raise SetupError(f"gsettings get failed: {r.stderr.strip()}")
    return parse_sources(r.stdout)


def gnome_set(env: dict, items: list[tuple[str, str]], restore: str | None = None) -> None:
    """Write `items` and read them back. A read-back that differs in any entry (an escape or quote
    that did not survive) restores `restore` (the raw text read before) and fails."""
    text = format_sources(items)
    if parse_sources(text) != items:
        raise SetupError("internal: input sources would not round-trip; nothing was changed")
    r = _run(["gsettings", "set", GNOME_SCHEMA, "sources", text], env)
    if r.returncode != 0:
        raise SetupError(f"gsettings set failed: {r.stderr.strip()}")
    try:
        back = gnome_get(env)
    except SetupError:
        back = None
    if back != items:
        if restore is None:
            raise SetupError("the input sources did not read back as written")
        rr = _run(["gsettings", "set", GNOME_SCHEMA, "sources", restore], env)
        if rr.returncode != 0:
            raise SetupError("the input sources did not read back as written, and restoring the previous "
                             f"list failed ({rr.stderr.strip()}); set it back by hand: "
                             + shlex.join(["gsettings", "set", GNOME_SCHEMA, "sources", restore]))
        raise SetupError("the input sources did not read back as written; the previous list was restored")


def ibus_knows_taipo(env: dict) -> bool:
    if not _have("ibus"):
        return False
    r = _run(["ibus", "list-engine"], env)
    return r.returncode == 0 and any(ln.split(" - ")[0].strip() == ENGINE for ln in r.stdout.splitlines())


def ibus_restart(env: dict) -> str:
    if not _have("ibus"):
        return "ibus command not found"
    r = _run(["ibus", "restart"], env, timeout=30)
    return "ibus restarted" if r.returncode == 0 else f"ibus restart failed ({(r.stderr or r.stdout).strip()[:120]})"


def enable_ibus(dry_run: bool = False) -> list[str]:
    env = session_env()
    msgs = []
    if not gnome_available(env):
        msgs.append("GNOME input sources not found: open `ibus-setup` > Input Method > Add > Chinese > Taipo")
        if not dry_run:
            msgs.append(ibus_restart(env))
        return msgs
    # A failed or unreadable `gsettings get` stops here: no backup, no made-up list.
    r = _run(["gsettings", "get", GNOME_SCHEMA, "sources"], env)
    if r.returncode != 0:
        raise SetupError(f"gsettings get failed: {r.stderr.strip()}; nothing was changed")
    raw = r.stdout.strip()
    cur = parse_sources(raw)
    changed = ("ibus", ENGINE) not in cur
    if not changed:
        msgs.append("Taipo is already in the GNOME input sources")
    else:
        new = cur or [("xkb", system_xkb_layout())]
        new = new + [("ibus", ENGINE)]
        backup = paths.config_dir() / BACKUP_GNOME
        if dry_run:
            msgs.append(f"would set sources to {format_sources(new)} (backup to {backup})")
            return msgs
        if not backup.exists():  # keep the first original only
            _write(backup, raw + "\n", 0o600)
        # This enable cycle's own record of the layout it made up for an empty list. Only that
        # layout, and only from this cycle, is removed again by disable.
        gnome_set(env, new, restore=raw)
        synth = paths.config_dir() / SYNTH_GNOME  # written only after the list really changed
        if cur:
            synth.unlink(missing_ok=True)
        else:
            _write(synth, format_sources(new[:1]) + "\n", 0o600)
        msgs.append(f"added Taipo to the GNOME input sources ({len(new)} sources; Super+Space switches)")
    # Restart only when needed: a new source, or an IBus started before the package was installed.
    if not dry_run and (changed or not ibus_knows_taipo(env)):
        msgs.append(ibus_restart(env))
    return msgs


def disable_ibus(dry_run: bool = False) -> list[str]:
    env = session_env()
    if not gnome_available(env):
        return ["GNOME input sources not found: remove Taipo in `ibus-setup` if you added it there"]
    r = _run(["gsettings", "get", GNOME_SCHEMA, "sources"], env)
    if r.returncode != 0:
        raise SetupError(f"gsettings get failed: {r.stderr.strip()}; nothing was changed")
    cur = parse_sources(r.stdout)
    if ("ibus", ENGINE) not in cur:
        return ["Taipo is not in the GNOME input sources"]
    new = [s for s in cur if s != ("ibus", ENGINE)]
    # The last enable started from an empty list and wrote a layout itself: give the empty list
    # back, but only when that made-up layout is all that is left.
    synth = paths.config_dir() / SYNTH_GNOME
    try:
        made_up = parse_sources(synth.read_text(encoding="utf-8"))
    except (OSError, SetupError):
        made_up = None
    if made_up and new == made_up:
        new = []
    if dry_run:
        return [f"would set sources to {format_sources(new)}"]
    gnome_set(env, new, restore=r.stdout.strip())
    synth.unlink(missing_ok=True)
    return [f"removed Taipo from the GNOME input sources ({len(new)} left)"]


def ibus_enabled(env: dict) -> bool | None:
    if not gnome_available(env):
        return None
    try:
        return ("ibus", ENGINE) in gnome_get(env)
    except SetupError:
        return None


# ---------------------------------------------------------------- Fcitx5 profile
def fcitx5_profile() -> Path:
    return paths._xdg("XDG_CONFIG_HOME", ".config") / "fcitx5" / "profile"


Section = list  # [name or None, [raw lines]]


def parse_ini(text: str) -> list[Section]:
    """Order-preserving INI: keeps comments, key case and `key=value` without spaces, which Fcitx5 expects."""
    secs: list[Section] = [[None, []]]
    for line in text.splitlines():
        m = re.match(r"^\[(.+)\]\s*$", line)
        if m:
            secs.append([m.group(1), []])
        else:
            secs[-1][1].append(line)
    return secs


def dump_ini(secs: list[Section]) -> str:
    out = []
    for name, lines in secs:
        if name is not None:
            out.append(f"[{name}]")
        out.extend(lines)
    return "\n".join(out).rstrip("\n") + "\n"


def _get(lines: list[str], key: str) -> str | None:
    for ln in lines:
        k, sep, v = ln.partition("=")
        if sep and k.strip() == key:
            return v
    return None


def _set(lines: list[str], key: str, value: str) -> None:
    for i, ln in enumerate(lines):
        k, sep, _ = ln.partition("=")
        if sep and k.strip() == key:
            lines[i] = f"{key}={value}"
            return
    lines.append(f"{key}={value}")


def _active_group(secs: list[Section]) -> str:
    """Index of the group named by [GroupOrder] 0=..., else the first group."""
    order = next((s for s in secs if s[0] == "GroupOrder"), None)
    first = _get(order[1], "0") if order else None
    groups = [s for s in secs if s[0] and re.fullmatch(r"Groups/\d+", s[0])]
    for g in groups:
        if first is not None and _get(g[1], "Name") == first:
            return g[0].split("/")[1]
    return groups[0][0].split("/")[1] if groups else "0"


def _items(secs: list[Section], gi: str) -> list[Section]:
    return [s for s in secs if s[0] and re.fullmatch(rf"Groups/{gi}/Items/\d+", s[0])]


def profile_add(text: str | None, layout: str = "us") -> tuple[str, bool]:
    """(new text, changed). Creates a minimal one-group profile when there is none."""
    if not text or not text.strip():
        text = (f"[Groups/0]\n# Group Name\nName=Default\n# Layout\nDefault Layout={layout}\n"
                f"# Default Input Method\nDefaultIM=keyboard-{layout}\n\n"
                f"[Groups/0/Items/0]\n# Name\nName=keyboard-{layout}\n# Layout\nLayout=\n\n"
                "[GroupOrder]\n0=Default\n")
    secs = parse_ini(text)
    gi = _active_group(secs)
    if not any(s[0] == f"Groups/{gi}" for s in secs):
        secs.insert(1, [f"Groups/{gi}", ["Name=Default", f"Default Layout={layout}", f"DefaultIM=keyboard-{layout}", ""]])
    items = _items(secs, gi)
    if any(_get(s[1], "Name") == ENGINE for s in items):
        return dump_ini(secs), False
    n = max((int(s[0].rsplit("/", 1)[1]) for s in items), default=-1) + 1
    new = [f"Groups/{gi}/Items/{n}", ["# Name", f"Name={ENGINE}", "# Layout", "Layout=", ""]]
    anchor = secs.index(items[-1]) if items else next(i for i, s in enumerate(secs) if s[0] == f"Groups/{gi}")
    if secs[anchor][1] and secs[anchor][1][-1].strip():
        secs[anchor][1].append("")
    secs.insert(anchor + 1, new)
    return dump_ini(secs), True


def profile_remove(text: str) -> tuple[str, bool]:
    secs = parse_ini(text)
    changed = False
    for g in [s for s in secs if s[0] and re.fullmatch(r"Groups/\d+", s[0])]:
        gi = g[0].split("/")[1]
        items = _items(secs, gi)
        keep = [s for s in items if _get(s[1], "Name") != ENGINE]
        if len(keep) == len(items):
            continue
        changed = True
        for s in items:
            if s not in keep:
                secs.remove(s)
        for i, s in enumerate(keep):  # keep Items/0..n-1 contiguous
            s[0] = f"Groups/{gi}/Items/{i}"
        if _get(g[1], "DefaultIM") == ENGINE:
            _set(g[1], "DefaultIM", _get(keep[0][1], "Name") if keep else "")
    return dump_ini(secs), changed


def _fcitx5_dbus(env: dict, method: str, *args: str) -> str | None:
    if not _have("gdbus"):
        return None
    r = _run(["gdbus", "call", "--session", "--dest", "org.fcitx.Fcitx5", "--object-path", "/controller",
              "--method", f"org.fcitx.Fcitx.Controller1.{method}", *args], env)
    return r.stdout.strip() if r.returncode == 0 else None


def _fcitx5_group(env: dict, group: str) -> tuple[str, list[tuple[str, str]]] | None:
    """(layout, items) of one group from the controller's `(sa(ss))` reply, or None."""
    info = _fcitx5_dbus(env, "InputMethodGroupInfo", group)
    if info is None:
        return None
    try:
        v = parse_variant(info, "(sa(ss))")
        if not (isinstance(v, tuple) and len(v) == 2 and isinstance(v[0], str)):
            return None
        return v[0], _pairs(v[1])
    except ValueError:
        return None


def _fcitx5_groups(env: dict) -> list[str] | None:
    out = _fcitx5_dbus(env, "InputMethodGroups")
    try:
        v = parse_variant(out, "(as)") if out is not None else None
    except ValueError:
        return None
    if isinstance(v, tuple) and len(v) == 1 and isinstance(v[0], list) and all(isinstance(g, str) for g in v[0]):
        return v[0]
    return None


def _fcitx5_live(env: dict, add: bool) -> str | None:
    """While fcitx5 runs it keeps the groups in memory and writes them back to the profile on exit, so a
    file edit alone would be lost. Change the current group through its D-Bus controller
    (org.fcitx.Fcitx.Controller1, Fcitx5 5.x), then read the group back: a Fcitx5 started before the
    addon was installed does not know `taipo` and drops it. None = not applied."""
    if add:
        cur = _fcitx5_dbus(env, "CurrentInputMethodGroup")
        try:
            v = parse_variant(cur, "(s)") if cur is not None else None
        except ValueError:
            v = None
        if not (isinstance(v, tuple) and len(v) == 1 and isinstance(v[0], str)):
            return None
        groups = [v[0]]
    else:
        groups = _fcitx5_groups(env)  # removal: every group, not only the current one
        if groups is None:
            return None
    changed = []
    for group in groups:
        g = _fcitx5_group(env, group)
        if g is None:
            return None
        layout, items = g
        if any(n == ENGINE for n, _ in items) == add:
            continue
        new = items + [(ENGINE, "")] if add else [it for it in items if it[0] != ENGINE]
        if _fcitx5_dbus(env, "SetInputMethodGroupInfo", group, layout, format_sources(new)) is None:
            return None
        back = _fcitx5_group(env, group)
        if back is None or back[1] != new:  # every other entry must survive unchanged
            return None
        changed.append(group)
    if not changed:
        return f"Taipo is {'already' if add else 'not'} in the Fcitx5 group {', '.join(groups)}"
    if _fcitx5_dbus(env, "Save") is None:  # not saved: Fcitx5 may write the old groups back on exit
        return None
    return f"{'added Taipo to' if add else 'removed Taipo from'} the running Fcitx5 group {', '.join(changed)}"


FCITX5_RESTART = ("Fcitx5 is running and did not take the change (it may have started before Taipo was "
                  "installed): quit it with `fcitx5-remote -e`, run `taipo-setup enable` again, then start `fcitx5 -d`")


def enable_fcitx5(dry_run: bool = False) -> list[str]:
    env = session_env()
    prof = fcitx5_profile()
    old = prof.read_text(encoding="utf-8") if prof.is_file() else None
    new, changed = profile_add(old, system_xkb_layout().split("+")[0])
    if dry_run:
        return [f"would {'add Taipo to' if changed else 'keep'} {prof}"]
    msgs = []
    if changed:
        backup = paths.config_dir() / BACKUP_FCITX5
        if old is not None and not backup.exists():
            _write(backup, old, 0o600)
        _write(prof, new)
        msgs.append(f"added Taipo to {prof}")
    else:
        msgs.append(f"Taipo is already in {prof}")
    if running("fcitx5"):
        live = _fcitx5_live(env, add=True)
        if live:
            msgs.append(live)
        else:
            if _have("fcitx5-remote"):
                _run(["fcitx5-remote", "-r"], env)  # best effort: reloads config and addons
            msgs.append(FCITX5_RESTART)
    return msgs


def disable_fcitx5(dry_run: bool = False) -> list[str]:
    env = session_env()
    prof = fcitx5_profile()
    msgs = []
    if prof.is_file():
        new, changed = profile_remove(prof.read_text(encoding="utf-8"))
        if dry_run:
            return [f"would {'remove Taipo from' if changed else 'keep'} {prof}"]
        if changed:
            _write(prof, new)
            msgs.append(f"removed Taipo from {prof}")
    if not dry_run and running("fcitx5"):
        live = _fcitx5_live(env, add=False)
        if live:
            msgs.append(live)
        else:
            if _have("fcitx5-remote"):
                _run(["fcitx5-remote", "-r"], env)
            msgs.append(FCITX5_RESTART.replace("taipo-setup enable", "taipo-setup disable"))
    return msgs or ["Taipo is not in the Fcitx5 profile"]


def fcitx5_enabled() -> bool | None:
    prof = fcitx5_profile()
    if not prof.is_file():
        return None
    secs = parse_ini(prof.read_text(encoding="utf-8"))
    return any(_get(s[1], "Name") == ENGINE for s in secs if s[0] and "/Items/" in s[0])


# ---------------------------------------------------------------- launcher for source installs
def user_desktop_file() -> Path:
    return paths.data_dir().parent / "applications" / DESKTOP_ID


def ensure_launcher() -> str | None:
    """Source installs have no /usr/share/applications entry: write one in ~/.local/share/applications."""
    root = paths.install_root()
    if Path("/usr/share/applications", DESKTOP_ID).is_file() and root == Path("/usr/lib/taipo"):
        return None
    tmpl = root / "data" / "taipo-settings.desktop.in"
    if not tmpl.is_file():
        return None
    icon = root / "data" / "dev.taipo.Settings.svg"
    text = tmpl.read_text(encoding="utf-8").replace("@ROOT@", str(root))
    if icon.is_file():
        text = re.sub(r"^Icon=.*$", f"Icon={icon}", text, flags=re.M)
    dest = user_desktop_file()
    if dest.is_file() and dest.read_text(encoding="utf-8") == text:
        return None
    _write(dest, text)
    return f"added the 「Taipo 設定」 launcher: {dest}"


# ---------------------------------------------------------------- enable / disable / doctor
def resolve_framework(fw: str | None) -> str:
    return fw if fw in FRAMEWORKS else detect_framework()[0]


def enable(framework: str | None = None, dry_run: bool = False) -> list[str]:
    _require_user()
    fw = resolve_framework(framework)
    msgs = enable_ibus(dry_run) if fw == "ibus" else enable_fcitx5(dry_run)
    if not dry_run:
        msg = ensure_launcher()
        if msg:
            msgs.append(msg)
    return msgs


def disable(framework: str | None = None, purge: bool = False, dry_run: bool = False) -> list[str]:
    _require_user()
    fws = [framework] if framework in FRAMEWORKS else list(FRAMEWORKS)
    msgs = []
    for fw in fws:
        if fw == "ibus":
            msgs += disable_ibus(dry_run)
        elif fw == "fcitx5" and (fcitx5_profile().is_file() or running("fcitx5")):
            msgs += disable_fcitx5(dry_run)
    if dry_run:
        return msgs
    d = user_desktop_file()
    if d.is_file():
        d.unlink()
        msgs.append(f"removed {d}")
    if purge:
        for p in (paths.data_dir(), paths.config_dir(), paths.state_dir()):
            if p.exists():
                shutil.rmtree(p)
                msgs.append(f"deleted {p}")
    else:
        msgs.append(f"kept your personal dictionary and settings ({paths.user_dict_file()}); --purge deletes them")
    return msgs


def _ibus_component() -> Path | None:
    # Like ibus-daemon: IBUS_COMPONENT_PATH, when set, replaces the system component directory.
    env = os.environ.get("IBUS_COMPONENT_PATH")
    dirs = [d for d in env.split(":") if d] if env else ["/usr/share/ibus/component", "/usr/local/share/ibus/component"]
    for d in dirs:
        for f in Path(d).glob("*.xml") if Path(d).is_dir() else []:
            try:
                if "<name>org.freedesktop.IBus.Taipo</name>" in f.read_text(encoding="utf-8", errors="ignore"):
                    return f
            except OSError:
                continue
    return None


def _data_dirs() -> list[Path]:
    home = paths._xdg("XDG_DATA_HOME", ".local/share")
    sys_dirs = os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share"
    return [home] + [Path(d) for d in sys_dirs.split(":") if d]


def _fcitx5_addon() -> Path | None:
    for d in _data_dirs():
        p = d / "fcitx5" / "addon" / "taipo.conf"
        if p.is_file():
            return p
    return None


def _check(cid, title, ok, state, fix=None):
    return {"id": cid, "title": title, "ok": ok, "state": state, "fix": None if ok else fix}


def doctor(framework: str | None = None) -> list[dict]:
    env = session_env()
    fw, why = (framework, "--framework") if framework in FRAMEWORKS else detect_framework()
    root = paths.install_root()
    out = []
    daemon = running("fcitx5" if fw == "fcitx5" else "ibus-daemon")
    out.append(_check("framework", "輸入法框架", True,
                      f"{'Fcitx5' if fw == 'fcitx5' else 'IBus'}（{why}）" + ("，執行中" if daemon else "，未執行")))
    native = (root / "libexec" / "taipo-ibus-engine").is_file() and (root / "lib" / "libtaipo_core.so").is_file()
    if fw == "ibus":
        comp = _ibus_component()
        ok = comp is not None and native
        state = (f"IBus 原生核心 v{__version__}（{comp}）" if ok else
                 "IBus 元件未註冊" if comp is None else f"IBus 元件已註冊，但缺原生引擎（{root}/libexec）")
        fix = ("安裝 taipo-ibus 套件：sudo apt install ./taipo-ibus_{v}_amd64.deb".format(v=__version__)
               if comp is None else "重新安裝 taipo-ibus 套件，或執行 packaging/build-native.sh")
    else:
        addon = _fcitx5_addon()
        ok = addon is not None
        state = f"Fcitx5 原生核心 v{__version__}（{addon}）" if ok else "Fcitx5 addon 未安裝"
        fix = f"安裝 fcitx5-taipo 套件：sudo apt install ./fcitx5-taipo_{__version__}_amd64.deb"
    out.append(_check("engine", "引擎", ok, state, fix))
    pack = find_pack()
    fix = "taipo-setup model install --model-path <file.tpk>"
    if pack is None:
        out.append(_check("model", "打字模型", False, "找不到離線模型，整句轉換停用", fix))
    else:
        try:
            validate_pack(pack)
            out.append(_check("model", "打字模型", True, BUNDLED_READY if is_bundled(pack) else
                              f"{pack.name}（{pack.stat().st_size >> 20} MiB，{pack.parent}）"))
        except SetupError as e:
            out.append(_check("model", "打字模型", False, str(e), fix))
    en = ibus_enabled(env) if fw == "ibus" else fcitx5_enabled()
    if en:
        src = ("已在 GNOME 輸入來源；按 Super+Space 切到 T" if fw == "ibus"
               else "已在 Fcitx5 輸入法群組；按 Ctrl+Space 切到 Taipo")
        out.append(_check("input_source", "系統輸入來源", True, src))
    else:
        out.append(_check("input_source", "系統輸入來源", False,
                          "尚未加入系統輸入來源" if en is False or fw == "fcitx5" else "無法讀取 GNOME 輸入來源",
                          f"taipo-setup enable --framework {fw}"))
    cfg = config.load()
    if not cfg.voice_enabled:
        out.append(_check("voice", "離線語音", True, "關閉（預設）"))
    elif voice_models.is_ready():
        out.append(_check("voice", "離線語音", True, "開啟，模型已就緒"))
    else:
        out.append(_check("voice", "離線語音", False, "已開啟，但模型未下載", "taipo-models voice download"))
    return out


def print_doctor(checks: list[dict]) -> None:
    for c in checks:
        print(f"{'✓' if c['ok'] else '✗'} {c['title']}：{c['state']}")
        if c["fix"]:
            print(f"    修正：{c['fix']}")


# ---------------------------------------------------------------- CLI
def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="taipo-setup", description="Set up Taipo for the current desktop user.")
    ap.add_argument("--version", action="version", version=f"taipo-setup {__version__}")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("detect")
    m = sub.add_parser("model")
    m.add_argument("action", choices=("install", "status"))
    m.add_argument("--url")
    m.add_argument("--sha256")
    m.add_argument("--model-path")
    m.add_argument("--local-dir")
    m.add_argument("--variant", choices=("int8", "int8_lmfp32"), default="int8")
    for name in ("enable", "disable", "uninstall", "doctor"):
        p = sub.add_parser(name)
        p.add_argument("--framework", choices=FRAMEWORKS)
        if name != "doctor":
            p.add_argument("--dry-run", action="store_true")
        if name in ("disable", "uninstall"):
            p.add_argument("--purge", action="store_true", help="also delete the personal dictionary, settings and models")
        if name == "doctor":
            p.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    try:
        if a.cmd == "detect":
            print(json.dumps(detect(), ensure_ascii=False, indent=2))
        elif a.cmd == "model" and a.action == "status":
            p = find_pack()
            print(p if p else "no typing model")
            return 0 if p else 1
        elif a.cmd == "model":
            def bar(done, total):
                if total:
                    print(f"\r{done * 100 // total:3d}%  {done >> 20}/{total >> 20} MiB", end="", file=sys.stderr)
            dest = install_model(url=a.url, sha256=a.sha256, model_path=a.model_path, local_dir=a.local_dir,
                                 variant=a.variant, progress=bar)
            print(f"\nmodel ready: {dest}", file=sys.stderr)
        elif a.cmd == "enable":
            for msg in enable(a.framework, a.dry_run):
                print(msg)
        elif a.cmd in ("disable", "uninstall"):
            for msg in disable(a.framework, a.purge, a.dry_run):
                print(msg)
            if a.cmd == "uninstall" and not a.dry_run:
                root = paths.install_root()
                if root == Path("/usr/lib/taipo"):
                    print("to remove the program: sudo apt remove taipo-ibus fcitx5-taipo")
                else:
                    print(f"to remove the program: rm -rf {root}")
        elif a.cmd == "doctor":
            checks = doctor(a.framework)
            if a.json:
                print(json.dumps(checks, ensure_ascii=False, indent=2))
            else:
                print_doctor(checks)
            return 0 if all(c["ok"] for c in checks) else 1
    except SetupError as e:
        print(f"taipo-setup: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
