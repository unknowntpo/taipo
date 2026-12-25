#!/usr/bin/env python3
"""iOS archive backup (docs/ios-testflight-setup.md, Step C). Run: python3 -I scripts/test_ios_archive_backup.py

No network, Keychain, Xcode or real home folder: the Hugging Face library and the Apple tools are fake, and the
upload script runs with a new environment whose PATH holds only test tools.
"""
import base64
import contextlib
import datetime
import hashlib
import importlib.util
import io
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
# Built at run time, so that no scanner takes this file for a leak.
JWT = "ey" + "JhbGciOiJFUzI1NiJ9." + "ey" + "Jpc3MiOiJmYWtlIn0." + "c2lnbmF0dXJl" * 4
TOKEN = "hf" + "_" + "t" * 34
# A .p8 file that is no real key: three lines between the markers, like Apple's.
LINES = ["Q7f" + "aB3x" * 15 + "Z", "mN8" + "kP2w" * 15 + "Y", "tR5vG6hJ"]
PEM = "\n".join(["-----BEGIN PRIVATE " + "KEY-----", *LINES, "-----END PRIVATE " + "KEY-----"]) + "\n"
KEY_ID, ISSUER = "K7TESTKEY9", "1b2c-ISSUER-77"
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
        for argument in (None, "--check-settings", "--check-names"):
            for name in self.env:
                self.assert_fails(name, argument=argument, env={k: v for k, v in self.env.items() if k != name})
            self.keychain = types.SimpleNamespace(returncode=44, stdout="")
            if argument == "--check-names":
                self.assertEqual(self.run_backup(argument)[0], 0)  # reads no Keychain
            else:
                self.assert_fails("Keychain", argument=argument)
            self.keychain = types.SimpleNamespace(returncode=0, stdout=TOKEN)
        (self.dir / "config").write_text("# comment\n" + "".join("%s=%s\n" % item for item in self.env.items()))
        self.hub.calls.clear()
        self.assertEqual(self.run_backup("--check-names", {}, "config")[0], 0)
        self.assertEqual(self.hub.calls, [])
        self.assertEqual(self.run_backup("--check-settings", {}, "config")[0], 0)
        self.assertEqual(self.hub.calls, ["look"])  # reads the repository, writes nothing
        self.hub.private = False
        self.assert_fails("not private", argument="--check-settings")


