#!/usr/bin/env python3
"""Spec 019 G22, G26, G28, G31, G32, G33, G35, G91: unit tests for scripts/public_leak_gate.py (standard library only).

Run: python3 -I scripts/test_public_leak_gate.py [TestClass]   (or python3 -m pytest scripts/test_public_leak_gate.py)

Every phrase, sentence, email, key and path here is made up. Fake keys and home paths are built at run time
so this file itself passes the leak gate (G19).
"""
import importlib.util
import os
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
GATE = os.path.join(HERE, "public_leak_gate.py")
NOREPLY = "10594519+unknowntpo@users.noreply.github.com"
SYNC_SHA = "0123456789abcdef0123456789abcdef01234567"

CORPUS = "f1\t企鵝在 Zorbletonia 圖書館借了三本 cookbook\nf2\t河馬喜歡在月亮上烤 marshmallow\n"
PATTERNS = "someone@example.com\n"
PHRASE = "Quorvex Lattice Set"
PHRASES = f"# made-up confidential phrases\n{PHRASE}\n"
REQUIRED = ("private/", ".public-exclude", ".github/workflows/public-sync.yml", "docs/", "AGENTS.md")
EXCLUDE = "# PRV-01 made up\n" + "".join(p + "\n" for p in REQUIRED)


def listing(paths, links=None):
    """The exclude list that names the top-level file or folder of each of `paths` as public, and `links` as allowed."""
    public = {p if p.startswith(".github/") else p.split("/")[0] + ("/" if "/" in p else "") for p in paths}
    return (EXCLUDE + "# PUB-01 made up\n" + "".join(f"!{p}\n" for p in sorted(public) if p not in REQUIRED)
            + "".join(f"!{path} -> {target}\n" for path, target in (links or {}).items()))


def png_chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)


def make_png(extra=b""):
    """A valid 1x1 PNG (`extra` = more chunks before IEND)."""
    ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + png_chunk(b"IDAT", zlib.compress(b"\x00\x00"))
            + extra + png_chunk(b"IEND", b""))


def make_split_png():
    """A valid 3x2 RGBA PNG whose image data spans two IDAT chunks."""
    raw = zlib.compress(b"".join(b"\x00" + b"\x7f" * 12 for _ in range(2)))
    ihdr = struct.pack(">IIBBBBB", 3, 2, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + png_chunk(b"IDAT", raw[:5])
            + png_chunk(b"IDAT", raw[5:]) + png_chunk(b"IEND", b""))


def make_interlaced_png():
    """A valid 1x1 interlaced (Adam7) greyscale PNG: only the first pass has a pixel."""
    ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 1)
    return (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + png_chunk(b"IDAT", zlib.compress(b"\x00\x80"))
            + png_chunk(b"IEND", b""))


def sized(magic, offset, body):
    """`magic` + body with the total length written as a big-endian uint32 at `offset` (ICNS, WOFF, WOFF2)."""
    data = bytearray(magic + body)
    total = len(data)
    data[offset:offset + 4] = struct.pack(">I", total)
    return bytes(data)


PNG = make_png()


def bad_pngs():
    """Astra Gate-2 P1: PNGs whose chunks and CRCs are well formed but that hold no valid image."""
    sig = b"\x89PNG\r\n\x1a\n"
    ihdr = lambda w=1, h=1, depth=8, colour=0, comp=0, filt=0, lace=0: png_chunk(
        b"IHDR", struct.pack(">IIBBBBB", w, h, depth, colour, comp, filt, lace))
    idat = png_chunk(b"IDAT", zlib.compress(b"\x00\x00"))
    iend = png_chunk(b"IEND", b"")
    wrong_crc = lambda chunk: chunk[:-1] + bytes([chunk[-1] ^ 1])
    return {
        "ihdr-crc": sig + wrong_crc(ihdr()) + idat + iend,
        "idat-crc": sig + ihdr() + wrong_crc(idat) + iend,
        "iend-crc": sig + ihdr() + idat + wrong_crc(iend),
        # Astra reproduction: 32 bytes, empty IHDR, no IDAT.
        "astra": bytes.fromhex("89504e470d0a1a0a0000000049484452a8a1ae0a0000000049454e44ae426082"),
        "no-idat": sig + ihdr() + iend,
        "short-ihdr": sig + png_chunk(b"IHDR", b"\x00" * 12) + idat + iend,
        "zero-width": sig + ihdr(w=0) + idat + iend,
        "zero-height": sig + ihdr(h=0) + idat + iend,
        "bad-depth": sig + ihdr(depth=3) + idat + iend,
        "bad-colour": sig + ihdr(colour=5) + idat + iend,
        "rgb-depth-4": sig + ihdr(depth=4, colour=2) + idat + iend,
        "bad-compression": sig + ihdr(comp=1) + idat + iend,
        "bad-interlace": sig + ihdr(lace=2) + idat + iend,
        "not-zlib": sig + ihdr() + png_chunk(b"IDAT", b"not zlib data") + iend,
        "truncated-zlib": sig + ihdr() + png_chunk(b"IDAT", zlib.compress(b"\x00\x00")[:-3]) + iend,
        "wrong-size": sig + ihdr() + png_chunk(b"IDAT", zlib.compress(b"\x00" * 64)) + iend,
        "trailing-zlib": sig + ihdr() + png_chunk(b"IDAT", zlib.compress(b"\x00\x00") + b"TAIL") + iend,
        "split-idat": sig + ihdr() + idat + png_chunk(b"gAMA", b"\x00\x00\xb1\x8f") + idat + iend,
        "iend-body": sig + ihdr() + idat + png_chunk(b"IEND", b"x"),
        "no-iend": sig + ihdr() + idat,
        "trailing-bytes": sig + ihdr() + idat + iend + b"\x00",
        "no-palette": sig + ihdr(colour=3) + idat + iend,
        "late-palette": sig + ihdr(colour=3) + idat + png_chunk(b"PLTE", b"\x00" * 3) + iend,
        "cut-palette": sig + ihdr(colour=3) + png_chunk(b"PLTE", b"\x00" * 4) + idat + iend,
        "two-ihdr": sig + ihdr() + ihdr() + idat + iend,
    }
# Not UTF-8 or Big5 text.
BINARY = (b"\xd8\x00\x41\x00\x00\xd8\x41\x00" + bytes([0xFF, 0x80, 0x00, 0x01])) * 32


