#!/usr/bin/env python3
"""iOS version and build number rules: one source, short numbers, no number used twice.

Run: python3 scripts/test_ios_testflight_version.py
"""
import importlib.util
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def load(rel):
    spec = importlib.util.spec_from_file_location("m_" + Path(rel).stem.replace("-", "_"), ROOT / rel)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class UploadScriptDefaultTests(unittest.TestCase):
    def run_script(self, *args, project=None, env=None):
        root = Path(tempfile.mkdtemp(prefix="taipo-tf-"))
        self.addCleanup(shutil.rmtree, root)
        (root / "scripts/ios").mkdir(parents=True)
        (root / "iOS").mkdir()
        shutil.copy(ROOT / "scripts/ios/upload-testflight.sh", root / "scripts/ios")
        (root / "iOS/project.yml").write_text(project or (ROOT / "iOS/project.yml").read_text())
        clean = {k: v for k, v in os.environ.items() if k != "BUILD_NUMBER"}
        return subprocess.run(["bash", str(root / "scripts/ios/upload-testflight.sh"), *args],
                              capture_output=True, text=True, env={**clean, **(env or {})})

    def test_default_numbers_come_from_project_yml(self):
        project = 'settings:\n  base:\n    MARKETING_VERSION: "1.1"\n    CURRENT_PROJECT_VERSION: "7"\n'
        self.assertEqual(self.run_script("--print-version", project=project).stdout.strip(), "1.1 (7)")

    def test_build_number_option_still_wins(self):
        out = self.run_script("--build-number", "9", "--print-version")
        self.assertTrue(out.stdout.strip().endswith("(9)"), out)

    def test_an_environment_variable_never_changes_the_build_number(self):
        out = self.run_script("--print-version", env={"BUILD_NUMBER": "99"})
        self.assertEqual(out.stdout, self.run_script("--print-version").stdout)
        self.assertNotIn("99", out.stdout)

    def test_a_number_with_letters_is_refused(self):
        self.assertNotEqual(self.run_script("--build-number", "2a", "--print-version").returncode, 0)

    def test_real_numbers_are_short(self):
        self.assertRegex(self.run_script("--print-version").stdout.strip(), r"^\d+\.\d+(\.\d+)? \([1-9]\d{0,3}\)$")


class DuplicateBuildTests(unittest.TestCase):
    def setUp(self):
        self.check = load("scripts/ios/check-testflight-build.py")

    def test_same_or_smaller_build_is_refused_with_a_suggestion(self):
        self.assertIsNone(self.check.conflict(1, []))
        self.assertIsNone(self.check.conflict(4, [1, 3]))
        for build in (3, 2):
            self.assertIn("use 4", self.check.conflict(build, [1, 3]))

    def test_only_this_version_counts_and_processing_uploads_count(self):
        asked = []

        def get(path):
            asked.append(path)
            if path.startswith("/v1/apps?"):
                return {"data": [{"id": "A"}]}
            if path.startswith("/v1/builds?"):
                return {"data": [{"attributes": {"version": "2"}}]}

            def upload(version, build, state):
                return {"attributes": {"cfBundleShortVersionString": version, "cfBundleVersion": build, "state": {"state": state}}}
            return {"data": [upload("1.1", "3", "PROCESSING"), upload("1.1", "8", "FAILED"),
                             upload("1.0.1", "202612180200", "COMPLETE")]}

        self.assertEqual(self.check.existing_builds("1.1", get), [2, 3])
        self.assertTrue(any("preReleaseVersion.version%5D=1.1" in p for p in asked), asked)

    def pages(self, replies):
        """A `get` that serves `replies` by path and fails on any other path."""
        def get(path):
            for start, reply in replies.items():
                if path == start or (start.endswith("?") and path.startswith(start)):
                    return reply
            raise AssertionError(path)
        return get

    def test_every_page_is_read(self):
        api = "https://api.appstoreconnect.apple.com"

        def upload(build):
            return {"attributes": {"cfBundleShortVersionString": "1.1", "cfBundleVersion": build, "state": {"state": "COMPLETE"}}}
        get = self.pages({
            "/v1/apps?": {"data": [{"id": "A"}]},
            "/v1/builds?": {"data": [{"attributes": {"version": "2"}}], "links": {"next": api + "/v1/builds-p2"}},
            "/v1/builds-p2": {"data": [{"attributes": {"version": "8"}}], "links": {"self": "x"}},
            "/v1/apps/A/buildUploads?": {"data": [upload("3")], "links": {"next": api + "/v1/uploads-p2"}},
            "/v1/uploads-p2": {"data": [upload("9")]},
        })
        found = self.check.existing_builds("1.1", get)
        self.assertEqual(found, [2, 3, 8, 9])
        self.assertIn("use 10", self.check.conflict(3, found))

    def test_a_next_page_on_another_host_is_refused(self):
        get = self.pages({"/v1/apps?": {"data": [{"id": "A"}]},
                          "/v1/builds?": {"data": [], "links": {"next": "https://example.com/v1/builds"}}})
        with self.assertRaises(ValueError):
            self.check.existing_builds("1.1", get)

    def test_a_build_that_cannot_be_compared_stops_the_upload(self):
        for number in ("2.1", "2a", "", None):
            get = self.pages({"/v1/apps?": {"data": [{"id": "A"}]},
                              "/v1/builds?": {"data": [{"attributes": {"version": number}}]},
                              "/v1/apps/A/buildUploads?": {"data": []}})
            with self.assertRaises(ValueError, msg=repr(number)):
                self.check.existing_builds("1.1", get)

    def test_der_signature_becomes_64_bytes(self):
        r, s = b"\x00" + b"\xff" * 32, b"\x01" * 31
        der = b"\x30" + bytes([4 + len(r) + len(s)]) + b"\x02" + bytes([len(r)]) + r + b"\x02" + bytes([len(s)]) + s
        self.assertEqual(self.check.raw_signature(der), b"\xff" * 32 + b"\x00" + b"\x01" * 31)

    def test_upload_checks_before_it_archives(self):
        script = (ROOT / "scripts/ios/upload-testflight.sh").read_text()
        self.assertLess(script.index("check-testflight-build.py"), script.index("xcodebuild archive"))


class ProjectTests(unittest.TestCase):
    def setUp(self):
        self.rc = load("scripts/check-release-consistency.py")

    def errors(self, project):
        root = Path(tempfile.mkdtemp(prefix="taipo-pv-"))
        self.addCleanup(shutil.rmtree, root)
        (root / "iOS").mkdir()
        (root / "iOS/project.yml").write_text(project)
        found = []
        self.rc.check_ios_build_number(root, found)
        return found

    def test_app_and_keyboard_share_one_build_number(self):
        project = (ROOT / "iOS/project.yml").read_text()
        self.assertEqual(self.errors(project), [])
        at = project.rindex("CFBundleVersion: $(CURRENT_PROJECT_VERSION)")
        self.assertTrue(self.errors(project[:at] + 'CFBundleVersion: "5"' + project[at + len("CFBundleVersion: $(CURRENT_PROJECT_VERSION)"):]))
        self.assertTrue(self.errors(re.sub(r'CURRENT_PROJECT_VERSION: "\d+"', 'CURRENT_PROJECT_VERSION: "x"', project)))


if __name__ == "__main__":
    unittest.main()