@unittest.skipUnless(sys.platform == "darwin", "needs PlistBuddy")
class UploadScriptTests(unittest.TestCase):
    """The real upload script in a small git repository, with fake tools, a fake key and a fake app.

    Only the check of iOS/Vendor is replaced. The fake Keychain has a fake key; the fallback model is one small file.
    """

    NOTICES = "sherpa-onnx\nONNX Runtime\nUniFFI\n## Data sources of the Key2Text model\n"

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="taipo-up-")).resolve()
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.repo = self.root / "repo"
        for name in ("repo/scripts/ios", "repo/iOS", "repo/private/release", "repo/iOS/App", "repo/iOS/Keyboard", "bin", "tmp", "home"):
            (self.root / name).mkdir(parents=True)
        self.build = datetime.datetime.now().strftime("%Y%m%d%H%M")
        (self.repo / "iOS/project.yml").write_text(
            'options:\n  deploymentTarget:\n    iOS: "18.0"\nsettings:\n    MARKETING_VERSION: "9.8"\n    CURRENT_PROJECT_VERSION: "7"\n')
        for name in ("key2text-v2p9a-30k", "key2text-v4"):
            self.model(self.repo / "iOS/Vendor" / name)
        self.options = self.repo / "iOS/ExportOptions-TestFlight.plist"
        shutil.copy(ROOT / "iOS/ExportOptions-TestFlight.plist", self.options)
        self.store_options = self.repo / "iOS/ExportOptions-AppStore.plist"
        shutil.copy(ROOT / "iOS/ExportOptions-AppStore.plist", self.store_options)
        self.notes = self.repo / "private/release/ios-1p1-testflight-notes.md"
        self.notes.write_text("For us only\n\n---\n\nPlease try this.\n\n---\n")
        self.settings = self.repo / "private/release/testflight-upload.env"
        self.settings.write_text("TAIPO_TESTFLIGHT_GROUP=dev\nTAIPO_TESTFLIGHT_TESTERS=4\nTAIPO_TESTFLIGHT_MIN_BUILD=202601010000\n")
        self.backup_settings = self.repo / "private/release/archive-backup.env"
        self.backup_settings.write_text("TAIPO_BACKUP_HF_REPO=a/b\nTAIPO_BACKUP_KEYCHAIN_SERVICE=item\nTAIPO_BACKUP_RECORD_DIR=records\n")
        # The Rust core: a source, its lexicon, and a build script that puts both and its own folder into the "library".
        for name in ("rust/taipo-core-ffi", "linux/rust/taipo-core/src", "Sources/TaipoCore/Resources"):
            (self.repo / name).mkdir(parents=True)
        (self.repo / "rust/taipo-core-ffi/Cargo.toml").write_text("x")
        self.rust = self.repo / "linux/rust/taipo-core/src/lib.rs"
        self.rust.write_text("rust of the commit")
        (self.repo / "Sources/TaipoCore/Resources/zh.tsv").write_text("x")
        (self.repo / ".gitignore").write_text("Artifacts/\nGenerated/\n")
        build = self.repo / "scripts/build-taipo-core-xcframework.sh"
        build.write_text("""#!/bin/bash
set -eu
echo rust >> "$FAKE_ROOT/calls"
[ -z "${RUST:-}" ] || exit "$RUST"
root="$(cd "$(dirname "$0")/.." && pwd)"
cat "$root/Sources/TaipoCore/Resources/zh.tsv" "$root/rust/taipo-core-ffi/Cargo.toml" > /dev/null
mkdir -p "$root/Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework" "$root/Packages/TaipoCoreFFI/Sources/TaipoRustCore/Generated"
{ echo "$root/linux/rust/taipo-core/src/lib.rs"; cat "$root/linux/rust/taipo-core/src/lib.rs"; } > "$root/Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework/lib.a"
echo bindings > "$root/Packages/TaipoCoreFFI/Sources/TaipoRustCore/Generated/taipo_core_ffi.swift"
""")
        build.chmod(0o755)
        self.library = self.repo / "Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework/lib.a"
        self.library.parent.mkdir(parents=True)
        self.library.write_text("/other/worktree/linux/rust/taipo-core/src/lib.rs\nold rust of another branch")
        for name in ("App", "Keyboard"):
            (self.repo / "iOS" / name / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps({"name": name}))
        (self.repo / "THIRD_PARTY_NOTICES.md").write_text(self.NOTICES)
        (self.repo / "scripts/ios/fallback-key2text.sha256").write_text(
            "".join(hashlib.sha256(data.encode()).hexdigest() + "  KeyEncoder.mlmodelc/" + name + "\n"
                    for name, data in (("metadata.json", self.METADATA), ("weights/weight.bin", "v4"))))
        shutil.copy(ROOT / "scripts/check-model-os.py", self.repo / "scripts")
        for name in ("backup-archive.py", "check-testflight-build.py", "asc_key.py", "with-rust-of-commit.sh"):
            shutil.copy(ROOT / "scripts/ios" / name, self.repo / "scripts/ios")
        self.script = self.repo / "scripts/ios/upload-testflight.sh"
        self.real = (ROOT / "scripts/ios/upload-testflight.sh").read_text()
        self.assertEqual(self.real.count("# ---- Main ----"), 1)
        self.script.write_text(self.real.replace(
            "# ---- Main ----", "check_assets() { :; }\n"))
        self.script.chmod(0o755)
        self.tool("../repo/scripts/ios/check-key2text-v2p9a.sh", 'exit "${V2P9A:-0}"')
        for name in ("awk bash cat chmod cmp cp cut date diff dirname env find git grep kill ls mkdir mktemp mv nice plutil ps rm sed shasum sort "
                     "sleep stat tail tar touch tr unzip wc zip").split():
            (self.root / "bin" / name).symlink_to(shutil.which(name, path="/usr/bin:/bin"))
        self.tool("cargo", "")
        self.tool("rustup", "printf 'aarch64-apple-darwin\\naarch64-apple-ios\\naarch64-apple-ios-sim\\n'")
        self.fakes = ["security", "getconf", "curl", "xcrun", "ssh", "sips", "xcodegen", "codesign", "python3", "uv",
                      "mac-build-queue", "xcodebuild"]
        for name in self.fakes[:5]:
            self.tool(name, 'echo "FORBIDDEN %s" >> "$FAKE_ROOT/calls"; exit 97' % name)
        self.keychain()
        self.tool("sips", "")
        self.tool("xcodegen", 'echo xcodegen >> "$FAKE_ROOT/calls"; exit "${XCODEGEN:-0}"')
        self.tool("codesign", 'exit "${CODESIGN:-0}"')
        # Offline questions go to the real programs; questions to App Store Connect get the wanted answer.
        self.tool("python3", r"""
case "$*" in *check-model-os.py*|*--print-notes*|*--check-names*|*asc_key.py\ run*) exec "$REAL_PYTHON" -I "$@";; esac
name=asc-before; case "$*" in *--after*) name=asc-after;; *--report*) name=asc-report;; *--free-at*) name=asc-free;; *--own-export*) name=asc-own;; esac
file="${!#}"  # --free-at writes the time of Apple there, --own-export needs it
[ -z "$(find "$FAKE_ROOT/tmp" "$FAKE_ROOT/home" -name '*.p8')" ] || exit 98
kind=""; case "$*" in *--after*--audience\ app-store*) kind=" app-store";; *--after*--audience\ internal*) ;; *--after*) exit 96;; esac
echo "$name$kind" >> "$FAKE_ROOT/calls"
[ "$name" = asc-after ] && exit "${ASC_AFTER:-0}"
[ "$name" = asc-before ] && exit "${ASC_BEFORE:-0}"
if [ "$name" = asc-free ]; then [ "${ASC_FREE:-0}" = 0 ] || exit "$ASC_FREE"; echo "time of Apple" > "$file"; exit 0; fi
[ "$name" != asc-own ] || [ "$(cat "$file")" = "time of Apple" ] || exit 97
exit "${ASC_AGAIN:-0}" """)
        # The first line of backup-archive.py starts `uv run --quiet --script FILE ARGUMENT`.
        self.tool("uv", 'shift 4; echo "backup $1" >> "$FAKE_ROOT/calls"\n'
                        '[ -z "$(find "$FAKE_ROOT/tmp" "$FAKE_ROOT/home" -name "*.p8")" ] || exit 98\n'
                        'case "$1" in --check-settings) exit "${BACKUP_CHECK:-0}";; esac; exit "${BACKUP:-0}"')
        self.tool("mac-build-queue", r"""
if [ "$1" = status ]; then
  if [ -n "${IN_QUEUE:-}" ]; then printf 'running\tpid=%s\twait=0.0s\tbash\t/x\n' "$PPID_OF_SCRIPT"; else echo idle; fi; exit 0
fi
echo queue >> "$FAKE_ROOT/calls"; shift 2; exec "$@" """)
        self.tool("xcodebuild", r"""
mode="$1"
while [ $# -gt 0 ]; do case "$1" in -exportPath) out="$2";; -archivePath) archive="$2";; -exportOptionsPlist) options="$2";; esac; shift; done
if [ "$mode" = archive ]; then
  echo archive >> "$FAKE_ROOT/calls"
  [ -z "$(find "$FAKE_ROOT/tmp" "$FAKE_ROOT/home" -name '*.p8')" ] || exit 98
  mkdir -p "$archive/Products/Applications"; cp "$FAKE_ROOT/archive/Info.plist" "$archive/"; cp -R "$FAKE_ROOT/archive/Taipo.app" "$archive/Products/Applications/"
  [ -z "${TOUCH:-}" ] || touch "$FAKE_ROOT/repo/$TOUCH"
  mkdir -p "$archive/Products/Applications/Taipo.app/Frameworks/TaipoRustCore.framework"
  [ -z "${OLD_RUST:-}" ] || echo "/other/worktree/linux/rust/taipo-core/src/lib.rs" > "$FAKE_ROOT/repo/Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework/lib.a"
  cp "$FAKE_ROOT/repo/Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework/lib.a" "$archive/Products/Applications/Taipo.app/Frameworks/TaipoRustCore.framework/TaipoRustCore"
  [ -z "${SWAP_RUST:-}" ] || echo other > "$FAKE_ROOT/repo/Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework/lib.a"
  [ -z "${MOVE:-}" ] || { git -C "$FAKE_ROOT/repo" checkout -q other; git -C "$FAKE_ROOT/repo" checkout -q -; }
  exit "${ARCHIVE:-0}"
fi
while IFS= read -r line; do case "$line" in *AuthKey_*) key="$line";; esac; done <<< "$(find private_keys -name '*.p8')"
[ "$(cat "$key")" = "$(cat "$FAKE_ROOT/key.pem")" ] && [ "$(stat -f %Lp private_keys) $(stat -f %Lp "$key")" = "700 600" ] || exit 98
mkdir -p "$out"
echo export >> "$FAKE_ROOT/calls"
echo "$FAKE_JWT" > "$out/Packaging.log"; echo "$FAKE_JWT" > "$archive/Packaging.log"; cp "$options" "$FAKE_ROOT/used-options.plist"; echo "$FAKE_JWT" > "$TMPDIR/Taipo.xcdistributionlogs"
echo "token $FAKE_JWT"; echo "Authorization: something"; echo "Exported by $KEY_NAME"; cat "$key"; sed -n 3p "$key"
mkdir -p "$FAKE_ROOT/ipa/Payload/Taipo.app/Frameworks/TaipoRustCore.framework"
[ -n "${IPA_OLD_RUST:-}" ] || cp "$archive/Products/Applications/Taipo.app/Frameworks/TaipoRustCore.framework/TaipoRustCore" "$FAKE_ROOT/ipa/Payload/Taipo.app/Frameworks/TaipoRustCore.framework/"
[ -n "${NO_IPA:-}" ] || (cd "$FAKE_ROOT/ipa" && zip -qr "$out/Taipo.ipa" .)
[ -z "${LOCK:-}" ] || chmod 555 "$out"
[ -z "${HANG:-}" ] || sleep 60
exit "${EXPORT:-0}" """)
        self.transporter = self.root / "bin/iTMSTransporter"
        self.tool("iTMSTransporter", r"""
echo transporter >> "$FAKE_ROOT/calls"
[ "$(cat "private_keys/AuthKey_$KEY_NAME.p8")" = "$(cat "$FAKE_ROOT/key.pem")" ] || exit 98
while [ $# -gt 0 ]; do [ "$1" != -assetFile ] || shasum -a 256 "$2" | cut -d' ' -f1 > "$FAKE_ROOT/sent"; shift; done
[ -z "${KILL:-}" ] || { kill "-$KILL" "$(ps -o ppid= -p "$PPID" | tr -d ' ')"; sleep 30; }
cat "private_keys/AuthKey_$KEY_NAME.p8"
echo "jwt $FAKE_JWT"; [ -n "${SILENT:-}" ] || echo "1 package was uploaded successfully:"
exit "${TRANSPORTER:-0}" """)
        self.env = {"HOME": str(self.root / "home"), "TMPDIR": str(self.root / "tmp"), "PATH": str(self.root / "bin"),
                    "FAKE_ROOT": str(self.root), "FAKE_JWT": JWT, "KEY_NAME": KEY_ID,
                    "REAL_PYTHON": sys.executable, "TAIPO_TRANSPORTER": str(self.transporter)}
        # Before anything runs: every tool that could reach something real is a test tool.
        found = subprocess.run(["/bin/bash", "-c", 'for n in "$@"; do command -v "$n" || echo none; done', "-", *self.fakes],
                               capture_output=True, text=True, env=self.env).stdout.split()
        if found != [str(self.root / "bin" / name) for name in self.fakes]:
            raise RuntimeError("the test tools are not in place; nothing was run")
        self.git("init", "-q")
        self.commit = self.save()
        self.record = self.root / ("home/Library/Developer/Xcode/Archives/Taipo/upload-attempts/9.8-" + self.build)
        self.app("archive/Taipo.app")
        self.app("ipa/Payload/Taipo.app", TFInternalTestingOnly=True)

    def tearDown(self):
        self.assertFalse([c for c in self.calls() if c.startswith("FORBIDDEN")])

    def keychain(self, pem=PEM):
        (self.root / "key.pem").write_text(pem)
        (self.root / "keychain").write_text(base64.b64encode(pem.encode()).decode())
        self.tool("security", f"""case "$*" in
  "find-generic-password -s taipo.asc.key_id -w") echo {KEY_ID};;
  "find-generic-password -s taipo.asc.issuer_id -w") echo {ISSUER};;
  "find-generic-password -s taipo.asc.p8_b64 -w") cat "$FAKE_ROOT/keychain"; echo;;
  *) echo "FORBIDDEN security $*" >> "$FAKE_ROOT/calls"; exit 97;; esac""")

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                              capture_output=True, text=True, check=True, env={**self.env, "PATH": "/usr/bin:/bin"}).stdout.strip()

    def save(self):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "x")
        return self.git("rev-parse", "HEAD")

    def app(self, path, folders=("key2text-v2p9a-30k", "key2text-v4"), **info):
        """A folder that passes all 8 checks."""
        app = self.root / path
        shutil.rmtree(app, ignore_errors=True)
        keyboard = app / "PlugIns/TaipoKeyboard.appex"
        keyboard.mkdir(parents=True)
        for name in folders:
            self.model(app / "Frameworks/TaipoKey2TextCoreML.framework" / name)
        version = {"MinimumOSVersion": "18.0", "CFBundleVersion": self.build, "CFBundleShortVersionString": "9.8"}
        (app / "Info.plist").write_bytes(plistlib.dumps({
            **version, "CFBundleIcons": {"CFBundlePrimaryIcon": {"CFBundleIconName": "AppIcon"}}, "UIBackgroundModes": ["audio"],
            "ITSAppUsesNonExemptEncryption": False, "TaipoGitCommit": self.commit[:12],
            "CFBundleIdentifier": "com.unknowntpo.taipo.ios", **info}))
        (keyboard / "Info.plist").write_bytes(plistlib.dumps({**version, "CFBundleIdentifier": "com.unknowntpo.taipo.ios.keyboard"}))
        for folder, name in ((app, "App"), (keyboard, "Keyboard")):
            shutil.copy(self.repo / "iOS" / name / "PrivacyInfo.xcprivacy", folder)
        self.archive_info()
        (app / "Assets.car").write_text("x")
        (app / "AppIcon60.png").write_text("x")
        (app / "THIRD_PARTY_NOTICES.md").write_text(self.NOTICES)
        return app

    METADATA = '[{"availability": {"iOS": "18.0", "macOS": "15.0"}}]'

    def model(self, folder):
        (folder / "KeyEncoder.mlmodelc/weights").mkdir(parents=True)
        (folder / "KeyEncoder.mlmodelc/weights/weight.bin").write_text("v4")
        (folder / "KeyEncoder.mlmodelc/metadata.json").write_text(self.METADATA)

    def archive_info(self, **change):
        (self.root / "archive/Info.plist").write_bytes(plistlib.dumps({"ApplicationProperties": {
            "ApplicationPath": "Applications/Taipo.app", "CFBundleIdentifier": "com.unknowntpo.taipo.ios",
            "CFBundleShortVersionString": "9.8", "CFBundleVersion": self.build, **change}}))

    def tool(self, name, body):
        path = self.root / "bin" / name
        path.unlink() if path.is_symlink() else None
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)

    def calls(self):
        path = self.root / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def run_script(self, mode="--upload", *more, build=None, commit=None, keep=False, **env):
        with contextlib.suppress(FileNotFoundError):
            (self.root / "calls").unlink()
        for old in (self.root / "home/Library/Developer/Xcode/Archives/Taipo").glob("*.xcarchive"):
            if not keep and mode == "--upload":
                shutil.rmtree(old)  # two runs in one second would want the same name
        args = [mode, "--build-number", self.build if build is None else build]
        args += ["--commit", self.commit if commit is None else commit] if mode in ("--upload", "--dry-run") else []
        return subprocess.run(["/bin/bash", str(self.script), *args, *more], capture_output=True, text=True,
                              env={**self.env, **env}, cwd=self.root)

    def assert_status(self, done, status, *words):
        self.assertEqual(done.returncode, status, done.stdout + done.stderr)
        for word in words:
            self.assertIn(word, done.stderr)
        self.assertEqual("Fix the cause above" in done.stderr, status in (3, 4), done.stderr)
        self.assert_no_secret(done.stdout + done.stderr)
        self.assertEqual(list((self.root / "tmp").iterdir()), [], "the temporary folder with the key is still there")

    def assert_no_secret(self, text):
        for secret in (JWT, KEY_ID, ISSUER, *LINES, LINES[0][20:40], LINES[1][-20:], "PRIVATE " + "KEY", "Authorization"):
            self.assertNotIn(secret, text)

    def files(self):
        return sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*") if ".git/" not in str(p))

    LOCAL = ["asc-before", "backup --check-settings", "xcodegen", "queue", "rust", "archive"]

    def test_an_upload_does_every_step_once_and_in_order(self):
        done = self.run_script()
        self.assert_status(done, 0)
        archive, = [c for c in self.calls() if c.startswith("backup /")]
        self.assertEqual(self.calls(), self.LOCAL + ["asc-free", "export", "asc-own", "transporter", archive, "asc-after"])
        self.assertIn("commit=" + self.commit, self.record.read_text())
        self.assertIn("archive=" + archive[len("backup "):], self.record.read_text())
        export, = self.record.parent.parent.glob("export-*")
        self.assertEqual(sorted(p.name for p in export.iterdir()), ["Taipo.ipa", "export.log", "upload.log"])
        for log in export.glob("*.log"):
            self.assert_no_secret(log.read_text())
        self.assertIn("Exported by <removed>", (export / "export.log").read_text())
        self.assertEqual(list(self.root.rglob("Packaging.log")) + list(self.root.rglob("*.p8")), [])
        values = dict(line.split("=", 1) for line in self.record.read_text().splitlines())
        self.assertEqual(values["ipa_sha256"], hashlib.sha256((export / "Taipo.ipa").read_bytes()).hexdigest())
        self.assertEqual((self.root / "sent").read_text().strip(), values["ipa_sha256"])
        self.assertEqual((values["version"], values["build"], values["result"]), ("9.8", self.build, "done"))
        self.assertEqual(self.git("status", "--porcelain"), "")
        # The same number again: refused, and nothing is asked or sent.
        self.assert_status(self.run_script(), 1, "already tried")
        self.assertEqual(self.calls(), [])

    def test_a_dry_run_only_prints(self):
        before = self.files()
        done = self.run_script("--dry-run")
        self.assert_status(done, 0)
        self.assertEqual((self.calls(), self.files()), ([], before))
        for n in range(1, 11):
            self.assertIn("==> [%d/10]" % n, done.stdout)
        for words in ("mac-build-queue run -- ", " xcodebuild archive -project", "-exportArchive", "-m upload -assetFile", "--after --notes", "with-rust-of-commit.sh"):
            self.assertIn(words, done.stdout)

    def test_a_build_for_the_app_store_needs_the_option_and_nothing_is_submitted(self):
        # Without the option, a file that everyone could get stops the run. The other way round too.
        self.app("ipa/Payload/Taipo.app")
        self.assert_status(self.run_script(), 1, "not marked for internal testing only")
        self.app("ipa/Payload/Taipo.app", TFInternalTestingOnly=True)
        self.assert_status(self.run_script("--upload", "--app-store"), 1, "cannot go to the App Store")
        self.assertFalse(self.record.exists())
        for mark in ({}, {"TFInternalTestingOnly": False}):  # Xcode leaves the mark out
            with self.subTest(mark):
                self.app("ipa/Payload/Taipo.app", **mark)
                done = self.run_script("--upload", "--app-store")
                self.assert_status(done, 0)
                archive, = [c for c in self.calls() if c.startswith("backup /")]
                self.assertEqual(self.calls(), self.LOCAL + ["asc-free", "export", "asc-own", "transporter", archive, "asc-after app-store"])
                self.assertEqual((self.root / "used-options.plist").read_bytes(), self.store_options.read_bytes())
                self.assertIn("audience=app-store\n", self.record.read_text())
                self.assertIn("nothing was submitted", done.stdout)
                self.record.unlink()

    def test_a_commit_that_went_up_for_internal_testing_never_goes_up_again_for_the_app_store(self):
        self.assert_status(self.run_script(), 0)
        earlier = self.record.read_text()
        self.build = (datetime.datetime.now() + datetime.timedelta(minutes=3)).strftime("%Y%m%d%H%M")
        self.app("archive/Taipo.app")
        self.app("ipa/Payload/Taipo.app")
        self.assert_status(self.run_script("--upload", "--app-store", keep=True), 1, "this commit was already sent")
        self.assertEqual(self.calls(), [])
        self.assertEqual(self.record.read_text(), earlier)

    def test_a_missing_key_is_not_the_same_as_a_plist_that_cannot_be_read(self):
        function = re.search(r"^plist_value\(\) \{.*?(?:\}  # [^\n]*|^\})$", self.script.read_text(), re.M | re.S).group()
        file = self.root / "some.plist"

        def value():
            return subprocess.run(["/bin/bash", "-c", 'fail() { echo "ERROR: $*" >&2; exit 1; }\n' + function + '\nplist_value "$1" Mark', "-", str(file)],
                                  capture_output=True, text=True)
        for data, want in (({}, "<missing>"), ({"Mark": False}, "false"), ({"Mark": True}, "true"), ({"Mark": ""}, "")):
            file.write_bytes(plistlib.dumps(data))
            self.assertEqual((value().returncode, value().stdout), (0, want + "\n"))
        file.chmod(0)
        broken = {"no permission": value()}
        file.chmod(0o600)
        file.write_text("not a plist")
        broken["not a plist"] = value()
        file.unlink()
        broken["no file"] = value()
        for name, done in broken.items():
            with self.subTest(name):
                self.assertEqual((done.returncode, done.stdout), (1, ""))
                self.assertIn("cannot read Mark", done.stderr)
        self.assertFalse(file.exists())
        # In a whole run the check of the icon name, which reads the file first, stops the script.
        (self.root / "ipa/Payload/Taipo.app/Info.plist").write_text("not a plist")
        for more in ((), ("--app-store",)):
            self.assert_status(self.run_script("--upload", *more), 1, "Error Reading File")
            self.assertFalse(self.record.exists())

    def test_the_two_kinds_of_build_have_their_own_export_options(self):
        internal, store = (plistlib.loads(p.read_bytes()) for p in (self.options, self.store_options))
        self.assertEqual((internal.pop("testFlightInternalTestingOnly"), store.pop("testFlightInternalTestingOnly")), (True, False))
        self.assertEqual(internal, store)
        self.app("ipa/Payload/Taipo.app")
        for value in (True, None):
            plist = {**store, "testFlightInternalTestingOnly": value}
            self.store_options.write_bytes(plistlib.dumps({k: v for k, v in plist.items() if v is not None}))
            self.commit = self.save()
            for mode in ("--upload", "--dry-run"):
                self.assert_status(self.run_script(mode, "--app-store"), 1, "testFlightInternalTestingOnly")
                self.assertEqual(self.calls(), [])
        for mode in ("--check-asc", "--finish", "--archive-only"):
            self.assert_status(self.run_script(mode, "--app-store"), 1, "--app-store works only with")
            self.assertEqual(self.calls(), [])

    def test_finish_knows_from_the_record_who_may_get_the_build(self):
        self.app("ipa/Payload/Taipo.app")
        done = self.run_script("--upload", "--app-store", BACKUP="1")
        self.assert_status(done, 3)
        command, = [line for line in done.stderr.splitlines() if "--finish" in line]
        (self.root / "calls").unlink()
        subprocess.run(["/bin/bash", "-c", command], env=self.env, cwd="/", check=True, capture_output=True)
        self.assertEqual(self.calls()[0], "asc-after app-store")
        self.set_record("audience", "everyone")
        self.assert_status(self.run_script("--finish", keep=True), 3, "audience")
        self.assertEqual(self.calls(), [])
        # A record from before this option has no such line. Those builds were all internal.
        self.record.write_text(self.record.read_text().replace("audience=everyone\n", ""))
        self.assert_status(self.run_script("--finish", keep=True), 0)
        self.assertEqual(self.calls()[0], "asc-after")

    def local_problems(self):
        """(name, what to change, options of the run, words in the message)"""
        def write(path, text):
            return lambda: path.write_text(text)

        def option(**values):
            def change():
                plist = plistlib.loads(self.options.read_bytes())
                plist.update(values)
                self.options.write_bytes(plistlib.dumps(plist))
            return change

        def attempt(build, commit, state):
            """The commit is read later: some of these changes are committed first."""
            def change():
                self.record.parent.mkdir(parents=True)
                self.record.with_name("9.8-" + build).write_text(f"commit={commit or self.commit}\nresult=unknown\nresult={state}\n")
            return change
        keep = lambda: None  # noqa: E731
        settings, tomorrow = self.settings.read_text(), datetime.datetime.now() + datetime.timedelta(days=2)
        return [
            ("no group", write(self.settings, settings.replace("=dev", "=")), {}, "TAIPO_TESTFLIGHT_GROUP"),
            ("no tester count", write(self.settings, settings.replace("=4", "=four")), {}, "TAIPO_TESTFLIGHT_TESTERS"),
            ("no smallest number", write(self.settings, settings.replace("MIN_BUILD", "X")), {}, "TAIPO_TESTFLIGHT_MIN_BUILD"),
            ("not a date", keep, {"build": "202613010000"}, "not a date and time"),
            ("day does not exist", keep, {"build": "202602310000"}, "not a date and time"),
            ("the number of project.yml", keep, {"build": "32"}, "not a date and time"),
            ("equal to the smallest", keep, {"build": "202601010000"}, "must be larger than 202601010000"),
            ("future", keep, {"build": tomorrow.strftime("%Y%m%d%H%M")}, "in the future"),
            ("short SHA", keep, {"commit": self.commit[:8]}, "full 40-character SHA"),
            ("another SHA", keep, {"commit": "0" * 40}, "not " + "0" * 40),
            ("changed file", write(self.repo / "iOS/project.yml", (self.repo / "iOS/project.yml").read_text() + "#\n"), {}, "not clean"),
            ("new file", write(self.repo / "new.txt", "x"), {}, "new.txt"),
            ("earlier attempt", attempt(self.build, "0" * 40, "done"), {}, "already tried"),
            *((f"this commit with another number, {state}", attempt("202601020304", None, state), {}, "--finish --build-number 202601020304")
              for state in ("unknown", "uploaded", "done")),
            ("a record without a commit", attempt("202601020304", "x", "unknown"), {}, "cannot read the commit"),
            ("no Transporter", self.transporter.unlink, {}, "missing iTMSTransporter"),
            ("no queue", (self.root / "bin/mac-build-queue").unlink, {}, "mac-build-queue"),
            ("export uploads", option(destination="upload"), {}, "destination"),
            ("export for everyone", option(testFlightInternalTestingOnly=False), {}, "testFlightInternalTestingOnly"),
            ("Xcode picks the number", option(manageAppVersionAndBuildNumber=True), {}, "manageAppVersionAndBuildNumber"),
            ("another method", option(method="debugging"), {}, "method"),
            ("export takes the number", option(generateAppStoreInformation=True), {}, "generateAppStoreInformation"),
            ("broken options", write(self.options, "<plist>"), {}, "invalid plist"),
            ("no notes file", self.notes.unlink, {}, "testflight-notes.md"),
            ("empty notes", write(self.notes, "x\n---\n\n---\n"), {}, "no test notes"),
            ("long notes", write(self.notes, "---\n" + "x" * 4001 + "\n---\n"), {}, "4001"),
            ("unfinished notes", write(self.notes, "---\n待補\n---\n"), {}, "not finished"),
            ("no backup settings", self.backup_settings.unlink, {}, "backup"),
        ]

    def test_every_local_stop_condition(self):
        for index in range(len(self.local_problems())):
            shutil.rmtree(self.root)
            self.setUp()
            name, change, options, word = self.local_problems()[index]
            with self.subTest(name):
                change()
                if "commit" not in options and name not in ("changed file", "new file") and "commit with" not in name:
                    self.commit = self.save()
                for mode in ("--upload", "--dry-run"):
                    self.assert_status(self.run_script(mode, **options), 1, word)
                    self.assertEqual(self.calls(), [])

    def test_a_missing_model_or_a_v5_model_stops(self):
        self.script.write_text(self.real)
        self.commit = self.save()
        for mode in ("--upload", "--dry-run"):
            self.assert_status(self.run_script(mode), 1, "SherpaOnnxC.xcframework")
            self.assert_status(self.run_script(mode, "--include-v5-exp", str(self.root)), 1, "only with --archive-only")
            self.assertEqual(self.calls(), [])

    def test_every_stop_condition_before_the_upload(self):
        def archive(**change):
            return lambda: self.app("archive/Taipo.app", **change)

        def ipa(**change):
            return lambda: self.app("ipa/Payload/Taipo.app", **{"TFInternalTestingOnly": True, **change})

        def plist(path, **change):
            def edit():
                file = self.root / path / "Info.plist"
                file.write_bytes(plistlib.dumps({**plistlib.loads(file.read_bytes()), **change}))
            return edit

        def put(path, text="x"):
            def edit():
                file = self.root / path
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(text)
            return edit
        keep = lambda: None  # noqa: E731
        three = ("key2text-v2p9a-30k", "key2text-v4", "key2text-v5")
        exported = self.LOCAL + ["asc-free", "export"]
        for name, change, env, word, calls in (
            ("App Store Connect says no", keep, {"ASC_BEFORE": "1"}, "", self.LOCAL[:1]),
            ("backup not ready", keep, {"BACKUP_CHECK": "1"}, "backup is not ready", self.LOCAL[:2]),
            ("xcodegen fails", keep, {"XCODEGEN": "3"}, "", self.LOCAL[:3]),
            ("the Rust core does not build", keep, {"RUST": "101"}, "", self.LOCAL[:5]),
            ("archive fails", keep, {"ARCHIVE": "65"}, "", self.LOCAL),
            ("the Rust core is replaced during the build", keep, {"SWAP_RUST": "1"}, "Rust core changed during the build", self.LOCAL),
            ("the app has another Rust core", keep, {"OLD_RUST": "1"}, "Rust core", self.LOCAL),
            ("worktree changes during the build", keep, {"TOUCH": "late.txt"}, "late.txt", self.LOCAL),
            ("a third model", archive(folders=three), {}, "key2text-v5", self.LOCAL),
            ("one model", archive(folders=three[:1]), {}, "Key2Text folders", self.LOCAL),
            ("another v2p9a file", keep, {"V2P9A": "1"}, "default Key2Text model", self.LOCAL),
            ("another build number", archive(CFBundleVersion="7"), {}, "CFBundleVersion", self.LOCAL),
            ("another version", archive(CFBundleShortVersionString="9.7"), {}, "CFBundleShortVersionString is '9.7'", self.LOCAL),
            ("another commit", archive(TaipoGitCommit="123456789012"), {}, "TaipoGitCommit is '123456789012'", self.LOCAL),
            ("a shorter start of the commit", archive(TaipoGitCommit=self.commit[:8]), {}, "TaipoGitCommit", self.LOCAL),
            ("no commit", archive(TaipoGitCommit=""), {}, "TaipoGitCommit", self.LOCAL),
            ("another app", archive(CFBundleIdentifier="com.unknowntpo.taipo.ios.beta"), {}, "CFBundleIdentifier", self.LOCAL),
            ("another keyboard", plist("archive/Taipo.app/PlugIns/TaipoKeyboard.appex", CFBundleIdentifier="com.unknowntpo.taipo.ios"),
             {}, "want 'com.unknowntpo.taipo.ios.keyboard'", self.LOCAL),
            ("a second extension", put("archive/Taipo.app/PlugIns/Other.appex/Info.plist"), {}, "more than TaipoKeyboard.appex", self.LOCAL),
            ("the archive is another app", lambda: self.archive_info(CFBundleIdentifier="com.example"), {}, "'com.example'", self.LOCAL),
            ("the archive has another number", lambda: self.archive_info(CFBundleVersion="7"), {}, "CFBundleVersion is '7'", self.LOCAL),
            ("another branch and back during the build", lambda: self.git("branch", "-f", "other"), {"MOVE": "1"}, "HEAD moved", self.LOCAL),
            ("bad signature", keep, {"CODESIGN": "1"}, "signature", self.LOCAL),
            ("export fails", keep, {"EXPORT": "70"}, "nothing was uploaded", exported),
            ("export fails with 3", keep, {"EXPORT": "3"}, "nothing was uploaded", exported),
            ("no .ipa", keep, {"NO_IPA": "1"}, "no Taipo.ipa", exported),
            (".ipa for everyone", ipa(TFInternalTestingOnly=False), {}, "internal testing only", exported),
            (".ipa with a third model", ipa(folders=three), {}, "key2text-v5", exported),
            (".ipa without the Rust core", keep, {"IPA_OLD_RUST": "1"}, "missing TaipoRustCore", exported),
            (".ipa with another Rust core", put("ipa/Payload/Taipo.app/Frameworks/TaipoRustCore.framework/TaipoRustCore",
                                                "/taipo-upload.1.abcdef/source/linux/rust/taipo-core/src/lib.rs"), {"IPA_OLD_RUST": "1"},
             "was not built from", exported),
            (".ipa of another app", ipa(CFBundleIdentifier="com.example"), {}, "'com.example'", exported),
            (".ipa of another commit", ipa(TaipoGitCommit="123456789012"), {}, "TaipoGitCommit", exported),
            (".ipa with a second app", put("ipa/Payload/Other.app/Info.plist"), {}, "more than Taipo.app", exported),
            ("other notices in the .ipa", put("ipa/Payload/Taipo.app/THIRD_PARTY_NOTICES.md", self.NOTICES + "\n"), {}, "is not THIRD_PARTY_NOTICES.md of the commit", exported),
            ("another upload took the number before the export", keep, {"ASC_FREE": "1"}, "", self.LOCAL + ["asc-free"]),
            ("the number has another entry than that of the export", keep, {"ASC_AGAIN": "1"}, "", exported + ["asc-own"]),
        ):
            with self.subTest(name):
                shutil.rmtree(self.root / "ipa/Payload")
                archive()()
                ipa()()
                change()
                self.assert_status(self.run_script(**env), 1, word)
                self.assertEqual(self.calls(), calls)
                self.assertFalse(self.record.exists())
                self.assertEqual(list(self.root.rglob("Packaging.log")), [])
                self.assertEqual(self.claims(), [])
                self.git("clean", "-fdq")

    def test_a_model_in_any_place_or_another_text_stops_the_upload(self):
        model, keyboard = "Taipo.app/Frameworks/TaipoKey2TextCoreML.framework/", "Taipo.app/PlugIns/TaipoKeyboard.appex/"
        for path, word in ((model + "key2text-v4/KeyEncoder.mlmodelc/weights/weight.bin", "does not match"),
                           (model + "key2text-v4/extra.txt", "does not match"),
                           (model + "Other.mlmodelc/model.mil", "another model"),
                           (model + "KeyEncoder.mlmodelc/coremldata.bin", "another model"),
                           ("Taipo.app/Frameworks/Other.framework/key2text-v9/a.bin", "another model"),
                           ("Taipo.app/Frameworks/Other.framework/speech.onnx", "another model"),
                           (keyboard + "Weights.bin", "another model"),
                           ("Taipo.app/big.dat", "another model"),
                           ("Taipo.app/THIRD_PARTY_NOTICES.md", "THIRD_PARTY_NOTICES.md of the commit"),
                           ("Taipo.app/PrivacyInfo.xcprivacy", "iOS/App/PrivacyInfo.xcprivacy of the commit"),
                           (keyboard + "PrivacyInfo.xcprivacy", "iOS/Keyboard/PrivacyInfo.xcprivacy of the commit")):
            with self.subTest(path):
                self.app("archive/Taipo.app")
                file = self.root / "archive" / path
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(b"0" * (9 << 20) if path.endswith("big.dat") else b"other")
                self.assert_status(self.run_script(), 1, word)
                self.assertEqual(self.calls(), self.LOCAL)
        self.app("archive/Taipo.app")
        shutil.rmtree(self.root / "archive" / model / "key2text-v4/KeyEncoder.mlmodelc")
        self.assert_status(self.run_script(), 1, "does not match")
        self.app("archive/Taipo.app")
        (self.root / "ipa/Extra").mkdir()
        (self.root / "ipa/Extra/hidden.mlmodel").write_text("x")
        self.assert_status(self.run_script(), 1, "hidden.mlmodel")  # next to Payload in the .ipa
        self.assertNotIn("transporter", self.calls())

    def test_DM8_an_app_for_an_older_iOS_than_its_model_stops(self):
        project = self.repo / "iOS/project.yml"
        good = project.read_text()
        for line in ('iOS: "17.0"', 'iOS: "17.9"', "iOS: 18", ""):
            with self.subTest(line):
                project.write_text(good.replace('iOS: "18.0"', line))
                self.commit = self.save()
                for mode in ("--upload", "--dry-run", "--archive-only"):
                    self.assert_status(self.run_script(mode), 1, "iOS/project.yml: the app allows an iOS that a bundled model")
                    self.assertEqual(self.calls(), [])
        project.write_text(good)
        self.commit = self.save()
        # What the built app says counts, not what the project asked for.
        plists = "Info.plist", "PlugIns/TaipoKeyboard.appex/Info.plist"
        for place, stage in (("archive/Taipo.app", self.LOCAL), ("ipa/Payload/Taipo.app", [*self.LOCAL, "asc-free", "export"])):
            for name in plists:
                for minimum in ("17.0", None):
                    with self.subTest(place=place, name=name, minimum=minimum):
                        self.app("archive/Taipo.app")
                        self.app("ipa/Payload/Taipo.app", TFInternalTestingOnly=True)
                        file = self.root / place / name
                        values = plistlib.loads(file.read_bytes())
                        del values["MinimumOSVersion"]
                        file.write_bytes(plistlib.dumps({**values, **({"MinimumOSVersion": minimum} if minimum else {})}))
                        self.assert_status(self.run_script(), 1, "[4/8]", name + ": the app allows an iOS that a bundled model")
                        self.assertEqual(self.calls(), stage)
        self.app("ipa/Payload/Taipo.app", TFInternalTestingOnly=True)
        self.app("archive/Taipo.app")
        newer = self.root / "archive/Taipo.app/Frameworks/TaipoKey2TextCoreML.framework/key2text-v2p9a-30k/KeyEncoder.mlmodelc/metadata.json"
        newer.write_text(self.METADATA.replace("18.0", "19.0"))
        self.assert_status(self.run_script(), 1, "needs iOS 19.0, but the app allows iOS 18.0")

    def test_the_notices_of_this_repository_pass_the_check(self):
        text = (ROOT / "THIRD_PARTY_NOTICES.md").read_text(encoding="utf-8")
        for part in self.NOTICES.splitlines():
            self.assertIn(part, text.splitlines() if part.startswith("## ") else text)

    def test_an_upload_with_an_unknown_result_is_status_4_and_is_never_repeated(self):
        other = (datetime.datetime.now() + datetime.timedelta(minutes=3)).strftime("%Y%m%d%H%M")
        for name, env in (("fails", {"TRANSPORTER": "1"}), ("fails with 75", {"TRANSPORTER": "75"}), ("says nothing", {"SILENT": "1"}),
                          ("is stopped", {"KILL": "TERM"}), ("the terminal closes", {"KILL": "HUP"})):
            with self.subTest(name):
                self.assert_status(self.run_script(**env), 4, "RESULT NOT KNOWN")
                self.assertEqual(self.calls().count("transporter"), 1)
                self.assertEqual(self.calls()[-1], "transporter")
                self.assertEqual(self.last_result(), "unknown")
                self.assert_status(self.run_script(keep=True), 1, "already tried")
                self.assert_status(self.run_script(build=other, keep=True), 1, "this commit was already sent")
                self.assertEqual(self.calls(), [])
                self.assert_status(self.run_script("--finish", ASC_AFTER="1"), 4)
                self.assertEqual(self.calls(), ["asc-after"])
                self.assertEqual(self.last_result(), "unknown")
                self.record.unlink()

    def claims(self):
        return sorted(p.name for p in self.root.glob("home/Library/Developer/Xcode/Archives/Taipo/upload-claims/*"))

    def last_result(self):
        return self.record.read_text().splitlines()[-1].partition("result=")[2]

    def test_only_an_upload_that_apple_calls_failed_opens_the_way_for_another_number(self):
        self.assert_status(self.run_script(TRANSPORTER="1"), 4)
        self.assert_status(self.run_script("--finish", ASC_AFTER="3"), 1, "Apple says that this upload failed")
        self.assertEqual(self.last_result(), "not-uploaded")
        self.assert_status(self.run_script("--finish"), 1, "nothing to finish")
        self.assertEqual(self.calls(), [])
        self.assert_status(self.run_script(), 1, "already tried")  # the number itself stays used
        earlier = self.record.read_text()
        self.build = (datetime.datetime.now() + datetime.timedelta(minutes=3)).strftime("%Y%m%d%H%M")
        self.app("archive/Taipo.app")
        self.app("ipa/Payload/Taipo.app", TFInternalTestingOnly=True)
        self.assert_status(self.run_script(), 0)
        self.assertEqual(self.record.read_text(), earlier)

    def test_without_the_key_the_upload_is_never_started_and_the_result_is_known(self):
        # The Keychain answers for the export, and not any more for iTMSTransporter.
        text = (self.root / "bin/security").read_text().replace("#!/bin/bash\n", '#!/bin/bash\n[ -z "$(ls "$FAKE_ROOT/home/Library/Developer/Xcode/Archives/Taipo/upload-attempts" 2>/dev/null)" ] || exit 36\n')
        (self.root / "bin/security").write_text(text)
        self.assert_status(self.run_script(), 1, "nothing was uploaded")
        self.assertNotIn("transporter", self.calls())
        self.assertEqual(self.last_result(), "not-uploaded")

    def test_finish_accepts_only_the_archive_and_the_commit_of_the_attempt(self):
        self.assert_status(self.run_script(BACKUP="1"), 3)
        record = self.record.read_text()
        archive = Path(dict(line.split("=", 1) for line in record.splitlines())["archive"])
        kept = self.root / "kept"
        shutil.copytree(archive, kept)
        app = "Products/Applications/Taipo.app/"

        def plist(path, **change):
            data = plistlib.loads((archive / path).read_bytes())
            (archive / path).write_bytes(plistlib.dumps({**data, **change}))
            digest = subprocess.run(["/bin/bash", "-c", 'cd "$1" && { find . -type f -exec shasum -a 256 {} +; } | LC_ALL=C sort | shasum -a 256', "-", str(archive)],
                                    capture_output=True, text=True).stdout.split()[0]
            self.set_record("archive_sha256", digest)  # also with the right digest, the identity counts
        for name, change, word in (
                ("one byte", lambda: (archive / app / "Assets.car").write_text("y"), "archive changed"),
                ("one more file", lambda: (archive / "new").write_text("y"), "archive changed"),
                ("a missing file", lambda: (archive / app / "Assets.car").unlink(), "archive changed"),
                ("no archive", lambda: shutil.rmtree(archive), "is not there"),
                ("another commit in the app", lambda: plist(app + "Info.plist", TaipoGitCommit="0" * 12), "TaipoGitCommit"),
                ("another number in the app", lambda: plist(app + "Info.plist", CFBundleVersion="8"), "CFBundleVersion"),
                ("another version of the archive", lambda: plist("Info.plist", ApplicationProperties={}), "ApplicationPath"),
                ("another version in the record", lambda: self.set_record("version", "9.7"), "another version or build number"),
                ("another number in the record", lambda: self.set_record("build", "7"), "another version or build number"),
                ("no digest in the record", lambda: self.set_record("archive_sha256", ""), "archive changed"),
                ("a short commit in the record", lambda: self.set_record("commit", self.commit[:12]), "no full commit")):
            with self.subTest(name):
                shutil.rmtree(archive, ignore_errors=True)
                shutil.copytree(kept, archive)
                self.record.write_text(record)
                change()
                self.assert_status(self.run_script("--finish", keep=True), 3, word)
                self.assertEqual(self.calls(), [])
        shutil.rmtree(archive, ignore_errors=True)
        shutil.copytree(kept, archive)
        self.record.write_text(record)
        # Other work since then changes nothing: the notes come from the commit of the attempt.
        self.notes.write_text("---\n待補\n---\n")
        self.save()
        self.assert_status(self.run_script("--finish", keep=True), 0)
        self.assertEqual(self.last_result(), "done")

    def set_record(self, name, value):
        self.record.write_text("".join(f"{name}={value}\n" if line.startswith(name + "=") else line
                                       for line in self.record.read_text().splitlines(True)))

    def test_a_changed_archive_is_not_backed_up(self):
        self.tool("iTMSTransporter", """echo transporter >> "$FAKE_ROOT/calls"
for a in "$HOME"/Library/Developer/Xcode/Archives/Taipo/*.xcarchive; do echo x > "$a/late"; done
echo "uploaded successfully" """)
        self.assert_status(self.run_script(), 3, "archive changed")
        self.assertEqual(self.calls()[-2:], ["transporter", "asc-after"])

    def test_the_ipa_that_is_sent_is_the_one_that_was_exported_and_checked(self):
        change = 'for f in "$HOME"/Library/Developer/Xcode/Archives/Taipo/export-*/Taipo.ipa; do echo x >> "$f"; done'
        real = (self.root / "bin/python3").read_text()
        for name, tool, body, word in (
                ("during the checks", "codesign", '[ -z "$(ls -d "$HOME"/Library/Developer/Xcode/Archives/Taipo/export-*)" ] || { %s; }' % change, "during the checks"),
                ("after the checks", "python3", real.replace("#!/bin/bash\n", "") .replace('exit "${ASC_AGAIN:-0}"', change), "before the upload")):
            with self.subTest(name):
                self.tool(tool, body)
                self.assert_status(self.run_script(), 1, "the .ipa changed " + word)
                self.assertNotIn("transporter", self.calls())
                self.assertFalse(self.record.exists())
                self.tool("codesign", "")
                self.tool("python3", real.replace("#!/bin/bash\n", ""))
        # While the Keychain waits for a person: another file at the public path changes nothing, because the copy is sent.
        waits = '[ ! -e "$HOME/Library/Developer/Xcode/Archives/Taipo/upload-attempts/9.8-%s" ] || { %s; }\n' % (self.build, "%s")
        keychain = (self.root / "bin/security").read_text().replace("#!/bin/bash\n", "")
        self.tool("security", waits % change + keychain)
        self.assert_status(self.run_script(), 0)
        values = dict(line.split("=", 1) for line in self.record.read_text().splitlines())
        self.assertEqual((self.root / "sent").read_text().strip(), values["ipa_sha256"])
        self.record.unlink()
        # And a change of the copy itself is found after the wait, before iTMSTransporter starts.
        self.tool("security", waits % 'chmod 600 "$TMPDIR"/taipo-upload.*/Taipo.ipa; echo x >> "$(echo "$TMPDIR"/taipo-upload.*/Taipo.ipa)"' + keychain)
        self.assert_status(self.run_script(), 1, "the file changed before the tool was started")
        self.assertNotIn("transporter", self.calls())
        self.assertEqual(self.last_result(), "not-uploaded")

    def test_the_rust_core_is_built_from_the_commit_and_not_taken_from_the_worktree(self):
        """git sees neither the old library nor, here, the changed source."""
        self.git("update-index", "--assume-unchanged", "linux/rust/taipo-core/src/lib.rs")
        self.rust.write_text("rust of nobody")
        self.assert_status(self.run_script(), 0)
        app, = self.record.parent.parent.glob("*.xcarchive/Products/Applications/Taipo.app")
        inside = (app / "Frameworks/TaipoRustCore.framework/TaipoRustCore").read_text()
        self.assertRegex(inside, r"/taipo-upload\.\d+\.\w+/source/linux/rust/taipo-core/src/lib\.rs\nrust of the commit$")
        self.assertEqual(self.library.read_text(), inside)

    def test_without_the_rust_tools_nothing_starts(self):
        for body in ("exit 1", "echo aarch64-apple-darwin"):
            self.tool("rustup", body)
            for mode in ("--upload", "--dry-run"):
                self.assert_status(self.run_script(mode), 1, "Rust" if "echo" in body else "rustup not found")
                self.assertEqual(self.calls(), [])

    def test_two_runs_for_one_commit_at_the_same_time_send_it_once(self):
        """The first run waits in its build until the second one, with another number, has ended."""
        other = (datetime.datetime.now() + datetime.timedelta(minutes=3)).strftime("%Y%m%d%H%M")
        self.tool("xcodegen", 'echo xcodegen >> "$FAKE_ROOT/calls"; for i in $(seq 200); do [ ! -e "$FAKE_ROOT/go" ] || exit 0; sleep 0.1; done; exit 1')
        (self.root / "bin/seq").symlink_to("/usr/bin/seq")
        args = ["/bin/bash", str(self.script), "--upload", "--commit", self.commit, "--build-number"]
        first = subprocess.Popen([*args, self.build], env=self.env, cwd=self.root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        for _ in range(200):
            if "xcodegen" in self.calls():
                break
            time.sleep(0.1)
        self.assertEqual(self.claims(), [self.commit])
        second = subprocess.run([*args, other], env=self.env, cwd=self.root, capture_output=True, text=True)
        self.assertEqual(second.returncode, 1, second.stderr)
        self.assertIn(f"another run for this commit is going on, or was stopped by force (process {first.pid})", second.stderr)
        self.assertEqual(self.claims(), [self.commit])  # the second run does not take the claim away
        (self.root / "go").touch()
        self.assertEqual(first.wait(60), 0, first.communicate())
        first.communicate()
        self.assertEqual(self.calls().count("transporter"), 1)
        self.assertEqual((self.claims(), [p.name for p in self.record.parent.iterdir()]), ([], ["9.8-" + self.build]))

    def test_the_export_uses_the_options_of_the_commit(self):
        """The file in the worktree changes during the build, and git does not look at it."""
        wanted = self.options.read_bytes()
        self.git("update-index", "--assume-unchanged", "iOS/ExportOptions-TestFlight.plist")
        self.options.write_bytes(plistlib.dumps({"destination": "upload", "method": "debugging"}))
        self.assert_status(self.run_script(), 0)
        self.assertEqual((self.root / "used-options.plist").read_bytes(), wanted)

    def test_a_dry_run_deletes_no_existing_file(self):
        archives = self.root / "home/Library/Developer/Xcode/Archives/Taipo"
        mine = [archives / f"export-{self.build}/Packaging.log", archives / "Taipo-1.xcarchive/Packaging.log",
                self.root / "tmp/taipo-upload.99999999.abcdef/private_keys/old.p8"]
        for file in mine:
            file.parent.mkdir(parents=True)
            file.write_text("keep")
        before = self.files()
        for more in ((), ("--archive-path", str(archives / "Taipo-2.xcarchive"))):
            args = ["/bin/bash", str(self.script), "--dry-run", "--build-number", self.build, "--commit", self.commit, *more]
            done = subprocess.run(args, capture_output=True, text=True, env=self.env, cwd=self.root)
            self.assertEqual((done.returncode, self.files()), (0, before), done.stderr)
        self.assertEqual([file.read_text() for file in mine], ["keep"] * 3)
        self.assertEqual(self.calls(), [])

    def test_what_a_forced_stop_left_is_deleted_at_the_next_start(self):
        old, other = self.root / "tmp/taipo-upload.99999999.abcdef", self.root / "tmp/taipo-upload.notes"
        self.assert_status(self.run_script(BACKUP_CHECK="1"), 1)
        running = subprocess.Popen(["/bin/bash", "-c", "sleep 60; :", "upload-testflight.sh"], env=self.env)
        self.addCleanup(running.kill)
        live = self.root / "tmp" / f"taipo-upload.{running.pid}.abcdef"
        for folder in (old, live, other):
            (folder / "private_keys").mkdir(parents=True)
        done = self.run_script(BACKUP_CHECK="1")
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertEqual((old.exists(), live.exists(), other.exists()), (False, True, True), done.stdout)

    def test_a_forced_stop_of_the_script_still_deletes_the_key(self):
        """kill -9 leaves no trap: asc_key.py sees that the script is gone, stops the tool and deletes the key."""
        done = self.run_script(KILL="KILL")
        self.assertEqual(done.returncode, -9)
        for _ in range(150):
            if not list(self.root.rglob("*.p8")) and not list(self.root.glob("tmp/*/output")):
                break
            time.sleep(0.1)
        self.assertEqual(list(self.root.rglob("*.p8")), [])
        log, = self.root.rglob("upload.log")
        self.assert_no_secret(log.read_text())
        self.assertEqual(self.last_result(), "unknown")
        archive, = self.record.parent.parent.glob("*.xcarchive")
        (archive / "Packaging.log").write_text("token")  # as if the stop came during the export
        folder, = (self.root / "tmp").iterdir()
        self.assertEqual((folder / "packaging-log").read_text(), str(archive / "Packaging.log"))
        # The claim stays: nobody knows what that run did. The message says what to delete.
        for mode in ("--upload", "--finish"):
            done = self.run_script(mode, keep=True)
            self.assertIn("was stopped by force", done.stderr)
            self.assertEqual(self.calls(), [])
        command, = [line for line in self.run_script(keep=True).stderr.splitlines() if line.startswith("  rm -r ")]
        subprocess.run(["/bin/bash", "-c", command], check=True, env=self.env)
        self.assert_status(self.run_script(keep=True), 1, "already tried")
        self.assertEqual(list(self.root.rglob("Packaging.log")), [])
        self.assert_status(self.run_script("--finish", keep=True), 0)

    def test_an_export_that_hangs_is_stopped_and_the_key_is_deleted(self):
        text = self.script.read_text()
        self.script.write_text(text.replace("EXPORT_LIMIT=1800", "EXPORT_LIMIT=2"))
        self.commit = self.save()
        for path in ("archive/Taipo.app", "ipa/Payload/Taipo.app"):
            self.app(path, TFInternalTestingOnly=True)
        start = time.monotonic()
        self.assert_status(self.run_script(HANG="1"), 1, "stopped after 2 seconds")
        self.assertLess(time.monotonic() - start, 30)
        self.assertEqual(self.calls()[-1], "export")
        self.assertEqual(list(self.root.rglob("Packaging.log")), [])
        self.assertEqual(list(self.root.rglob("*.p8")), [])

    def test_check_asc_only_asks(self):
        before = self.files()
        self.assert_status(self.run_script("--check-asc"), 0)
        self.assertEqual(self.calls(), ["asc-report"])
        (self.root / "calls").unlink()
        self.assertEqual(self.files(), before)

    def test_after_the_upload_a_problem_is_status_3_and_finish_does_the_rest(self):
        for env in ({"BACKUP": "1"}, {"ASC_AFTER": "1"}):
            done = self.run_script(**env)
            self.assert_status(done, 3, "is uploaded. Do not upload again")
            self.assertEqual(self.calls()[-1], "asc-after")  # both steps run, whichever fails
            archive = self.calls()[-2]
            command, = [line for line in done.stderr.splitlines() if "--finish" in line]
            (self.root / "calls").unlink()
            self.assertEqual(self.last_result(), "uploaded")
            subprocess.run(["/bin/bash", "-c", command], env=self.env, cwd="/", check=True, capture_output=True)
            self.assertEqual(self.calls(), ["asc-after", archive])
            self.assertEqual(self.last_result(), "done")
            self.assert_status(self.run_script("--finish", keep=True, BACKUP="1"), 3)
            self.record.unlink()
        self.assert_status(self.run_script("--finish"), 1, "no upload attempt")
        self.assertEqual(self.calls(), [])

    def test_inside_a_queued_job_the_build_does_not_wait_for_itself(self):
        done = self.run_script("--dry-run")
        self.assertIn("mac-build-queue run", done.stdout)
        text = self.script.read_text()
        self.script.write_text(text.replace("set -euo pipefail\n", "set -euo pipefail\nexport PPID_OF_SCRIPT=$$\n", 1))
        self.commit = self.save()
        for path in ("archive/Taipo.app", "ipa/Payload/Taipo.app"):
            self.app(path, TFInternalTestingOnly=True)
        self.assert_status(self.run_script(IN_QUEUE="1"), 0)
        self.assertNotIn("queue", self.calls())
        self.assertIn("archive", self.calls())

    def test_archive_only_never_exports_or_uploads(self):
        self.assert_status(self.run_script("--archive-only"), 0)
        self.assertEqual(self.calls(), ["xcodegen", "queue", "archive"])
        self.assert_status(self.run_script("--help"), 0)

    def test_an_unset_variable_is_not_a_success(self):
        self.script.write_text(self.script.read_text().replace('step "[4/10]', ': "$NOT_SET"\nstep "[4/10]'))
        self.commit = self.save()
        self.assert_status(self.run_script(), 1, "NOT_SET")
        self.assertNotIn("transporter", self.calls())

    def test_a_key_that_the_keychain_does_not_give_stops_before_the_export(self):
        for body in ("exit 1", "echo", 'case "$*" in *p8_b64*) echo bm90IGEga2V5;; *) echo A1;; esac',
                     'case "$*" in *p8_b64*) echo "<not base64>";; *) echo A1;; esac'):
            with self.subTest(body):
                self.tool("security", body)
                self.assert_status(self.run_script(), 1, "nothing was uploaded")
                self.assertEqual(self.calls(), self.LOCAL + ["asc-free"])
                self.assertEqual(list(self.root.rglob("*.p8")), [])

    def test_a_temporary_folder_that_cannot_be_removed_is_reported(self):
        done = self.run_script(LOCK="1")
        for folder in (self.root / "tmp").rglob("export"):
            folder.chmod(0o755)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("CLEANUP NOT COMPLETE", done.stderr)
        self.assertNotIn("transporter", self.calls())


if __name__ == "__main__":
    unittest.main()
