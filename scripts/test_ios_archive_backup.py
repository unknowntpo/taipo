#!/usr/bin/env python3
"""iOS archive backup (docs/ios-testflight-setup.md, Step C). Run: python3 -I scripts/test_ios_archive_backup.py

No network, Keychain, Xcode or real home folder: the Hugging Face library and the Apple tools are fake, and the
upload script runs with a new environment whose PATH holds only test tools.
"""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
# Built at run time, so that no scanner takes this file for a leak.
JWT = "ey" + "JhbGciOiJFUzI1NiJ9." + "ey" + "Jpc3MiOiJmYWtlIn0." + "c2lnbmF0dXJl" * 4
TOKEN = "hf" + "_" + "t" * 34
PACKAGE = "testflight-archives/Taipo-9.8-7.xcarchive.tar.gz"
RECORD = PACKAGE + ".json"


class FakeHub(types.ModuleType):
    """`huggingface_hub` with one repository in memory; same parameter names as the real HfApi."""

    def __init__(self):
        super().__init__("huggingface_hub")
        self.private, self.revisions, self.calls = True, [{}], []
        self.lfs = lambda data: (hashlib.sha256(data).hexdigest(), len(data))
        self.on_look = self.on_add = self.on_commit = lambda: None

    def HfApi(self, *, token):
        assert token == TOKEN
        return self

    def CommitOperationAdd(self, path_in_repo, path_or_fileobj):
        self.on_add()
        data = path_or_fileobj if isinstance(path_or_fileobj, bytes) else Path(path_or_fileobj).read_bytes()
        return path_in_repo, data

    def files(self, revision=None):
        return self.revisions[-1 if revision is None else int(revision)]

    def repo_info(self, repo_id, *, revision=None, files_metadata=False):
        assert repo_id == "someone/repo" and files_metadata
        self.calls.append("look")
        self.on_look()
        siblings = []
        for name, data in self.files(revision).items():
            sha, size = self.lfs(data) if name == PACKAGE else (None, len(data))
            siblings.append(types.SimpleNamespace(rfilename=name, size=size,
                                                  lfs=sha and types.SimpleNamespace(sha256=sha)))
        return types.SimpleNamespace(private=self.private, sha=revision or str(len(self.revisions) - 1), siblings=siblings)

    def hf_hub_download(self, repo_id, filename, *, revision, local_dir):
        path = Path(local_dir) / filename
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(self.files(revision)[filename])
        return str(path)

    def create_commit(self, repo_id, operations, *, commit_message, parent_commit=None):
        if parent_commit not in (None, str(len(self.revisions) - 1)):
            raise RuntimeError("conflict " + TOKEN)
        self.calls.append("commit")
        self.revisions.append(dict(self.files(), **dict(operations)))
        oid = str(len(self.revisions) - 1)
        self.on_commit()
        return types.SimpleNamespace(oid=oid)


class BackupTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location("backup_archive", ROOT / "scripts/ios/backup-archive.py")
        self.mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.mod)
        self.dir = Path(tempfile.mkdtemp(prefix="taipo-backup-"))
        self.addCleanup(shutil.rmtree, self.dir)
        self.archive = self.dir / "Taipo.xcarchive"
        self.app = self.archive / "Products/Applications/Taipo.app"
        self.symbols = self.archive / "dSYMs/Taipo"
        self.app.mkdir(parents=True)
        self.symbols.parent.mkdir()
        self.symbols.write_bytes(b"symbols")
        (self.app / "Taipo").write_bytes(b"binary")
        (self.app / "Taipo").chmod(0o755)
        (self.app / "link").symlink_to("Taipo")
        (self.app / "Info.plist").write_bytes(plistlib.dumps({"TaipoGitCommit": "abc1234"}))
        (self.archive / "Info.plist").write_bytes(plistlib.dumps({"ApplicationProperties": {
            "ApplicationPath": "Applications/Taipo.app", "CFBundleShortVersionString": "9.8", "CFBundleVersion": "7"}}))
        self.record = self.dir / "records/Taipo-9.8-7.xcarchive.tar.gz.json"
        self.env = {"TAIPO_BACKUP_HF_REPO": "someone/repo", "TAIPO_BACKUP_KEYCHAIN_SERVICE": "item",
                    "TAIPO_BACKUP_RECORD_DIR": str(self.record.parent)}
        self.hub = FakeHub()
        self.keychain = types.SimpleNamespace(returncode=0, stdout=TOKEN + "\n")
        for patch in (mock.patch.object(self.mod.subprocess, "run", lambda *args, **options: self.keychain),
                      mock.patch.dict(sys.modules, {"huggingface_hub": self.hub})):
            patch.start()
            self.addCleanup(patch.stop)

    def run_backup(self, argument=None, env=None, config="none"):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = self.mod.main([argument or str(self.archive)], self.env if env is None else env, self.dir / config)
        self.assertNotIn(TOKEN, out.getvalue())
        self.assertNotIn(JWT.split(".")[2], out.getvalue())
        return code, out.getvalue()

    def assert_ok(self):
        code, out = self.run_backup()
        self.assertEqual(code, 0, out)

    def assert_fails(self, word, **options):
        """Fails with this word, commits nothing, and leaves the local record alone."""
        record = self.record.read_bytes() if self.record.exists() else None
        self.hub.calls.clear()
        code, out = self.run_backup(**options)
        self.assertEqual(code, 1, out)
        self.assertIn("BACKUP FAILED", out)
        self.assertIn(word, out)
        self.assertNotIn("commit", self.hub.calls)
        self.assertEqual(self.record.read_bytes() if self.record.exists() else None, record)

    def test_first_backup(self):
        (self.archive / "Packaging.log").write_text("Bearer " + JWT)
        (self.app / "Packaging.log").write_text("an app resource")
        self.assert_ok()
        blob = self.hub.files()[PACKAGE]
        self.assertEqual(json.loads(self.record.read_text()), json.loads(self.hub.files()[RECORD]))
        self.assertEqual(json.loads(self.record.read_text()), {
            "version": "9.8", "build": "7", "source_commit": "abc1234", "path": PACKAGE, "files": 5,
            "sha256": hashlib.sha256(blob).hexdigest(), "size": len(blob)})
        with tarfile.open(fileobj=io.BytesIO(blob)) as tar:
            members = {m.name: m for m in tar}
        app = "Taipo.xcarchive/Products/Applications/Taipo.app/"
        self.assertNotIn("Taipo.xcarchive/Packaging.log", members)
        self.assertIn(app + "Packaging.log", members)
        self.assertEqual((members[app + "Taipo"].mode & 0o777, members[app + "link"].linkname), (0o755, "Taipo"))

    # An incomplete backup is never a success.

    def test_the_package_must_equal_the_archive(self):
        package = self.dir / "p.tar.gz"
        self.mod.pack(self.archive, package)
        self.mod.check_same(package, self.archive)

        def relink():
            (self.app / "link").unlink()
            (self.app / "link").symlink_to("Info.plist")
        backup = self.dir / "copy"
        shutil.copytree(self.archive, backup, symlinks=True)
        for change in (lambda: self.symbols.write_bytes(b"other"), self.symbols.unlink, relink,
                       lambda: (self.app / "new").write_bytes(b""), lambda: (self.app / "empty").mkdir(),
                       lambda: (self.app / "Taipo").chmod(0o644), lambda: self.archive.chmod(self.archive.stat().st_mode ^ 0o010)):
            change()
            with self.assertRaisesRegex(self.mod.BackupError, "different"):
                self.mod.check_same(package, self.archive)
            shutil.rmtree(self.archive)
            shutil.copytree(backup, self.archive, symlinks=True)

    def test_a_repeated_member_or_one_outside_the_root_folder_is_refused(self):
        package = self.dir / "p.tar.gz"
        for old, new in (("Taipo.xcarchive/dSYMs", "Other.xcarchive/dSYMs"), ("Taipo.xcarchive/dSYMs/Taipo", "x"),
                         ("Taipo.xcarchive/dSYMs/Taipo", "Taipo.xcarchive/dSYMs")):
            with tarfile.open(package, "w:gz") as tar:
                def rename(member):
                    member.name = member.name.replace(old, new)
                    return member
                tar.add(self.archive, arcname="Taipo.xcarchive", filter=rename)
            with self.assertRaisesRegex(self.mod.BackupError, "root folder"):
                self.mod.check_same(package, self.archive)

    def test_a_file_added_after_packing_is_found(self):
        pack = self.mod.pack

        def pack_then_add(archive, package):
            pack(archive, package)
            (self.app / "late").write_bytes(b"x")
        with mock.patch.object(self.mod, "pack", pack_then_add):
            self.assert_fails("late")

    @unittest.skipIf(os.geteuid() == 0, "root reads everything")
    def test_unreadable_parts_are_an_error(self):
        (self.archive / "Packaging.log").write_text("log")
        for path in (self.symbols.parent, self.symbols, self.archive / "Packaging.log"):
            mode = path.stat().st_mode
            path.chmod(0)
            try:
                self.assert_fails("PermissionError")
                with self.assertRaises(PermissionError):
                    self.mod.archive_tree(self.archive)
            finally:
                path.chmod(mode)

    def test_the_uploaded_package_is_checked(self):
        good = self.hub.lfs
        for lfs in (lambda d: ("0" * 64, len(d)), lambda d: (good(d)[0], 1), lambda d: (None, len(d))):
            self.hub.revisions, self.hub.lfs = [{}], lfs
            code, out = self.run_backup()
            self.assertEqual(code, 1)
            self.assertIn("SHA-256", out)
        self.hub.lfs = good
        for name in (PACKAGE, RECORD):
            self.hub.revisions, self.hub.on_commit = [{}], lambda: self.hub.files().pop(name)
            self.assertEqual(self.run_backup()[0], 1)
        self.assertFalse(self.record.exists())

    # An existing backup is never replaced.

    def test_a_second_run_checks_and_writes_nothing_remote(self):
        self.assert_ok()
        record = self.record.read_bytes()
        self.record.unlink()
        self.archive = self.archive.rename(self.dir / "Another name.xcarchive")
        for _ in range(2):  # without a local record, then with an equal one
            self.assert_ok()
            self.assertEqual((len(self.hub.revisions), self.record.read_bytes()), (2, record))

    def test_another_archive_with_the_same_version_stops(self):
        self.assert_ok()
        self.symbols.write_bytes(b"other")
        self.assert_fails("different")

    def test_half_a_backup_stops(self):
        for name in (PACKAGE, RECORD):
            self.hub.revisions = [{name: b"{}"}]
            self.assert_fails("only")

    def test_a_wrong_remote_record_stops(self):
        self.assert_ok()
        self.record.unlink()
        good = json.loads(self.hub.files()[RECORD])
        for key in good:
            self.hub.files()[RECORD] = json.dumps(dict(good, **{key: "wrong"})).encode()
            self.assert_fails(key)

    def test_a_local_record_without_a_remote_backup_stops(self):
        self.assert_ok()
        self.hub.revisions.append({})
        self.assert_fails("the repository has none")

    def test_the_local_record_is_never_replaced(self):
        self.assert_ok()
        good, other = self.record.read_text(), self.dir / "other.json"
        self.record.write_text(json.dumps(dict(json.loads(good), size=1)))
        self.assert_fails("size")
        self.record.unlink()
        for text in (good, None):  # a link, also one to nothing
            other.write_text(text) if text else other.unlink()
            self.record.symlink_to(other)
            self.assertEqual(self.run_backup()[0], 1)
            self.assertEqual(other.read_text() if other.exists() else None, text)
            self.record.unlink()

    def test_a_record_that_cannot_be_written_is_not_reported_as_done(self):
        self.record.parent.write_text("a file, not a folder")
        code, out = self.run_backup()
        self.assertEqual(code, 1)
        self.assertIn("remote check complete", out)
        self.assertNotIn("done", out)

    def test_a_commit_by_someone_else_is_a_conflict(self):
        self.hub.on_add = lambda: self.hub.revisions.append({PACKAGE: b"theirs", RECORD: b"{}"})
        self.assert_fails("conflict")

    # Privacy, secrets and settings.

    def test_a_repository_that_is_not_private_gets_nothing(self):
        for self.hub.private in (False, None):
            self.assert_fails("not private")
        self.hub.private = True
        self.hub.on_look = lambda: setattr(self.hub, "private", self.hub.calls.count("look") < 2)
        self.assert_fails("not private")

    def test_tokens_and_keys_stop_the_backup(self):
        path = self.app / "notes.txt"
        for secret in (JWT, TOKEN, "Bearer " + "a" * 20, "-----BEGIN " + "PRIVATE KEY-----", "gh" + "p_" + "a" * 36):
            path.write_text("x " + secret)
            self.assert_fails("notes.txt")
            path.unlink()
        for make in (lambda p: p.write_text(""), lambda p: p.symlink_to("x")):
            make(self.app / JWT)
            self.assert_fails("<removed>")
            (self.app / JWT).unlink()
        path.symlink_to(JWT)
        self.assert_fails("notes.txt")

    def test_the_personal_dictionary_and_key_files_stop_the_backup(self):
        for name in ("user.json", "User.JSON", "cert.p12", "CERT.P12", "cert.pfx", "Cert.PFX", "key.p8", "KEY.P8"):
            for make in (lambda p: p.write_bytes(b"\x30\x03\x02\x01\x00"), lambda p: p.symlink_to("missing")):
                make(self.app / name)  # binary, so no text header gives it away; then a broken link
                self.assert_fails(name)
                (self.app / name).unlink()
        (self.app / "superuser.json").write_bytes(b"x")  # another name is fine
        self.assert_ok()

    def test_missing_settings_are_an_error(self):
        for argument in (None, "--check-settings"):
            for name in self.env:
                self.assert_fails(name, argument=argument, env={k: v for k, v in self.env.items() if k != name})
            self.keychain = types.SimpleNamespace(returncode=44, stdout="")
            self.assert_fails("Keychain", argument=argument)
            self.keychain = types.SimpleNamespace(returncode=0, stdout=TOKEN)
        (self.dir / "config").write_text("# comment\n" + "".join("%s=%s\n" % item for item in self.env.items()))
        self.assertEqual(self.run_backup("--check-settings", {}, "config")[0], 0)
        self.assertEqual(self.hub.calls, [])


