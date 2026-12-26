# /// script
# requires-python = ">=3.10"
# dependencies = ["fonttools==4.60.1", "brotli==1.1.0"]
# ///
"""Subset the site font to the characters that site/ uses. Run it again after changing any text in site/.

  uv run scripts/site/fonts.py           download the full fonts once, write site/assets/fonts/*.woff2
  uv run scripts/site/fonts.py --check   exit 1 when a character on the site is missing from a subset, or when the leak
                                         gate would refuse the file
  uv run scripts/site/fonts.py --verify  download the full font again, rebuild, and compare: the bytes, the licence, the tables,
                                         the names, the characters and every outline. Exit 1 when anything differs or is extra

The leak gate lets only the exact approved file through (PINNED_BINARIES in scripts/public_leak_gate.py). The same text
and the same full font give the same bytes. New text can give a new file. The owner decided on 2026-12-24: this one file needs
no new approval while it is still Noto Sans TC and --verify passes. Then put its SHA-256 in PINNED_BINARIES.
"""
import hashlib
import re
import struct
import sys
import tempfile
import urllib.request
from pathlib import Path

from fontTools import subset
from fontTools.pens.recordingPen import DecomposingRecordingPen
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "scripts"))
import public_leak_gate  # noqa: E402

OUT = ROOT / "site/assets/fonts"
CACHE = Path.home() / ".cache/taipo-site-fonts"
RAW = "https://github.com/google/fonts/raw/main/ofl/"
TEXT_FILES = [*sorted(str(p.relative_to(ROOT / "site")) for p in (ROOT / "site").rglob("*.html")), "app.js", "ios/ios.js"]
FONTS = {
    "noto-sans-tc-taipo.woff2": (RAW + "notosanstc/NotoSansTC%5Bwght%5D.ttf", RAW + "notosanstc/OFL.txt", (400, 800)),
}
SOURCES = {  # google/fonts, commit b950a7257470b900078f2bf3223823a8602de7e1 (2022-12-09), Noto Sans TC 2.004
    FONTS["noto-sans-tc-taipo.woff2"][0]: "864727d210d54f2537bbe23b3a839436c3992af72de9322af5270897246bd44f",
    FONTS["noto-sans-tc-taipo.woff2"][1]: "1c05c68c34f9708415aada51f17e1b0092d2cea709bf4a94cd38114f9e73d7d9",
}
OUR_NAME, RENAMED = "Taipo Text Subset", (1, 3, 4, 6, 16)  # the subset must not carry the original family name
TABLES = set("BASE GDEF GPOS GSUB HVAR OS/2 STAT avar cmap fvar gasp glyf gvar head hhea hmtx loca maxp name post".split())
UNFILLED = r"【待填[^】]*】"  # a value that a release fills in: the font stays the same when it is filled
ALWAYS = "".join(map(chr, range(0x20, 0x7F))) + "，。、；：？！「」『』（）／…—–·‧“”‘’é↑↓←→"

KEPT = "二互共典受口另叫各呼因國境外她妳守宣層工差布師府批撰據教未格條款步歷環異百盲科稿精組績考聞育臺評賴跑距辭逐高"  # in the approved file, on no page now: kept, so the file and its SHA-256 stay the same


def wanted():
    text = ALWAYS + KEPT
    for name in TEXT_FILES:
        text += re.sub(r"<svg.*?</svg>|" + UNFILLED, "", (ROOT / "site" / name).read_text("utf-8"), flags=re.S)
    return {ord(c) for c in text if c.isprintable()}


def fetch(url, folder=CACHE):
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / url.removeprefix(RAW).replace("/", "-")
    if not path.exists():
        path.write_bytes(urllib.request.urlopen(url).read())
    if hashlib.sha256(path.read_bytes()).hexdigest() != SOURCES[url]:
        sys.exit(f"{path}: not the file that this script was written for; look at what changed in {url}")
    return path


def approved(name):
    """Says so when the leak gate would refuse the file."""
    path = OUT / name
    rel, sha = path.relative_to(ROOT).as_posix(), hashlib.sha256(path.read_bytes()).hexdigest()
    pinned = public_leak_gate.PINNED_BINARIES.get(rel, set())
    if sha not in pinned:
        print(f"{rel}: NOT THE APPROVED FILE; the leak gate will stop the publication.\n"
              f"  SHA-256 now:      {sha}\n  SHA-256 approved: {', '.join(sorted(pinned)) or 'none'}\n"
              "  If the change is meant: run --verify. When it passes, put the new value in PINNED_BINARIES in\n"
              "  scripts/public_leak_gate.py, and keep the published ones.")
    return sha in pinned


def build(out, sources=CACHE):
    """Writes the fonts and LICENSES.txt to out. Returns, for every font, the source glyphs in the order of the new file."""
    out.mkdir(parents=True, exist_ok=True)
    need, kept = wanted(), {}
    notice = ["The font in this folder is a subset of the font below, renamed for this site.\n"
              "It is under the SIL Open Font License 1.1. The full text follows.\n"]
    for name, (url, licence, weights) in FONTS.items():
        font = TTFont(fetch(url, sources), recalcTimestamp=False)  # no build time in the file: the same text gives the same bytes
        order = font.getGlyphOrder()
        opt = subset.Options(flavor="woff2", layout_features=["*"], hinting=False, desubroutinize=True)
        opt.drop_tables += ["DSIG", "vhea", "vmtx", "VORG"]
        s = subset.Subsetter(opt)
        s.populate(unicodes=need)
        s.subset(font)
        kept[name] = [g for g in order if g in s.glyphs_retained]
        if weights:  # keep only the weight range that styles.css uses
            font = instancer.instantiateVariableFont(font, {"wght": weights})
        for r in font["name"].names:
            if r.nameID in RENAMED:
                r.string = OUR_NAME
        font.flavor = "woff2"
        font.save(out / name)
        notice.append(f"\n{'=' * 78}\n{name}\nSource: {url}\n{'=' * 78}\n\n" + fetch(licence, sources).read_text("utf-8-sig"))
    (out / "LICENSES.txt").write_text("".join(notice))
    return kept


