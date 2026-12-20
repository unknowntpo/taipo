#!/usr/bin/env python3
"""Spec 019 G55: every rule of the public boundary passes on a good fixture and fails when it is broken on purpose.

Run: python3 -I scripts/test_public_rules.py   (or with test names)
Fixtures are made-up repositories on disk; nothing here reads the network. The table in
docs/process/public-boundary.md names the tests of each rule, and scripts/mutate_public_rules.py proves that they work.
"""
import concurrent.futures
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
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
SYNC = os.path.join(HERE, "public-sync.sh")
LIST = """# made-up list
# PRV-01 made-up private data
private/
# PRV-02 sync settings
.public-exclude
.github/workflows/public-sync.yml
docs/
AGENTS.md
# PUB-01 made-up public files
!README.md
!Sources/
!scripts/
"""
FILES = {".public-exclude": LIST, "README.md": "hello\n", "Sources/a.swift": "let a = 1\n", "docs/plan.md": "plan\n",
         "private/asr-eval/sentences.tsv": "f1\t企鵝在圖書館借了三本沒有封面的食譜\n",
         "private/leak-patterns.txt": "someone@example.com\n", "private/leak-phrases.txt": "Quorvex Lattice Set\n"}
NOREPLY = "10594519+unknowntpo@users.noreply.github.com"
ENV = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "PUBLIC_", "GITHUB_"))}
ENV.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="Eric Chang", GIT_AUTHOR_EMAIL=NOREPLY,
           GIT_COMMITTER_NAME="Eric Chang", GIT_COMMITTER_EMAIL=NOREPLY, TAIPO_PYTHON=sys.executable)


def load():
    spec = importlib.util.spec_from_file_location("public_rules", os.path.join(HERE, "public_rules.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


R = load()


def git(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], env=ENV, check=True, capture_output=True, text=True).stdout.strip()


def write(repo, files):
    for path, text in files.items():
        path = os.path.join(repo, path)
        if text is None:
            os.remove(path)
            continue
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)


def commit(repo, files, message="change"):
    write(repo, files)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "--allow-empty", "-m", message)
    return git(repo, "rev-parse", "HEAD")


def table(rows=None):
    """A rule table that agrees with CHECKS, with test_file() and with the required private entries."""
    lines = [R.REQUIRED_LINE + "、".join(f"`{p}`" for p in R.public_list.REQUIRED_PRIVATE), "",
             "| ID | Rule | Reason | Check | Tests |", "| --- | --- | --- | --- | --- |"]
    for rule, check in R.CHECKS.items():
        lines.append(f"| {rule} | made up | made up | `{check.__name__}` | `test_{rule}_fixture` |")
    return "\n".join(lines) + "\n"


def test_file():
    return "class T:\n" + "".join(f"    def test_{rule}_fixture(self):\n        pass\n" for rule in R.CHECKS)


