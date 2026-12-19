#!/usr/bin/env python3
"""Spec 019 leak gate: scan a generated public tree (and a commit) for private data.

Usage:
  public_leak_gate.py --tree DIR | --git-dir GITDIR (--git-tree TREE | --commit COMMIT) [--extract DIR]
                      --exclude FILE --corpus FILE --patterns FILE --phrases FILE [--meta FILE]
                      [--summary FILE] [--verified FILE]
  public_leak_gate.py --code-of PATH --phrases FILE

--git-dir scans the raw Git objects of TREE (or of COMMIT and its tree): `git ls-tree -rz` lists every
path, mode and object id, `git cat-file --batch` returns the stored bytes. No checkout and no attribute
(filter, eol, working-tree-encoding) runs between the object store and the scanner. The gate hashes every
blob it scanned, rebuilds the tree objects from those hashes and checks that the result is TREE; with
--commit it also hashes the raw commit and checks its tree line. --verified gets `tree <id>` (and
`commit <id>`) only when every hash matched, so public-sync.sh can check that the object it pushes is the
object that was scanned. --extract writes the raw bytes to DIR for a dry-run reader. --tree scans a
directory instead (unit tests and manual runs).

Findings go to stdout as `<code>:line rule` (line 0 = the whole file; `commit` = the commit). Matched text and
file paths are never printed: <code> is `redacted-<12 hex of HMAC-SHA256(key, path)>`, the key being the
SHA-256 of the private phrase list, so only a holder of that list can map a code back to a path
(`--code-of PATH`). File paths go through the text rules too. Files that are not valid UTF-8 are also decoded
as UTF-16 (LE and BE), Big5 (cp950) and Latin-1, and every decoding is scanned. Identities (--patterns) are
also found when they are written as character codes (hexadecimal or decimal lists, string escapes, lists of
one-character strings) or as joined strings, in file contents, file paths and the commit message. A symlink fails when its target is absolute or leaves the tree (in --git-dir mode: `..` only at the start and never above the tree root);
otherwise its target text is scanned like file text. A gitlink (submodule) fails. The exclude list must keep
the three REQUIRED_EXCLUDES entries. Private phrases (--phrases) and private sentences are also matched across
line breaks. Model, model-config, tokenizer, key and certificate files and model directories fail by name, path
segment, header or content whatever their size (private-asset). A file whose extension is in FORMAT_CHECKS must
be a structurally valid file of that format, under a FORMAT_PATHS directory, with no TPK1 marker; any other
file that is not text fails unless its exact path and header are in BINARY_ALLOW_PATHS (binary). The commit
message must have the fixed shape of Spec 019 Behavior 7 (message-format). .github/workflows/ goes through
scripts/workflow_policy.py in public mode.
Exit 0 = clean, 1 = findings, 2 = missing or unreadable input.
Standard library only. Python 3.10+.
"""
import argparse
import bisect
import hashlib
import hmac
import json
import os
import posixpath
import re
import struct
import subprocess
import sys
import unicodedata
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # -I drops the script directory
import workflow_policy  # noqa: E402

NOREPLY = "10594519+unknowntpo@users.noreply.github.com"
SIZE_LIMIT = 5 * 1024 * 1024  # 5 MB; the largest public file (zh.tsv) is 2.3 MB
FRAGMENT_LEN = 10  # Example: N=10, K=2 caught all 6 private files with 0 public false positives
FRAGMENT_MIN_NON_ASCII = 2
MEDIA_EXT = set(
    "wav m4a flac caf mp3 aac ogg opus bin gguf ggml safetensors onnx pt pth npz mlmodel profraw".split()
)
# macOS and Windows home directories anywhere; Linux home and root home directories only where a path starts
# (so a nested tmp/home directory passes).
# Built by concatenation so this source line does not match itself (G19).
HOME_PATH = re.compile(r"/Users/[A-Za-z0-9._-]+/|(?<![\w./~-])/home/[A-Za-z0-9._-]+/|(?<![\w./~-])/ro" + r"ot/"
                       r"|\b[A-Za-z]:\\Us" + r"ers\\[^\\\s]+\\", re.I)
REQUIRED_EXCLUDES = ["private/", ".public-exclude", ".github/workflows/public-sync.yml"]
# private-asset: weights, compiled models and model directories, model configs, Linux TPK1 packs, tokenizers,
# keys, certificates, the personal dictionary. Any path segment with one of these extensions or a model-directory
# name, a matching file name, a TPK1 header, or a *config*.json that holds model-configuration keys.
ASSET_EXT = set("tpk1 mlmodelc mlpackage ckpt tflite h5 tiktoken p8 p12 pfx pem key jks keystore mobileprovision "
                "provisionprofile".split())
ASSET_NAME = re.compile(r"(?i)(.*tokenizer.*\.json|tokenizer\.model|user\.json|\.env(\..*)?|id_(rsa|ecdsa|ed25519)"
                        r"|coreml_config\.json|.*model_config.*\.json)")
ASSET_SEGMENT = re.compile(r"(?i)key2text-.*")  # Key2Text model directories (key2text-<version>)
CONFIG_NAME = re.compile(r"(?i).*config.*\.json")
MODEL_CONFIG_KEYS = {"model_type", "architectures", "hidden_size", "num_hidden_layers", "num_attention_heads",
                     "vocab_size", "torch_dtype", "d_model", "n_layer", "n_head", "max_position_embeddings",
                     "compute_units", "seq_len", "input_names", "output_names"}
