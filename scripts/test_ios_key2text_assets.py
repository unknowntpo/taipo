#!/usr/bin/env python3
"""Spec 054 DM5: a build without the complete default iPhone model (v2p9a-30k) fails and names the file.
Run: python3 -m unittest scripts/test_ios_key2text_assets.py"""
import hashlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
IOS = ROOT / "scripts/ios"
NAMES = [line[66:] for line in (IOS / "default-key2text.sha256").read_text().splitlines()]


class DefaultModelTests(unittest.TestCase):
    """The real scripts with small stand-in files and a list of their hashes: no weights are needed."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="taipo-k2t-"))
        self.addCleanup(shutil.rmtree, self.root)
        self.scripts = self.root / "scripts/ios"
        self.scripts.mkdir(parents=True)
        for name in ("check-key2text-v2p9a.sh", "prepare-assets.sh"):
            shutil.copy(IOS / name, self.scripts)
        self.model = self.root / "model"
        for name in NAMES:
            (self.model / name).parent.mkdir(parents=True, exist_ok=True)
            (self.model / name).write_text("test " + name)
        (self.scripts / "default-key2text.sha256").write_text(
            "".join(f"{hashlib.sha256((self.model / n).read_bytes()).hexdigest()}  {n}\n" for n in NAMES))
        # prepare-assets.sh downloads nothing when this folder exists.
        self.vendor = self.root / "iOS/Vendor"
        (self.vendor / "SherpaOnnxC.xcframework").mkdir(parents=True)
        self.staged = self.vendor / "key2text-v2p9a-30k"

    def run_script(self, name, *args):
        return subprocess.run(["/bin/bash", str(self.scripts / name), *map(str, args)], capture_output=True, text=True)

    def assert_fails(self, done, *words):
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        for word in ("error: Key2Text v2p9a-30k", "--key2text-v2p9a-dir", *words):
            self.assertIn(word, done.stderr)

    def test_DM5_the_list_is_the_iOS_subset(self):
        self.assertEqual(len(NAMES), 13)
        self.assertEqual({n.split("/")[0] for n in NAMES}, {"KeyEncoder.mlmodelc", "SharedDecoderStep.mlmodelc",
                         "coreml_config.json", "key_tokenizer.json", "output_tokenizer.json"})

    def test_DM5_the_check_names_every_bad_file(self):
        check = "check-key2text-v2p9a.sh"
        self.assertEqual(self.run_script(check, self.model).returncode, 0)
        for name in NAMES:
            with self.subTest(name=name):
                good = (self.model / name).read_bytes()
                (self.model / name).unlink()
                self.assert_fails(self.run_script(check, self.model), f"missing {self.model / name}")
                (self.model / name).write_bytes(good[:-1] + b"!")
                self.assert_fails(self.run_script(check, self.model), f"sha256 mismatch for {self.model / name}")
                (self.model / name).write_bytes(good)
        extra = self.model / "SharedDecoderStepB4.mlmodelc/model.mil"
        extra.parent.mkdir()
        extra.write_text("desktop")
        self.assert_fails(self.run_script(check, self.model), f"unexpected file {extra}")
        self.assert_fails(self.run_script(check, self.root / "none"), f"missing folder {self.root / 'none'}")

    def test_DM5_prepare_needs_the_default_model_once(self):
        prepare = "prepare-assets.sh"
        self.assert_fails(self.run_script(prepare, "--shipping-only"), f"missing folder {self.staged}")
        for args in (("--key2text-v2p9a-dir", self.model), ()):
            done = self.run_script(prepare, "--shipping-only", *args)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        # A bad source never replaces a good copy.
        (self.model / "key_tokenizer.json").write_text("other")
        self.assert_fails(self.run_script(prepare, "--shipping-only", "--key2text-v2p9a-dir", self.model), "key_tokenizer.json")
        self.assertEqual(self.run_script("check-key2text-v2p9a.sh", self.staged).returncode, 0)

    def test_DM5_builds_and_uploads_run_the_check(self):
        project = (ROOT / "iOS/project.yml").read_text()
        target = project.split("\n  TaipoKey2TextCoreML:\n", 1)[1].split("\n  TaipoIME:\n", 1)[0]
        self.assertIn("      - path: Vendor/key2text-v2p9a-30k\n        type: folder\n        buildPhase: resources\n", target)
        self.assertIn('scripts/ios/check-key2text-v2p9a.sh" "${SRCROOT}/Vendor/key2text-v2p9a-30k"', target.split("preBuildScripts:")[1].split("postBuildScripts:")[0])
        upload = (IOS / "upload-testflight.sh").read_text()
        for folder in ('"$VENDOR_DIR/key2text-v2p9a-30k"', '"$K2T_V2P9A_FW_DIR"'):
            self.assertIn(f'"$TOOLS/check-key2text-v2p9a.sh" {folder} || fail', upload)
        for path in (ROOT / "iOS/project.yml", IOS / "upload-testflight.sh"):
            self.assertNotIn("TAIPO_BUNDLE_L2C", path.read_text())


if __name__ == "__main__":
    unittest.main()
