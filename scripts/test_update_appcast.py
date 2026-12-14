#!/usr/bin/env python3
"""Spec 050 Behavior 14 (MB29): unit tests for scripts/update-appcast.py. No Keychain, no network:
a fake sign_update prints a made-up signature."""
import importlib.util
import stat
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

sys.dont_write_bytecode = True  # no scripts/__pycache__ (it embeds the local path; leak gate G19)
ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("update_appcast", ROOT / "scripts/update-appcast.py")
appcast = importlib.util.module_from_spec(spec)
spec.loader.exec_module(appcast)
NS = {"sparkle": appcast.SPARKLE_NS}
FAKE_SIG = "ZmFrZS1zaWduYXR1cmUtZm9yLXRlc3RzLW9ubHk="

CHANGELOG = """# 更新紀錄

## v0.1.2（2026-12-14）

第一行說明 <b>不是標籤</b> & 符號。

### 打字

- 手機號碼 `0912345678` 原樣直出。
- 解鎖 5,652 個同音字 ]]> 不會破壞 XML。

## v0.1.1-beta（2026-12-14）

- 舊版。
"""


EMPTY_FEED = """<?xml version="1.0" encoding="utf-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Taipo</title>
    <link>https://taipo.dev/appcast.xml</link>
    <description>Taipo macOS updates</description>
    <language>zh-TW</language>
  </channel>
</rss>
"""
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


class UpdateAppcastTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.dmg = self.dir / "Taipo-0.1.2-arm64.dmg"
        self.dmg.write_bytes(b"x" * 1234)
        self.changelog = self.dir / "CHANGELOG.md"
        self.changelog.write_text(CHANGELOG, encoding="utf-8")
        self.feed = self.dir / "appcast.xml"
        self.feed.write_text(EMPTY_FEED, encoding="utf-8")
        self.signer = self.dir / "sign_update"
        self.signer.write_text(f'#!/bin/sh\necho \'sparkle:edSignature="{FAKE_SIG}" length="1234"\'\n')
        self.signer.chmod(self.signer.stat().st_mode | stat.S_IXUSR)

    def tearDown(self):
        self.tmp.cleanup()

    def run_main(self, *extra, version="0.1.2", build="202612142020", dmg=None):
        return appcast.main(["--dmg", str(dmg or self.dmg), "--version", version, "--build", build,
                             "--appcast", str(self.feed), "--changelog", str(self.changelog),
                             "--pub-date", "Mon, 14 Dec 2026 12:00:00 GMT", *extra])

    def items(self):
        return ET.fromstring(self.feed.read_text(encoding="utf-8")).findall("channel/item")

    def test_committed_feed_is_valid_and_every_item_is_complete(self):
        rss = ET.fromstring((ROOT / "site/appcast.xml").read_text(encoding="utf-8"))
        self.assertEqual(rss.tag, "rss")
        self.assertEqual(rss.findtext("channel/link"), "https://taipo.dev/appcast.xml")
        for item in rss.findall("channel/item"):
            for name in ("version", "shortVersionString", "minimumSystemVersion"):
                self.assertTrue(item.findtext(SPARKLE + name))
            enclosure = item.find("enclosure")
            self.assertTrue(enclosure.get("url", "").startswith("https://github.com/unknowntpo/taipo/releases/download/"))
            self.assertGreater(int(enclosure.get("length")), 0)
            self.assertTrue(enclosure.get(SPARKLE + "edSignature"))

    def test_writes_all_sparkle_fields_from_sign_update(self):
        self.assertEqual(self.run_main("--sign-update", str(self.signer)), 0)
        [item] = self.items()
        self.assertEqual(item.findtext("sparkle:version", namespaces=NS), "202612142020")
        self.assertEqual(item.findtext("sparkle:shortVersionString", namespaces=NS), "0.1.2")
        self.assertEqual(item.findtext("sparkle:minimumSystemVersion", namespaces=NS), "14.0")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("length"), "1234")
        self.assertEqual(enclosure.get(f"{{{appcast.SPARKLE_NS}}}edSignature"), FAKE_SIG)
        self.assertEqual(enclosure.get("url"),
                         "https://github.com/unknowntpo/taipo/releases/download/v0.1.2/Taipo-0.1.2-arm64.dmg")

    def test_release_notes_are_escaped_and_only_this_version(self):
        self.run_main("--signature", FAKE_SIG, "--length", "1234")
        raw = self.feed.read_text(encoding="utf-8")
        ET.fromstring(raw)
        self.assertNotIn("<b>", raw)
        notes = self.items()[0].findtext("description")
        self.assertIn("<li>手機號碼 <code>0912345678</code> 原樣直出。</li>", notes)
        self.assertIn("<h3>打字</h3>", notes)
        self.assertIn("&lt;b&gt;不是標籤&lt;/b&gt; &amp; 符號", notes)  # changelog text is never HTML
        self.assertIn("]]&gt;", notes)
        self.assertNotIn("舊版", notes)

    def test_same_build_is_replaced_and_newer_goes_first(self):
        self.run_main("--signature", FAKE_SIG, "--length", "1234")
        self.run_main("--signature", FAKE_SIG, "--length", "1234")
        self.assertEqual(len(self.items()), 1)
        dmg3 = self.dir / "Taipo-0.1.3-arm64.dmg"
        dmg3.write_bytes(b"y" * 10)
        self.changelog.write_text(CHANGELOG.replace("## v0.1.2", "## v0.1.3\n\n- 新版。\n\n## v0.1.2", 1), encoding="utf-8")
        self.run_main("--signature", FAKE_SIG, "--length", "10", version="0.1.3", build="202612200000", dmg=dmg3)
        self.assertEqual([i.findtext("sparkle:shortVersionString", namespaces=NS) for i in self.items()],
                         ["0.1.3", "0.1.2"])

    def test_output_leaves_the_feed_untouched(self):
        before = self.feed.read_text(encoding="utf-8")
        out = self.dir / "dry-run.xml"
        self.run_main("--signature", FAKE_SIG, "--length", "1234", "--output", str(out))
        self.assertEqual(self.feed.read_text(encoding="utf-8"), before)
        self.assertEqual(len(ET.fromstring(out.read_text(encoding="utf-8")).findall("channel/item")), 1)

    def test_rejects_bad_input(self):
        for extra, kwargs in [(["--signature", FAKE_SIG, "--length", "99"], {}),       # wrong length
                              (["--signature", FAKE_SIG, "--length", "1234"], {"build": "1.2"}),
                              (["--signature", FAKE_SIG, "--length", "1234"], {"version": "0.1.9"}),  # name/notes
                              ([], {})]:
            with self.assertRaises(SystemExit, msg=str((extra, kwargs))):
                self.run_main(*extra, **kwargs)
        self.assertEqual(self.items(), [])


if __name__ == "__main__":
    unittest.main()
