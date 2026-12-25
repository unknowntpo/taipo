#!/usr/bin/env python3
"""iOS version and build number rules: one source, short numbers, no number used twice.

Run: python3 scripts/test_ios_testflight_version.py
"""
import argparse
import base64
import contextlib
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import urllib.parse
from pathlib import Path
from unittest import mock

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

        self.assertEqual(self.check.existing_builds("1.1", get), [2, 3, 8])  # also the FAILED one
        self.assertEqual(self.check.existing_builds("1.1", get, 202612180200), [2, 3, 8, 202612180200])  # used by 1.0.1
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


# Paths and query parameters of Apple's OpenAPI description of the App Store Connect API, version 4.6.1.
QUERIES = {
    r"/v1/apps": {"filter[bundleId]"},
    r"/v1/apps/\w+/betaGroups": {"limit"},
    r"/v1/apps/\w+/buildUploads": {"limit", "include"},
    r"/v1/betaGroups/\w+/(betaTesters|builds)": {"limit"},
    r"/v1/betaTesters": {"filter[builds]", "limit"},
    r"/v1/builds": {"filter[app]", "filter[preReleaseVersion.version]", "filter[version]", "filter[buildAudienceType]",
                    "filter[processingState]", "filter[expired]", "sort", "limit"},
    r"/v1/builds/\w+/individualTesters": {"limit"},
    r"/v1/builds/\w+/buildBetaDetail": set(),
    r"/v1/builds/\w+/betaBuildLocalizations": set(),
}


class FakeConnect:
    """App Store Connect with one app, its groups and one build. Only the paths that the script uses.

    The attributes and values are those that the real service gave on 2026-12-22, or that the description names."""

    def __init__(self):
        self.testers, self.alone, self.listed, self.asked = 4, [], [], []
        self.groups = {"D": {"name": "dev", "isInternalGroup": True, "hasAccessToAllBuilds": True},
                       "F": {"name": "Friends", "isInternalGroup": False, "hasAccessToAllBuilds": None}}
        self.build = {"version": "9", "processingState": "VALID", "expired": False, "buildAudienceType": "INTERNAL_ONLY"}
        self.detail = {"internalBuildState": "IN_BETA_TESTING", "externalBuildState": "NOT_APPLICABLE"}
        self.holders, self.uploads, self.notes, self.sent = {"D"}, [], {"en-US": "old"}, []
        self.keep_notes, self.upload_version = True, "1.1"
        self.full_uploads = None  # whole entries, in place of `uploads`
        self.next_uploads = None  # what the question after that one sees

    def get(self, path):
        path, _, query = path.partition("?")
        query = dict(urllib.parse.parse_qsl(query, strict_parsing=True)) if query else {}
        allowed, = [names for pattern, names in QUERIES.items() if re.fullmatch(pattern, path)]
        assert set(query) <= allowed and int(query.get("limit", 1)) <= 200, (path, query)
        self.asked.append((path, query))
        if path == "/v1/apps":
            return {"data": [{"id": "A"}]}
        if path == "/v1/apps/A/betaGroups":
            return {"data": [{"id": k, "attributes": v} for k, v in self.groups.items()]}
        if path == "/v1/betaGroups/D/betaTesters":
            return {"data": [{"id": n} for n in range(self.testers)]}
        if path == "/v1/betaGroups/F/betaTesters":
            return {"data": [{"id": "friend"}]}
        if path == "/v1/builds/B/individualTesters":
            return {"data": [{"id": n} for n in self.alone]}
        if path == "/v1/betaTesters":
            assert query["filter[builds]"] == "B"
            return {"data": [{"id": n} for n in self.listed]}
        if path == "/v1/apps/A/buildUploads" and self.full_uploads is not None:
            now = self.full_uploads
            if self.next_uploads is not None:
                self.full_uploads, self.next_uploads = self.next_uploads, None
            return {"data": now}
        if path == "/v1/apps/A/buildUploads":
            return {"data": [{"attributes": {"cfBundleShortVersionString": self.upload_version, "cfBundleVersion": n, "state": {"state": s}}}
                             for n, s in self.uploads]}
        if path == "/v1/builds":
            return {"data": [{"id": "B", "attributes": self.build}] if self.build else []}
        if path == "/v1/builds/B/buildBetaDetail":
            return {"data": {"attributes": self.detail}}
        if path == "/v1/builds/B/betaBuildLocalizations":
            return {"data": [{"id": k, "attributes": {"locale": k, "whatsNew": v}} for k, v in self.notes.items()]}
        for group in self.groups:
            if path == f"/v1/betaGroups/{group}/builds":
                return {"data": [{"id": "B"}] if group in self.holders else []}
        raise AssertionError(path)

    def send(self, method, path, data):
        self.sent.append((method, path))
        values = data["data"]["attributes"]
        if self.keep_notes:
            self.notes[values.get("locale") or path.rsplit("/", 1)[1]] = values["whatsNew"]


