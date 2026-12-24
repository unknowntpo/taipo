#!/usr/bin/env python3
"""Spec 050 Behavior 7 (MB38): unit tests for scripts/release_model.py. The models are small made-up files."""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True  # no scripts/__pycache__ (it embeds the local path; leak gate G19)
ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "scripts/release_model.py"
VARIABLES = ("KEY2TEXT_MODEL_DIR", "EXPECTED_KEY2TEXT_ENCODER_SHA256")
DECODERS = ("SharedDecoderStep.mlmodelc/weights/weight.bin", "SharedDecoderStepB4.mlmodelc/weights/weight.bin")
FILES = ("KeyEncoder.mlmodelc/weights/weight.bin", *DECODERS, "key_tokenizer.json")
SHA = "a" * 64


class Case(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name) / "checkout"
        self.root.mkdir()
        self.model = Path(folder.name) / "models/model one"
        self.app = Path(folder.name) / "app/key2text-int4"

    def tool(self, *args, **variables):
        env = {k: v for k, v in os.environ.items() if k not in VARIABLES}
        return subprocess.run([sys.executable, "-I", str(TOOL), "--root", str(self.root), *map(str, args)],
                              env={**env, **variables}, capture_output=True, text=True)

    def passes(self, result, text):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(text, result.stdout)

    def fails(self, result, text):
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(text, result.stderr)


class PinTests(Case):
    def pin_file(self, text=None):
        (self.root / "private/release").mkdir(parents=True)
        if text is None:
            text = (': "${KEY2TEXT_MODEL_DIR:=$HOME/models/model one}"\n'
                    ': "${EXPECTED_KEY2TEXT_ENCODER_SHA256:=' + SHA + '}"\n')
        (self.root / "private/release/macos-model.env").write_text(text, encoding="utf-8")

    def test_MB38_the_pinned_model_is_used(self):
        self.pin_file()
        self.assertEqual(self.tool("pin", HOME="/h").stdout, f"/h/models/model one\n{SHA}\n")

    def test_MB38_a_different_variable_stops(self):
        self.pin_file()
        self.fails(self.tool("pin", HOME="/h", KEY2TEXT_MODEL_DIR="/other"), "this release pins /h/models/model one")
        self.fails(self.tool("pin", HOME="/h", EXPECTED_KEY2TEXT_ENCODER_SHA256="b" * 64), f"this release pins {SHA}")

    def test_MB38_the_same_variable_passes(self):
        self.pin_file()
        self.passes(self.tool("pin", HOME="/h", KEY2TEXT_MODEL_DIR="/h/models/model one",
                              EXPECTED_KEY2TEXT_ENCODER_SHA256=SHA), SHA)

    def test_MB38_a_private_checkout_without_a_pinned_model_stops(self):
        (self.root / "private").mkdir()
        self.fails(self.tool("pin", KEY2TEXT_MODEL_DIR="/other"), "no pinned model")

    def test_MB38_half_a_pin_stops(self):
        self.pin_file("KEY2TEXT_MODEL_DIR=/m\n")
        self.fails(self.tool("pin"), "does not set both")

    def test_MB38_a_public_checkout_uses_the_variables_or_the_default(self):
        self.assertEqual(self.tool("pin", KEY2TEXT_MODEL_DIR="/other").stdout, "/other\n\n")
        self.assertEqual(self.tool("pin", HOME="/h").stdout,
                         "/h/Library/Application Support/Taipo/models/key2text-int4\n\n")


class VerifyTests(Case):
    def setUp(self):
        super().setUp()
        for name in FILES:
            path = self.model / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(name.encode())
        self.write_config(self.model, {"soft_key_input": True, "display_name": "working title"})
        self.manifest = self.root / "private/release/model-manifests/model one.sha256"
        self.manifest.parent.mkdir(parents=True)
        self.manifest.write_text("".join(
            f"{hashlib.sha256((self.model / name).read_bytes()).hexdigest()}  {name}\n"
            for name in (*FILES, "coreml_config.json")), encoding="utf-8")
        shutil.copytree(self.model, self.app)
        self.write_config(self.app, {"soft_key_input": True})

    def write_config(self, folder, config):
        (folder / "coreml_config.json").write_text(json.dumps(config, indent=2), encoding="utf-8")

    def verify(self):
        return self.tool("verify", self.model, "--bundled", self.app)

    def test_MB38_the_listed_model_and_its_copy_pass(self):
        self.passes(self.tool("verify", self.model), "all 5 files match")
        self.passes(self.verify(), "also in the app")

    def test_MB38_a_changed_decoder_stops_before_and_after_the_build(self):
        for name in DECODERS:
            for folder in (self.model, self.app):
                with self.subTest(name=name, folder=folder.name):
                    path = folder / name
                    good = path.read_bytes()
                    path.write_bytes(good[:-1] + b"!")
                    self.fails(self.verify(), f"{folder}: changed: {name}")
                    path.write_bytes(good)

    def test_MB38_a_missing_or_extra_file_stops(self):
        for folder in (self.model, self.app):
            with self.subTest(folder=folder.name):
                (folder / ".DS_Store").write_bytes(b"x")
                self.fails(self.verify(), "not in the list: .DS_Store")
                (folder / ".DS_Store").unlink()
                (folder / "key_tokenizer.json").rename(self.root / "away")
                self.fails(self.verify(), "missing: key_tokenizer.json")
                (self.root / "away").rename(folder / "key_tokenizer.json")

    def test_MB38_the_config_may_only_lose_its_display_name(self):
        self.write_config(self.app, {"soft_key_input": True, "display_name": "working title"})
        self.fails(self.verify(), "still has display_name")
        self.write_config(self.app, {"soft_key_input": False})
        self.fails(self.verify(), "changed: coreml_config.json")

    def test_MB38_a_symlink_stops(self):
        path = self.model / DECODERS[0]
        path.rename(self.root / "weight.bin")
        path.symlink_to(self.root / "weight.bin")
        self.fails(self.verify(), "symlink")

    def test_MB38_a_model_without_a_list_stops(self):
        self.manifest.unlink()
        self.fails(self.verify(), "no file list for this model")

    def test_MB38_a_public_checkout_says_that_nothing_is_compared(self):
        shutil.rmtree(self.root / "private")
        self.passes(self.verify(), "not compared")


class ReleaseScriptTests(unittest.TestCase):
    def test_MB38_the_release_script_checks_before_and_after_the_build(self):
        text = (ROOT / "scripts/release-macos-dmg.sh").read_text(encoding="utf-8")
        order = [text.index(part) for part in (
            'scripts/release_model.py pin)"', 'verify "$KEY2TEXT_MODEL_DIR"\n', "xcodebuild -scheme",
            'ditto "$KEY2TEXT_MODEL_DIR"', 'check_bundled_model "$IME"', 'check_bundled_model "$NESTED"',
            'scripts/make-installer-dmg.sh "$APP"', 'check_bundled_model "$MNT/')]
        self.assertEqual(order, sorted(order))
        self.assertIsNone(re.search(r"source .*macos-model\.env|KEY2TEXT_MODEL_DIR:-", text))


if __name__ == "__main__":
    unittest.main()