ASSET_MAGIC = (b"TPK1",)
# binary: archives by extension or header, and any file that is not text, except these listed formats
# (extension -> structural check, only under FORMAT_PATHS) and paths (exact path -> header).
ARCHIVE_EXT = set("zip gz tgz tar xz bz2 7z rar zst lz4 dmg pkg ipa xip jar aar whl apk deb rpm".split())
ARCHIVE_MAGIC = (b"PK\x03\x04", b"PK\x05\x06", b"\x1f\x8b", b"BZh", b"\xfd7zXZ\x00", b"7z\xbc\xaf\x27\x1c",
                 b"Rar!", b"\x28\xb5\x2f\xfd")
# Where each listed binary format may live (the public tree has one PNG, under iOS/App/Assets.xcassets/).
FORMAT_PATHS = {"png": ("site/", "iOS/App/Assets.xcassets/")}
FORMAT_PATHS_DEFAULT = ("site/",)
BINARY_ALLOW_PATHS = {
    "Sources/TaipoCore/Resources/zh.tlex": b"TLEX",
    "Sources/TaipoCore/Resources/en.tlex": b"TLEX",
}
TEXT_CONTROL_OK = set("\t\n\r\f\v\x1b")
COAUTHOR = re.compile(r"Co-authored-by: [^<>\n]+ <(\d+\+)?[A-Za-z0-9-]+@users\.noreply\.github\.com>")
SECRETS = [
    re.compile(r"(?<![A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{36}"),
    re.compile(r"github_pat_[A-Za-z0-9_]{82}"),
    re.compile(r"(?<![A-Za-z0-9])hf_[A-Za-z0-9]{30,}"),
    re.compile(r"(?<![A-Za-z0-9])AKIA[0-9A-Z]{16}"),
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    re.compile(r"(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}"),
    re.compile(r"(?<![A-Za-z0-9])xox[abp]-[A-Za-z0-9-]{10,}"),
]
RULES = [
    "excluded-path", "private-sentence", "private-fragment", "media", "home-path",
    "private-identity", "secret", "symlink", "author", "committer",
    "private-phrase", "private-asset", "binary", "message-format", "gitlink",
] + workflow_policy.RULES
ALT_ENCODINGS = ("utf-16-le", "utf-16-be", "cp950", "latin-1")
# private-identity also reads text written as character codes: escapes inside a string (\u{41}, \u0041, \U00000041,
# \x41, &#65;, &#x41;, %41), lists of codes (0x41, U+0041, 65, also mixed), lists of one-character strings, and
# strings next to each other or joined with `+`. It guards against a name that slips in by one of these usual
# spellings; an encoding somebody makes up is not recognized (Spec 019 Behavior 5).
HEX = "[0-9A-Fa-f]"
CHAR_ESCAPE = re.compile(rf"\\u\{{({HEX}{{1,8}})\}}|\\U({HEX}{{8}})|\\[uU]({HEX}{{4}})|\\[xX]({HEX}{{2}})|%({HEX}{{2}})"
                         rf"|&#[xX]({HEX}{{1,6}});|&#(\d{{1,7}});")
DECIMAL_ESCAPE = 7  # its group in CHAR_ESCAPE
# Escapes of a fixed length come first, so `\u0041b` is one code and the letter b.
HEX_CODE = (rf"\\u\{{({HEX}{{1,8}})\}}|\\U({HEX}{{8}})|\\[uU]({HEX}{{4}})|\\[xX]({HEX}{{2}})|%({HEX}{{2}})"
            rf"|&#[xX]({HEX}{{1,6}})|\b0[xX]({HEX}{{1,8}})|\b[uU]\+({HEX}{{4,6}})"
            rf"|(?:\\[uU]\{{?|\b[uU]\+)({HEX}{{1,3}})(?!{HEX})")
DECIMAL_CODE = r"(?<![\w.])(?P<decimal>\d{2,7})(?![\w.])"
CODE_LISTS = [re.compile(r) for r in (HEX_CODE, DECIMAL_CODE, HEX_CODE + "|" + DECIMAL_CODE,
                                      rf"""(["'])(?P<char>{CHAR_ESCAPE.pattern}|[^\\"'\s])\1""")]
CODE_GAP = 48  # characters between two codes of one list, runs of spaces as one: `, ` up to `)!), Character(Unicode.Scalar(`
CODE_GAP_RAW = 2000  # with the spaces, such as a comment that was taken out
STRING = r""""(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'"""
STRING_LITERAL = re.compile(STRING)
STRING_JOIN = re.compile(r"[\s+\\&.()]*")  # what may stand between two strings that make one text
# Comments neither end a list of codes nor add to it. Each view blanks the comments of one family of languages.
COMMENTS = [re.compile(STRING + "|" + c, re.S) for c in (r"(//[^\n]*|/\*.*?\*/|<!--.*?-->)", r"(#[^\n]*)")]


class MissingInput(Exception):
    pass