class InternalOnlyTests(unittest.TestCase):
    def setUp(self):
        self.check = load("scripts/ios/check-testflight-build.py")
        self.asc = FakeConnect()
        folder = Path(tempfile.mkdtemp(prefix="taipo-notes-"))
        self.addCleanup(shutil.rmtree, folder)
        self.notes = folder / "notes.md"
        self.notes.write_text("inside\n---\nTry this\n---\n")
        self.sleeps = []

    def options(self, **more):
        return argparse.Namespace(**{**dict(version="1.1", build=9, group="dev", testers=4, notes=str(self.notes), wait=60, own_export=None,
                                              audience="internal"), **more})

    def before(self, **more):
        with contextlib.redirect_stdout(io.StringIO()):
            self.check.before(self.options(**more), self.asc.get)

    def after(self, on_sleep=lambda: None, **more):
        def sleep(seconds):
            self.sleeps.append(seconds)
            on_sleep()
        with contextlib.redirect_stdout(io.StringIO()):
            self.check.after(self.options(**more), self.asc.get, self.asc.send, sleep)

    def refused(self, word, call):
        with self.assertRaises(self.check.Refused) as caught:
            call()
        self.assertIn(word, str(caught.exception))

    def test_before_the_upload_only_dev_with_4_testers_gets_builds(self):
        self.asc.build = None
        self.before()  # an external group that gets nothing by itself is allowed
        for testers in (3, 5):
            self.asc.testers = testers
            self.refused(f"has {testers} testers", self.before)
        self.asc.testers = 4
        self.asc.groups["F"]["hasAccessToAllBuilds"] = True
        self.refused("'Friends' also gets every new build", self.before)
        self.asc.groups["F"]["hasAccessToAllBuilds"] = None
        self.asc.groups["D"]["isInternalGroup"] = False
        self.refused("found 0 internal groups", self.before)

    def test_dev_must_get_new_builds_by_itself_and_every_internal_group_must_have_a_clear_state(self):
        self.asc.build = None
        for value in (False, None):
            self.asc.groups["D"]["hasAccessToAllBuilds"] = value
            self.refused("automatic distribution is not on for group 'dev'", self.before)
        del self.asc.groups["D"]["hasAccessToAllBuilds"]
        self.refused("automatic distribution is not on", self.before)
        self.asc.groups["D"]["hasAccessToAllBuilds"] = True
        other = self.asc.groups["O"] = {"name": "other", "isInternalGroup": True, "hasAccessToAllBuilds": False}
        self.before()
        for value, word in ((True, "'other' also gets every new build"), (None, "not known if internal group 'other'")):
            other["hasAccessToAllBuilds"] = value
            self.refused(word, self.before)
        other.update(isInternalGroup=None, hasAccessToAllBuilds=False)
        self.refused("not known if group 'other' is internal", self.before)

    def test_after_the_upload_the_testers_are_exactly_the_4_of_dev(self):
        self.asc.listed = [0, 1, 2, 3]  # with the testers of the group
        self.after()
        self.asc.sent.clear()
        self.asc.alone = [2]  # also a member of dev must not have it alone: leaving dev would not take it away
        self.refused("1 testers have the build without a group", self.after)
        self.asc.alone, self.asc.listed = [], [0, 1, 2, 3, "stranger"]
        self.refused("1 testers of the build are not in group 'dev'", self.after)
        self.assertEqual(self.asc.sent, [])
        self.asc.listed = [0, 1]
        self.refused("not ready after 60 seconds", self.after)
        self.assertIn(("/v1/builds/B/individualTesters", {"limit": "200"}), self.asc.asked)

    def test_a_failed_upload_has_its_own_status_only_when_no_other_entry_is_left(self):
        self.asc.build, self.asc.uploads = None, [("9", "FAILED"), ("8", "COMPLETE")]
        with self.assertRaises(self.check.UploadFailed):
            self.after()
        self.asc.uploads.append(("9", "PROCESSING"))
        with self.assertRaises(self.check.Refused) as caught:
            self.after()
        self.assertNotIsInstance(caught.exception, self.check.UploadFailed)

    def report(self, **more):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.check.report(self.options(**more), self.asc.get)
        return out.getvalue()

    def test_the_report_shows_every_group_and_tries_the_questions_for_later(self):
        out = self.report(build=10)
        for line in ("group 'dev': internal, 4 testers, automatic distribution on",
                     "group 'Friends': external, 1 testers, automatic distribution no value",
                     "1.1 (10) is free", "tried on build 9: PASS (the build lists 0 testers)"):
            self.assertIn(line, out)
        self.asc.alone = [1]
        self.assertIn("tried on build 9: NOT PASSED, 1 testers", self.report(build=10))
        self.refused("build 9 is not larger", lambda: self.report())
        self.asc.build = None
        self.assertIn("no earlier internal build", self.report())
        self.asc.groups["D"]["hasAccessToAllBuilds"] = False
        self.refused("automatic distribution", self.report)

    def test_only_after_sends_a_change(self):
        """The real main(), with a fake Keychain and a fake network."""
        methods, date = [], self.FREE_AT

        def urlopen(request, timeout):
            methods.append(request.get_method())
            self.assertRegex(request.get_header("Authorization"), r"^Bearer [\w-]+\.[\w-]+\.[\w-]{86}$")
            path = request.full_url[len(self.check.API):]
            reply = self.asc.get(path) if request.get_method() == "GET" else self.asc.send(request.get_method(), path, json.loads(request.data))
            answer = io.BytesIO(json.dumps(reply or {}).encode())
            answer.headers = {"Date": date}
            return answer
        reads = []

        def read_key():
            reads.append(1)
            return self.check.asc_key.Key("K1", "I1", throwaway_key())
        free_at, taken = self.notes.with_name("free-at"), self.notes.with_name("taken")
        base = ["x", "--version", "1.1", "--group", "dev", "--testers", "4"]
        no_entry, own = self.notes.with_name("no-entry"), ["--build", "10", "--own-export", str(free_at)]
        no_entry.write_text(self.FREE_AT)
        for args, status, wanted in ((["--build", "10"], 0, {"GET"}), (["--build", "10", "--report"], 0, {"GET"}),
                                     (["--build", "9"], 1, {"GET"}),
                                     (["--build", "10", "--free-at", str(free_at)], 0, {"GET"}),
                                     (["--build", "9", "--free-at", str(taken)], 1, {"GET"}),
                                     (own, 0, {"GET"}),
                                     (["--build", "10", "--own-export", str(no_entry)], 1, {"GET"}),
                                     (["--build", "10", "--own-export", str(taken)], 1, set()),
                                     (["--build", "9", "--after", "--notes", str(self.notes)], 0, {"GET", "PATCH", "POST"})):
            methods.clear(), reads.clear()
            self.asc.full_uploads = [self.entry("10")] if args is own else None
            with self.subTest(args), mock.patch.object(self.check.urllib.request, "urlopen", urlopen), \
                    mock.patch.object(self.check.asc_key, "read_key", read_key), mock.patch.object(sys, "argv", base + args), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(self.check.main(), status)
            self.assertEqual((set(methods), len(reads)), (wanted, 1 if wanted else 0))
        with self.subTest("the time of Apple is kept, and only for a free number"):
            self.assertEqual(free_at.read_text(), "Thu, 24 Dec 2026 01:39:30 GMT")
            self.assertFalse(taken.exists())
        with self.subTest("a time without a zone is not kept"):
            date = "Thu, 24 Dec 2026 01:39:30"
            with mock.patch.object(self.check.urllib.request, "urlopen", urlopen), \
                    mock.patch.object(self.check.asc_key, "read_key", read_key), \
                    mock.patch.object(sys, "argv", base + ["--build", "10", "--free-at", str(taken)]), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(self.check.main(), 1)
            self.assertFalse(taken.exists())

    def test_a_number_that_an_export_reserved_stops_the_upload(self):
        self.asc.build = None
        self.asc.uploads = [("9", "AWAITING_UPLOAD")]
        self.refused("build 9 is not larger", self.before)

    # The entry that the export of 2026-12-24 made, as Apple gave it. It is in the time of California.
    FREE_AT = "Thu, 24 Dec 2026 01:39:30 GMT"

    def entry(self, number="9", **more):
        attributes = {"cfBundleShortVersionString": "1.1", "cfBundleVersion": number, "platform": "IOS", "uploadedDate": None,
                      "createdDate": "2026-12-23T17:39:38-08:00", "state": {"state": "AWAITING_UPLOAD", "errors": []}}
        return {"id": f"U{number}", "attributes": {**attributes, **more}, "relationships": {"build": {"data": None}}}

    def own(self):
        self.before(own_export=self.FREE_AT)

    def test_the_one_entry_that_our_export_made_does_not_stop_the_upload(self):
        self.asc.build, self.asc.full_uploads = None, [self.entry(), self.entry("8", state={"state": "COMPLETE"})]
        self.own()
        self.asc.full_uploads[0]["attributes"]["createdDate"] = "2026-12-23T17:39:30-08:00"  # the same second
        self.own()
        self.refused("build 9 is not larger", self.before)  # before the archive it still counts

    def test_no_entry_after_the_export_stops_the_upload(self):
        """The export always made one. Without it, nobody knows what Transporter would do with the number."""
        self.asc.build = None
        for entries in ([], [self.entry("8", state={"state": "COMPLETE"})]):
            self.asc.full_uploads = entries
            self.refused("no upload has build 9", self.own)

    def test_the_last_look_at_the_entry_counts_and_not_only_its_id(self):
        self.asc.build = None
        for later, word in (([self.entry(state={"state": "PROCESSING"})], "its state is 'PROCESSING'"),
                            ([self.entry(state={"state": "COMPLETE"})], "its state is 'COMPLETE'"),
                            ([self.entry(uploadedDate="2026-12-23T17:39:50-08:00")], "uploaded date"),
                            ([], "no upload has build 9"), ([self.entry(), {**self.entry(), "id": "U2"}], "2 uploads")):
            with self.subTest(word):
                self.asc.full_uploads, self.asc.next_uploads = [self.entry()], later
                self.refused(word, self.own)

    def test_the_log_says_what_was_seen(self):
        self.asc.build, self.asc.full_uploads = None, [self.entry()]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.check.before(self.options(own_export=self.FREE_AT), self.asc.get)
        for word in ("1 upload", "AWAITING_UPLOAD", "2026-12-23T17:39:38-08:00", self.FREE_AT):
            self.assertIn(word, out.getvalue())

    def test_any_other_entry_with_our_number_stops_the_upload(self):
        self.asc.build = None
        for word, change in (
                ("made before", {"createdDate": "2026-12-23T17:39:29-08:00"}),
                ("state", {"state": {"state": "PROCESSING"}}), ("state", {"state": {"state": "COMPLETE"}}), ("state", {"state": {"state": "FAILED"}}),
                ("version", {"cfBundleShortVersionString": "1.0.1"}), ("platform", {"platform": "MAC_OS"}),
                ("uploaded", {"uploadedDate": "2026-12-23T17:39:50-08:00"})):
            with self.subTest(change):
                self.asc.full_uploads = [self.entry(**change)]
                self.refused(word, self.own)
        self.asc.full_uploads = [self.entry()]
        self.asc.full_uploads[0]["relationships"]["build"]["data"] = {"type": "builds", "id": "B"}
        self.refused("has a build", self.own)
        self.asc.full_uploads = [self.entry(), {**self.entry(), "id": "U2"}]
        self.refused("2 uploads", self.own)
        self.asc.full_uploads = [self.entry(), self.entry("10")]
        self.refused("build 9 is not larger than the latest build 10", self.own)
        self.asc.full_uploads, self.asc.build = [self.entry()], {"version": "9"}  # a build, though the entry names none
        self.refused("build 9 is not larger", self.own)

    def test_an_entry_that_cannot_be_read_stops_the_upload(self):
        self.asc.build = None
        for name in ("createdDate", "uploadedDate", "state", "platform", "cfBundleShortVersionString"):
            with self.subTest(name):
                self.asc.full_uploads = [self.entry()]
                del self.asc.full_uploads[0]["attributes"][name]
                self.refused("cannot read", self.own)
        for change in ({"createdDate": None}, {"createdDate": "yesterday"}, {"createdDate": "2026-12-23T17:39:38"}, {"state": None}, {"state": {}}):
            with self.subTest(change):
                self.asc.full_uploads = [self.entry(**change)]
                self.refused("cannot read", self.own)
        for broken in ({}, {"build": {}}, None):
            with self.subTest(broken):
                self.asc.full_uploads = [{**self.entry(), "relationships": broken}]
                self.refused("cannot read", self.own)
        self.asc.full_uploads = [self.entry()]
        for time in ("", "soon", "Thu, 24 Dec 2026 01:39:30"):
            self.refused("cannot read", lambda: self.before(own_export=time))
        # Two times without a zone can be compared, but the answer means nothing.
        self.asc.full_uploads = [self.entry(createdDate="2026-12-24T01:39:38")]
        for time in ("Thu, 24 Dec 2026 01:39:30", "Thu, 24 Dec 2026 01:39:30 -0000"):
            self.refused("cannot read", lambda: self.before(own_export=time))

    def test_a_number_with_any_upload_is_never_used_again(self):
        self.asc.build = None
        for state in ("FAILED", "COMPLETE", "PROCESSING", "AWAITING_UPLOAD", None):
            self.asc.uploads = [("9", state)]
            self.refused("build 9 is not larger", self.before)
        self.asc.uploads = [("8", "FAILED")]
        self.before()
        self.asc.uploads, self.asc.upload_version = [("9", "FAILED")], "1.0.1"
        self.refused("build 9 is not larger", self.before)
        self.asc.uploads = [("10", "COMPLETE")]  # a larger number of another version does not matter (TN2420)
        self.before()

    def test_after_the_upload_the_notes_are_saved_once(self):
        self.after()
        self.assertEqual(self.asc.notes, {"en-US": "Try this", "zh-Hant": "Try this"})
        self.assertEqual(sorted(self.asc.sent), [("PATCH", "/v1/betaBuildLocalizations/en-US"), ("POST", "/v1/betaBuildLocalizations")])
        self.asc.sent.clear()
        self.after()
        self.assertEqual((self.asc.sent, self.sleeps), ([], []))
        self.asc.notes, self.asc.keep_notes = {}, False
        self.refused("did not keep the test notes", self.after)

    def test_it_waits_for_apple_and_then_gives_up(self):
        ready, self.asc.build = self.asc.build, None
        self.after(on_sleep=lambda: setattr(self.asc, "build", ready))
        self.assertEqual(self.sleeps, [self.check.POLL])
        self.asc.build = {**ready, "processingState": "PROCESSING"}
        self.refused("not ready after 60 seconds", self.after)
        self.asc.build, self.asc.holders = ready, set()
        self.refused("test notes saved: yes", self.after)

    def test_a_build_for_the_app_store_is_eligible_and_still_only_dev_has_it(self):
        """The states are those that App Store Connect gave for 1.0.0 (202612141206) on 2026-12-24."""
        def eligible(external="READY_FOR_BETA_SUBMISSION"):
            self.asc = FakeConnect()
            self.asc.build["buildAudienceType"] = "APP_STORE_ELIGIBLE"
            self.asc.detail["externalBuildState"] = external

        def store():
            self.after(audience="app-store")
        eligible()
        store()
        # The test notes are the only change. No version, no submission, no group.
        self.assertEqual(sorted(self.asc.sent), [("PATCH", "/v1/betaBuildLocalizations/en-US"), ("POST", "/v1/betaBuildLocalizations")])
        for state in ("WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW", "BETA_APPROVED", "IN_BETA_TESTING", "NOT_APPLICABLE", None):
            with self.subTest(state):
                eligible(state)
                self.refused("external testing state", store)
        eligible()
        self.asc.holders.add("F")
        self.refused("'Friends' has the build", store)
        for audience in ("INTERNAL_ONLY", None):
            self.asc = FakeConnect()
            self.asc.build["buildAudienceType"] = audience
            self.refused("cannot go to the App Store", store)
            self.assertEqual(self.asc.sent, [])

    def test_anyone_else_with_the_build_is_an_error(self):
        for change, word in ((lambda: self.asc.build.update(buildAudienceType="APP_STORE_ELIGIBLE"), "not for internal testing only"),
                             (lambda: self.asc.detail.update(externalBuildState="READY_FOR_BETA_SUBMISSION"), "external testing state"),
                             (lambda: self.asc.holders.add("F"), "'Friends' has the build"),
                             (lambda: setattr(self.asc, "testers", 5), "has 5 testers"),
                             (lambda: self.asc.build.update(processingState="INVALID"), "cannot be tested"),
                             (lambda: self.asc.build.update(expired=True), "cannot be tested")):
            self.asc = FakeConnect()
            change()
            self.refused(word, self.after)
            self.assertEqual(self.asc.sent, [])
        self.asc = FakeConnect()
        self.asc.build, self.asc.uploads = None, [("9", "FAILED")]
        self.refused("could not process", self.after)


