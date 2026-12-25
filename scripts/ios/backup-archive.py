#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.9"
# dependencies = ["huggingface_hub>=0.34,<2"]
# ///
"""Back up one iOS .xcarchive to a private Hugging Face model repository.

Usage: scripts/ios/backup-archive.py PATH.xcarchive | --check-settings | --check-names

Settings (environment, or KEY=VALUE lines in private/release/archive-backup.env), what this protects against,
and what it does not: docs/ios-testflight-setup.md, Step C. A second run writes nothing to the repository: it
checks the backup that is there. Any doubt is an error for a person to look at.
--check-settings: the token is in the Keychain, and it opens a repository that is private.
--check-names: only that the settings are there; no Keychain and no network.
"""
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONFIG_FILE = ROOT / "private/release/archive-backup.env"
SETTINGS = ("TAIPO_BACKUP_HF_REPO", "TAIPO_BACKUP_KEYCHAIN_SERVICE", "TAIPO_BACKUP_RECORD_DIR")
EXPORT_LOG = "Packaging.log"  # at the root of the archive only; Xcode can write a token into it
SECRET = re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----|eyJ[\w-]{15,}\.eyJ[\w-]+(\.[\w-]+)?|Bearer +[\w.-]{16,}"
                    rb"|hf_[A-Za-z0-9]{30,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_\w{20,}|AKIA[0-9A-Z]{16}")

PRIVATE_NAME = re.compile(r"user\.json|.*\.(p12|pfx|p8)", re.I)  # the personal dictionary and key files


class BackupError(Exception):
    pass


def load_settings(env, config_file):
    lines = config_file.read_text().splitlines() if config_file.is_file() else []
    values = dict(line.split("=", 1) for line in lines if "=" in line and not line.startswith("#"))
    values.update({k: env[k] for k in SETTINGS if env.get(k)})
    missing = [k for k in SETTINGS if not values.get(k)]
    if missing:
        raise BackupError("not configured: set %s in the environment or in %s" % (", ".join(missing), config_file))
    return [values[k] for k in SETTINGS]


def keychain_token(service):
    done = subprocess.run(["security", "find-generic-password", "-s", service, "-w"], capture_output=True, text=True)
    if done.returncode != 0 or not done.stdout.strip():
        raise BackupError("no access token in the Keychain item %s" % service)
    return done.stdout.strip()


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def archive_tree(archive):
    """{path: (kind, permissions, content)} of the archive on disk. Anything unreadable or secret is an error."""
    def stop(error):
        raise error

    paths = [Path(d) / n for d, dirs, files in os.walk(archive, onerror=stop) for n in dirs + files]
    tree = {}
    for path in [archive] + paths:
        name = "" if path == archive else path.relative_to(archive).as_posix()
        if PRIVATE_NAME.fullmatch(path.name):
            raise BackupError("a personal dictionary or key file: %s" % name)
        mode, data = path.lstat().st_mode & 0o777, b""
        if path.is_symlink():
            tree[name] = ("link", 0, os.readlink(path))
        elif path.is_dir():
            tree[name] = ("dir", mode, "")
        else:
            data = path.read_bytes()
            tree[name] = ("file", mode, hashlib.sha256(data).hexdigest())
        if name == EXPORT_LOG:
            del tree[name]
        elif SECRET.search(b"\n".join([os.fsencode(name or archive.name), os.fsencode(tree[name][2]), data])):
            raise BackupError("possible token or key in %s" % (name or archive.name))
    return tree


def package_tree(package):
    """The same for a package. Every member must be under one root folder; the name of the root is free."""
    tree, roots = {}, set()
    with tarfile.open(package) as tar:
        for member in tar:
            root, _, name = member.name.partition("/")
            roots.add(root)
            if name in tree or len(roots) > 1:
                raise BackupError("the package has a repeated name or a second root folder")
            if member.issym():
                tree[name] = ("link", 0, member.linkname)
            elif member.isdir():
                tree[name] = ("dir", member.mode & 0o777, "")
            else:
                tree[name] = ("file", member.mode & 0o777, hashlib.sha256(tar.extractfile(member).read()).hexdigest())
    return tree


def check_same(package, archive):
    """The one check: unpacked, the package is the archive on disk."""
    ours, theirs = archive_tree(archive), package_tree(package)
    if ours != theirs:
        names = sorted(n or "(root)" for n in set(ours) | set(theirs) if ours.get(n) != theirs.get(n))
        raise BackupError("the package and the archive are different: %s" % ", ".join(names[:5]))


def pack(archive, package):
    log = "%s/%s" % (archive.name, EXPORT_LOG)
    with tarfile.open(package, "w:gz", compresslevel=6) as tar:
        tar.add(archive, arcname=archive.name, filter=lambda member: None if member.name == log else member)