def read_nonempty_lines(path, what):
    if not os.path.isfile(path):
        raise MissingInput(f"{what} not found")
    with open(path, encoding="utf-8") as f:
        lines = [l.strip() for l in f.read().splitlines()]
    lines = [l for l in lines if l and not l.startswith("#")]
    if not lines:
        raise MissingInput(f"{what} is empty")
    return lines


def normalize(text):
    return "".join(text.split()).lower()


def alnum(text):
    """Letters and digits only, lowercased: phrases match across spaces, punctuation, comment markers and lines."""
    return "".join(c for c in text.lower() if c.isalnum())


def load_phrases(path):
    phrases = sorted({alnum(p) for p in read_nonempty_lines(path, "private phrase list")} - {""})
    if not phrases:
        raise MissingInput("private phrase list is empty")
    return phrases


def check_required_excludes(lines):
    have = {l.lstrip("/") for l in lines}
    for entry in REQUIRED_EXCLUDES:
        if entry not in have:
            raise MissingInput(f"exclude list lacks the required entry {entry}")


def load_corpus(path):
    """Return (full sentences, fragment windows), both normalized."""
    sentences = []
    for line in read_nonempty_lines(path, "corpus"):
        text = line.split("\t", 1)[1] if "\t" in line else line
        text = normalize(text)
        if text:
            sentences.append(text)
    if not sentences:
        raise MissingInput("corpus is empty")
    windows = set()
    for s in sentences:
        if len(s) < FRAGMENT_LEN:
            windows.add(s)
            continue
        for i in range(len(s) - FRAGMENT_LEN + 1):
            w = s[i:i + FRAGMENT_LEN]
            if sum(1 for c in w if ord(c) > 127) >= FRAGMENT_MIN_NON_ASCII:
                windows.add(w)
    return sentences, windows


def exclude_regex(pattern):
    """Patterns are anchored at the repo root. `dir/` = everything under dir; `*` and `?` never cross `/`."""
    pattern = pattern.lstrip("/")
    if pattern.endswith("/"):
        return re.compile(re.escape(pattern) + ".*")
    out = ""
    i = 0
    while i < len(pattern):
        if pattern.startswith("**", i):
            out += ".*"
            i += 2
        elif pattern[i] == "*":
            out += "[^/]*"
            i += 1
        elif pattern[i] == "?":
            out += "[^/]"
            i += 1
        else:
            out += re.escape(pattern[i])
            i += 1
    return re.compile(out)


class GitError(Exception):
    """A git subprocess failed; only the subcommand name is kept (never its output)."""


def redaction_key(phrases):
    return hashlib.sha256("\n".join(phrases).encode("utf-8")).digest()


def path_code(key, rel):
    """The code printed instead of a path: an HMAC keyed by the private phrase list, so it cannot be guessed."""
    return "redacted-" + hmac.new(key, rel.encode("utf-8", "surrogateescape"), hashlib.sha256).hexdigest()[:12]


def code_char(value):
    """The character of a code; a space for a value that is none, so it never joins its neighbours."""
    return chr(value) if 0x20 <= value <= 0x10FFFF and not 0xD800 <= value <= 0xDFFF else " "


def unescape(text):
    """The text with its character escapes read."""
    return CHAR_ESCAPE.sub(lambda m: code_char(int(m.group(m.lastindex), 10 if m.lastindex == DECIMAL_ESCAPE else 16)), text)


def code_text(m):
    """The character that one match of a CODE_LISTS pattern stands for."""
    groups = m.groupdict()
    if groups.get("char") is not None:
        return unescape(groups["char"])
    if groups.get("decimal") is not None:
        return code_char(int(groups["decimal"]))
    return code_char(int(m.group(m.lastindex), 16))


def codes_join(gap):
    return len(gap) <= CODE_GAP_RAW and len(" ".join(gap.split())) <= CODE_GAP


def code_views(text):
    """The text, and the text without the comments of each family of languages; every position stays the same."""
    views = [text]
    for pattern in COMMENTS:
        view = pattern.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)) if m.group(1) else m.group(0), text)
        if view not in views:
            views.append(view)
    return views