def throwaway_key() -> bytes:
    made = subprocess.run("openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt",
                          shell=True, capture_output=True, check=True)
    return made.stdout


class KeyTests(unittest.TestCase):
    """scripts/ios/asc_key.py with a key that is made for each test. The real Keychain is never asked."""

    def setUp(self):
        self.asc_key = load("scripts/ios/asc_key.py")
        self.key = self.asc_key.Key("K7TESTKEY9", "1b2c-ISSUER-77", throwaway_key())
        self.folder = Path(tempfile.mkdtemp(prefix="taipo-key-"))
        self.addCleanup(shutil.rmtree, self.folder)

    def test_a_signature_is_valid_and_the_key_is_no_file(self):
        with mock.patch.object(self.asc_key, "open", side_effect=AssertionError, create=True):
            signed = self.asc_key.sign(self.key, b"a.b")
        (self.folder / "key").write_bytes(self.key.pem)
        (self.folder / "signature").write_bytes(signed)
        done = subprocess.run(["openssl", "dgst", "-sha256", "-prverify", str(self.folder / "key"), "-signature",
                               str(self.folder / "signature")], input=b"a.b", capture_output=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_no_piece_of_the_key_stays_in_a_log(self):
        pem = self.key.pem.decode()
        lines = pem.splitlines()
        body = "".join(lines[1:-1])
        packed = base64.b64encode(self.key.pem).decode()
        for name, text in {
                "the file": pem, "Windows line ends": pem.replace("\n", "\r\n"), "one middle line": lines[2], "the last line": lines[-2],
                "no first line": "\n".join(lines[1:]), "indented": "\n".join("    " + line for line in lines[1:-1]),
                "in one line": body, "as JSON": json.dumps({"key": pem}), "Keychain form": packed, "wrapped again": "\n".join(re.findall(".{1,40}", body)),
                "in a sentence": f"cannot parse '{body[50:90]}' (line 2)", "URL form": body.replace("+", "-").replace("/", "_"),
                "cut": "x=" + packed[31:80] + "...", "no end": "\n".join(lines[:3])}.items():
            with self.subTest(name):
                left = self.asc_key.clean(f"before\n{text}\nafter\n", self.key)
                flat = left.replace("-", "+").replace("_", "/")
                for start in range(len(body) - 12):
                    self.assertNotIn(body[start:start + 12], flat)
                for start in range(len(packed) - 12):
                    self.assertNotIn(packed[start:start + 12], flat)
                self.assertNotIn(lines[-2], left)
                self.assertTrue(left.startswith("before\n"))
                self.assertTrue(left.endswith("after\n") or name == "no end", left)

    def test_not_started_is_said_only_when_nothing_was_started(self):
        """The upload script takes 75 as "nothing was sent". Any problem after the start must be another status."""
        def run(command, **broken):
            with mock.patch.object(self.asc_key, "read_key", return_value=self.key), mock.patch.object(self.asc_key.signal, "signal"), \
                    mock.patch.object(self.asc_key.os, "getppid", **broken), contextlib.redirect_stdout(io.StringIO()), \
                    contextlib.redirect_stderr(io.StringIO()):
                status = self.asc_key.run(self.folder, self.folder / "log", 20, command)
            self.assertFalse((self.folder / "private_keys").exists())
            (self.folder / "output").unlink(missing_ok=True)
            return status
        self.assertEqual(run([str(self.folder / "no-such-tool")]), 75)
        self.assertEqual(run(["sleep", "30"], side_effect=[1, OSError]), 1)
        self.assertEqual((run(["false"]), run(["sh", "-c", "exit 75"]), run(["true"])), (1, 1, 0))

    def test_ids_and_tokens_are_removed_and_the_rest_stays(self):
        token = "ey" + "JhbGciOiJFUzI1NiJ9." + "ey" + "Jpc3MiOiJmYWtlIn0." + "c2ln" * 9
        text = f"-apiKey K7TESTKEY9 -apiIssuer 1B2C-issuer-77\njwt {token}\nAuthorization: abc\n1 package was uploaded successfully: /var/tmp/Library/Developer/Xcode/Archives/Taipo.ipa\n"
        self.assertEqual(self.asc_key.clean(text, self.key),
                         "-apiKey <removed> -apiIssuer <removed>\njwt <removed>\n1 package was uploaded successfully: /var/tmp/Library/Developer/Xcode/Archives/Taipo.ipa\n")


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
