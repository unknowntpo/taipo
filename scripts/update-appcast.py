#!/usr/bin/env python3
"""Spec 050 Behavior 14: write the Sparkle 2 item for a notarized DMG into site/appcast.xml.

Standard library only. The newest item comes first; an existing item with the same
sparkle:version is replaced, older items are kept.

  scripts/update-appcast.py --dmg .build/release/Taipo-0.1.2-arm64.dmg --version 0.1.2 \\
      --build 202612142020 --sign-update <path to Sparkle bin/sign_update> [--account taipo-sparkle]
  scripts/update-appcast.py ... --signature <base64> --length <bytes>   (no sign_update; tests)

  --appcast   the feed to update (default site/appcast.xml)
  --output    write here instead of --appcast (the release dry run writes under .build/)
  --changelog CHANGELOG.md; the "## v<version>" section becomes the release notes

The private EdDSA key stays in the macOS Keychain: sign_update reads it there and prints only
`sparkle:edSignature="..." length="..."`.
"""
import argparse
import email.utils
import html
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"
FEED_URL = "https://taipo.dev/appcast.xml"
DOWNLOAD_URL = "https://github.com/unknowntpo/taipo/releases/download/v{version}/Taipo-{version}-arm64.dmg"
MINIMUM_SYSTEM_VERSION = "14.0"
SEMVER = re.compile(r"\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?")
SIGN_OUTPUT = re.compile(r'sparkle:edSignature="([A-Za-z0-9+/=]+)"\s+length="(\d+)"')

ET.register_namespace("sparkle", SPARKLE_NS)
ET.register_namespace("dc", DC_NS)


def sparkle(tag: str) -> str:
    return f"{{{SPARKLE_NS}}}{tag}"


def sign(sign_update: str, dmg: Path, account: str) -> tuple:
    """(signature, length) from Sparkle's sign_update."""
    out = subprocess.run([sign_update, "--account", account, str(dmg)], check=True,
                         capture_output=True, text=True).stdout
    m = SIGN_OUTPUT.search(out)
    if not m:
        raise SystemExit("sign_update printed no sparkle:edSignature/length")
    return m.group(1), int(m.group(2))


def release_notes_html(changelog: str, version: str) -> str:
    """The "## v<version>" section of CHANGELOG.md as simple HTML (headings, lists, paragraphs)."""
    m = re.search(rf"^## v{re.escape(version)}(?![0-9A-Za-z.-]).*$", changelog, flags=re.M)
    if not m:
        raise SystemExit(f"CHANGELOG.md has no '## v{version}' section")
    body = re.split(r"^## ", changelog[m.end():], flags=re.M)[0]

    def inline(text: str) -> str:
        return re.sub(r"`([^`]+)`", r"<code>\1</code>", html.escape(text.strip(), quote=False))

    parts, in_list = [], False
    for line in body.splitlines():
        if line.startswith("- "):
            if not in_list:
                parts.append("<ul>")
                in_list = True
            parts.append(f"<li>{inline(line[2:])}</li>")
            continue
        if in_list:
            parts.append("</ul>")
            in_list = False
        if line.startswith("### "):
            parts.append(f"<h3>{inline(line[4:])}</h3>")
        elif line.strip():
            parts.append(f"<p>{inline(line)}</p>")
    if in_list:
        parts.append("</ul>")
    return "\n".join(parts)


def empty_feed() -> ET.Element:
    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Taipo"
    ET.SubElement(channel, "link").text = FEED_URL
    ET.SubElement(channel, "description").text = "Taipo macOS updates"
    ET.SubElement(channel, "language").text = "zh-TW"
    return rss


def make_item(version: str, build: str, signature: str, length: int, notes: str, pub_date: str) -> ET.Element:
    item = ET.Element("item")
    ET.SubElement(item, "title").text = f"Taipo {version}"
    ET.SubElement(item, "pubDate").text = pub_date
    ET.SubElement(item, sparkle("version")).text = build
    ET.SubElement(item, sparkle("shortVersionString")).text = version
    ET.SubElement(item, sparkle("minimumSystemVersion")).text = MINIMUM_SYSTEM_VERSION
    ET.SubElement(item, "description").text = notes  # ElementTree escapes the HTML
    ET.SubElement(item, "enclosure", {
        "url": DOWNLOAD_URL.format(version=version),
        "length": str(length),
        "type": "application/octet-stream",
        sparkle("edSignature"): signature,
    })
    return item


def update(feed_xml, version: str, build: str, signature: str, length: int, notes: str, pub_date: str) -> str:
    rss = ET.fromstring(feed_xml) if feed_xml and feed_xml.strip() else empty_feed()
    channel = rss.find("channel")
    if channel is None:
        raise SystemExit("appcast has no <channel>")
    for old in channel.findall("item"):
        if (old.findtext(sparkle("version")) or "").strip() == build:
            channel.remove(old)
    items = channel.findall("item")
    index = list(channel).index(items[0]) if items else len(channel)
    channel.insert(index, make_item(version, build, signature, length, notes, pub_date))
    ET.indent(rss, space="  ")
    return '<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(rss, encoding="unicode") + "\n"


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dmg", type=Path, required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--sign-update")
    parser.add_argument("--account", default="taipo-sparkle")
    parser.add_argument("--signature")
    parser.add_argument("--length", type=int)
    parser.add_argument("--appcast", type=Path, default=Path("site/appcast.xml"))
    parser.add_argument("--output", type=Path)
    parser.add_argument("--changelog", type=Path, default=Path("CHANGELOG.md"))
    parser.add_argument("--pub-date", default=email.utils.formatdate(usegmt=True))
    args = parser.parse_args(argv)

    if not SEMVER.fullmatch(args.version):
        raise SystemExit(f"--version is not semantic: {args.version!r}")
    if not args.build.isdigit():
        raise SystemExit(f"--build must be the numeric CFBundleVersion: {args.build!r}")
    if not args.dmg.is_file():
        raise SystemExit(f"no DMG at {args.dmg}")
    expected = f"Taipo-{args.version}-arm64.dmg"
    if args.dmg.name != expected:
        raise SystemExit(f"DMG is named {args.dmg.name}, the download URL expects {expected}")
    if args.sign_update:
        signature, length = sign(args.sign_update, args.dmg, args.account)
    elif args.signature and args.length is not None:
        signature, length = args.signature, args.length
    else:
        raise SystemExit("pass --sign-update, or --signature and --length")
    if length != args.dmg.stat().st_size:
        raise SystemExit(f"length {length} differs from the DMG size {args.dmg.stat().st_size}")

    notes = release_notes_html(args.changelog.read_text(encoding="utf-8"), args.version)
    feed = args.appcast.read_text(encoding="utf-8") if args.appcast.is_file() else ""
    out = update(feed, args.version, args.build, signature, length, notes, args.pub_date)
    ET.fromstring(out)  # never write a feed Sparkle cannot parse
    target = args.output or args.appcast
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(out, encoding="utf-8")
    print(f"appcast: {target} <- {args.version} ({args.build}), {length} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