class Gate:
    def __init__(self, sentences, windows, identities, phrases=()):
        self.phrases = list(phrases)
        self.sentences = sentences
        self.windows = windows
        self.short = [w for w in windows if len(w) < FRAGMENT_LEN]
        self.identities = [i.lower() for i in identities]
        self.key = redaction_key(self.phrases)
        self.findings = []
        self.counts = {r: 0 for r in RULES}

    def hit(self, where, line, rule):
        finding = f"{where}:{line} {rule}"
        if finding in self.findings:  # the same line found again in another decoding
            return
        self.findings.append(finding)
        self.counts[rule] += 1

    def text_rules(self, where, text, rules=("sentence", "home", "identity", "secret", "phrase")):
        lines = text.splitlines()
        for n, line in enumerate(lines, 1):
            rule = self.line_rule(line, rules)
            if rule:
                self.hit(where, n, rule)
        self.cross_line(where, lines)
        if "identity" in rules:
            for n in sorted(self.encoded_identity(text)):
                self.hit(where, n, "private-identity")

    def cross_line(self, where, lines):
        """Private phrases and full sentences split over several lines; reported at the line where they start."""
        if len(lines) < 2:
            return
        for norm, needles, rule in ((alnum, self.phrases, "private-phrase"),
                                    (normalize, self.sentences, "private-sentence")):
            joined, starts = [], []
            pos = 0
            for line in lines:
                starts.append(pos)
                part = norm(line)
                joined.append(part)
                pos += len(part)
            flat = "".join(joined)
            for needle in needles:
                i = flat.find(needle)
                while i >= 0:
                    n = next(k for k in range(len(starts) - 1, -1, -1) if starts[k] <= i)
                    self.hit(where, n + 1, rule)
                    i = flat.find(needle, i + 1)

    def encoded_identity(self, text):
        """The lines where an identity written as character codes or as joined strings starts."""
        ends = [m.start() for m in re.finditer("\n", text)]
        found = {n for n, line in enumerate(text.splitlines(), 1)
                 if CHAR_ESCAPE.search(line) and self.names_in(unescape(line))}
        for view in code_views(text):
            for token in CODE_LISTS:
                found |= self.runs(view, ends, ((m.start(), m.end(), code_text(m)) for m in token.finditer(view)), codes_join)
            found |= self.runs(view, ends, ((m.start(), m.end(), unescape(m.group(0)[1:-1]))
                                            for m in STRING_LITERAL.finditer(view)), STRING_JOIN.fullmatch)
        return found

    def names_in(self, text):
        low = text.lower()
        return any(i in low for i in self.identities)

    def runs(self, text, ends, tokens, joins):
        """Puts tokens that belong together into one text and returns the lines where an identity starts in it."""
        found, run, starts, last = set(), [], [], None

        def close():
            low = "".join(run)
            for needle in self.identities:
                i = low.find(needle)
                while i >= 0:
                    found.add(bisect.bisect_left(ends, starts[i]) + 1)
                    i = low.find(needle, i + 1)
        for start, end, part in tokens:
            if last is not None and not joins(text[last:start]):
                close()
                run, starts = [], []
            part = part.lower()
            run.append(part)
            starts += [start] * len(part)
            last = end
        close()
        return found

    def path_name(self, rel):
        """The code printed for a file (never the path); the path itself goes through the text rules."""
        where = path_code(self.key, rel)
        rule = self.line_rule(rel, ("sentence", "home", "identity", "secret", "phrase"))
        if rule or self.encoded_identity(rel):
            self.hit(where, 0, rule or "private-identity")
        return where

    def line_rule(self, line, rules):
        if "sentence" in rules:
            norm = normalize(line)
            if any(s in norm for s in self.sentences):
                return "private-sentence"
            if any(norm[i:i + FRAGMENT_LEN] in self.windows for i in range(len(norm) - FRAGMENT_LEN + 1)) or any(
                w in norm for w in self.short
            ):
                return "private-fragment"
        if "home" in rules and HOME_PATH.search(line):
            return "home-path"
        if "identity" in rules:
            low = line.lower()
            if any(i in low for i in self.identities):
                return "private-identity"
        if "secret" in rules and any(p.search(line) for p in SECRETS):
            return "secret"
        if "phrase" in rules and self.phrases:
            flat = alnum(line)
            if any(p in flat for p in self.phrases):
                return "private-phrase"
        return None


# ---------------------------------------------------------------------------------------------------------
# Format checks. A file named with a listed binary extension must really be a file of that format.

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
# Image data and colour chunks only: text (tEXt, zTXt, iTXt), EXIF and private chunks fail.
PNG_CHUNKS = {b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"sRGB", b"gAMA", b"cHRM", b"pHYs", b"iCCP", b"sBIT",
              b"bKGD"}


# Allowed bit depths per colour type (PNG spec 11.2.2).
PNG_DEPTHS = {0: (1, 2, 4, 8, 16), 2: (8, 16), 3: (1, 2, 4, 8), 4: (8, 16), 6: (8, 16)}
PNG_CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
ADAM7 = ((0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2))