@unittest.skipUnless(sys.platform == "darwin", "needs PlistBuddy")
class UploadScriptTests(unittest.TestCase):
    """The real upload script without its checks of the app itself, with fake tools."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="taipo-up-")).resolve()
        self.addCleanup(shutil.rmtree, self.root)
        for name in ("scripts/ios", "iOS", "bin", "tmp", "home/.appstoreconnect/private_keys"):
            (self.root / name).mkdir(parents=True)
        self.key = self.root / "home/.appstoreconnect/private_keys/AuthKey_K.p8"
        self.key.write_text("fake")
        (self.root / "iOS/project.yml").write_text('    MARKETING_VERSION: "9.8"\n    CURRENT_PROJECT_VERSION: "7"\n')
        self.options("upload")
        text = (ROOT / "scripts/ios/upload-testflight.sh").read_text()
        for start, end in (('echo "==> [Pre-flight] Checking iOS/Vendor', 'echo "==> [XcodeGen]'),
                           ('APP_PATH="$ARCHIVE_PATH/', 'ARCHIVE_SIZE=')):
            first = text.index(start)
            text = text[:first] + "APP_SHORT=9.8 APP_VER=7 BUNDLE_V5_EXP=0\n" + text[text.index(end, first):]
        self.script = self.root / "scripts/ios/upload-testflight.sh"
        self.script.write_text(text)
        for name in "awk base64 cat chmod date dirname du mkdir mktemp nice plutil rm rmdir".split():
            (self.root / "bin" / name).symlink_to(shutil.which(name, path="/usr/bin:/bin"))
        self.fakes = ["security", "getconf", "uv", "curl", "xcrun", "codesign", "sips", "git", "xcodegen", "python3", "xcodebuild"]
        for name in self.fakes[:5]:
            self.tool(name, 'echo "FORBIDDEN %s" >> "$FAKE_ROOT/calls"; exit 97' % name)
        for name in self.fakes[5:10]:
            self.tool(name, "")
        self.tool("xcodebuild", r'''
mode="$1"
while [ $# -gt 0 ]; do case "$1" in -exportPath) out="$2";; -archivePath) archive="$2";; esac; shift; done
if [ "$mode" = archive ]; then echo archive >> "$FAKE_ROOT/calls"; mkdir -p "$archive"; exit 0; fi
echo export >> "$FAKE_ROOT/calls"
echo "$FAKE_JWT" > "$out/Packaging.log"; echo kept > "$out/Summary.plist"
[ -z "${LOCK:-}" ] || chmod 555 "$out"
exit "${EXPORT_STATUS_WANTED:-0}"''')
        self.backup("")
        self.env = {"HOME": str(self.root / "home"), "TMPDIR": str(self.root / "tmp"), "PATH": str(self.root / "bin"),
                    "FAKE_ROOT": str(self.root), "FAKE_JWT": JWT, "ASC_API_KEY_ID": "K", "ASC_API_ISSUER_ID": "I"}
        self.old_log = self.root / "tmp/Taipo_earlier.xcdistributionlogs/IDEDistributionPipeline.log"
        self.old_log.parent.mkdir()
        self.old_log.write_text(JWT)
        os.utime(self.old_log, (1, 1))
        # Before anything runs: every tool that could reach something real is a test tool.
        found = subprocess.run(["/bin/bash", "-c", 'for n in "$@"; do command -v "$n" || echo none; done', "-", *self.fakes],
                               capture_output=True, text=True, env=self.env).stdout.split()
        if found != [str(self.root / "bin" / name) for name in self.fakes]:
            raise RuntimeError("the test tools are not in place; nothing was run")

    def tearDown(self):
        self.assertFalse([c for c in self.calls() if c.startswith("FORBIDDEN")])
        self.assertEqual((self.old_log.read_text(), self.old_log.stat().st_mtime), (JWT, 1))

    def options(self, destination):
        (self.root / "iOS/ExportOptions-TestFlight.plist").write_bytes(plistlib.dumps({"destination": destination}))

    def tool(self, name, body):
        path = self.root / "bin" / name
        path.unlink() if path.is_symlink() else None
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)

    def backup(self, body):
        self.tool("../scripts/ios/backup-archive.py", 'echo "backup $1" >> "$FAKE_ROOT/calls"\n' + body)

    def calls(self):
        path = self.root / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def run_script(self, *args, **env):
        with contextlib.suppress(FileNotFoundError):
            (self.root / "calls").unlink()
        done = subprocess.run(["/bin/bash", str(self.script), *args, "--archive-path", "a folder/a.xcarchive"],
                              capture_output=True, text=True, env=dict(self.env, **env), cwd=self.root)
        shutil.rmtree(self.root / "a folder", ignore_errors=True)
        return done

    def assert_status(self, done, status, *words):
        self.assertEqual(done.returncode, status, done.stdout + done.stderr)
        for word in words:
            self.assertIn(word, done.stderr)
        self.assertEqual("Do not upload again" in done.stderr, status == 3)

    def test_backup_follows_a_successful_upload_only(self):
        archive = "backup %s/a folder/a.xcarchive" % self.root
        self.assert_status(self.run_script("--upload"), 0)
        self.assertEqual(self.calls(), ["backup --check-settings", "archive", "export", archive])
        self.assertEqual([p.name for p in (self.root / "home").rglob("export-*/*")], ["Summary.plist"])
        self.assert_status(self.run_script("--help"), 0)
        self.assert_status(self.run_script("--dry-run"), 0)
        self.assertEqual(self.calls(), ["archive"])
        for status in ("70", "3"):
            self.assert_status(self.run_script("--upload", EXPORT_STATUS_WANTED=status), 1, "status " + status)
            self.assertNotIn(archive, self.calls())

    def test_a_stop_before_the_upload_is_neither_0_nor_3(self):
        text = self.script.read_text()
        self.script.write_text(text.replace('echo "==> [XcodeGen]', ': "$NOT_SET"\necho "==> [XcodeGen]'))
        self.assert_status(self.run_script("--upload"), 1, "NOT_SET")
        self.script.write_text(text)
        for name in ("xcodegen", "awk"):  # awk is the first command that can fail with its own status
            self.tool(name, "exit 3")
            self.assert_status(self.run_script("--upload"), 1)
            self.assertNotIn("export", self.calls())

    def test_a_failed_backup_is_status_3_with_a_command_that_works(self):
        self.backup("exit 1")
        done = self.run_script("--upload")
        self.assert_status(done, 3, "BACKUP NOT COMPLETE")
        self.assertIn("WARNING", done.stderr)  # --check-settings failed before the upload
        self.backup("")
        self.run_hint(done)
        self.assertEqual(self.calls()[-1], "backup %s/a folder/a.xcarchive" % self.root)

    def run_hint(self, done):
        command, = [line for line in done.stderr.splitlines() if line.startswith("  ")]
        subprocess.run(["/bin/bash", "-c", command], env=self.env, cwd="/", check=True)

    def test_a_log_that_cannot_be_removed(self):
        for wanted, status in (("0", 3), ("70", 1)):
            done = self.run_script("--upload", LOCK="1", EXPORT_STATUS_WANTED=wanted)
            for folder in (self.root / "home").rglob("export-*"):
                folder.chmod(0o755)
            self.assert_status(done, status, "CLEANUP NOT COMPLETE")
            self.run_hint(done)
            self.assertFalse(list((self.root / "home").rglob("Packaging.log")))

    def test_a_temporary_key_is_removed_or_reported(self):
        self.key.unlink()
        self.tool("security", "echo ZmFrZS1rZXk=")
        self.assert_status(self.run_script("--upload"), 0)
        self.assertEqual(list(self.root.rglob("*.p8")), [])
        self.tool("rm", 'case "$*" in *.p8) exit 1;; esac; exec /bin/rm "$@"')
        for wanted, status in (("0", 3), ("70", 1)):
            done = self.run_script("--upload", EXPORT_STATUS_WANTED=wanted)
            key, = self.root.rglob("*.p8")
            self.assert_status(done, status, "CLEANUP NOT COMPLETE", str(key))
            self.assertNotIn("fake-key", done.stdout + done.stderr)
            key.unlink()

    def test_only_an_upload_destination_is_accepted(self):
        self.options("export")
        self.assert_status(self.run_script("--upload"), 1, "destination")
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
