#!/usr/bin/env python3
"""Spec 054 DM8: an app never promises an OS version that a bundled Core ML model cannot run on.
Run: python3 -I scripts/test_check_model_os.py"""
import importlib.util
import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/check-model-os.py"
APPLE = {"macOS": "15.0", "iOS": "18.0", "tvOS": "18.0"}


class ModelOSTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="taipo-model-os-"))
        self.addCleanup(shutil.rmtree, self.root)
        self.one = self.model("one/A.mlmodelc", [{"availability": APPLE}])
        self.model("two/B.mlmodelc", [{"availability": {**APPLE, "iOS": "17.0"}}])

    def model(self, name, content):
        path = self.root / name / "metadata.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content if isinstance(content, str) else json.dumps(content))
        return path

    def run_check(self, *args):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), *map(str, args)], capture_output=True, text=True)

    def assert_fails(self, done, *words):
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        for word in words:
            self.assertIn(word, done.stderr)

    def test_DM8_the_app_must_ask_for_at_least_the_version_of_every_model(self):
        for minimum in ("18", "18.0", "18.0.0", "18.1", "26.0"):
            self.assertEqual(self.run_check("iOS", minimum, self.root).returncode, 0, minimum)
        for minimum in ("17.0", "17.9", "9.0"):
            self.assert_fails(self.run_check("iOS", minimum, self.root), "A.mlmodelc needs iOS 18.0", f"iOS {minimum}")
        # The second folder counts too, and only the wanted platform does.
        self.assert_fails(self.run_check("iOS", "17.0", self.root / "two", self.root / "one"), "A.mlmodelc needs iOS 18.0")
        self.assertEqual(self.run_check("iOS", "17.0", self.root / "two").returncode, 0)

    def test_DM8_the_same_check_works_for_the_Mac(self):
        self.assertEqual(self.run_check("macOS", "15.0", self.root).returncode, 0)
        self.assert_fails(self.run_check("macOS", "14.0", self.root), "A.mlmodelc needs macOS 15.0", "macOS 14.0")

    def test_DM8_what_is_not_known_stops_too(self):
        for minimum in ("", "<missing>", "18.x", "18.0.0.0"):
            self.assert_fails(self.run_check("iOS", minimum, self.root), "not a version")
        for content in ("{", "[]", "7", [{}], [7], [{"availability": 7}], [{"availability": {"macOS": "15.0"}}],
                        [{"availability": {"iOS": "***"}}], [{"availability": {"iOS": 18}}]):
            self.one.write_text(content if isinstance(content, str) else json.dumps(content))
            self.assert_fails(self.run_check("iOS", "26.0", self.root), "A.mlmodelc", "does not say")
        self.one.unlink()
        self.assert_fails(self.run_check("iOS", "26.0", self.root), "A.mlmodelc", "does not say")

    def test_DM8_a_folder_without_a_model_stops(self):
        (self.root / "empty").mkdir()
        for folder in ("empty", "none"):
            self.assert_fails(self.run_check("iOS", "26.0", self.root / "one", self.root / folder), f"no model in {self.root / folder}")

    def test_DM8_the_project_the_CI_and_the_spec_name_the_same_iOS(self):
        project = (ROOT / "iOS/project.yml").read_text()
        self.assertEqual(re.findall(r"^ *(?:iOS: |IPHONEOS_DEPLOYMENT_TARGET.*)(.*)$", project, re.M), ['"18.0"'])
        spec = importlib.util.spec_from_file_location("ci_matrix", ROOT / "scripts/ci_matrix.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertEqual(module.IOS_MIN, "18.0")


if __name__ == "__main__":
    unittest.main()