def _png_data_size(width, height, depth, colour, interlace):
    """Bytes of filtered image data the IHDR fields require (a filter byte plus packed pixels per row)."""
    bits = depth * PNG_CHANNELS[colour]
    passes = ADAM7 if interlace else ((0, 0, 1, 1),)
    total = 0
    for x0, y0, dx, dy in passes:
        w, h = (width - x0 + dx - 1) // dx, (height - y0 + dy - 1) // dy
        if w > 0 and h > 0:
            total += h * (1 + (w * bits + 7) // 8)
    return total


def valid_png(d):
    """Signature; a 13-byte IHDR first with valid fields; only listed chunks with good CRCs; one run of IDAT
    chunks that inflates to exactly the image size; an empty IEND last with nothing after it."""
    if not d.startswith(PNG_SIGNATURE):
        return False
    i, chunks = len(PNG_SIGNATURE), []
    while True:
        if i + 12 > len(d):
            return False
        n = struct.unpack(">I", d[i:i + 4])[0]
        kind = d[i + 4:i + 8]
        if i + 12 + n > len(d) or kind not in PNG_CHUNKS:
            return False
        if zlib.crc32(d[i + 4:i + 8 + n]) & 0xFFFFFFFF != struct.unpack(">I", d[i + 8 + n:i + 12 + n])[0]:
            return False
        chunks.append((kind, d[i + 8:i + 8 + n]))
        i += 12 + n
        if kind == b"IEND":
            break
    kinds = [k for k, _ in chunks]
    if i != len(d) or chunks[-1][1] or kinds[0] != b"IHDR" or kinds.count(b"IHDR") != 1 or kinds.count(b"IEND") != 1:
        return False
    if len(chunks[0][1]) != 13:
        return False
    width, height, depth, colour, comp, filt, lace = struct.unpack(">IIBBBBB", chunks[0][1])
    if not (0 < width < 2 ** 31 and 0 < height < 2 ** 31) or depth not in PNG_DEPTHS.get(colour, ()):
        return False
    if comp != 0 or filt != 0 or lace not in (0, 1):
        return False
    first = kinds.index(b"IDAT") if b"IDAT" in kinds else -1
    count = kinds.count(b"IDAT")
    if first < 0 or kinds[first:first + count] != [b"IDAT"] * count:
        return False
    expected = _png_data_size(width, height, depth, colour, lace)
    inflater = zlib.decompressobj()
    try:
        raw = inflater.decompress(b"".join(body for k, body in chunks if k == b"IDAT"), expected + 1)
    except zlib.error:
        return False
    return len(raw) == expected and inflater.eof and not inflater.unused_data and not inflater.unconsumed_tail


def _length_at(d, offset, fmt):
    size = struct.calcsize(fmt)
    return len(d) >= offset + size and struct.unpack(fmt, d[offset:offset + size])[0] == len(d)


def valid_ico(d):
    if len(d) < 6 or d[:4] != b"\x00\x00\x01\x00":
        return False
    count = struct.unpack("<H", d[4:6])[0]
    return count > 0 and len(d) >= 6 + 16 * count


FORMAT_CHECKS = {
    "png": valid_png,
    "jpg": lambda d: d.startswith(b"\xff\xd8\xff") and d.endswith(b"\xff\xd9"),
    "jpeg": lambda d: d.startswith(b"\xff\xd8\xff") and d.endswith(b"\xff\xd9"),
    "gif": lambda d: d[:6] in (b"GIF87a", b"GIF89a") and d.endswith(b";"),
    "ico": valid_ico,
    "icns": lambda d: d[:4] == b"icns" and _length_at(d, 4, ">I"),
    "woff": lambda d: d[:4] == b"wOFF" and _length_at(d, 8, ">I"),
    "woff2": lambda d: d[:4] == b"wOF2" and _length_at(d, 8, ">I"),
}


def is_media(rel, data):
    parts = rel.split("/")
    if any(p.rsplit(".", 1)[-1].lower() in MEDIA_EXT for p in parts if "." in p):
        return True
    if len(data) > SIZE_LIMIT:
        return True
    head = data[:12]
    return (head[:4] == b"RIFF" and head[8:12] == b"WAVE") or head[:4] == b"GGUF" or head[4:8] == b"ftyp"


def segment_ext(rel):
    return {p.rsplit(".", 1)[-1].lower() for p in rel.split("/") if "." in p}


JSON_KEY_LIMIT = 10000
# Deepest `[`/`{` nesting a config may have. The limit is explicit because the interpreter's own recursion
# limit is not: Python 3.14+ parses 100000 nested arrays without RecursionError.
JSON_DEPTH_LIMIT = 64
JSON_TOKEN = re.compile(r'"(?:[^"\\]|\\.)*"|[\[\]{}]', re.S)


def _json_depth(text):
    """Deepest `[`/`{` nesting outside JSON strings."""
    depth = deepest = 0
    for m in JSON_TOKEN.finditer(text):
        token = m.group()
        if token in "[{":
            depth += 1
            deepest = max(deepest, depth)
        elif token in "]}":
            depth -= 1
    return deepest


def _config_keys(source):
    """Every object key of a JSON document (bytes or str) at any depth, duplicates included, or None when it
    does not parse, nests deeper than JSON_DEPTH_LIMIT or has more than JSON_KEY_LIMIT keys."""
    keys, count = set(), 0

    def collect(pairs):
        nonlocal count
        count += len(pairs)
        if count > JSON_KEY_LIMIT:
            raise ValueError("too many keys")
        keys.update(k for k, _ in pairs)
        return {}

    try:
        if isinstance(source, bytes):  # decode as json.loads does, so the depth scan sees the same text
            source = source.decode(json.detect_encoding(source), "surrogatepass")
        if _json_depth(source) > JSON_DEPTH_LIMIT:
            return None
        json.loads(source, object_pairs_hook=collect)
    except Exception:  # undecodable, not JSON, nested too deep or too large
        return None
    return keys


def is_private_asset(rel, data):
    parts = rel.split("/")
    name = parts[-1]
    if (segment_ext(rel) & ASSET_EXT or ASSET_NAME.fullmatch(name) or any(ASSET_SEGMENT.fullmatch(p) for p in parts)
            or data.startswith(ASSET_MAGIC)):
        return True
    if CONFIG_NAME.fullmatch(name):
        # json.loads on bytes reads UTF-8 (with or without BOM), UTF-16 and UTF-32; a config it cannot read, or
        # cannot search fully, fails closed. Every text encoding is_text accepts that also parses as JSON must be
        # model-key free too.
        keys = _config_keys(data)
        if keys is None or keys & MODEL_CONFIG_KEYS:
            return True
        for text in text_decodings(data):
            keys = _config_keys(text)
            if keys and keys & MODEL_CONFIG_KEYS:
                return True
    return False


def text_decodings(data):
    """Strict decodings, in order, that is_text tries: UTF-8, UTF-16 (when it looks like UTF-16), Big5."""
    candidates = ["utf-8"]
    if data[:2] in (b"\xff\xfe", b"\xfe\xff") or (len(data) % 2 == 0 and b"\x00" in data):
        candidates += ["utf-16"] if data[:2] in (b"\xff\xfe", b"\xfe\xff") else ["utf-16-le", "utf-16-be"]
    candidates.append("cp950")
    for enc in candidates:
        try:
            yield data.decode(enc)
        except UnicodeDecodeError:
            continue


def is_text(data):
    """True when the bytes decode strictly (UTF-8, UTF-16 or Big5) to characters a text file holds."""
    return any(all(c in TEXT_CONTROL_OK or unicodedata.category(c) not in ("Cc", "Cn", "Co", "Cs") for c in text)
               for text in text_decodings(data))


def is_unlisted_binary(rel, data):
    """The extension is checked first: a listed binary format must be valid (and allowed at that path) whatever
    its bytes look like; then text passes; then only an exact listed path with its header passes."""
    if segment_ext(rel) & ARCHIVE_EXT or data.startswith(ARCHIVE_MAGIC) or data[257:262] == b"ustar":
        return True
    name = rel.rsplit("/", 1)[-1]
    ext = name.rsplit(".", 1)[-1].lower() if "." in name else ""
    if ext in FORMAT_CHECKS:
        return not (rel.startswith(FORMAT_PATHS.get(ext, FORMAT_PATHS_DEFAULT)) and FORMAT_CHECKS[ext](data)
                    and not any(m in data for m in ASSET_MAGIC))
    if is_text(data):
        return False
    if rel in BINARY_ALLOW_PATHS:
        return not data.startswith(BINARY_ALLOW_PATHS[rel])
    return True


def decodings(data):
    """UTF-8, plus UTF-16, Big5 and Latin-1 when the bytes are not clean UTF-8 text (invalid bytes or NULs)."""
    text = data.decode("utf-8", errors="replace")
    out = [text]
    if "�" in text or "\x00" in text:
        out += [data.decode(enc, errors="replace") for enc in ALT_ENCODINGS]
    return out


# ---------------------------------------------------------------------------------------------------------
# Entries: (path, mode, bytes). A symlink's bytes are its target; a gitlink has none.

class Entry:
    __slots__ = ("rel", "mode", "data", "fs_path")

    def __init__(self, rel, mode, data, fs_path=None):
        self.rel, self.mode, self.data, self.fs_path = rel, mode, data, fs_path


def dir_entries(tree):
    for dirpath, dirnames, filenames in os.walk(tree):
        # os.walk lists a symlink to a directory under dirnames and does not follow it.
        links = sorted(d for d in dirnames if os.path.islink(os.path.join(dirpath, d)))
        dirnames[:] = sorted(d for d in dirnames if d not in links)
        for name in sorted(filenames + links):
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, tree).replace(os.sep, "/")
            if os.path.islink(path):
                yield Entry(rel, "120000", os.fsencode(os.readlink(path)), path)
                continue
            with open(path, "rb") as f:
                data = f.read()
            yield Entry(rel, "100755" if os.access(path, os.X_OK) else "100644", data, path)