class Case(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        """private main (2 commits) and a public repository: one ported commit, then one sync commit."""
        cls.base = tempfile.mkdtemp(prefix="taipo-rules-")
        cls.addClassCleanup(shutil.rmtree, cls.base, ignore_errors=True)
        priv, pub = os.path.join(cls.base, "priv"), os.path.join(cls.base, "pub")
        for repo in (priv, pub):
            git(cls.base, "init", "-q", "-b", "main", repo)
        first = commit(pub, {"README.md": "hello\n"}, "Initial public release")
        commit(priv, {**FILES, R.TABLE: table(), R.TESTS: test_file()},
               f"Port the public release\n\nPorted-From: unknowntpo/taipo@{first}")
        cls.publish(priv, pub)
        git(priv, "switch", "-q", "--orphan", "public-approvals")
        commit(priv, {}, "Approval records")
        git(priv, "switch", "-q", "main")

    @staticmethod
    def record(priv, source, text=None, **fields):
        """Adds (or changes) the approval record of a source commit; text=False deletes it."""
        sha, back = git(priv, "rev-parse", source), git(priv, "branch", "--show-current")
        record = {"commit": sha, "item": "7", "approved_by": "somebody", "approved_on": "2026-12-19", "reason": "x", **fields}
        git(priv, "switch", "-q", "public-approvals")
        commit(priv, {f"test-branch/{sha}.json": None if text is False else text or json.dumps(record)})
        git(priv, "switch", "-q", back)
        return sha

    @staticmethod
    def publish(priv, pub, source="HEAD", extra=None):
        """A sync commit on the public branch that is checked out; `extra` changes its files."""
        source = git(priv, "rev-parse", source)
        for path in git(pub, "ls-files").splitlines():
            os.remove(os.path.join(pub, path))
        for path in git(priv, "ls-tree", "-r", "--name-only", source).splitlines():
            if not path.startswith(("private/", "docs/", "AGENTS.md", ".public-exclude", ".github/")):
                write(pub, {path: git(priv, "show", f"{source}:{path}") + "\n"})
        return commit(pub, extra or {}, f"Sync from private main\n\nSynced-From: {source}")

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="taipo-rules-")
        self.addCleanup(shutil.rmtree, self.dir, ignore_errors=True)
        self.priv, self.pub = os.path.join(self.dir, "priv"), os.path.join(self.dir, "pub")
        shutil.copytree(os.path.join(self.base, "priv"), self.priv)
        shutil.copytree(os.path.join(self.base, "pub"), self.pub)

    def run_rules(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = R.main([*args, "--repo", self.priv])
        return code, out.getvalue()

    def check(self, *args):
        return self.run_rules("check", *args)

    def audit(self, *args, private=None, public=None):
        return self.run_rules("audit", "--private", private or self.priv, "--public", public or self.pub, *args)

    def fails(self, result, rule, finding):
        """Exactly `rule` fails, with `finding`, and the exit code says so."""
        code, out = result
        self.assertEqual(re.findall(r"^(PB\d+) FAIL", out, re.M), [rule], out)
        self.assertIn(finding, out)
        self.assertEqual(code, 1, out)

    def index(self, repo, entries, message="change"):
        """A commit with `entries` {path: (mode, text)} added in the index only: any name works on any file system."""
        for path, (mode, text) in entries.items():
            blob = subprocess.run(["git", "-C", repo, "hash-object", "-w", "--stdin"], env=ENV, check=True, input=text,
                                  capture_output=True, text=True).stdout.strip()
            # On a Mac, git would change a decomposed name on its command line to the composed form.
            git(repo, "-c", "core.ignorecase=false", "-c", "core.precomposeunicode=false", "update-index", "--add", "--cacheinfo", f"{mode},{blob},{path}")
        git(repo, "commit", "-q", "-m", message)
        return git(repo, "rev-parse", "HEAD")

    def sync(self, *args, env=None, dry_run=True, source="main"):
        """public-sync.sh in test mode; give --public for the steps that read the public repository."""
        return subprocess.run(["bash", SYNC, "--repo", self.priv, "--source", source, "--main-ref", "refs/heads/main",
                               *(["--dry-run"] if dry_run else []), *args],
                              env={**ENV, "PUBLIC_SYNC_TEST_MODE": "1", **(env or {})},
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

    def relist(self, old, new):
        self.assertIn(old, LIST)
        write(self.priv, {".public-exclude": LIST.replace(old, new, 1)})


class RuleTests(Case):
    def test_control_good_repositories_pass_every_rule(self):
        for (code, out), rules in ((self.check(), R.CHECKOUT_RULES), (self.check("--tree", "HEAD"), R.TREE_RULES),
                                   (self.audit(), list(R.CHECKS))):
            self.assertEqual(code, 0, out)
            self.assertEqual(re.findall(r"^(PB\d+) PASS$", out, re.M), rules, out)

    # PB1: the list itself
    def test_PB1_each_entry_needs_a_rule_and_a_reason(self):
        for old, new, finding in (
                ("# PRV-01 made-up private data\n", "", "line 2: no rule ID above this entry"),
                ("# PUB-01 made-up public files", "# PUB-01", "PUB-01 has no reason"),
                ("# PRV-02 sync", "# PRV-01 sync", "PRV-01 is used twice"),
                ("# PRV-02 sync", "# PRV02 sync", "line 4: a comment below the first rule must be a rule header"),
                ("docs/\n", "docs/\n!LICENSE\n", "PRV-02 and this entry are not of the same class"),
                ("!Sources/\n", "!Sources/\nprivate2/\n", "PUB-01 and this entry are not of the same class")):
            with self.subTest(finding=finding):
                self.relist(old, new)
                self.fails(self.check(), "PB1", finding)

    def test_PB1_an_entry_is_a_literal_path(self):
        for good in ("a b", "a.b/", "é/", "#x", "a-b", "a>b"):
            self.relist("!Sources/\n", f"!Sources/\n!{good}\n")
            self.assertEqual(self.check()[0], 0, good)
        for bad in ("a*", "a?", "a[b]", "a/**", "**/", "!new", "", "a!b", "a\\b", "/a", "//", "a//b", "./a", "a/..", "../a", ".",
                    " a", "a ", "a/ b", "a\tb", "a\u00a0b", "a\u200bb", "a\r", "a -> ", " -> b", "a/ -> b", "a -> b -> c"):
            for old, new in (("!Sources/\n", f"!Sources/\n!{bad}\n"), ("docs/\n", f"docs/\n{bad}\n")):
                if new in ("docs/\n\n", "docs/\n!new\n"):
                    continue  # an empty line and a public entry, both well formed
                with self.subTest(line=new):
                    self.relist(old, new)
                    self.fails(self.check(), "PB1", "not a literal path")

    def test_PB1_the_required_private_entries_stay(self):
        for entry in ("private/", ".public-exclude", ".github/workflows/public-sync.yml", "docs/", "AGENTS.md"):
            with self.subTest(entry=entry):
                self.relist(f"\n{entry}\n", "\n")
                code, out = self.check()
                self.assertIn(f"PB1 FAIL (1)\n  the private entry {entry} is missing", out)
                self.assertEqual(code, 1)
                self.relist("!Sources/\n", f"!Sources/\n!{entry}\n")  # public as well: not possible either
                self.assertEqual(self.check()[0], 1)

    def test_PB1_a_given_list_replaces_the_one_of_the_repository(self):
        given = os.path.join(self.dir, "list")
        with open(given, "w", encoding="utf-8") as f:
            f.write(LIST + "!new*\n")
        self.assertEqual(self.check()[0], 0)
        for args in ([], ["--tree", "HEAD"]):
            self.fails(self.check("--rules", given, *args), "PB1", "not a literal path")
        self.fails(self.audit("--rules", given), "PB1", "not a literal path")
        r = self.sync("--exclude-file", given)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("PB1 FAIL (1)", r.stdout)

    INPUTS = (".public-exclude", "private/asr-eval/sentences.tsv", "private/leak-patterns.txt", "private/leak-phrases.txt")

    def test_PB1_the_private_inputs_are_regular_files(self):
        """A symlink is read as the text of its target, so a comparison list would silently match nothing."""
        leaks = ("", FILES[self.INPUTS[1]].split("\t")[1], FILES[self.INPUTS[2]], FILES[self.INPUTS[3]])
        for path, leak in zip(self.INPUTS, leaks):
            with self.subTest(path=path):
                self.setUp()
                real = os.path.join(self.priv, path)
                os.rename(real, real + ".real")
                os.symlink(os.path.basename(real) + ".real", real)
                commit(self.priv, {"Sources/demo": leak})
                for code, out in (self.check(), self.audit()):
                    self.assertEqual(code, 1, out)
                    self.assertRegex(out, "PB1 FAIL")
                    self.assertIn(f"{path}: not a regular file", out)
                r = self.sync("--public", self.pub)
                self.assertNotEqual(r.returncode, 0, r.stdout)
                self.assertIn("PB1 FAIL", r.stdout)

    def test_PB1_the_target_of_a_listed_link_is_a_public_path(self):
        for target in ("../README.md", "a.swift", "../Sources", "sub/../a.swift"):  # controls
            self.relist("!Sources/\n", f"!Sources/\n!Sources/ref -> {target}\n")
            self.assertEqual(self.check()[0], 0, target)
        for target in ("../docs/plan.md", "../docs", "../Docs/plan.md", "x/../../docs/plan.md", "../../other", "..", "/etc/hosts",
                       "../plans/idea.md"):
            with self.subTest(target=target):
                self.setUp()
                self.relist("!Sources/\n", f"!Sources/\n!Sources/ref -> {target}\n")
                os.symlink(target, os.path.join(self.priv, "Sources/ref"))
                commit(self.priv, {})
                self.fails(self.check(), "PB1", "line 12: the target of this link is not a public path")
                self.fails(self.audit(), "PB1", "line 12: the target of this link is not a public path")
                r = self.sync("--public", self.pub)
                self.assertNotEqual(r.returncode, 0, r.stdout)
                self.assertIn("PB1 FAIL (1)", r.stdout)

    def test_PB1_a_released_file_needs_its_blob_and_a_reason(self):
        blob = "0123456789" * 4
        self.relist("!Sources/\n", f"!Sources/\n!Sources/plan.md = {blob} the owner published it\n")
        self.assertEqual(self.check()[0], 0)
        for bad in (f"!Sources/plan.md = {blob}", f"!Sources/plan.md = {blob} ", f"!Sources/plan.md = {blob[:7]} reason",
                    "!Sources/plan.md = reason", f"!Sources/ = {blob} reason"):
            with self.subTest(line=bad):
                self.relist("!Sources/\n", f"!Sources/\n{bad}\n")
                self.fails(self.check(), "PB1", "line 12: not a literal path")
        self.relist("!Sources/\n", f"!Sources/\n!Sources/a = {blob} one\n!Sources/a = {blob} two\n")
        self.fails(self.check(), "PB1", "line 13: a second line for the same file")

    def test_PB1_the_sync_stops_at_a_problem_of_the_list(self):
        self.relist("!Sources/\n", "!Sources/\n!new*\n")
        commit(self.priv, {})
        r = self.sync()
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("PB1 FAIL (1)", r.stdout)

    # PB2: every path is classified
    def test_PB2_an_unclassified_path_fails(self):
        write(self.priv, {"plans/idea.md": "new\n"})  # not even added to git
        self.fails(self.check(), "PB2", "no rule: plans/idea.md")
        write(self.priv, {"plans/more.md": "new\n"})
        self.fails(self.check(), "PB2", "PB2 FAIL (2)")
        commit(self.priv, {})
        self.fails(self.check("--tree", "HEAD"), "PB2", "no rule: plans/idea.md")
        self.fails(self.audit(), "PB2", "no rule: plans/idea.md")

    def test_PB2_another_spelling_of_a_listed_path_is_not_classified(self):
        for path in ("sources/b.swift", "Docs/b.md", "readme.md", "README.md/x", "Sources2/b", "Sources"):
            with self.subTest(path=path):
                tree = {"Sources/a.swift": "x\n", path: "x\n"} if path != "Sources" else {path: "x\n"}
                paths = R.public_list.parse(LIST)
                self.assertIsNone(paths.rule(path, True) or paths.rule(path, False))
                with mock.patch.object(R, "tree_entries", lambda repo, commit: {p: "100644 blob 0" for p in tree}):
                    self.fails(self.check("--tree", "HEAD"), "PB2", f"no rule: {path}")

    def test_PB2_the_sync_checks_the_source_commit(self):
        good = git(self.priv, "rev-parse", "HEAD")
        bad = commit(self.priv, {"plans/idea.md": "new\n"})
        self.assertEqual(self.sync(source=good).returncode, 0)
        commit(self.priv, {"plans/idea.md": None})
        r = self.sync(source=bad)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("PB2 FAIL (1)", r.stdout)

    def test_PB2_the_gate_checks_every_path_of_the_tree_again(self):
        def gate(tree):
            lists = [os.path.join(self.priv, p) for p in (".public-exclude", "private/asr-eval/sentences.tsv",
                                                          "private/leak-patterns.txt", "private/leak-phrases.txt")]
            return subprocess.run([sys.executable, "-I", os.path.join(HERE, "public_leak_gate.py"), "--git-dir",
                                   os.path.join(self.priv, ".git"), "--git-tree", tree, "--exclude", lists[0], "--corpus",
                                   lists[1], "--patterns", lists[2], "--phrases", lists[3]], capture_output=True, text=True)
        r = gate(git(self.priv, "rev-parse", "HEAD:Sources"))  # a tree of files that no entry names as public
        self.assertEqual((r.returncode, len(re.findall(r":0 excluded-path$", r.stdout, re.M))), (1, 1), r.stderr)
        git(self.priv, "rm", "-rq", "--cached", "private", "docs", ".public-exclude")
        r = gate(git(self.priv, "write-tree"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_PB2_no_failing_git_call_lets_a_sync_through(self):
        """One sync per git call of a sync, in which that call fails. Nothing may be pushed."""
        commit(self.priv, {"Sources/b.swift": "let b = 2\n"})
        fake = os.path.join(self.dir, "bin")
        os.mkdir(fake)
        with open(os.path.join(fake, "git"), "w", encoding="utf-8") as f:
            f.write('#!/bin/sh\necho "$*" >> "$CALLS"\n'
                    'if [ "$(wc -l < "$CALLS")" -eq "$FAIL_AT" ]; then exit 128; fi\nexec ' + shutil.which("git") + ' "$@"\n')
        os.chmod(os.path.join(fake, "git"), 0o755)

        def run(n):
            public, calls = os.path.join(self.dir, f"public-{n}"), os.path.join(self.dir, f"calls-{n}")
            git(self.dir, "clone", "-q", "--bare", self.pub, public)
            before = git(public, "rev-parse", "main")
            r = self.sync("--public", public, dry_run=False,
                          env={"PATH": fake + os.pathsep + ENV["PATH"], "CALLS": calls, "FAIL_AT": str(n)})
            with open(calls, encoding="utf-8") as f:
                return n, r, f.read().splitlines(), git(public, "rev-parse", "main") != before
        _, r, calls, pushed = run(0)  # control: no call fails
        self.assertTrue(r.returncode == 0 and pushed, r.stdout)
        self.assertGreater(len(calls), 20)
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            for n, r, seen, pushed in pool.map(run, range(1, len(calls) + 1)):
                with self.subTest(call=calls[n - 1]):
                    self.assertFalse(pushed, r.stdout)
                    self.assertNotEqual(r.returncode, 0, r.stdout)

    def test_PB2_the_sync_stops_at_an_unclassified_path_and_does_not_print_it(self):
        good = self.sync()
        self.assertEqual(good.returncode, 0, good.stdout)
        commit(self.priv, {"plans/idea.md": "new\n"})
        bad = self.sync()
        self.assertNotEqual(bad.returncode, 0, bad.stdout)
        self.assertIn("PB2 FAIL (1)", bad.stdout)
        self.assertNotIn("idea", bad.stdout)

    def test_PB2_an_unreadable_list_or_tree_fails(self):
        self.assertEqual(self.check("--tree", "no-such-tree")[0], 1)
        write(self.priv, {".public-exclude": None})
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertEqual(out.count("FAIL (1)\n  cannot read: .public-exclude"), 5, out)  # all but PB8

    def test_PB2_a_private_main_without_files_fails(self):
        rules = os.path.join(self.dir, "list")
        shutil.copy(os.path.join(self.priv, ".public-exclude"), rules)
        commit(self.priv, {p: None for p in git(self.priv, "ls-files").splitlines()})
        code, out = self.audit("--rules", rules)
        self.assertEqual(code, 1)
        self.assertIn("PB2 FAIL (1)\n  cannot read: the private repository has no files", out)

    # PB3: one class only
    def test_PB3_entries_that_contain_each_other_fail(self):
        for old, new, finding in (
                ("docs/\n", "docs/\nSources/secret.swift\n", "PRV-02 and PUB-01: Sources/secret.swift and Sources/"),
                ("docs/\n", "docs/\nSources/secret\n", "Sources/secret and Sources/"),
                ("docs/\n", "docs/\nsources/NOTE\n", "sources/NOTE and Sources/"),
                ("docs/\n", "docs/\nReadMe.md\n", "ReadMe.md and README.md"),
                ("!Sources/\n", "!Sources/\n!docs/plan.md\n", "docs/ and docs/plan.md"),
                ("!Sources/\n", "!Sources/\n!Sources/\n", "PUB-01 and PUB-01: Sources/ and Sources/"),
                ("!Sources/\n", "!Sources/\n!Sources\n", "Sources/ and Sources"),
                ("!Sources/\n", "!Sources/\n!caf\u00e9/\n!cafe\u0301/x\n", "caf\u00e9/ and cafe\u0301/x"),
                ("!Sources/\n", "!Sources/\n!Stra\u00dfe/\n!strasse/x\n", "Stra\u00dfe/ and strasse/x")):
            with self.subTest(finding=finding):
                self.relist(old, new)
                self.fails(self.check(), "PB3", finding)
        self.relist("!Sources/\n", "!Sources/\n!Sources2/\n!docs.md\n")  # control: only the start is the same
        self.assertEqual(self.check()[0], 0)

    def test_PB3_public_names_that_a_mac_cannot_tell_apart_fail(self):
        for path, finding in (("Sources/A.swift", "same name: Sources/A.swift and Sources/a.swift"),
                              ("Sources/CAFE\u0301", "same name: Sources/CAFE\u0301 and Sources/caf\u00e9"),
                              ("Sources/Sub/y", "same name: Sources/Sub and Sources/sub"),
                              ("Sources/A.swift/x", "same name: Sources/A.swift and Sources/a.swift")):
            with self.subTest(path=path):
                self.setUp()
                self.index(self.priv, {"Sources/caf\u00e9": ("100644", "x\n"), "Sources/sub/x": ("100644", "x\n")})
                self.assertEqual(self.check("--tree", "HEAD")[0], 0)
                self.index(self.priv, {path: ("100644", "x\n")})
                self.fails(self.check("--tree", "HEAD"), "PB3", finding)
                r = self.sync()
                self.assertNotEqual(r.returncode, 0, r.stdout)
                self.assertIn("PB3 FAIL (1)", r.stdout)

    # PB4: no private path on a public branch
    def test_PB4_a_private_path_on_public_main_fails(self):
        self.publish(self.priv, self.pub, extra={"docs/plan.md": "plan\n"})
        code, out = self.audit()
        self.assertEqual(code, 1)
        self.assertIn("PB4 FAIL (1)\n  PRV-02: docs/plan.md (public branches: main)", out)

    def test_PB4_a_private_path_on_another_public_branch_fails(self):
        git(self.pub, "switch", "-q", "-c", "old-work")
        commit(self.pub, {"docs/plan.md": "plan\n"})
        git(self.pub, "switch", "-q", "main")
        self.fails(self.audit(), "PB4", "PRV-02: docs/plan.md (public branches: old-work)")
        git(self.pub, "branch", "-q", "-m", "old-work", "ci/ios-test")
        code, out = self.audit()
        self.assertEqual((code, re.findall(r"^(PB\d+) FAIL", out, re.M)), (1, ["PB4", "PB11"]), out)  # PB11: no record
        self.assertIn("PRV-02: docs/plan.md (public branches: ci/ios-test)", out)

    def test_PB4_an_unreadable_public_repository_fails(self):
        code, out = self.audit(public=os.path.join(self.dir, "missing"))
        self.assertEqual(code, 1)
        self.assertEqual(re.findall(r"^(PB\d+) FAIL \(1\)\n  cannot read: git ls-remote", out, re.M), ["PB4", "PB5", "PB6", "PB7", "PB9", "PB10", "PB11"], out)

    def test_PB4_a_public_repository_without_main_fails(self):
        git(self.pub, "switch", "-q", "--detach")
        git(self.pub, "branch", "-q", "-D", "main")
        code, out = self.audit()
        self.assertEqual(code, 1)
        self.assertIn("PB4 FAIL (1)\n  cannot read: the public repository has no branch main", out)

    def during_fetch(self, *changes):
        """Runs the audit; before the nth fetch of the public branches, changes[n] happens on the public repository."""
        real, left = R.git, list(changes)

        def wrapped(repo, *args):
            if args[0] == "fetch" and args[-1].endswith("refs/public/*") and left:
                left.pop(0)()
            return real(repo, *args)
        with mock.patch.object(R, "git", wrapped):
            return self.audit()

    def test_PB4_a_branch_that_moves_during_the_audit_is_not_missed(self):
        def add(name):
            def change():
                git(self.pub, "switch", "-q", "-C", name)
                commit(self.pub, {"docs/plan.md": name + "\n"})
            return change
        git(self.pub, "branch", "gone")
        code, out = self.during_fetch(lambda: git(self.pub, "branch", "-D", "gone"))
        self.assertEqual(code, 0, out)  # read again: the branch is really gone
        self.fails(self.during_fetch(add("new")), "PB4", "PRV-02: docs/plan.md (public branches: new)")
        git(self.pub, "switch", "-q", "main")
        git(self.pub, "branch", "-f", "new", "main")  # the same branch name with another commit
        self.fails(self.during_fetch(add("new")), "PB4", "PRV-02: docs/plan.md (public branches: new)")
        git(self.pub, "switch", "-q", "main")
        git(self.pub, "branch", "-D", "new")
        code, out = self.during_fetch(add("one"), add("two"))
        self.assertEqual(code, 1)
        self.assertIn("PB4 FAIL (1)\n  cannot read: the public branches changed while they were read", out)

    PLAN = "The plan that only the owner may publish, in some words.\n"

    def refused_copy(self, *args):
        r = self.sync("--public", self.pub, *args)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("1 new public file(s) have the exact content of a private file", r.stdout)
        self.assertNotIn("idea", r.stdout)

    def test_PB4_the_sync_stops_at_a_private_file_with_a_public_path(self):
        commit(self.priv, {"docs/idea.md": self.PLAN, "docs/empty": "", "docs/small": "x" * 31})
        self.assertEqual(self.sync("--public", self.pub).returncode, 0)
        git(self.priv, "mv", "docs/idea.md", "Sources/idea.md")  # moved
        commit(self.priv, {"Sources/empty": "", "Sources/small": "x" * 31})
        self.refused_copy()
        commit(self.priv, {"Sources/idea.md": None, "docs/idea.md": "another text now\n"})
        self.assertEqual(self.sync("--public", self.pub).returncode, 0)
        commit(self.priv, {"Sources/Sub/idea.txt": self.PLAN})  # back from an old commit under another name
        self.refused_copy()
        blob = git(self.priv, "rev-parse", "HEAD:Sources/Sub/idea.txt")
        for path, oid, ok in (("Sources/Sub/idea.txt", blob, True), ("Sources/other.txt", blob, False),
                              ("Sources/Sub/idea.txt", "0" * 40, False)):
            with self.subTest(path=path, oid=oid):
                self.relist("!Sources/\n", f"!Sources/\n!{path} = {oid} the owner published it\n")
                commit(self.priv, {})
                self.assertEqual(self.sync("--public", self.pub).returncode, 0) if ok else self.refused_copy()

    def test_PB4_a_private_file_under_an_old_private_path_is_found_too(self):
        """A path that the list does not name any more counts as private; a merge commit counts too."""
        base = git(self.priv, "rev-parse", "HEAD")
        git(self.priv, "switch", "-q", "-c", "side")
        commit(self.priv, {"side.txt": "x\n"})
        git(self.priv, "switch", "-q", "main")
        commit(self.priv, {"Sources/b.swift": "b\n"})
        git(self.priv, "merge", "-q", "--no-commit", "--no-ff", "side")
        write(self.priv, {"notes.md": self.PLAN})
        git(self.priv, "rm", "-qf", "side.txt")
        commit(self.priv, {}, "merge")
        self.assertEqual(len(git(self.priv, "rev-list", "--parents", "-1", "HEAD").split()), 3, base)
        commit(self.priv, {"notes.md": None, "Sources/idea.md": self.PLAN})
        self.refused_copy()

    def test_PB4_a_shallow_private_history_fails(self):
        commit(self.priv, {"Sources/b.swift": "b\n"})
        git(self.dir, "clone", "-q", "--depth", "1", "file://" + self.priv, os.path.join(self.dir, "shallow"))
        self.priv = os.path.join(self.dir, "shallow")
        self.assertNotEqual(self.sync("--public", self.pub).returncode, 0)

    def on_branch(self, files, links=()):
        git(self.pub, "switch", "-q", "-C", "old-work", "main")
        for path, target in links:
            os.symlink(target, os.path.join(self.pub, path))
        commit(self.pub, files)
        git(self.pub, "switch", "-q", "main")

    def test_PB4_a_private_file_on_another_public_branch_fails(self):
        commit(self.priv, {"docs/idea.md": self.PLAN})
        self.on_branch({"Sources/new.md": self.PLAN + "changed\n"})
        self.assertEqual(self.audit()[0], 0)
        self.on_branch({"Sources/new.md": self.PLAN})
        self.fails(self.audit(), "PB4", "Sources/new.md (public branches: old-work): the exact content of a private file")

    def test_PB4_private_text_on_another_public_branch_fails(self):
        sentence = FILES["private/asr-eval/sentences.tsv"].split("\t")[1].strip()
        for rule, line, path, text in (
                ("secret", 2, "Sources/x", "a\n" + "gh" + "p_" + "a" * 36 + "\n"),
                ("private-identity", 1, "Sources/x", "Someone@example.com\n"),
                ("private-identity", 1, "Sources/x", '"someone@" + "example.com"\n'),
                ("private-sentence", 1, "Sources/x", sentence + "\n"),
                ("private-fragment", 1, "Sources/x", sentence[:5] + "\n" + sentence[5:10] + "\n"),
                ("private-phrase", 0, "Sources/quorvex-lattice-set", "x\n"),
                ("private-asset", 0, "Sources/cert.p12", "x\n")):
            with self.subTest(rule=rule, text=text):
                self.on_branch({path: text})
                self.fails(self.audit(), "PB4", f"{path} (public branches: old-work):{line} {rule}")

    def test_PB4_the_audit_needs_the_private_comparison_lists(self):
        for path in self.INPUTS[1:]:
            for text in (None, "# only a comment\n", " \n"):
                with self.subTest(path=path, text=text):
                    self.setUp()
                    commit(self.priv, {path: text})
                    self.fails(self.audit(), "PB4", "cannot read: ")
                    self.assertNotEqual(self.sync().returncode, 0)

    def test_PB4_an_empty_public_main_fails(self):
        public = commit(self.pub, {p: None for p in git(self.pub, "ls-files").splitlines()})
        commit(self.priv, {}, f"Port\n\nPorted-From: unknowntpo/taipo@{public}")
        code, out = self.audit()
        self.assertEqual(code, 1)
        self.assertIn("PB4 FAIL (1)\n  cannot read: public main has no files", out)

    # PB5: every public file is classified
    def test_PB5_an_unclassified_file_on_a_public_branch_fails(self):
        git(self.pub, "switch", "-q", "-c", "old-work")
        commit(self.pub, {"notes.md": "x\n"})
        git(self.pub, "switch", "-q", "main")
        self.fails(self.audit(), "PB5", "no rule: notes.md (public branches: old-work)")

    # PB6: every sync commit is a commit of private main
    def test_PB6_a_sync_from_a_commit_outside_private_main_fails(self):
        git(self.priv, "switch", "-q", "-c", "feature")
        commit(self.priv, {"Sources/b.swift": "let b = 2\n"})
        public = self.publish(self.priv, self.pub)
        self.fails(self.audit(), "PB6", f"{public}: its Synced-From is not a commit of private main")

    def test_PB6_a_sync_commit_with_other_files_fails(self):
        public = self.publish(self.priv, self.pub, extra={"Sources/a.swift": "let a = 2\n"})
        self.fails(self.audit(), "PB6", f"{public}: its files are not the public files of private")

    def test_PB6_the_audit_and_the_sync_refuse_the_same_commits(self):
        source = git(self.priv, "rev-parse", "HEAD")
        title = f"Sync from private main\n\nSynced-From: {source}"
        other = {"GIT_AUTHOR_EMAIL": "other@example.org"}, {"GIT_COMMITTER_EMAIL": "other@example.org"}

        def empty(message, env=None):
            subprocess.run(["git", "-C", self.pub, "commit", "-q", "--allow-empty", "-m", message], env={**ENV, **(env or {})}, check=True)

        def merge():
            git(self.pub, "switch", "-q", "-c", "side", "HEAD~1")
            git(self.pub, "commit", "-q", "--allow-empty", "-m", title)
            git(self.pub, "switch", "-q", "main")
            git(self.pub, "merge", "-q", "-s", "ours", "side", "-m", title)
        for make, problem in (
                (lambda: empty(title, other[0]), "its author is not the sync account"),
                (lambda: empty(title, other[1]), "its committer is not the sync account"),
                (lambda: empty(f"Unrelated\n\nSynced-From: {source}"), "it does not have the title of a sync commit"),
                (lambda: empty(f"Sync from private main\nSynced-From: {source}"), "it does not have the title of a sync commit"),
                (lambda: empty(f"Sync from private main\n\nSynced-From: {source[:7]}"), "its Synced-From is not a commit"),
                (lambda: empty(title + "\nSynced-From: broken"), "its Synced-From is not a commit"),
                (lambda: empty(title + "\nThis line makes the paragraph ordinary text.\nAnd this.\nAnd this."), "its Synced-From is not a commit"),
                (merge, "it does not have one parent"),
                (lambda: self.index(self.pub, {"Sources/a.swift": ("100755", "let a = 1\n")}, title), "its files are not the public files")):
            with self.subTest(problem=problem):
                self.setUp()
                self.assertEqual(self.sync("--public", self.pub).returncode, 0)  # control
                make()
                public = git(self.pub, "rev-parse", "main")
                self.fails(self.audit(), "PB6", f"{public}: {problem}")
                r = self.sync("--public", self.pub)
                self.assertNotEqual(r.returncode, 0, r.stdout)
                self.assertIn("not ported into private main", r.stdout)
                self.assertIn(public, r.stdout)

    def test_PB6_an_old_sync_commit_is_checked_too(self):
        public = self.publish(self.priv, self.pub, extra={"Sources/a.swift": "let a = 2\n"})
        self.publish(self.priv, self.pub)
        self.fails(self.audit(), "PB6", f"{public}: its files are not the public files of private")

    def test_PB6_a_new_sync_commit_needs_a_class_for_every_file(self):
        for stripped in (False, True):  # also when a later list looks like an old one
            with self.subTest(list_without_public_entries=stripped):
                self.setUp()
                files = {".public-exclude": re.sub(r"(?m)^!.*\n", "", LIST)} if stripped else {}
                source = commit(self.priv, {"notes": "x\n", **files})
                public = self.publish(self.priv, self.pub)
                commit(self.priv, {"notes": None, ".public-exclude": LIST})
                self.publish(self.priv, self.pub)
                self.fails(self.audit(), "PB6", f"{public}: private {source} has files without a class")

    def test_PB6_an_old_sync_commit_before_the_public_entries_passes(self):
        old = re.sub(r"(?m)^!.*\n", "", LIST)
        first = git(self.pub, "rev-list", "--max-parents=0", "main")
        git(self.pub, "reset", "-q", "--hard", first)
        git(self.priv, "switch", "-q", "--orphan", "old")
        commit(self.priv, {**FILES, ".public-exclude": old, "notes": "x\n"}, f"Port\n\nPorted-From: unknowntpo/taipo@{first}")
        self.publish(self.priv, self.pub)
        commit(self.priv, {"notes": None, ".public-exclude": LIST, R.TABLE: table(), R.TESTS: test_file()})
        git(self.priv, "branch", "-q", "-M", "main")
        self.assertEqual(self.sync("--public", self.pub).returncode, 0)
        self.publish(self.priv, self.pub)
        code, out = self.audit()
        self.assertEqual(code, 0, out)

    def test_PB6_no_sync_commit_fails(self):
        git(self.pub, "reset", "-q", "--hard", "HEAD~1")
        self.fails(self.audit(), "PB6", "cannot read: public main has no sync commit")

    # PB7: every other public commit was ported
    def test_PB7_a_commit_that_was_not_ported_fails(self):
        public = commit(self.pub, {"README.md": "changed\n"}, "Change on the public repository")
        self.fails(self.audit(), "PB7", f"{public}: no Ported-From in private main names this commit")

    def test_PB7_the_sync_refuses_it_too_until_it_is_ported(self):
        public = commit(self.pub, {"README.md": "changed\n"}, "Change on the public repository")
        r = self.sync("--public", self.pub)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertRegex(r.stdout, f"not ported into private main .*: {public};")
        commit(self.priv, {"README.md": "changed\n"}, f"Port\n\nPorted-From: unknowntpo/taipo@{public}")
        self.assertEqual(self.sync("--public", self.pub).returncode, 0)
        self.assertEqual(self.audit()[0], 0)

    def test_PB7_only_a_trailer_names_a_ported_commit(self):
        public = commit(self.pub, {"README.md": "changed\n"}, "Change on the public repository")
        line = f"Ported-From: unknowntpo/taipo@{public}"
        for message in (f"Pending\n\n{line}\nThis is a pending task.", f"Pending\n\n{line}\n\nNot yet.", f"Pending\n\n{line}0",
                        f"Pending\n\n{line[:-1]}", line):
            with self.subTest(message=message):
                commit(self.priv, {}, message)
                self.fails(self.audit(), "PB7", f"{public}: no Ported-From")
                r = self.sync("--public", self.pub)
                self.assertNotEqual(r.returncode, 0, r.stdout)
                self.assertIn("not ported into private main", r.stdout)

    def test_PB7_a_ported_commit_must_be_on_private_main(self):
        public = commit(self.pub, {"README.md": "changed\n"}, "Change on the public repository")
        git(self.priv, "switch", "-q", "-c", "feature")
        commit(self.priv, {}, f"Port\n\nPorted-From: unknowntpo/taipo@{public}")
        self.fails(self.audit(), "PB7", f"{public}: no Ported-From")

    # PB9: no symlink that the list does not name with its target
    def allow_link(self, line="!Sources/ok -> ../README.md"):
        self.relist("!Sources/\n", f"!Sources/\n{line}\n")

    def test_PB9_only_a_link_with_the_listed_target_passes(self):
        self.allow_link()
        link = os.path.join(self.priv, "Sources/ok")
        os.symlink("../README.md", link)
        self.assertEqual(self.check()[0], 0)
        for path, target in (("Sources/ok", "../README.md/"), ("Sources/ok", ".././README.md"), ("Sources/ok", "../readme.md"),
                             ("Sources/ok", "../README.md\n"), ("Sources/ok", "../docs/plan.md"), ("Sources/ok2", "../README.md"),
                             ("Sources/root", ".."), ("Sources/link", "root/docs/plan.md"), ("Sources/link", "../docs/plan\nx"),
                             ("Sources/link", "a.swift"), ("Sources/link", "/etc/hosts")):
            with self.subTest(path=path, target=target):
                os.remove(link)
                link = os.path.join(self.priv, path)
                os.symlink(target, link)
                self.fails(self.check(), "PB9", f"{path}: a symlink that the list does not allow with this target")

    def test_PB9_a_link_on_another_public_branch_fails(self):
        git(self.pub, "switch", "-q", "-c", "old-work")
        os.symlink("a.swift", os.path.join(self.pub, "Sources/link"))
        commit(self.pub, {})
        git(self.pub, "switch", "-q", "main")
        self.fails(self.audit(), "PB9", "Sources/link (public branches: old-work): a symlink that the list does not allow")

    def test_PB9_the_sync_stops_at_the_link(self):
        self.allow_link()
        os.symlink("../README.md", os.path.join(self.priv, "Sources/ok"))
        commit(self.priv, {})
        good = self.sync()
        self.assertEqual(good.returncode, 0, good.stdout)
        os.symlink("root/docs/plan.md", os.path.join(self.priv, "Sources/link"))
        commit(self.priv, {})
        r = self.sync()
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertEqual(len(re.findall(r"redacted-\w+:0 symlink", r.stdout)), 1, r.stdout)
        self.assertNotIn("plan", r.stdout)

    # PB10: no binary data that passes for text
    BINARY = ("\u0100\u0141" * 64).encode("utf-16-le")  # 256 bytes with NULs that are valid UTF-16 letters

    def add_binary(self, repo, path="Sources/weights.txt", data=None):
        os.makedirs(os.path.dirname(os.path.join(repo, path)), exist_ok=True)
        with open(os.path.join(repo, path), "wb") as f:
            f.write(data or self.BINARY)

    def test_PB10_binary_data_that_decodes_as_utf16_fails(self):
        self.assertEqual((len(self.BINARY), b"\0" in self.BINARY), (256, True))
        self.add_binary(self.priv, "Sources/big5.txt", "長頸鹿在公園跳舞\n".encode("cp950"))  # controls
        self.add_binary(self.priv, "Sources/TaipoCore/Resources/zh.tlex", b"TLEX" + bytes(64))
        self.assertEqual(self.check()[0], 0)
        for data in (self.BINARY, b"\xff\xfe" + self.BINARY, self.BINARY[:16], b"\0"):  # a small file counts too
            self.add_binary(self.priv, data=data)
            self.fails(self.check(), "PB10", "Sources/weights.txt: not text and not a listed binary file")

    def test_PB10_binary_data_on_another_public_branch_fails(self):
        git(self.pub, "switch", "-q", "-c", "old-work")
        self.add_binary(self.pub)
        commit(self.pub, {})
        git(self.pub, "switch", "-q", "main")
        self.fails(self.audit(), "PB10", "Sources/weights.txt (public branches: old-work): not text")

    def test_PB10_an_image_format_that_no_public_file_uses_fails(self):
        self.relist("!Sources/\n", "!Sources/\n!site/\n")
        commit(self.priv, {})
        self.assertEqual(self.check()[0], 0)
        self.add_binary(self.priv, "site/x.gif", b"GIF89a;")
        self.fails(self.check(), "PB10", "site/x.gif: not text and not a listed binary file")
        commit(self.priv, {})
        self.assertNotEqual(self.sync("--public", self.pub).returncode, 0)
        git(self.priv, "reset", "-q", "--hard", "HEAD~1")
        git(self.pub, "switch", "-q", "-c", "old-work")
        self.add_binary(self.pub, "site/x.gif", b"GIF89a;")
        commit(self.pub, {})
        git(self.pub, "switch", "-q", "main")
        self.fails(self.audit(), "PB10", "site/x.gif (public branches: old-work): not text")

    def test_PB10_the_sync_stops_at_binary_data(self):
        self.add_binary(self.priv)
        commit(self.priv, {})
        r = self.sync()
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertRegex(r.stdout, r"redacted-\w+:0 binary")

    # PB11: the test branch holds only approved commits
    def push_test_branch(self, source="feature", extra=None, start="main"):
        """What scripts/public-test-branch.sh leaves: one commit on public main that names its source."""
        git(self.pub, "switch", "-q", "-C", "ci/ios-test", start)
        public = self.publish(self.priv, self.pub, source, extra)
        git(self.pub, "switch", "-q", "main")
        return public

    def feature(self, text="let b = 2\n"):
        git(self.priv, "switch", "-q", "-C", "feature")
        source = commit(self.priv, {"Sources/b.swift": text})
        git(self.priv, "switch", "-q", "main")
        return source

    def test_PB11_an_approved_push_passes(self):
        self.feature()
        self.record(self.priv, "feature")
        self.push_test_branch()
        code, out = self.audit()
        self.assertEqual(code, 0, out)

    def test_PB11_a_push_without_a_record_fails(self):
        self.feature()
        for source in ("feature", "main"):  # a source on private main needs a record too
            public = self.push_test_branch(source)
            sha = git(self.priv, "rev-parse", source)
            self.fails(self.audit(), "PB11", f"{public} on ci/ios-test: {sha}: no approval record")

    def test_PB11_the_commit_of_public_main_needs_a_record_too(self):
        git(self.pub, "branch", "ci/ios-test", "main")
        self.fails(self.audit(), "PB11", "no approval record")
        self.record(self.priv, "main")
        self.assertEqual(self.audit()[0], 0)

    def test_PB11_a_deleted_test_branch_passes_and_its_record_stays(self):
        self.feature()
        source = self.record(self.priv, "feature")
        self.push_test_branch()
        git(self.pub, "branch", "-q", "-D", "ci/ios-test")
        self.assertEqual(self.audit()[0], 0)
        self.record(self.priv, "feature", False)  # without the branch, the record must still stay
        self.fails(self.audit(), "PB11", f"test-branch/{source}.json: this record was changed or deleted later")

    def test_PB11_a_second_commit_on_the_branch_fails(self):
        """Both are approved and the head is clean; the commit below it still shows a private sentence."""
        self.feature(FILES["private/asr-eval/sentences.tsv"].split("\t")[1])
        self.record(self.priv, "feature")
        self.push_test_branch()
        self.feature()
        self.record(self.priv, "feature")
        public = self.push_test_branch(start="ci/ios-test")
        self.fails(self.audit(), "PB11", f"{public} on ci/ios-test: its parent is not on public main")

    def test_PB11_the_branch_stays_good_when_public_main_moves_on(self):
        text = "let b = 2  // long enough to compare\n"
        commit(self.priv, {"docs/old.md": text})
        commit(self.priv, {"docs/old.md": None, "Sources/b.swift": text})  # public main gets a former private file
        self.relist("!scripts/\n", f"!scripts/\n!Sources/b.swift = {git(self.priv, 'rev-parse', 'HEAD:Sources/b.swift')} made up\n")
        commit(self.priv, {})
        self.publish(self.priv, self.pub)
        self.relist("!scripts/\n", "!scripts/\n")  # once it is there, the line may go
        commit(self.priv, {})
        self.feature("let b = 3\n")
        git(self.priv, "switch", "-q", "feature")
        commit(self.priv, {"Sources/b.swift": text})
        git(self.priv, "switch", "-q", "main")
        self.record(self.priv, "feature")
        self.push_test_branch()
        self.assertEqual(self.audit()[0], 0)
        commit(self.priv, {"Sources/b.swift": "let b = 4\n"})
        self.publish(self.priv, self.pub)
        code, out = self.audit()
        self.assertEqual(code, 0, out)

    def pushed_from(self, files):
        """The test branch with an approved source that changes `files`; returns the sync dry run of that source."""
        git(self.priv, "switch", "-q", "-C", "feature")
        commit(self.priv, files)
        git(self.priv, "switch", "-q", "main")
        self.record(self.priv, "feature")
        self.push_test_branch()
        return self.sync("--public", self.pub, source="feature")

    def refused_source(self, files, finding):
        r = self.pushed_from(files)
        self.assertNotEqual(r.returncode, 0, r.stdout)  # the push refuses it
        self.fails(self.audit(), "PB11", finding)

    def test_PB11_a_source_without_a_required_private_entry_fails(self):
        self.refused_source({".public-exclude": LIST.replace("AGENTS.md\n", "")}, "its source fails PB1")

    def test_PB11_a_source_with_overlapping_entries_fails(self):
        self.refused_source({".public-exclude": LIST + "!Sources/a.swift\n"}, "its source fails PB3")

    def test_PB11_a_source_with_an_empty_comparison_list_fails(self):
        for path in self.INPUTS[1:]:
            with self.subTest(path=path):
                self.refused_source({path: "# nothing\n"}, "cannot read: the comparison lists")

    def test_PB11_a_source_older_than_private_main_passes(self):
        r = self.pushed_from({"Sources/b.swift": "let b = 2\n"})
        self.assertEqual(r.returncode, 0, r.stdout)
        commit(self.priv, {".public-exclude": LIST + "# PUB-02 made up\n!new/\n", "new/c.swift": "let c = 3\n",
                           "private/leak-phrases.txt": "Quorvex Lattice Set\nAnother Made Up Phrase\n"})
        code, out = self.audit()
        self.assertEqual(code, 0, out)

    def test_PB11_content_that_the_push_refuses_fails(self):
        sentence = FILES["private/asr-eval/sentences.tsv"].split("\t")[1]
        plan = "a plan that is long enough to compare\n"
        commit(self.priv, {"docs/idea.md": plan})
        idea = LIST + "# PUB-02 made up\n!ideas/\n"
        for files, rules, finding in (
                ({"Sources/b.swift": sentence}, ["PB4", "PB11"], "text"),
                ({"Sources/b.swift": plan}, ["PB11"], "1 new public file(s) have the exact content of a private file"),
                ({".public-exclude": idea, "ideas/a.md": "idea\n"}, ["PB5", "PB11"], "excluded-path")):
            with self.subTest(finding=finding):
                git(self.priv, "switch", "-q", "-C", "feature", "main~1")  # the source does not have docs/idea.md
                commit(self.priv, files)
                git(self.priv, "switch", "-q", "main")
                self.record(self.priv, "feature")
                self.push_test_branch()
                code, out = self.audit()
                self.assertEqual((code, re.findall(r"^(PB\d+) FAIL", out, re.M)), (1, rules), out)
                self.assertRegex(out, r"on ci/ios-test: .*" + re.escape(finding) if finding != "text" else r"on ci/ios-test: redacted-\w+:1 ")

    def test_PB11_an_invalid_record_fails(self):
        for number, (fields, finding) in enumerate((
                ({"text": "{"}, "not valid JSON"), ({"text": "[]"}, "not a JSON object"),
                ({"approved_by": " "}, "approved_by of the approval record is missing or blank"),
                ({"commit": "1" * 40}, "the approval record is for another commit"),
                ({"approved_on": "2026-02-30"}, "approved_on is not a date"))):
            with self.subTest(finding=finding):
                self.feature(f"let b = {number}\n")
                self.record(self.priv, "feature", **fields)
                self.push_test_branch()
                self.fails(self.audit(), "PB11", finding)

    def test_PB11_a_record_that_was_changed_or_deleted_fails(self):
        old = self.record(self.priv, "main", reason="first")
        self.assertEqual(self.audit()[0], 0)  # control: records are only added
        for text in (None, False):
            self.record(self.priv, "main", text, reason="second")
            self.fails(self.audit(), "PB11", f"test-branch/{old}.json: this record was changed or deleted later")

    def test_PB11_a_deleted_record_fails(self):
        old = self.record(self.priv, "main")
        self.record(self.priv, "main", False)
        self.fails(self.audit(), "PB11", f"test-branch/{old}.json: this record was changed or deleted later")

    def test_PB11_a_commit_that_names_no_source_fails(self):
        git(self.pub, "switch", "-q", "-c", "ci/ios-test")
        public = commit(self.pub, {"README.md": "changed\n"}, "Change")
        git(self.pub, "switch", "-q", "main")
        self.fails(self.audit(), "PB11", f"{public} on ci/ios-test: it does not name one source commit")

    def test_PB11_other_files_than_the_approved_ones_fail(self):
        source = self.feature()
        self.record(self.priv, "feature")
        for extra in ({"Sources/b.swift": "let b = 9\n"}, {"Sources/c.swift": "let c = 1\n"}, {"Sources/b.swift": None}):
            public = self.push_test_branch(extra=extra)
            self.fails(self.audit(), "PB11", f"{public} on ci/ios-test: its files are not the public files of private {source}")

    def test_PB11_other_text_in_the_commit_fails(self):
        source = self.feature()
        self.record(self.priv, "feature")
        message = f"Sync from private main\n\nSynced-From: {source}"
        person, text = "its author, committer or another header", "its message has other text"
        for finding, args, said in (
                (person, ["--author", f"Secret Name <{NOREPLY}>"], message), (person, ["--author", "Eric Chang <a@example.com>"], message),
                (text, [], message + "\nCo-authored-by: A B <1+a@users.noreply.github.com>"),
                (text, [], message.replace("\n\n", "\n\nsecret plan\n\n"))):
            with self.subTest(args=args, said=said):
                self.push_test_branch()
                git(self.pub, "switch", "-q", "ci/ios-test")
                git(self.pub, "commit", "-q", "--amend", "-m", said, *args)
                git(self.pub, "switch", "-q", "main")
                code, out = self.audit()
                self.assertEqual((code, re.findall(r"^(PB\d+) FAIL", out, re.M)), (1, ["PB11"]), out)
                self.assertIn(finding, out)
                self.assertNotIn("ecret", out)
        self.push_test_branch()
        git(self.pub, "switch", "-q", "ci/ios-test")
        for setting in ("user.name=Secret Name", "i18n.commitEncoding=ISO-8859-1"):  # the committer, another header line
            env = {k: v for k, v in ENV.items() if k != "GIT_COMMITTER_NAME"}
            env.update(GIT_COMMITTER_NAME="Secret Name" if "name" in setting else "Eric Chang")
            subprocess.run(["git", "-C", self.pub, "-c", setting, "commit", "-q", "--amend", "-m", message], env=env, check=True)
            self.fails(self.audit(), "PB11", person)

    def test_PB11_a_gitlink_fails_also_when_the_source_has_it(self):
        # A gitlink to a commit also stops the rules that read every file; one to the id of a file looks like that file.
        for target, rules in (("main", ["PB4", "PB9", "PB10", "PB11"]), ("main:README.md", ["PB11"])):
            with self.subTest(target=target):
                link = ["update-index", "--add", "--cacheinfo", f"160000,{git(self.priv, 'rev-parse', target)},Sources/sub"]
                git(self.priv, "switch", "-q", "-C", "feature", "main")
                git(self.priv, *link)
                git(self.priv, "commit", "-q", "-m", f"link to {target}")
                source = git(self.priv, "rev-parse", "HEAD")
                git(self.priv, "switch", "-q", "main")
                self.record(self.priv, "feature")
                git(self.pub, "switch", "-q", "-C", "ci/ios-test", "main")
                git(self.pub, *link)
                git(self.pub, "commit", "-q", "-m", f"Sync from private main\n\nSynced-From: {source}")
                git(self.pub, "switch", "-q", "main")
                code, out = self.audit()
                self.assertEqual((code, re.findall(r"^(PB\d+) FAIL", out, re.M)), (1, rules), out)
                self.assertRegex(out, r"on ci/ios-test: redacted-\w+:0 gitlink\n")

    def test_PB11_an_unreadable_approvals_branch_fails(self):
        git(self.priv, "branch", "-q", "-D", "public-approvals")
        self.fails(self.audit(), "PB11", "cannot read: the branch public-approvals of the private repository")

    # PB8: the table, the checks and the tests agree
    def test_PB8_table_checks_and_tests_agree(self):
        row = next(line for line in table().splitlines() if line.startswith("| PB4 "))
        for old, new, finding in (
                (row + "\n", "", "PB4: a check without a row in the table"),
                (row, row + "\n" + row.replace("PB4", "PB99"), "PB99: in the table, but no check runs it"),
                (row, row.replace("`check_no_private_path`", "`check_list`"), "PB4: the table names another check"),
                (row, row.replace("_fixture", "_gone"), "PB4: the table and scripts/test_public_rules.py name different tests"),
                ("`docs/`", "`site/`", "name different entries"),
                ("、`AGENTS.md`", "", "name different entries"),
                (row, row + "\n" + row, "PB4: a row needs a new ID and five filled cells"),
                (row, row.replace("| made up", "| ", 1), "PB4: a row needs a new ID and five filled cells")):
            with self.subTest(finding=finding):
                write(self.priv, {R.TABLE: table().replace(old, new, 1)})
                self.fails(self.check(), "PB8", finding)

    def test_PB8_every_test_is_in_the_table_and_runs(self):
        one = "    def test_PB4_fixture(self):\n"
        for new, finding in ((one + "        pass\n    def test_PB4_more(self):\n", "different tests: ['test_PB4_more']"),
                             ("    @unittest." + "sk" + "ip('later')\n" + one, "no test may be left out"),
                             ("    @unittest." + "sk" + "ipUnless(0, 'later')\n" + one, "no test may be left out"),
                             ("    @unittest.expected" + "Failure\n" + one, "no test may be left out"),
                             (one + "        self.sk" + "ipTest('later')\n", "no test may be left out")):
            with self.subTest(finding=finding, new=new):
                write(self.priv, {R.TESTS: test_file().replace(one, new)})
                self.fails(self.check(), "PB8", finding)

    def test_PB8_the_audit_reads_the_table_of_private_main(self):
        for path in (R.TABLE, R.TESTS):
            with self.subTest(path=path):
                self.setUp()
                text = {R.TABLE: table(), R.TESTS: test_file()}[path]
                commit(self.priv, {path: None})
                write(self.priv, {path: text})  # only in the checkout
                code, out = self.audit()
                self.fails((code, out), "PB8", "cannot read: git cat-file")
                self.assertIn("rule table and tests: private main " + git(self.priv, "rev-parse", "HEAD"), out)
                code, out = self.audit("--rules", os.path.join(self.priv, ".public-exclude"))
                self.assertEqual(code, 0, out)  # a preview: the files of the checkout, and the output says so
                self.assertIn("rule table and tests: the files of the checkout " + self.priv, out)

    def test_PB8_a_missing_table_fails(self):
        write(self.priv, {R.TABLE: None})
        self.fails(self.check(), "PB8", "cannot read: public-boundary.md")


if __name__ == "__main__":
    unittest.main()
