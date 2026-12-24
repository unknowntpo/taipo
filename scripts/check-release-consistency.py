#!/usr/bin/env python3
"""Release consistency gate (Layer 1 of docs/process/release-checklist.md).

Fast, standard library only. Exit 0 when every check passes, 1 otherwise; each failure prints one line.

  python3 scripts/check-release-consistency.py [--root DIR] [--check-site-version]

Checks:
  a. Version: CFBundleShortVersionString is the same in Packaging/Info.plist and
     Packaging/Settings-Info.plist, equals the default VERSION in scripts/release-macos-dmg.sh, and is
     the first "## v<version>" heading of CHANGELOG.md (an optional date may follow, e.g.
     "## v0.1.2（2026-12-14）"), which has at least one "- " entry. Every "v<version>" in
     README.md is that version. iOS: MARKETING_VERSION in iOS/project.yml ("1.1" or "1.1.0") is the
     first "## iOS <version>" heading, and the app and the keyboard both read the one
     CURRENT_PROJECT_VERSION there.
  b. Site: every data-i18n / data-svg-i18n key in site/index.html exists in both the zh and en
     dictionaries of site/app.js, the two dictionaries have the same keys, no value is empty, and an
     active (not commented-out) Cloudflare Web Analytics beacon <script> is present.
  c. Licenses: LICENSE, MODEL_LICENSE.md, NOTICE and THIRD_PARTY_NOTICES.md exist and carry the
     required notices.
  d. Public text: README.md, CHANGELOG.md, site/index.html, site/app.js, NOTICE,
     THIRD_PARTY_NOTICES.md, MODEL_LICENSE.md and docs/process/release-checklist.md contain no stale
     or confidential phrase. docs/ is private: the public repository skips the checklist and says so; only TAIPO_REPOSITORY=public at the
     root of a public checkout makes it one (Spec 019 G54). Everywhere else the private list must exist and have entries (Spec 019 G34).
  e. Updater (Spec 050 Behavior 14): Packaging/Settings-Info.plist has SUFeedURL
     https://taipo.dev/appcast.xml, an SUPublicEDKey that is a base64 32-byte Ed25519 public key, and
     SUEnableAutomaticChecks; both plists have a numeric CFBundleVersion; site/appcast.xml is a valid
     RSS feed whose items carry sparkle:version, sparkle:shortVersionString, sparkle:edSignature and
     length.

  --check-site-version (run after the notarized DMG is uploaded and site/ is updated): every
  "v<version>" and "Taipo-<version>-arm64.dmg" in site/index.html and site/app.js is the plist version,
  and the first site/appcast.xml item is that version.
"""
import argparse
import base64
import binascii
import plistlib
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # -I drops the script directory
import public_leak_gate  # noqa: E402
import public_list  # noqa: E402

# (d) Stale product wording that must not come back. Confidential phrases (internal document IDs,
# training-data names, exact model size, quantization recipe) are listed, one per line, in
# private/release-forbidden-phrases.txt, which never reaches the public repo (.public-exclude:
# private/); listing them here would publish them.
FORBIDDEN_PHRASES = [
    "整句模式（選用）",
    "CoreML Key2Text 整句模式",
    "| 之後 | iOS 鍵盤 |",
    "開關（打字引擎",
]
PRIVATE_PHRASES_FILE = "private/release-forbidden-phrases.txt"
PUBLIC_TEXT_FILES = ["README.md", "CHANGELOG.md", "site/index.html", "site/privacy/index.html", "site/app.js", "NOTICE",
                     "THIRD_PARTY_NOTICES.md", "MODEL_LICENSE.md", "docs/process/release-checklist.md"]
PRIVATE_TEXT_FILES = {"docs/process/release-checklist.md"}  # absent from the public repo

# (c) file -> notices it must contain.
REQUIRED_NOTICES = {
    "LICENSE": ["Apache License", "Version 2.0"],
    "MODEL_LICENSE.md": ["All Rights Reserved"],
    "NOTICE": ["Apache License, Version 2.0", "MODEL_LICENSE.md", "THIRD_PARTY_NOTICES.md",
               "Sentences from Tatoeba, https://tatoeba.org (CC BY 2.0 FR)", "Sparkle (MIT)"],
    "THIRD_PARTY_NOTICES.md": ["Sentences from Tatoeba, https://tatoeba.org (CC BY 2.0 FR)",
                               "mlx-swift", "mlx-audio-swift", "swift-transformers",
                               "sherpa-onnx", "ONNX Runtime", "sherpa-onnx-qwen3-asr-0.6B-int8",
                               "## Sparkle (MIT)", "Copyright (c) 2006-2013 Andy Matuschak."],
}