def describe(archive, remote=None, package=None):
    """Everything the record says. All of it can be computed again from the archive and the package."""
    info = plistlib.loads((archive / "Info.plist").read_bytes())["ApplicationProperties"]
    app = plistlib.loads((archive / "Products" / info["ApplicationPath"] / "Info.plist").read_bytes())
    facts = {"version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
             "source_commit": app.get("TaipoGitCommit", "")}
    if not all(re.fullmatch(r"[0-9.]+", facts[k]) for k in ("version", "build")):
        raise BackupError("unexpected version or build in Info.plist")
    if package:
        files = sum(kind == "file" for kind, _, _ in package_tree(package).values())
        facts.update(path=remote, sha256=sha256(package), size=package.stat().st_size, files=files)
    return facts


def check_record(text, facts, where):
    record = json.loads(text)
    wrong = [k for k in facts if record.get(k) != facts[k]]
    if wrong:
        raise BackupError("%s has other values for: %s" % (where, ", ".join(wrong)))


def write_record(record, facts):
    """Create the local record. Never replace a file or follow a link."""
    record.parent.mkdir(parents=True, exist_ok=True)
    if record.exists() and not record.is_symlink():
        return check_record(record.read_text(), facts, record)
    with open(record, "x") as file:
        file.write(json.dumps(facts, indent=2, sort_keys=True) + "\n")


def look(api, repo, revision=None):
    """The revision and {name: (SHA-256 of a large file, size)}, only for a private repository."""
    info = api.repo_info(repo, revision=revision, files_metadata=True)
    if info.private is not True:
        raise BackupError("the backup repository is not private")
    return info.sha, {f.rfilename: (f.lfs.sha256 if f.lfs else None, f.size) for f in info.siblings}


def backup(archive, record_dir, api, repo, folder):
    from huggingface_hub import CommitOperationAdd
    name = "Taipo-%(version)s-%(build)s.xcarchive.tar.gz" % describe(archive)
    remote, remote_record = "testflight-archives/" + name, "testflight-archives/" + name + ".json"
    record = ROOT / record_dir / (name + ".json")
    revision, files = look(api, repo)
    there = [n for n in (remote, remote_record) if n in files]
    if len(there) == 1:
        raise BackupError("the repository has only %s; check it by hand" % there[0])
    if there:
        package, text = [Path(api.hf_hub_download(repo, n, revision=revision, local_dir=str(folder))) for n in there]
        check_same(package, archive)
        facts = describe(archive, remote, package)
        check_record(text.read_text(), facts, remote_record)
        print("==> [Backup] already there and equal to the archive: %s" % remote)
    else:
        if os.path.lexists(record):
            raise BackupError("%s says there is a backup, but the repository has none; check it by hand" % record)
        package = folder / name
        pack(archive, package)
        check_same(package, archive)
        facts = describe(archive, remote, package)
        look(api, repo)  # still private? Any new commit since the first look makes create_commit fail.
        print("==> [Backup] uploading %s (%d bytes)..." % (remote, facts["size"]), flush=True)
        commit = api.create_commit(
            repo, [CommitOperationAdd(remote, str(package)),
                   CommitOperationAdd(remote_record, json.dumps(facts, sort_keys=True).encode())],
            commit_message="Back up iOS %(version)s (%(build)s) from %(source_commit)s" % facts, parent_commit=revision)
        files = look(api, repo, commit.oid)[1]
        if files.get(remote) != (facts["sha256"], facts["size"]) or remote_record not in files:
            raise BackupError("commit %s does not hold the package with the right SHA-256 and size" % commit.oid)
        print("==> [Backup] remote check complete (SHA-256 and size): %s (commit %s)" % (remote, commit.oid))
    write_record(record, facts)
    print("    Record (commit this file): %s" % record)


def main(argv, env=os.environ, config_file=CONFIG_FILE):
    try:
        if len(argv) != 1:
            raise BackupError("usage: backup-archive.py PATH.xcarchive | --check-settings | --check-names")
        repo, service, record_dir = load_settings(env, config_file)
        if argv[0] == "--check-names":
            return 0
        token = keychain_token(service)
        from huggingface_hub import HfApi
        if argv[0] == "--check-settings":
            look(HfApi(token=token), repo)
        else:
            with tempfile.TemporaryDirectory(prefix="taipo-backup-") as folder:
                backup(Path(argv[0]).resolve(), record_dir, HfApi(token=token), repo, Path(folder))
        return 0
    except Exception as error:  # every failure must be visible, without a secret
        text = str(error) if isinstance(error, BackupError) else "%s: %s" % (type(error).__name__, error)
        print("BACKUP FAILED: " + SECRET.sub(b"<removed>", os.fsencode(text)).decode(errors="replace"), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
