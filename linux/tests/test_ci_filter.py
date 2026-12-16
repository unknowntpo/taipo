"""scripts/ci-needs-swift.sh, the CI step that may skip the Swift suite (audit 7817da1 P1-8)."""
import os
import shutil
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "ci-needs-swift.sh"

pytestmark = pytest.mark.skipif(not shutil.which("git") or not SCRIPT.is_file(),
                                reason="needs git and the repository's scripts/ (not in a linux/-only copy)")


def git(repo, *a):
    return subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True).stdout


@pytest.fixture
def repo(tmp_path):
    r = tmp_path / "r"
    r.mkdir()
    git(r, "init", "-q")
    git(r, "config", "user.email", "t@example.invalid")
    git(r, "config", "user.name", "t")
    (r / "Sources").mkdir()
    (r / "Sources" / "A.swift").write_text("let a = 1\n")
    (r / "linux").mkdir()
    (r / "linux" / "keep.txt").write_text("x\n")
    git(r, "add", "-A")
    git(r, "commit", "-qm", "base")
    return r


def run(repo, rng):
    p = subprocess.run(["sh", str(SCRIPT), rng], cwd=repo, capture_output=True, text=True, timeout=120)
    assert p.returncode == 0, p.stderr
    return p.stdout.strip()


def commit(repo, msg="c"):
    git(repo, "add", "-A")
    git(repo, "commit", "-qm", msg)


def test_one_swift_file_among_20000_linux_paths_needs_swift(repo):
    d = repo / "linux" / "many"
    d.mkdir()
    for i in range(20000):
        (d / f"f{i:05d}.txt").write_text("")
    (repo / "Sources" / "X.swift").write_text("let x = 1\n")
    commit(repo)
    assert run(repo, "HEAD~1...HEAD") == "needs_swift=true"


def test_linux_only_change_skips_swift(repo):
    (repo / "linux" / "keep.txt").write_text("y\n")
    commit(repo)
    assert run(repo, "HEAD~1...HEAD") == "needs_swift=false"


def test_rename_out_of_swift_sources_needs_swift(repo):
    git(repo, "mv", "Sources/A.swift", "linux/A.swift")
    commit(repo)
    assert run(repo, "HEAD~1...HEAD") == "needs_swift=true"


def test_git_error_or_no_range_needs_swift(repo):
    assert run(repo, "no-such-ref...HEAD") == "needs_swift=true"
    assert run(repo, "") == "needs_swift=true"
    assert run(repo, "HEAD...HEAD") == "needs_swift=true"  # empty list