BEACON_SCRIPT = re.compile(r"<script[^>]*static\.cloudflareinsights\.com/beacon\.min\.js[^>]*>", re.I)
BEACON_TOKEN = re.compile(r'"token"\s*:\s*"([0-9a-fA-F]+)"')
IOS_PRIVACY_MANIFESTS = ["iOS/App/PrivacyInfo.xcprivacy", "iOS/Keyboard/PrivacyInfo.xcprivacy"]
REQUIRED_IOS_PRIVACY_APIS = {
    "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1", "1C8F.1"},
    "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1"},
    "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1"},
}
SEMVER = r"\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?"
IOS_VERSION = r"\d+\.\d+(?:\.\d+)?"  # App Store versions may be two-part ("1.1"); macOS stays X.Y.Z
# "v0.1.1-beta" or "Taipo-0.1.1-beta-arm64.dmg"; \b keeps "macOS v14" style text out (needs X.Y.Z).
VERSION_MENTION = re.compile(rf"(?<![0-9A-Za-z.])v({SEMVER})(?![0-9A-Za-z])|Taipo-({SEMVER})-arm64\.dmg")


def strip_html_comments(html: str) -> str:
    return re.sub(r"<!--.*?-->", "", html, flags=re.S)


def version_mentions(text: str) -> list:
    """(line, version) for every v<semver> and DMG file name in text."""
    found = []
    for m in VERSION_MENTION.finditer(text):
        found.append((text[:m.start()].count("\n") + 1, m.group(1) or m.group(2)))
    return found


def plist_version(root: Path) -> str:
    path = root / "Packaging/Info.plist"
    if not path.is_file():
        return ""
    with path.open("rb") as f:
        return plistlib.load(f).get("CFBundleShortVersionString", "")


def read(root: Path, rel: str, errors: list) -> str:
    path = root / rel
    if not path.is_file():
        errors.append(f"missing file: {rel}")
        return ""
    return path.read_text(encoding="utf-8")


def check_version(root: Path, errors: list) -> None:
    versions = {}
    for rel in ["Packaging/Info.plist", "Packaging/Settings-Info.plist"]:
        path = root / rel
        if not path.is_file():
            errors.append(f"missing file: {rel}")
            continue
        with path.open("rb") as f:
            versions[rel] = plistlib.load(f).get("CFBundleShortVersionString", "")
    if len(set(versions.values())) != 1:
        errors.append(f"version: CFBundleShortVersionString differs: {versions}")
        return
    version = next(iter(versions.values()), "")
    if not re.fullmatch(r"\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?", version):
        errors.append(f"version: CFBundleShortVersionString is not semantic: {version!r}")
        return

    release = read(root, "scripts/release-macos-dmg.sh", errors)
    m = re.search(r'VERSION="\$\{VERSION:-([^}]+)\}"', release)
    if release and (not m or m.group(1) != version):
        errors.append(f"version: scripts/release-macos-dmg.sh default VERSION is "
                      f"{m.group(1) if m else 'missing'}, plists say {version}")

    changelog = read(root, "CHANGELOG.md", errors)
    if not changelog:
        return
    headings = re.findall(rf"^## v({SEMVER})", changelog, flags=re.M)
    if not headings:
        errors.append("version: CHANGELOG.md has no '## v<version>' heading")
        return
    if headings[0] != version:
        errors.append(f"version: first CHANGELOG.md heading is v{headings[0]}, plists say {version}")
    section = re.split(r"^## ", changelog.split(f"## v{headings[0]}", 1)[1], flags=re.M)[0]
    if not re.search(r"^\s*- \S", section, flags=re.M):
        errors.append(f"version: CHANGELOG.md v{headings[0]} has no entries")

    readme = read(root, "README.md", errors)
    for line, found in version_mentions(readme):
        if found != version:
            errors.append(f"version: README.md:{line} mentions v{found}, plists say {version}")

    ios_project = read(root, "iOS/project.yml", errors)
    if ios_project:
        ios_match = re.search(r'^\s*MARKETING_VERSION:\s*"([^"]+)"', ios_project, flags=re.M)
        if not ios_match:
            errors.append("version: iOS/project.yml is missing MARKETING_VERSION")
        else:
            ios_version = ios_match.group(1)
            ios_headings = re.findall(rf"^## iOS ({IOS_VERSION})(?![\d.])", changelog, flags=re.M)
            if not ios_headings:
                errors.append(f"version: CHANGELOG.md has no '## iOS {ios_version}' heading")
            elif ios_headings[0] != ios_version:
                errors.append(f"version: first iOS CHANGELOG.md heading is iOS {ios_headings[0]}, iOS/project.yml says {ios_version}")
            else:
                ios_section = re.split(r"^## ", changelog.split(f"## iOS {ios_headings[0]}", 1)[1], flags=re.M)[0]
                if not re.search(r"^\s*- \S", ios_section, flags=re.M):
                    errors.append(f"version: CHANGELOG.md iOS {ios_headings[0]} has no entries")