def load_gate():
    spec = importlib.util.spec_from_file_location("public_leak_gate", GATE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


G = load_gate()


def code(rel, phrases=PHRASES):
    """The redacted code the gate prints for `rel` with this phrase list."""
    lines = [l.strip() for l in phrases.splitlines()]
    loaded = sorted({G.alnum(l) for l in lines if l and l[0] not in "#@"} - {""})
    return G.path_code(G.redaction_key(loaded), rel)


def home(name="alice"):
    return "/Us" + "ers/" + name + "/"


def meta(message, author=NOREPLY, committer=NOREPLY):
    return (f"tree {'0' * 40}\nauthor Eric Chang <{author}> 1761609600 +0000\n"
            f"committer Eric Chang <{committer}> 1761609600 +0000\n\n{message}")


def run_gate(files=None, links=None, message=None, exclude=None, phrases=PHRASES, corpus=CORPUS,
             patterns=PATTERNS):
    """Builds a tree from `files` (str or bytes values) and runs the gate. Returns (status, stdout, stderr)."""
    d = tempfile.mkdtemp(prefix="taipo-gate-")
    tree = os.path.join(d, "tree")
    os.makedirs(tree)
    for rel, content in (files or {}).items():
        path = os.path.join(tree, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(content.encode("utf-8") if isinstance(content, str) else content)
    for rel, target in (links or {}).items():
        path = os.path.join(tree, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        os.symlink(target, path)
    if exclude is None:
        exclude = listing([*(files or {}), *(links or {})], links)
    inputs = {"exclude": exclude, "corpus.tsv": corpus, "patterns.txt": patterns, "phrases.txt": phrases}
    for name, text in inputs.items():
        if text is not None:
            with open(os.path.join(d, name), "w", encoding="utf-8") as f:
                f.write(text)
    args = [sys.executable, "-I", GATE, "--tree", tree, "--exclude", os.path.join(d, "exclude"),
            "--corpus", os.path.join(d, "corpus.tsv"), "--patterns", os.path.join(d, "patterns.txt"),
            "--phrases", os.path.join(d, "phrases.txt")]
    if message is not None:
        with open(os.path.join(d, "meta"), "w", encoding="utf-8") as f:
            f.write(meta(message) if isinstance(message, str) else meta(*message))
        args += ["--meta", os.path.join(d, "meta")]
    r = subprocess.run(args, capture_output=True, text=True)
    return r.returncode, r.stdout, r.stderr


class GateCase(unittest.TestCase):
    def assertFinding(self, result, finding):
        """`finding` is `path:line rule`; the gate must print the path's redacted code, never the path."""
        status, out, err = result
        self.assertNotEqual(status, 0, out + err)
        loc, rule = finding.rsplit(" ", 1)
        path, line = loc.rsplit(":", 1)
        if path != "commit" and not path.startswith("redacted-"):
            self.assertNotIn(path, out + err)
            finding = f"{code(path)}:{line} {rule}"
        self.assertIn(finding, out.splitlines(), out + err)

    def assertClean(self, result):
        status, out, err = result
        self.assertEqual(status, 0, out + err)

    def assertNotPrinted(self, result, *texts):
        _, out, err = result
        for t in texts:
            self.assertNotIn(t.lower(), (out + err).lower())


class EncodedIdentityTests(GateCase):
    """A name in the leak patterns is found as plain text in any case and written as character codes."""
    NAME = "Zorvik"  # made up

    def gate(self, text, name="Tests/a.swift"):
        return run_gate({name: text}, patterns=PATTERNS + self.NAME.lower() + "\n")

    def test_plain_and_encoded_names_fail(self):
        n = self.NAME
        hexes = [f"0x{ord(c):02X}" for c in n]
        cases = {
            "plain": f"// {n}",
            "upper": n.upper(),
            "hex-array": "let a = [" + ", ".join(hexes) + "]",
            "hex-lower": "[" + ",".join(h.lower() for h in hexes) + "]",
            "long-hex": " ".join(f"0x{ord(c):08x}" for c in n),
            "scalars": " + ".join(f"String(Character(Unicode.Scalar({h})!))" for h in hexes),
            "u-plus": " ".join(f"U+{ord(c):04X}" for c in n),
            "decimal": "bytes([" + ", ".join(str(ord(c)) for c in n) + "])",
            "swift-escapes": '"' + "".join(f"\\u{{{ord(c):x}}}" for c in n) + '"',
            "padded-swift-escapes": '"' + "".join(f"\\u{{{ord(c):04X}}}" for c in n) + '"',
            "separate-escapes": ", ".join(f'"\\u{{{ord(c):X}}}"' for c in n),
            "json-escapes": '"' + "".join(f"\\u{ord(c):04x}" for c in n) + '"',
            "byte-escapes": '"' + "".join(f"\\x{ord(c):02x}" for c in n) + '"',
            "html-hex": "".join(f"&#x{ord(c):x};" for c in n),
            "html-decimal": "".join(f"&#{ord(c)};" for c in n),
            "percent": "".join(f"%{ord(c):02X}" for c in n),
            "partly-escaped": f'"\\u{{{ord(n[0]):x}}}{n[1:]}"',
            "letters": "[" + ", ".join(f'"{c}"' for c in n) + "].joined()",
            "joined-letters": " + ".join(f"'{c}'" for c in n),
        }
        for name, line in cases.items():
            with self.subTest(form=name):
                r = self.gate("first line\n" + line + "\n")
                self.assertFinding(r, "Tests/a.swift:2 private-identity")
                self.assertNotPrinted(r, n, n.lower())

    def test_codes_over_several_lines_are_reported_where_they_start(self):
        r = self.gate("let a = [\n" + "".join(f"    0x{ord(c):x},  // {i}\n" for i, c in enumerate(self.NAME)) + "]\n")
        self.assertFinding(r, "Tests/a.swift:2 private-identity")

    def test_paths_and_the_commit_message_are_read_too(self):
        percent = "".join(f"%{ord(c):02X}" for c in self.NAME)
        for path in (f"guide/{self.NAME}.md", f"guide/{percent}.md", f"guide/{percent.lower()}/a.md"):
            with self.subTest(path=path):
                self.assertFinding(self.gate("x\n", name=path), f"{path}:0 private-identity")
        codes = ", ".join(f"0x{ord(c):x}" for c in self.NAME)
        for text in (self.NAME, percent, codes):
            with self.subTest(message=text):
                r = run_gate({"a.txt": "x\n"}, message=f"Sync\n\n{text}\n", patterns=PATTERNS + self.NAME.lower() + "\n")
                self.assertRegex(r[1], r"(?m)^commit:\d+ private-identity$")

    def test_usual_ways_to_split_a_name_fail(self):
        cases = {
            "mixed-bases": "[90, 0x6f, 114, 118, 105, 107]",
            "line-comment": "[90, // 10\n111,114,118,105,107]",
            "block-comment": "[90, /* 10, 0x0a */ 111,114,118,105,107]",
            "hash-comment": "[90,  # 10 of them\n 111, 114, 118, 105, 107]",
            "long-comment": "[90, // " + "a long remark 10 " * 12 + "\n111,114,118,105,107]",
            "mixed-bases-and-comments": "[0x5A, // 1\n111, // 2\n0x72, // 3\n118, 105, 107]",
            "comment-after-a-string-with-slashes": "f(\"https://example.org\", [90, // 10\n111,114,118,105,107])",
            "joined-strings": '"Zor" + "vik"',
            "adjacent-strings": '"Zor" "vik"',
            "strings-on-two-lines": '"Zor"\n    + "vik"',
            "three-strings": "'Z' + 'orv' + 'ik'",
            "joined-strings-with-a-comment": '"Zor" + // first half\n    "vik"',
            "joined-strings-with-an-escape": r'"\u{5A}or" + "vik"',
        }
        for name, text in cases.items():
            with self.subTest(form=name):
                self.assertFinding(self.gate("first line\n" + text + "\n"), "Tests/a.swift:2 private-identity")

    def test_an_escape_of_fixed_length_takes_no_letter_after_it(self):
        # `A`, `b` and `c` are hexadecimal digits too.
        for text in (r'"\u005Aabc"', r'"\x5Aabc"', r'"\U0000005Aabc"', "%5Aabc", r'"Z\u0061bc"', r'["\u005A", "a", "b", "c"]'):
            with self.subTest(text=text):
                r = run_gate({"a.json": f"first line\n{text}\n"}, patterns=PATTERNS + "zabc\n")
                self.assertFinding(r, "a.json:2 private-identity")

    def test_other_codes_pass(self):
        codes = [ord(c) for c in self.NAME]
        cases = {
            "another-name": "[" + ", ".join(hex(c + 1) for c in codes) + "]",
            "one-code-missing": "[" + ", ".join(hex(c) for c in codes[:-1]) + "]",
            "another-code-between": "[" + ", ".join(hex(c) for c in codes[:3] + [0x1F600] + codes[3:]) + "]",
            "no-character": "0x110000, 0xD800, 0x7, 9999999 \\u{110000} &#9999999;",
            "far-apart": ("\n" + "." * 80 + "\n").join(hex(c) for c in codes),
            "strings-of-a-list": '["Zor", "vik"]',
            "strings-with-words-between": '"Zor" and then "vik"',
            "mixed-bases-of-another-name": "[90, 0x6f, 114, 118, 105, 108]",
        }
        for name, text in cases.items():
            with self.subTest(form=name):
                self.assertClean(self.gate(text + "\n"))


class RequiredExcludeTests(GateCase):
    """G26: the gate fails closed when the exclude list drops a required entry or has any other problem."""

    ok = listing(["guide/ok.md"])

    def refused(self, exclude):
        status, out, err = run_gate({"guide/ok.md": "ok\n"}, exclude=exclude)
        self.assertEqual(status, 2, f"{exclude}: {out}{err}")
        self.assertIn("the exclude list has ", err)
        self.assertIn("fail closed", err)

    def test_G26_each_required_entry(self):
        self.assertClean(run_gate({"guide/ok.md": "ok\n"}, exclude=self.ok))
        for entry in REQUIRED:
            with self.subTest(entry=entry):
                self.refused(self.ok.replace(f"\n{entry}\n", "\n", 1))
                self.refused(self.ok.replace(f"\n{entry}\n", f"\n# {entry}\n", 1))

    def test_G26_every_other_problem_of_the_list_fails_too(self):
        for extra in ("!guide/*.md\n", "!!new\n", "!\n", "!/new\n", "!guide/ok.md\n", "!Guide/\n"):
            with self.subTest(extra=extra):
                self.refused(self.ok + extra)

    def test_G26_a_path_that_the_list_does_not_name_as_public_fails(self):
        for path in ("new.md", "Guide/ok.md", "docs/plan.md", "guide2/ok.md"):
            with self.subTest(path=path):
                self.assertFinding(run_gate({path: "ok\n"}, exclude=self.ok), f"{path}:0 excluded-path")


class PrivateAssetTests(GateCase):
    """G31: model, tokenizer, TPK1, key, certificate and personal-dictionary files fail by name or header,
    whatever their size; unknown binaries and archives fail; listed formats and paths pass."""

    def test_G31_small_tokenizer_in_site(self):
        r = run_gate({"site/debug/key_tokenizer.json": '{"vocab": {"a": 1, "b": 2}}\n' + " " * 170})
        self.assertFinding(r, "site/debug/key_tokenizer.json:0 private-asset")
        self.assertNotPrinted(r, "vocab")

    def test_G31_asset_names(self):
        cases = {
            "Models/foo.tpk1": "not really a pack\n",
            "Models/k2t/tokenizer_config.json": "{}\n",
            "Models/x.mlmodelc/model.mil": "program\n",
            "Models/model.ckpt": "x\n",
            "certs/AuthKey_FAKE0000.p8": "fake\n",
            "certs/dev.p12": BINARY,
            "certs/site.pem": "fake\n",
            "certs/server.key": "fake\n",
            "Data/user.json": '{"entries": []}\n',
            "config/.env": "A=1\n",
            "site/debug/coreml_config.json": '{"model_type": "synthetic"}\n',  # Astra reproduction D
            "Models/coreml_config.json": "{}\n",
            "Models/k2t/model_config.v2.json": "{}\n",
            "Models/key2text-v9/README.md": "weights live here\n",
            "Models/x.mlpackage/Manifest.json": "{}\n",
            "site/app-config.json": '{"ui": {"hidden_size": 512, "theme": "dark"}}\n',
        }
        for rel, content in cases.items():
            with self.subTest(rel=rel):
                self.assertFinding(run_gate({rel: content}), f"{rel}:0 private-asset")

    def test_G31_model_config_keys_in_any_text_encoding(self):
        """Astra Gate-2 P1: the model-key check parses the raw bytes (UTF-8, UTF-16, UTF-32), and a
        `*config*.json` that does not parse (or is too large to search) fails closed."""
        body = '{"ui":{"hidden_size":512,"theme":"dark"}}'
        cases = {
            "utf-8": body.encode("utf-8"),
            "utf-8-sig": body.encode("utf-8-sig"),
            "utf-16": body.encode("utf-16"),        # with BOM: Astra reproduction
            "utf-16-le": body.encode("utf-16-le"),  # no BOM
            "utf-16-be": body.encode("utf-16-be"),
            "utf-32": body.encode("utf-32"),
            "escaped": b'{"ui": {"hidden\\u005fsize": 512}}',
            "duplicate-key": b'{"a": {"hidden_size": 1}, "a": 2}',  # json.loads keeps only the last "a"
            "broken": b'{"ui": {"hidden_size": 512,',
            "not-json": b"hidden_size = 512\n",
            "cp950": '{"名稱": "長頸鹿", "hidden_size": 1}'.encode("cp950"),
            "deep": b"[" * 100000 + b"]" * 100000,
            "many-keys": ("{" + ",".join(f'"k{i}": {i}' for i in range(20000)) + "}").encode(),
        }
        for label, content in cases.items():
            with self.subTest(encoding=label):
                self.assertFinding(run_gate({"site/app-config.json": content}), "site/app-config.json:0 private-asset")

    def test_G31_config_nesting_depth_limit_is_explicit(self):
        """Python 3.14+ parses 100000 nested arrays without RecursionError, so the gate enforces its own
        JSON_DEPTH_LIMIT (64): deeper fails closed, 64 levels and brackets inside strings pass."""
        limit = G.JSON_DEPTH_LIMIT
        self.assertEqual(limit, 64)
        too_deep = {
            "arrays": "[" * (limit + 1) + "]" * (limit + 1),
            "objects": '{"a":' * (limit + 1) + "1" + "}" * (limit + 1),
            "utf-16": ("[" * (limit + 1) + "]" * (limit + 1)).encode("utf-16"),
        }
        for label, content in too_deep.items():
            with self.subTest(case=label):
                self.assertFinding(run_gate({"site/app-config.json": content}), "site/app-config.json:0 private-asset")
        at_limit = '{"a":' * (limit - 1) + "[1]" + "}" * (limit - 1)
        brackets_in_strings = '{"note": "' + "[{" * 200 + '\\" ]}", "x": [1]}'
        self.assertEqual(G._json_depth(at_limit), limit)
        self.assertEqual(G._json_depth(brackets_in_strings), 2)
        self.assertClean(run_gate({
            "site/app-config.json": at_limit,
            "site/str-config.json": brackets_in_strings,
        }))

    def test_G31_plain_config_json_and_model_named_code_pass(self):
        plain = '{"theme": "dark", "lang": "zh-TW"}\n'
        self.assertClean(run_gate({
            "site/config.json": plain,
            "Sources/taipo-key2text-helper/main.swift": "print(1)\n",
            "benchmarks/submissions/taipo-key2text-v1.json": '{"score": 1}\n',
        }))

    def test_G31_tpk1_header_under_another_name(self):
        r = run_gate({"Data/blob.dat": b"TPK1" + b"\x01\x00" * 50})
        self.assertFinding(r, "Data/blob.dat:0 private-asset")

    def test_G31_archives_and_unknown_binaries(self):
        cases = {
            "vendor/thing.zip": b"PK\x03\x04" + b"\x00" * 40,
            "vendor/renamed.txt": b"PK\x03\x04" + b"\x14\x00" * 20,
            "notes/log.gz": b"\x1f\x8b\x08\x00" + b"\x00" * 20,
            "vendor/pkg.tar": b"plain words\n",
            "Data/blob.dat": BINARY,
            "site/assets/fake.png": BINARY,         # a PNG name without the PNG header
            "Data/other.tlex": b"TLEX\x01\x00" + BINARY,  # .tlex only at the two listed paths
            # Astra reproduction D: no default header for an unknown extension; the declared format is checked
            # before the text test.
            "site/a.dat": b"\x00no-format\x00\x00\xff",
            "site/fake.png": b"\x89PNG\r\n\x1a\n\x00\x00TPK1",
            "bad.png": b"hello\n",
            "site/tpk1.png": make_png(png_chunk(b"IDAT", b"TPK1" + b"\x00" * 8)),  # valid PNG carrying TPK1
            "site/text.png": make_png(png_chunk(b"tEXt", b"Comment\x00hidden")),  # text chunks fail
            "Packaging/icon.png": PNG,              # a valid PNG outside the allowed paths
            # Formats that no public file uses are refused whatever the bytes are.
            "site/x.jpg": b"\xff\xd8\xff" + BINARY + b"\xff\xd9",
            "site/x.gif": b"GIF89a;",
            "site/a.woff2": sized(b"wOF2", 8, b"\x00" * 8 + BINARY),
            "site/AppIcon.icns": sized(b"icns", 4, b"\x00\x00\x00\x00" + BINARY),
        }
        cases.update({f"site/bad-{k}.png": v for k, v in bad_pngs().items()})
        for rel, content in cases.items():
            with self.subTest(rel=rel):
                self.assertFinding(run_gate({rel: content}), f"{rel}:0 binary")

    def test_G31_listed_formats_and_paths_pass(self):
        files = {
            "site/assets/icon.png": PNG,
            "site/assets/split.png": make_split_png(),
            "site/assets/laced.png": make_interlaced_png(),
            "iOS/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png": PNG,
            "site/assets/mark.svg": "<svg xmlns='http://www.w3.org/2000/svg'/>\n",
            "Sources/TaipoCore/Resources/zh.tlex": b"TLEX\x01\x00\x01\x00" + BINARY,
            "Sources/TaipoCore/Resources/en.tlex": b"TLEX\x01\x00\x02\x00" + BINARY,
            "Sources/TaipoCore/Resources/zh.tsv": "字\tzi4\n",
            "Sources/TaipoKey2Text/KeyTokenizer.swift": "struct KeyTokenizer {}\n",
            "guide/tokenizer-notes.md": "how the tokenizer works\n",
            "guide/big5.txt": "長頸鹿在 Quibbleton 公園跳了兩小時 tango\n".encode("cp950"),
        }
        self.assertClean(run_gate(files))

    def test_PB10_the_site_font_passes_only_at_its_path_with_its_sha256(self):
        """The owner approved one font file. The real file is the control; every other path or byte fails."""
        rel = "site/assets/fonts/noto-sans-tc-taipo.woff2"
        self.assertEqual(set(G.PINNED_BINARIES), {rel, *self.FILMS})
        with open(os.path.join(os.path.dirname(HERE), rel), "rb") as f:
            font = f.read()
        self.assertClean(run_gate({rel: font}))
        for label, data in {"one byte": font[:-1] + bytes([font[-1] ^ 1]), "one byte more": font + b"\0", "empty": b"",
                            "text": b"plain words\n", "another font": sized(b"wOF2", 8, b"\x00" * 8 + BINARY)}.items():
            with self.subTest(data=label):
                result = run_gate({rel: data})
                self.assertFinding(result, f"{rel}:0 binary")
                self.assertIn("does not have an approved SHA-256", result[2])
        for other in ("site/noto-sans-tc-taipo.woff2", "site/assets/fonts/other.woff2", "site/assets/fonts/other.txt",
                      "Sources/noto-sans-tc-taipo.woff2"):
            with self.subTest(path=other):
                self.assertFinding(run_gate({other: font}), f"{other}:0 binary")

    FILMS = tuple("site/assets/film/" + name for name in (
        "ios-slip.mp4", "ios-slip.webm", "ios-typing.mp4", "ios-typing.webm", "slip.mp4", "slip.png", "typing.mp4", "typing.png"))

    def test_PB10_the_site_films_pass_only_at_their_path_with_their_sha256(self):
        """The owner approved the site films, and the pictures of the Mac films. Each real file is the control; other bytes and other paths fail."""
        real = {}
        for rel in self.FILMS:
            with open(os.path.join(os.path.dirname(HERE), rel), "rb") as f:
                real[rel] = f.read()
        self.assertClean(run_gate(real))
        for rel, data in real.items():
            kind = "media" if rel.endswith(".mp4") else "binary"  # a picture is a plain PNG, which may stand at another path
            for label, wrong in {"one byte": data[:-1] + bytes([data[-1] ^ 1]), "one byte more": data + b"\0",
                                 "the other film": real[rel.replace("slip", "x").replace("typing", "slip").replace("x.", "typing.")]}.items():
                with self.subTest(path=rel, data=label):
                    self.assertFinding(run_gate({rel: wrong}), f"{rel}:0 {kind}")
            other = rel.replace("film/", "film/more-")
            with self.subTest(path=other):
                self.assertClean(run_gate({other: data})) if rel.endswith(".png") else self.assertFinding(run_gate({other: data}), f"{other}:0 {kind}")

    def test_PB10_the_site_font_in_other_letter_case_or_as_a_symlink_fails(self):
        rel = "site/assets/fonts/noto-sans-tc-taipo.woff2"
        with open(os.path.join(os.path.dirname(HERE), rel), "rb") as f:
            font = f.read()
        for other in ("site/assets/fonts/noto-sans-tc-taipo.WOFF2", "site/assets/fonts/Noto-Sans-TC-Taipo.woff2",
                      "site/assets/Fonts/noto-sans-tc-taipo.woff2"):
            with self.subTest(path=other):
                self.assertFinding(run_gate({other: font}), f"{other}:0 binary")
        self.assertFinding(run_gate({"site/words.txt": "plain words\n"}, links={rel: "../../words.txt"}, exclude=listing([rel])),
                           f"{rel}:0 symlink")

    def test_PB10_utf16_is_not_text(self):
        """Weights can be valid UTF-16, so no UTF-16 file passes, with or without a byte order mark."""
        for label, data in {"words": "plain words\n".encode("utf-16-le"), "mark": "plain words\n".encode("utf-16"),
                            "letters": ("\u0100\u0141" * 64).encode("utf-16-be")}.items():
            with self.subTest(data=label):
                self.assertFinding(run_gate({"guide/a.txt": data}), "guide/a.txt:0 binary")


    def test_G31_png_validator_accepts_real_and_synthetic_pngs(self):
        """Every PNG tracked in this repository and the synthetic positives pass; the invalid ones fail."""
        root = os.path.dirname(HERE)
        tracked = subprocess.run(["git", "-C", root, "ls-files", "-z", "*.png"], capture_output=True,
                                 check=True).stdout.split(b"\0")
        paths = [os.path.join(root, p.decode()) for p in tracked if p]
        self.assertTrue(paths)
        for path in paths:
            with self.subTest(path=path), open(path, "rb") as f:
                self.assertTrue(G.valid_png(f.read()))
        for label, data in {"1x1": PNG, "split": make_split_png(), "interlaced": make_interlaced_png()}.items():
            with self.subTest(png=label):
                self.assertTrue(G.valid_png(data))
        for label, data in bad_pngs().items():
            with self.subTest(png=label):
                self.assertFalse(G.valid_png(data))


class PrivatePhraseTests(GateCase):
    """G32: the private phrase list applies to every path, text line (comments included), symlink target and
    the commit message, also when a phrase is split across lines; the phrase is never printed."""

    def test_G32_phrase_in_source_comment(self):
        r = run_gate({"Sources/a.swift": "let x = 1\n// trained on quorvex-lattice_SET v2\n"})
        self.assertFinding(r, "Sources/a.swift:2 private-phrase")
        self.assertNotPrinted(r, "quorvex", "lattice")

    def test_G32_phrase_split_across_lines(self):
        r = run_gate({"Sources/b.py": "x = 1\n# trained on Quorvex\n#   Lattice\n# Set and more\n"})
        self.assertFinding(r, "Sources/b.py:2 private-phrase")
        self.assertNotPrinted(r, "quorvex")

    def test_G32_phrase_in_path_symlink_and_message(self):
        r = run_gate({"guide/quorvex-lattice-set.md": "ok\n"})
        status, out, _ = r
        self.assertNotEqual(status, 0)
        self.assertRegex(out, r"(?m)^redacted-[0-9a-f]{12}:0 private-phrase$")
        self.assertNotPrinted(r, "quorvex")
        self.assertFinding(run_gate({"guide/a.md": "a\n"}, links={"guide/l": "QuorvexLatticeSet"}),
                           "guide/l:1 private-phrase")
        m = run_gate({"guide/ok.md": "ok\n"}, message=f"Sync from private main\n\nSynced-From: {SYNC_SHA}\n{PHRASE}\n")
        self.assertIn("commit:4 private-phrase", m[1].splitlines(), m[1])

    def test_G32_sentence_split_across_lines(self):
        r = run_gate({"guide/s.md": "intro\n河馬喜歡在月亮上\n烤 marshmallow\n"})
        self.assertFinding(r, "guide/s.md:2 private-sentence")
        self.assertNotPrinted(r, "河馬", "marshmallow")

    def test_G9_fragment_split_across_lines(self):
        for text, line in (("// 企鵝在 Z\norbletonia\n", 1), ("note\n\n在月亮上烤\n\n  marsh\nx\n", 3), ("企鵝在zorble\r\nt\r\n", 1)):
            with self.subTest(text=text):
                r = run_gate({"Sources/a.swift": text})
                self.assertFinding(r, f"Sources/a.swift:{line} private-fragment")
                self.assertNotPrinted(r, "企鵝", "月亮")
        self.assertClean(run_gate({"Sources/a.swift": "企鵝在zor\nble, t\n在月亮上烤\n// marsh\n"}))  # something stands between

    def test_G32_unrelated_text_passes(self):
        self.assertClean(run_gate({"guide/a.md": "Quorvex alone\nLattice alone\n"}))

    def test_G32_list_missing_empty_or_only_comments_fails_closed(self):
        for name, phrases in (("missing", None), ("empty", "\n\n"), ("comments", "# a\n  # b\n")):
            with self.subTest(name=name):
                status, _, err = run_gate({"guide/ok.md": "ok\n"}, phrases=phrases)
                self.assertEqual(status, 2, err)
                self.assertIn("fail closed", err)


class AllowedNameTests(GateCase):
    """G91: an @allow line lets one attribution file show the name in one approved line, and nothing else."""
    NAME = "Data from Quorvex-2."
    LIST = f"Quorvex2\nQuorvex\nLattice\n@allow NOTICE {NAME}\n"

    def test_G91_the_allowed_name_passes_in_its_file_only(self):
        self.assertClean(run_gate({"NOTICE": f"{self.NAME}\n", "README.md": "ok\n"}, phrases=self.LIST))
        for rel in ("README.md", "THIRD_PARTY_NOTICES.md", "Sources/a.swift", "Sources/NOTICE"):
            with self.subTest(rel=rel):
                r = run_gate({"NOTICE": "ok\n", rel: f"// {self.NAME}\n"}, phrases=self.LIST)
                self.assertNotEqual(r[0], 0, r[1])
                self.assertIn(f"{code(rel, self.LIST)}:1 private-phrase", r[1].splitlines())
                self.assertNotPrinted(r, "quorvex")

    def test_G91_other_phrases_still_fail_in_the_attribution_file(self):
        for text in ("Quorvex alone\n", "Quorvex 3\n", "Lattice\n", "Quorvex-2 Lattice\n", "Quorvex-2 and Quorvex\n"):
            with self.subTest(text=text):
                r = run_gate({"NOTICE": text}, phrases=self.LIST)
                self.assertIn(f"{code('NOTICE', self.LIST)}:1 private-phrase", r[1].splitlines(), r[1] + r[2])

    def test_G91_paths_links_and_the_commit_message_are_never_allowed(self):
        self.assertRegex(run_gate({"guide/quorvex-2.md": "ok\n"}, phrases=self.LIST)[1], r"(?m)^redacted-[0-9a-f]{12}:0 private-phrase$")
        r = run_gate({"guide/a.md": "a\n"}, links={"NOTICE": "guide/quorvex-2"}, phrases=self.LIST)
        self.assertIn(f"{code('NOTICE', self.LIST)}:1 private-phrase", r[1].splitlines(), r[1] + r[2])
        r = run_gate({"NOTICE": "ok\n"}, message=f"Sync from private main\n\nSynced-From: {SYNC_SHA}\n{self.NAME}\n", phrases=self.LIST)
        self.assertIn("commit:4 private-phrase", r[1].splitlines(), r[1])

    def test_G91_a_wrong_allow_line_fails_closed(self):
        for line in ("@allow README.md Quorvex-2", "@allow Quorvex-2", "@allow NOTICE", "@allow NOTICE Unlisted", "@allow NOTICE ...",
                     "@allow  NOTICE Quorvex-2", "@allow notice Quorvex-2", "@allow * Quorvex-2", "@ALLOW NOTICE Quorvex-2", "@other"):
            with self.subTest(line=line):
                r = run_gate({"NOTICE": "ok\n"}, phrases=f"Quorvex\n{line}\n")
                self.assertEqual(r[0], 2, r[1] + r[2])
                self.assertIn("fail closed", r[2])
                self.assertNotPrinted(r, "quorvex", "unlisted")

    def test_G91_a_list_with_only_allow_lines_fails_closed(self):
        self.assertEqual(run_gate({"NOTICE": "ok\n"}, phrases="@allow NOTICE Quorvex-2\n")[0], 2)


class ApprovedLineTests(GateCase):
    """G91: an @allow line approves one whole line of one attribution file, and nothing else."""
    LINE = "- Quorvex-2 (CC-BY-4.0), https://example.com/quorvex-2"
    LIST = f"Quorvex2\nQuorvex\nLattice\n@allow NOTICE {LINE}\n"
    BLOCKED = {  # the name again, in text that nobody approved
        "longer name": "model=Quorvex-2XL",
        "training settings": "train Quorvex-2 epochs=4",
        "data path": "data/Quorvex-2/train",
        "list": "- Quorvex-2, another set, a third set",
        "name twice": "Quorvex-2 Quorvex-2",
        "settings on the next line": "Quorvex-2\nepochs=4",
        "text after the approved line": LINE + " epochs=4",
        "text before the approved line": "train " + LINE,
        "space before the approved line": " " + LINE,
        "other letter case": LINE.lower(),
        "other spaces": LINE.replace(" (", "  ("),
        "first half of the approved line": LINE.split(",")[0] + ",\nhttps://example.com/",
        "only a shorter phrase": "Quorvex 3",
        "another phrase": "Lattice",
    }

    def test_G91_the_approved_line_passes_in_its_file_only(self):
        for end in ("\n", " \t\n", "\r\n", ""):
            with self.subTest(end=end):
                self.assertClean(run_gate({"NOTICE": f"Data:\n{self.LINE}{end}", "README.md": "ok\n"}, phrases=self.LIST))
        for rel in ("README.md", "THIRD_PARTY_NOTICES.md", "Sources/a.swift", "Sources/NOTICE"):
            with self.subTest(rel=rel):
                r = run_gate({"NOTICE": "ok\n", rel: self.LINE + "\n"}, phrases=self.LIST)
                self.assertNotEqual(r[0], 0, r[1])
                self.assertIn(f"{code(rel, self.LIST)}:1 private-phrase", r[1].splitlines())
                self.assertNotPrinted(r, "quorvex")

    def test_G91_the_name_in_any_other_line_fails(self):
        for what, text in self.BLOCKED.items():
            with self.subTest(what):
                r = run_gate({"NOTICE": f"{self.LINE}\n{text}\n"}, phrases=self.LIST)
                self.assertEqual(r[1].splitlines()[:1], [f"{code('NOTICE', self.LIST)}:2 private-phrase"], r[1] + r[2])
                self.assertNotPrinted(r, "quorvex")

    def test_G91_a_phrase_over_two_lines_fails(self):
        first, second = "- Quorvex-2 and Quorvex", "2 or Quorvex"
        for allow in (f"@allow NOTICE {first}\n", f"@allow NOTICE {first}\n@allow NOTICE {second}\n"):
            with self.subTest(allow=allow):
                phrases = "Quorvex2\nQuorvex\n" + allow
                self.assertClean(run_gate({"NOTICE": first + "\n"}, phrases=phrases))
                r = run_gate({"NOTICE": f"{first}\n{second}\n"}, phrases=phrases)
                self.assertIn(f"{code('NOTICE', phrases)}:1 private-phrase", r[1].splitlines(), r[1] + r[2])

    def test_G91_paths_links_and_the_commit_message_are_never_allowed(self):
        self.assertRegex(run_gate({"guide/quorvex-2.md": "ok\n"}, phrases=self.LIST)[1], r"(?m)^redacted-[0-9a-f]{12}:0 private-phrase$")
        phrases = self.LIST + "@allow NOTICE guide/quorvex-2\n"
        r = run_gate({"guide/a.md": "a\n"}, links={"NOTICE": "guide/quorvex-2"}, phrases=phrases)
        self.assertIn(f"{code('NOTICE', phrases)}:1 private-phrase", r[1].splitlines(), r[1] + r[2])
        r = run_gate({"NOTICE": "ok\n"}, message=f"Sync from private main\n\nSynced-From: {SYNC_SHA}\n{self.LINE}\n", phrases=self.LIST)
        self.assertIn("commit:4 private-phrase", r[1].splitlines(), r[1])

    def test_G91_a_wrong_allow_line_fails_closed(self):
        for line in (f"@allow README.md {self.LINE}", "@allow Quorvex-2", "@allow NOTICE", "@allow NOTICE Unlisted", "@allow NOTICE ...",
                     f"@allow  NOTICE {self.LINE}", f"@allow notice {self.LINE}", f"@allow * {self.LINE}", f"@ALLOW NOTICE {self.LINE}",
                     "@other", "@allow NOTICE Quorvex", "@allow NOTICE - quorvex:"):  # the last two: only the phrase
            with self.subTest(line=line):
                r = run_gate({"NOTICE": "ok\n"}, phrases=f"Quorvex\n{line}\n")
                self.assertEqual(r[0], 2, r[1] + r[2])
                self.assertIn("fail closed", r[2])
                self.assertNotPrinted(r, "quorvex", "unlisted")

    def test_G91_a_list_with_only_allow_lines_fails_closed(self):
        self.assertEqual(run_gate({"NOTICE": "ok\n"}, phrases=f"@allow NOTICE {self.LINE}\n")[0], 2)


class CommitMessageTests(GateCase):
    """G33: the commit message has a fixed shape; any other line, a non-noreply co-author or a private path
    fails; the text is never printed."""

    ok = f"Sync from private main\n\nSynced-From: {SYNC_SHA}\n"

    def test_G33_fixed_message_passes(self):
        self.assertClean(run_gate({"guide/ok.md": "ok\n"}, message=self.ok))
        coauthor = "Co-authored-by: Ada <123+ada-dev@users.noreply.github.com>\n"
        self.assertClean(run_gate({"guide/ok.md": "ok\n"}, message=self.ok + coauthor))

    def test_G33_private_title_line_fails(self):
        r = run_gate({"guide/ok.md": "ok\n"}, message=self.ok + "- Tune zentrapod weights\n")
        self.assertIn("commit:4 message-format", r[1].splitlines(), r[1])
        self.assertNotPrinted(r, "zentrapod")

    def test_G33_coauthor_needs_noreply(self):
        r = run_gate({"guide/ok.md": "ok\n"}, message=self.ok + "Co-authored-by: Ada <ada@corp.example>\n")
        self.assertIn("commit:4 message-format", r[1].splitlines(), r[1])
        self.assertNotPrinted(r, "corp.example")

    def test_G33_missing_synced_from_fails(self):
        r = run_gate({"guide/ok.md": "ok\n"}, message="Sync from private main\n")
        self.assertIn("commit:0 message-format", r[1].splitlines(), r[1])

    def test_G33_cross_platform_home_paths(self):
        linux = "/ho" + "me/alice/notes"
        windows = "C:" + "\\Us" + "ers\\alice\\notes"
        for text in (home() + "x", linux, windows):
            with self.subTest(text=text[:4]):
                r = run_gate({"guide/p.md": f"see {text}\n"})
                self.assertFinding(r, "guide/p.md:1 home-path")
                self.assertNotPrinted(r, "alice")
        # Positive controls: a path that only contains /home/ deeper inside, and ~ paths.
        self.assertClean(run_gate({"guide/p.md": "use /tmp/home/Library/Application Support/Taipo\n"
                                                "or ~/Library/Application Support/Taipo\n"}))


class WorkflowGateTests(GateCase):
    """G30: the gate runs the workflow policy on the generated tree in public mode."""

    def test_G30_gate_rejects_unknown_and_unsafe_workflows(self):
        ok = ("name: ci\non:\n  pull_request:\npermissions:\n  contents: read\njobs:\n  site-checks:\n"
              "    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v4\n        with:\n"
              "          persist-credentials: false\n")
        self.assertClean(run_gate({".github/workflows/ci.yml": ok}))
        self.assertFinding(run_gate({".github/workflows/evil.yml": ok}), ".github/workflows/evil.yml:0 workflow-unknown")
        leaky = ok + "      - run: echo ${{ secrets.ZORBLE_TOKEN }}\n"
        r = run_gate({".github/workflows/ci.yml": leaky})
        self.assertFinding(r, ".github/workflows/ci.yml:13 workflow-secret")
        self.assertNotPrinted(r, "zorble")


GIT_ENV = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="Fixture",
               GIT_AUTHOR_EMAIL="fixture@example.com", GIT_COMMITTER_NAME="Fixture",
               GIT_COMMITTER_EMAIL="fixture@example.com")


def git(repo, *args, data=None):
    r = subprocess.run(["git", "-C", repo, *args], input=data, capture_output=True, env=GIT_ENV)
    if r.returncode != 0:
        raise AssertionError(f"git {args[0]} failed")
    return r.stdout.decode().strip()


def inputs_dir(phrases, exclude):
    d = tempfile.mkdtemp(prefix="taipo-gate-in-")
    for name, text in {"exclude": exclude, "corpus.tsv": CORPUS, "patterns.txt": PATTERNS, "phrases.txt": phrases}.items():
        with open(os.path.join(d, name), "w", encoding="utf-8") as f:
            f.write(text)
    return d


def run_git_gate(git_dir, target, phrases=PHRASES, commit=False, extra=(), links=None, exclude=None):
    """The list names every file of `target` as public and allows only `links`."""
    d = inputs_dir(phrases, exclude or listing(git(git_dir, "ls-tree", "-rz", "--name-only", target).strip("\0").split("\0"), links))
    args = [sys.executable, "-I", GATE, "--git-dir", git_dir, "--commit" if commit else "--git-tree", target,
            "--exclude", os.path.join(d, "exclude"), "--corpus", os.path.join(d, "corpus.tsv"),
            "--patterns", os.path.join(d, "patterns.txt"), "--phrases", os.path.join(d, "phrases.txt"),
            "--verified", os.path.join(d, "verified"), "--summary", os.path.join(d, "summary"), *extra]
    r = subprocess.run(args, capture_output=True, text=True)
    def read(name):
        path = os.path.join(d, name)
        return open(path, encoding="utf-8").read() if os.path.exists(path) else ""
    return (r.returncode, r.stdout, r.stderr), read("verified"), read("summary")


def new_repo():
    repo = tempfile.mkdtemp(prefix="taipo-gate-git-")
    git(repo, "init", "-q", "-b", "main")
    return repo


class GitObjectTests(GateCase):
    """G28: --git-dir scans the raw Git objects (no checkout, no attribute conversion) and writes the ids it
    rebuilt from the scanned bytes."""

    def test_G28_working_tree_encoding_does_not_hide_a_phrase(self):
        # Astra reproduction A: the blob holds UTF-8 (c3 a9); the working tree file holds Latin-1 (e9).
        phrases = PHRASES + "CaféCanary\n"
        repo = new_repo()
        with open(os.path.join(repo, ".gitattributes"), "w") as f:
            f.write("data.txt working-tree-encoding=ISO-8859-1\n")
        with open(os.path.join(repo, "data.txt"), "wb") as f:
            f.write(b"Caf\xe9Canary\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "encoded")
        self.assertIn(b"\xc3\xa9", subprocess.run(["git", "-C", repo, "cat-file", "blob", "HEAD:data.txt"],
                                                  capture_output=True).stdout)
        r, verified, _ = run_git_gate(os.path.join(repo, ".git"), "HEAD", phrases=phrases)
        self.assertNotEqual(r[0], 0, r[1] + r[2])
        self.assertIn(f"{code('data.txt', phrases)}:1 private-phrase", r[1].splitlines(), r[1] + r[2])
        self.assertEqual(verified, "")
        self.assertNotPrinted(r, "canary", "data.txt")

    def test_G28_verified_ids_match_git(self):
        repo = new_repo()
        os.makedirs(os.path.join(repo, "guide/sub"))
        for rel, text in {"README.md": "hi\n", "guide/a.md": "a\n", "guide/sub/b.md": "b\n", "guide-x.md": "x\n",
                          "run.sh": "#!/bin/sh\n"}.items():
            with open(os.path.join(repo, rel), "w") as f:
                f.write(text)
        os.chmod(os.path.join(repo, "run.sh"), 0o755)
        os.symlink("../README.md", os.path.join(repo, "guide/readme"))
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "files")
        tree = git(repo, "rev-parse", "HEAD^{tree}")
        links = {"guide/readme": "../README.md"}
        r, verified, _ = run_git_gate(os.path.join(repo, ".git"), "HEAD", links=links)
        self.assertClean(r)
        self.assertEqual(verified, f"tree {tree}\n")
        r, verified, _ = run_git_gate(os.path.join(repo, ".git"), "HEAD", commit=True, links=links)
        self.assertNotEqual(r[0], 0)  # a fixture commit has the wrong author and message
        self.assertIn("commit:0 author", r[1].splitlines())
        self.assertEqual(verified, "")

    def test_G28_extract_writes_raw_bytes(self):
        repo = new_repo()
        with open(os.path.join(repo, ".gitattributes"), "w") as f:
            f.write("a.txt working-tree-encoding=ISO-8859-1\n")
        with open(os.path.join(repo, "a.txt"), "wb") as f:
            f.write(b"caf\xe9\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "x")
        out = tempfile.mkdtemp(prefix="taipo-gate-out-")
        r, _, _ = run_git_gate(os.path.join(repo, ".git"), "HEAD", extra=("--extract", os.path.join(out, "t")))
        self.assertClean(r)
        with open(os.path.join(out, "t", "a.txt"), "rb") as f:
            self.assertEqual(f.read(), b"caf\xc3\xa9\n")

    def test_G28_extract_never_writes_outside(self):
        # An in-tree symlink `A` plus a file `a/b`: on a case-insensitive filesystem `a/` would resolve through `A`.
        repo = new_repo()
        outside = tempfile.mkdtemp(prefix="taipo-gate-outside-")
        git(repo, "config", "core.ignorecase", "false")
        entries = {"a/b.md": "b\n", "README.md": "hi\n"}
        for rel, text in entries.items():
            blob = git(repo, "hash-object", "-w", "--stdin", data=text.encode())
            git(repo, "update-index", "--add", "--cacheinfo", f"100644,{blob},{rel}")
        for rel, target in {"A": outside, "B": "README.md"}.items():
            blob = git(repo, "hash-object", "-w", "--stdin", data=target.encode())
            git(repo, "update-index", "--add", "--cacheinfo", f"120000,{blob},{rel}")
        tree = git(repo, "write-tree")
        out = os.path.join(tempfile.mkdtemp(prefix="taipo-gate-out-"), "t")
        run_git_gate(os.path.join(repo, ".git"), tree, extra=("--extract", out),
                     exclude=listing(["README.md", "B"], {"B": "README.md"}))
        self.assertEqual(os.listdir(outside), [])
        self.assertFalse(os.path.islink(os.path.join(out, "A")))  # a symlink that the list does not allow is not written
        self.assertTrue(os.path.islink(os.path.join(out, "B")))

    def test_G28_gitlinks_and_unlisted_symlinks_fail(self):
        repo = new_repo()
        with open(os.path.join(repo, "README.md"), "w") as f:
            f.write("hi\n")
        git(repo, "add", "-A")
        sha = git(repo, "hash-object", "-w", "README.md")
        git(repo, "update-index", "--add", "--cacheinfo", f"160000,{'1' * 40},vendor/sub")
        links = {"guide/up": "../README.md", "guide/out": "../..", "guide/sneaky": "x/../../README.md",
                 "root-up": "../x", "abs": "/etc/passwd", "guide/other": "README.md"}
        for rel, target in links.items():
            blob = git(repo, "hash-object", "-w", "--stdin", data=target.encode())
            git(repo, "update-index", "--add", "--cacheinfo", f"120000,{blob},{rel}")
        tree = git(repo, "write-tree")
        self.assertTrue(sha)
        allowed = {"guide/up": "../README.md", "guide/other": "../README.md"}
        r, _, _ = run_git_gate(os.path.join(repo, ".git"), tree, links=allowed)
        lines = r[1].splitlines()
        self.assertIn(f"{code('vendor/sub')}:0 gitlink", lines, r[1])
        for rel in ("guide/out", "guide/sneaky", "root-up", "abs", "guide/other"):  # the last: listed with another target
            self.assertIn(f"{code(rel)}:0 symlink", lines, rel)
        self.assertNotIn(f"{code('guide/up')}:0 symlink", lines)


class RedactionTests(GateCase):
    """G22, G35: no finding prints a path or file name, on stdout, stderr or the job summary (Astra reproduction E);
    --code-of maps a path to its code for whoever holds the phrase list."""

    def test_G35_content_hit_never_prints_the_file_name(self):
        repo = new_repo()
        with open(os.path.join(repo, "CustomerName.md"), "w") as f:
            f.write(PHRASE + "\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "x")
        r, _, summary = run_git_gate(os.path.join(repo, ".git"), "HEAD")
        self.assertNotEqual(r[0], 0)
        self.assertIn(f"{code('CustomerName.md')}:1 private-phrase", r[1].splitlines())
        for text in (r[1], r[2], summary):
            self.assertNotIn("CustomerName", text)
            self.assertNotIn("quorvex", text.lower())
        self.assertIn(code("CustomerName.md"), summary)

    def test_G35_code_of_and_key(self):
        d = inputs_dir(PHRASES, EXCLUDE)
        out = subprocess.run([sys.executable, "-I", GATE, "--code-of", "guide/a.md", "--phrases",
                              os.path.join(d, "phrases.txt")], capture_output=True, text=True).stdout.strip()
        self.assertEqual(out, code("guide/a.md"))
        self.assertRegex(out, r"^redacted-[0-9a-f]{12}$")
        self.assertNotEqual(code("guide/a.md"), code("guide/a.md", PHRASES + "another\n"))  # keyed by the list


if __name__ == "__main__":
    unittest.main()