def drawn(font, glyph, weight):
    glyphs = font.getGlyphSet(location={"wght": weight})
    pen = DecomposingRecordingPen(glyphs)
    glyphs[glyph].draw(pen)
    return glyphs[glyph].width, pen.value


def apart(one, two):
    """The largest difference between two outlines in font units (1000 to the em); infinite when their shapes differ."""
    if [(op, len(pts)) for op, pts in one[1]] != [(op, len(pts)) for op, pts in two[1]]:
        return float("inf")
    pairs = [(p, q) for (_, a), (_, b) in zip(one[1], two[1]) for p, q in zip(a, b) if p is not None and q is not None]
    return max([abs(one[0] - two[0])] + [abs(p[i] - q[i]) for p, q in pairs for i in (0, 1)])


def verify():
    bad = 0

    def tell(what, ok, detail):
        nonlocal bad
        bad += not ok
        print("ok  " if ok else "FAIL", what + ":", detail)

    with tempfile.TemporaryDirectory() as folder:
        fresh, again = Path(folder) / "source", Path(folder) / "built"
        kept = build(again, fresh)  # a new download, not the cache
        for url, sha in SOURCES.items():
            tell("source", True, f"{url} {sha}")
        tell("licence", (again / "LICENSES.txt").read_bytes() == (OUT / "LICENSES.txt").read_bytes(), "LICENSES.txt is the OFL of the source, word for word")
        tell("files", {p.name for p in OUT.iterdir()} == {*FONTS, "LICENSES.txt"}, sorted(p.name for p in OUT.iterdir()))
        for name, (url, _, weights) in FONTS.items():
            data = (OUT / name).read_bytes()
            tell("rebuilt", data == (again / name).read_bytes(), f"{name} {hashlib.sha256(data).hexdigest()}, {len(data)} bytes")
            # WOFF2 has two places for free data, and a file can go on after its end
            _, _, length, count, _, _, packed, _, _, *extra = struct.unpack(">4sIIHHIIHHIIIII", data[:48])
            font, full = TTFont(OUT / name), TTFont(fetch(url, fresh))
            end = 48 + sum(len(e.toString()) for e in font.reader.tables.values()) + packed
            tell("container", length == len(data) and not any(extra) and not any(data[end:]) and len(data) - end < 4, f"no metadata block, no private block, nothing after the end; {count} tables")
            have, source = set(font.reader.keys()), set(full.reader.keys())
            tell("tables", have == TABLES and have <= source, " ".join(sorted(have)) + "; not taken over: " + " ".join(sorted(source - have)))
            old = {(r.nameID, r.platformID, r.langID): r.toUnicode() for r in full["name"].names}
            new = {(r.nameID, r.platformID, r.langID): r.toUnicode() for r in font["name"].names}
            tell("names", all(v == (OUR_NAME if k[0] in RENAMED else old.get(k)) for k, v in new.items()) and (0, 3, 1033) in new, "; ".join(f"{k[0]}={v}" for k, v in sorted(new.items())))
            cmap, whole = font.getBestCmap(), full.getBestCmap()
            need = wanted()
            tell("characters", set(cmap) == need, f"{len(cmap)}, the ones on the site, the {len(KEPT)} in KEPT and no other; extra: {''.join(map(chr, sorted(set(cmap) - need))) or 'none'}, missing: {''.join(map(chr, sorted(need - set(cmap)))) or 'none'}")
            glyphs = dict(zip(font.getGlyphOrder(), kept[name]))
            tell("glyphs", len(glyphs) == len(font.getGlyphOrder()) == len(kept[name]) and all(glyphs[g] == whole[c] for c, g in cmap.items()), f"{len(glyphs)}: {len(set(cmap.values()))} for the characters, the others are their variants (.notdef, vertical, narrow, regional)")
            empty = [g for g, o in glyphs.items() if o == ".notdef" and not drawn(font, g, weights[0])[1]]  # the subsetter empties it
            most = max(apart(drawn(font, g, w), drawn(full, o, w)) for g, o in glyphs.items() if g not in empty for w in weights)
            tell("outlines", most <= 2, f"every glyph at weights {weights} against the source ({len(empty)} left empty: .notdef); largest difference {most:.2f} of 1000 units (rounding)")
    return 1 if bad else 0


def main():
    if "--verify" in sys.argv:
        return verify()
    if "--check" in sys.argv:
        need, bad = wanted(), 0
        for name in FONTS:
            have = set(TTFont(OUT / name).getBestCmap())
            missing = sorted(chr(c) for c in need - have)
            print(f"{name}: {(OUT / name).stat().st_size / 1024:.0f} KB, {len(have)} characters, missing: {''.join(missing) or 'none'}")
            bad += bool(missing) + (not approved(name))
        return 1 if bad else 0
    build(OUT)
    for name in FONTS:
        print(name, f"{(OUT / name).stat().st_size / 1024:.0f} KB", len(TTFont(OUT / name).getBestCmap()), "characters")
        approved(name)
    return 0


if __name__ == "__main__":
    sys.exit(main())