def run_git(git_dir, *args, data=None):
    r = subprocess.run(["git", "--git-dir", git_dir, *args], input=data, capture_output=True)
    if r.returncode != 0:
        raise GitError(args[0])
    return r.stdout


def cat_batch(git_dir, oids, kind, fmt):
    """Raw bytes of each object, checked against its id (the hash of what was read is the id that was asked)."""
    oids = list(dict.fromkeys(oids))
    if not oids:
        return {}
    out = run_git(git_dir, "cat-file", "--batch", data="".join(o + "\n" for o in oids).encode("ascii"))
    objects, i = {}, 0
    for oid in oids:
        nl = out.index(b"\n", i)
        head = out[i:nl].decode("ascii").split(" ")
        if len(head) != 3 or head[0] != oid or head[1] != kind:
            raise GitError("cat-file")
        size = int(head[2])
        body = out[nl + 1:nl + 1 + size]
        if len(body) != size or out[nl + 1 + size:nl + 2 + size] != b"\n":
            raise GitError("cat-file")
        if hashlib.new(fmt, kind.encode("ascii") + b" %d\0" % size + body).hexdigest() != oid:
            raise GitError("cat-file")
        objects[oid] = body
        i = nl + 2 + size
    return objects


def tree_id(records, fmt):
    """The id of the tree built from (path bytes, mode, oid) records, as Git would write it."""
    root = {}
    for path, mode, oid in records:
        node = root
        parts = path.split(b"/")
        for p in parts[:-1]:
            node = node.setdefault(p, {})
            if not isinstance(node, dict):
                raise GitError("ls-tree")
        node[parts[-1]] = (mode, oid)

    def build(node):
        items = []
        for name, v in node.items():
            if isinstance(v, dict):
                items.append((name + b"/", b"40000", name, build(v)))
            else:
                items.append((name, v[0].encode("ascii"), name, v[1]))
        items.sort(key=lambda x: x[0])
        body = b"".join(m + b" " + n + b"\0" + bytes.fromhex(o) for _, m, n, o in items)
        return hashlib.new(fmt, b"tree %d\0" % len(body) + body).hexdigest()

    return build(root)