def check_ios_build_number(root: Path, errors: list) -> None:
    """iOS/project.yml holds the one build number, and the app and the keyboard both read it."""
    project = read(root, "iOS/project.yml", errors)
    if not project:
        return
    values = re.findall(r"^\s*CURRENT_PROJECT_VERSION:\s*(.+?)\s*$", project, flags=re.M)
    if len(values) != 1 or not re.fullmatch(r'"[1-9]\d*"', values[0]):
        errors.append(f"version: iOS/project.yml needs exactly one numeric CURRENT_PROJECT_VERSION, found {values}")
    for key, variable in [("CFBundleShortVersionString", "MARKETING_VERSION"), ("CFBundleVersion", "CURRENT_PROJECT_VERSION")]:
        found = re.findall(rf"^\s*{key}:\s*(.+?)\s*$", project, flags=re.M)
        if len(found) < 2 or any(v != f"$({variable})" for v in found):
            errors.append(f"version: the iOS app and keyboard {key} must both be $({variable}), found {found}")


def dictionary_entries(app_js: str, lang: str) -> dict:
    """key -> string value (None when the value is not a one-line string literal)."""
    m = re.search(rf"^\s*{lang}:\s*\{{(.*?)^\s*\}}", app_js, flags=re.M | re.S)
    if not m:
        return {}
    entries = {}
    for key, rest in re.findall(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*:(.*)$", m.group(1), flags=re.M):
        literal = re.match(r"""\s*(?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|`((?:[^`\\]|\\.)*)`)""", rest)
        entries[key] = None if not literal else next(g for g in literal.groups() if g is not None)
    return entries


def dictionary_keys(app_js: str, lang: str) -> set:
    return set(dictionary_entries(app_js, lang))


def check_site(root: Path, errors: list) -> None:
    html = read(root, "site/index.html", errors)
    app = read(root, "site/app.js", errors)
    if not html or not app:
        return
    zh = dictionary_keys(app, "zh")
    en = dictionary_keys(app, "en")
    if not zh or not en:
        errors.append("site: cannot find the zh/en dictionaries in site/app.js")
        return
    for key in sorted(zh - en):
        errors.append(f"site: i18n key only in zh: {key}")
    for key in sorted(en - zh):
        errors.append(f"site: i18n key only in en: {key}")
    used = set(re.findall(r'data-(?:svg-)?i18n="([^"]+)"', html))
    for key in sorted(used - zh):
        errors.append(f"site: index.html uses i18n key missing in zh: {key}")
    for key in sorted(used - en):
        errors.append(f"site: index.html uses i18n key missing in en: {key}")
    for lang in ["zh", "en"]:
        for key, value in sorted(dictionary_entries(app, lang).items()):
            if value is not None and not value.strip():
                errors.append(f"site: i18n value for {key} is empty in {lang}")
    index_beacon = BEACON_SCRIPT.search(strip_html_comments(html))
    if not index_beacon:
        errors.append("site: active Cloudflare Web Analytics beacon <script> missing from site/index.html")
        index_token = None
    else:
        tm = BEACON_TOKEN.search(index_beacon.group(0))
        index_token = tm.group(1) if tm else None
        if not index_token or set(index_token) == {"0"}:
            errors.append("site: site/index.html Cloudflare beacon token is missing or invalid")
    privacy_html = read(root, "site/privacy/index.html", errors)
    if privacy_html:
        privacy_beacon = BEACON_SCRIPT.search(strip_html_comments(privacy_html))
        if not privacy_beacon:
            errors.append("site: active Cloudflare Web Analytics beacon <script> missing from site/privacy/index.html")
        else:
            ptm = BEACON_TOKEN.search(privacy_beacon.group(0))
            privacy_token = ptm.group(1) if ptm else None
            if not privacy_token or set(privacy_token) == {"0"}:
                errors.append("site: site/privacy/index.html Cloudflare beacon token is missing or invalid")
            elif index_token and privacy_token != index_token:
                errors.append("site: site/privacy/index.html Cloudflare beacon token does not match site/index.html")


def check_ios_privacy_manifests(root: Path, errors: list) -> None:
    for rel in IOS_PRIVACY_MANIFESTS:
        path = root / rel
        if not path.is_file():
            errors.append(f"privacy: missing {rel}")
            continue
        try:
            with path.open("rb") as f:
                manifest = plistlib.load(f)
        except Exception as exc:
            errors.append(f"privacy: invalid plist {rel}: {exc}")
            continue
        if manifest.get("NSPrivacyTracking") is not False:
            errors.append(f"privacy: {rel} must set NSPrivacyTracking = false")
        if manifest.get("NSPrivacyCollectedDataTypes") != []:
            errors.append(f"privacy: {rel} must declare empty NSPrivacyCollectedDataTypes")
        accessed = manifest.get("NSPrivacyAccessedAPITypes") or []
        by_type = {
            entry.get("NSPrivacyAccessedAPIType"): set(entry.get("NSPrivacyAccessedAPITypeReasons") or [])
            for entry in accessed
            if isinstance(entry, dict)
        }
        for api_type, req_reasons in REQUIRED_IOS_PRIVACY_APIS.items():
            missing = sorted(req_reasons - by_type.get(api_type, set()))
            if missing:
                errors.append(f"privacy: {rel} missing {api_type} reason(s): {missing}")


def check_site_version(root: Path, errors: list) -> None:
    version = plist_version(root)
    for rel in ["site/index.html", "site/app.js"]:
        for line, found in version_mentions(read(root, rel, errors)):
            if found != version:
                errors.append(f"site-version: {rel}:{line} mentions {found}, plists say {version}")
    items = appcast_items(root, errors)
    first = items[0].findtext(f"{{{SPARKLE_NS}}}shortVersionString") if items else None
    if first != version:
        errors.append(f"site-version: first site/appcast.xml item is {first}, plists say {version}")


SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
FEED_URL = "https://taipo.dev/appcast.xml"


def appcast_items(root: Path, errors: list) -> list:
    text = read(root, "site/appcast.xml", errors)
    if not text:
        return []
    try:
        rss = ET.fromstring(text)
    except ET.ParseError as e:
        errors.append(f"updater: site/appcast.xml is not valid XML: {e}")
        return []
    if rss.tag != "rss" or rss.find("channel") is None:
        errors.append("updater: site/appcast.xml is not an RSS feed with a <channel>")
        return []
    return rss.findall("channel/item")


def check_updater(root: Path, errors: list) -> None:
    plists = {}
    for rel in ["Packaging/Info.plist", "Packaging/Settings-Info.plist"]:
        path = root / rel
        if path.is_file():
            with path.open("rb") as f:
                plists[rel] = plistlib.load(f)
    for rel, plist in plists.items():
        if not str(plist.get("CFBundleVersion", "")).isdigit():
            errors.append(f"updater: {rel} CFBundleVersion is not numeric: {plist.get('CFBundleVersion')!r}")
    settings = plists.get("Packaging/Settings-Info.plist", {})
    if settings.get("SUFeedURL") != FEED_URL:
        errors.append(f"updater: Settings-Info.plist SUFeedURL is {settings.get('SUFeedURL')!r}, expected {FEED_URL}")
    try:
        key = base64.b64decode(settings.get("SUPublicEDKey", ""), validate=True)
    except (binascii.Error, ValueError):
        key = b""
    if len(key) != 32:
        errors.append("updater: Settings-Info.plist SUPublicEDKey is not a base64 32-byte Ed25519 public key")
    if settings.get("SUEnableAutomaticChecks") is not True:
        errors.append("updater: Settings-Info.plist SUEnableAutomaticChecks is not true")
    for index, item in enumerate(appcast_items(root, errors), 1):
        enclosure = item.find("enclosure")
        fields = {
            "sparkle:version": (item.findtext(f"{{{SPARKLE_NS}}}version") or "").isdigit(),
            "sparkle:shortVersionString": bool(item.findtext(f"{{{SPARKLE_NS}}}shortVersionString")),
            "sparkle:edSignature": enclosure is not None and bool(enclosure.get(f"{{{SPARKLE_NS}}}edSignature")),
            "length": enclosure is not None and (enclosure.get("length") or "").isdigit(),
        }
        for name, ok in fields.items():
            if not ok:
                errors.append(f"updater: site/appcast.xml item {index} lacks a valid {name}")


def check_licenses(root: Path, errors: list) -> None:
    for rel, notices in REQUIRED_NOTICES.items():
        text = read(root, rel, errors)
        if not text:
            continue
        for notice in notices:
            if notice not in text:
                errors.append(f"licenses: {rel} lacks {notice!r}")


def check_phrases(root: Path, errors: list) -> str:
    confidential = []
    allowed = {}  # file -> its approved lines, from the private list (public_list.split_phrases)
    private = root / PRIVATE_PHRASES_FILE
    if private.is_file():
        lines = [raw.strip() for raw in private.read_text(encoding="utf-8").splitlines()]
        try:
            listed, allowed = public_list.split_phrases([line for line in lines if line and not line.startswith("#")])
        except ValueError as e:
            errors.append(f"phrases: {e}")
            listed = [line for line in lines if line and line[0] not in "#@"]
        confidential = sorted({public_list.alnum(phrase) for phrase in listed} - {""})
        note = f"{len(FORBIDDEN_PHRASES) + len(confidential)} phrases incl. private list"
    else:
        note = f"{len(FORBIDDEN_PHRASES)} public phrases; {PRIVATE_PHRASES_FILE} not found"
    # Spec 019 G34: a private checkout must carry a non-empty private list; the public repo
    # (public_list.is_public_copy) has no private/ and checks the public phrases only. Two separate lists, two separate scopes:
    #   private/release-forbidden-phrases.txt (this check): release wording banned from the 9 public release
    #     files in PUBLIC_TEXT_FILES only.
    #   private/leak-phrases.txt (scripts/public_leak_gate.py via public-sync.sh): confidential words banned
    #     from every path, line and commit of the whole public tree.
    # The leak gate never reads this release list, so a confidential word must be in private/leak-phrases.txt
    # to be kept out of the public repo; listing it here only keeps it out of the 9 release files.
    try:
        public = public_list.is_public_copy(root)
    except public_list.NotACheckout as e:
        errors.append(f"phrases: {e}")
        public = False
    if not public and not confidential:
        errors.append(f"phrases: {PRIVATE_PHRASES_FILE} is missing or has no entries in a private checkout")
    gate = public_leak_gate.Gate((), (), (), confidential)
    for rel in PUBLIC_TEXT_FILES:
        if rel in PRIVATE_TEXT_FILES and public and not (root / rel).exists():
            note += f"; {rel} skipped: not in the public repository"
            continue
        text = read(root, rel, errors)
        for phrase in FORBIDDEN_PHRASES:  # an approved line never passes a public phrase
            line = next((n for n, line in enumerate(text.split("\n"), 1) if phrase.lower() in line.lower()), None)
            if line:
                errors.append(f"phrases: {rel}:{line} contains forbidden phrase {phrase!r}")
        # Spec 019 G91: the matching of the leak gate itself, so that a phrase over several lines is found here too.
        # A confidential phrase is never printed, only the line where it starts.
        found = gate.matches(text, allowed.get(rel, ()))
        for line in sorted({n for n, rule in found if rule == "private-phrase"}):
            errors.append(f"phrases: {rel}:{line} contains forbidden phrase (private list entry)")
    return note


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--check-site-version", action="store_true",
                        help="also require site/ download links and version pills to match the plists "
                             "(run after the notarized DMG is uploaded and site/ is updated)")
    args = parser.parse_args()
    errors: list = []
    check_version(args.root, errors)
    check_ios_build_number(args.root, errors)
    check_site(args.root, errors)
    check_ios_privacy_manifests(args.root, errors)
    check_licenses(args.root, errors)
    check_updater(args.root, errors)
    note = check_phrases(args.root, errors)
    if args.check_site_version:
        check_site_version(args.root, errors)
    for error in errors:
        print(f"FAIL {error}")
    if errors:
        print(f"release consistency: {len(errors)} problem(s)")
        return 1
    site = ", site version" if args.check_site_version else ""
    print(f"release consistency: ok (version, README version, site i18n + beacon, licenses, updater, "
          f"public phrases: {note}{site})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