def git_entries(git_dir, tree, fmt):
    """Every entry of `tree` from the raw objects, and the tree id rebuilt from the scanned bytes."""
    records = []
    for rec in run_git(git_dir, "ls-tree", "-rz", "--full-tree", tree).split(b"\0"):
        if not rec:
            continue
        head, _, path = rec.partition(b"\t")
        mode, kind, oid = head.decode("ascii").split(" ")
        records.append((path, mode, kind, oid))
    blobs = cat_batch(git_dir, [r[3] for r in records if r[2] == "blob"], "blob", fmt)
    entries = []
    hashed = []
    for path, mode, kind, oid in records:
        data = blobs.get(oid, b"")
        if kind == "blob":  # re-hash what the scanner gets, not what git said
            oid = hashlib.new(fmt, b"blob %d\0" % len(data) + data).hexdigest()
        hashed.append((path, mode, oid))
        entries.append(Entry(path.decode("utf-8", "surrogateescape"), mode, data))
    return entries, tree_id(hashed, fmt)


def lexical_link_escapes(rel, target):
    """Strict check without the filesystem: absolute, `..` after a name, or more `..` than the link's depth."""
    if target.startswith("/") or "\\" in target:
        return True
    up = 0
    for i, p in enumerate(p for p in target.split("/") if p not in ("", ".")):
        if p == "..":
            if i != up:
                return True
            up += 1
    return up > rel.count("/")


def fs_link_escapes(tree, entry, target):
    if os.path.isabs(target):
        return True
    root = os.path.realpath(tree)
    resolved = os.path.realpath(os.path.join(os.path.dirname(entry.fs_path), target))
    return os.path.commonpath([root, resolved]) != root


def scan_entries(gate, entries, excludes, link_escapes):
    entries = list(entries)
    for e in entries:
        rel = e.rel
        where = gate.path_name(rel)
        parts = rel.split("/")
        if (any(r.fullmatch(rel) for r in excludes) or any(p in ("", ".", "..") for p in parts)
                or any(p.lower() == ".git" for p in parts)):
            gate.hit(where, 0, "excluded-path")
            continue
        if e.mode == "160000":
            gate.hit(where, 0, "gitlink")
            continue
        if e.mode == "120000":
            if link_escapes(e, e.data.decode("utf-8", "surrogateescape")):
                gate.hit(where, 0, "symlink")
            gate.text_rules(where, e.data.decode("utf-8", "replace"))
            continue
        if e.mode not in ("100644", "100755"):
            gate.hit(where, 0, "binary")
            continue
        if is_private_asset(rel, e.data):
            gate.hit(where, 0, "private-asset")
            continue
        if is_media(rel, e.data):
            gate.hit(where, 0, "media")
            continue
        if is_unlisted_binary(rel, e.data):
            gate.hit(where, 0, "binary")
        for text in decodings(e.data):
            gate.text_rules(where, text)
    prefix = workflow_policy.WORKFLOW_DIR + "/"
    for e in entries:
        if not e.rel.startswith(prefix):
            continue
        name = e.rel[len(prefix):]
        if "/" in name or e.mode not in ("100644", "100755"):
            gate.hit(gate.path_name(e.rel), 0, "workflow-unknown")
            continue
        for finding in workflow_policy.check_workflow(name, e.data.decode("utf-8", "replace"), public=True):
            loc, rule = finding.rsplit(" ", 1)
            path, line = loc.rsplit(":", 1)
            gate.hit(gate.path_name(path), int(line), rule)


def extract(entries, out):
    """Raw bytes to a directory, for a dry-run reader. Invalid paths, gitlinks and escaping symlinks are
    skipped; regular files are written before any symlink, and nothing is written through a parent directory
    that resolves outside `out` (a case-insensitive filesystem can merge `A` and `a`)."""
    os.makedirs(out, exist_ok=True)
    root = os.path.realpath(out)

    def inside(path):
        parent = os.path.realpath(os.path.dirname(path))
        return os.path.commonpath([root, parent]) == root

    valid = [e for e in entries if e.mode != "160000"
             and not any(p in ("", ".", "..") or p.lower() == ".git" for p in e.rel.split("/"))]
    for e in sorted(valid, key=lambda e: e.mode == "120000"):
        path = os.path.join(out, *e.rel.split("/"))
        if not inside(path):
            continue
        os.makedirs(os.path.dirname(path), exist_ok=True)
        if not inside(path) or os.path.lexists(path):
            continue
        if e.mode == "120000":
            target = os.fsdecode(e.data)
            if not lexical_link_escapes(e.rel, target):
                os.symlink(target, path)
            continue
        with open(path, "xb") as f:
            f.write(e.data)
        if e.mode == "100755":
            os.chmod(path, 0o755)


def scan_meta(gate, raw):
    header, _, message = raw.partition("\n\n")
    for line in header.splitlines():
        for field in ("author", "committer"):
            if line.startswith(field + " "):
                m = re.search(r"<([^>]*)>", line)
                if not m or m.group(1) != NOREPLY:
                    gate.hit("commit", 0, field)
    gate.text_rules("commit", message)
    check_message_shape(gate, message)


def check_message_shape(gate, message):
    """Spec 019 Behavior 7: the title, a blank line, Synced-From, then GitHub noreply co-authors. Nothing else."""
    lines = message.split("\n")
    while lines and lines[-1] == "":
        lines.pop()
    synced = 0
    for n, line in enumerate(lines, 1):
        if n == 1:
            ok = line == "Sync from private main"
        elif n == 2:
            ok = line == ""
        elif re.fullmatch(r"Synced-From: [0-9a-f]{40}", line):
            ok = synced == 0 and n == 3
            synced += 1
        else:
            ok = synced == 1 and bool(COAUTHOR.fullmatch(line))
        if not ok:
            gate.hit("commit", n, "message-format")
    if synced != 1:
        gate.hit("commit", 0, "message-format")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tree")
    ap.add_argument("--git-dir")
    ap.add_argument("--git-tree")
    ap.add_argument("--commit")
    ap.add_argument("--extract")
    ap.add_argument("--exclude")
    ap.add_argument("--corpus")
    ap.add_argument("--patterns")
    ap.add_argument("--phrases", required=True, help="the private phrase list (one per line, # comments)")
    ap.add_argument("--meta")
    ap.add_argument("--summary", help="append per-rule counts and redacted findings here (markdown)")
    ap.add_argument("--verified", help="with --git-dir: write the scanned tree (and commit) ids here")
    ap.add_argument("--code-of", help="print the redacted code of a path and exit")
    args = ap.parse_args()
    try:
        return run(args)
    except MissingInput as e:
        print(f"leak gate: {e}; fail closed", file=sys.stderr)
    except GitError as e:
        print(f"leak gate: git {e} failed; fail closed", file=sys.stderr)
    except Exception as e:  # never echo file content or paths: only the error class
        print(f"leak gate: cannot read an input ({type(e).__name__}); fail closed", file=sys.stderr)
    return 2


def run(args):
    phrases = load_phrases(args.phrases)
    if args.code_of is not None:
        print(path_code(redaction_key(phrases), args.code_of))
        return 0
    if bool(args.tree) == bool(args.git_dir):
        raise MissingInput("give exactly one of --tree and --git-dir")
    if args.git_dir and bool(args.git_tree) == bool(args.commit):
        raise MissingInput("--git-dir needs exactly one of --git-tree and --commit")
    for value, what in ((args.exclude, "exclude list"), (args.corpus, "corpus"), (args.patterns, "leak patterns")):
        if not value:
            raise MissingInput(f"{what} not given")
    exclude_lines = read_nonempty_lines(args.exclude, "exclude list")
    check_required_excludes(exclude_lines)
    excludes = [exclude_regex(p) for p in exclude_lines]
    sentences, windows = load_corpus(args.corpus)
    identities = read_nonempty_lines(args.patterns, "leak patterns")
    gate = Gate(sentences, windows, identities, phrases)
    verified = []
    if args.tree:
        if not os.path.isdir(args.tree):
            raise MissingInput("tree not found")
        entries = list(dir_entries(args.tree))
        scan_entries(gate, entries, excludes, lambda e, t: fs_link_escapes(args.tree, e, t))
        if args.meta:
            with open(args.meta, encoding="utf-8", errors="replace") as f:
                scan_meta(gate, f.read())
    else:
        fmt = run_git(args.git_dir, "rev-parse", "--show-object-format").decode("ascii").strip()
        if fmt not in ("sha1", "sha256"):
            raise GitError("rev-parse")
        if args.commit:
            commit = run_git(args.git_dir, "rev-parse", "--verify", args.commit + "^{commit}").decode("ascii").strip()
            raw = cat_batch(args.git_dir, [commit], "commit", fmt)[commit]
            m = re.match(rb"tree ([0-9a-f]+)\n", raw)
            if not m:
                raise GitError("cat-file")
            tree = m.group(1).decode("ascii")
            scan_meta(gate, raw.decode("utf-8", errors="replace"))
            verified.append(f"commit {commit}")
        else:
            tree = run_git(args.git_dir, "rev-parse", "--verify", args.git_tree + "^{tree}").decode("ascii").strip()
        entries, rebuilt = git_entries(args.git_dir, tree, fmt)
        if rebuilt != tree:
            print("leak gate: the scanned bytes do not hash to the tree; fail closed", file=sys.stderr)
            return 2
        verified.insert(0, f"tree {tree}")
        scan_entries(gate, entries, excludes, lambda e, t: lexical_link_escapes(e.rel, t))
        if args.extract:
            extract(entries, args.extract)
    for f in gate.findings:
        print(f)
    counts = " ".join(f"{r}={n}" for r, n in gate.counts.items())
    print(f"leak gate: {len(gate.findings)} findings ({counts})", file=sys.stderr)
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as f:
            f.write("| Gate rule | Hits |\n| --- | --- |\n")
            f.writelines(f"| {r} | {n} |\n" for r, n in gate.counts.items())
            f.writelines(f"- `{x}`\n" for x in gate.findings)
    if gate.findings:
        return 1
    if args.verified and verified:
        with open(args.verified, "w", encoding="utf-8") as f:
            f.write("\n".join(verified) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
