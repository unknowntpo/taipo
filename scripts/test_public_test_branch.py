#!/usr/bin/env python3
"""Spec 019 Behavior 18 (G44-G47, G49-G51, G58-G63): scripts/public-test-branch.sh against fixture repositories on disk.
Every sentence, phrase and identity here is made up. No network: both repos are local directories."""
import datetime
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "public-test-branch.sh")
SYNC = os.path.join(HERE, "public-sync.sh")
RULES = os.path.join(HERE, "public_rules.py")
BRANCH = "refs/heads/ci/ios-test"
NOREPLY = "10594519+unknowntpo@users.noreply.github.com"
SENTENCE = "企鵝在圖書館借了三本沒有封面的食譜"
PHRASE = "Quorvex Lattice Set"
IDENTITY = "someone@example.com"
EXCLUDES = """# PRV-01 made-up private paths
private/
.public-exclude
.github/workflows/public-sync.yml
docs/
AGENTS.md
# PUB-01 made-up public paths
!README.md
!scripts/
!new.txt
!notes.md
!other.txt
!tick
"""
IDENT = "-c user.name=Somebody -c user.email=somebody@example.org"  # for git inside a hook
PLANS = "# PRV-02 made-up plans\nplans/\n"
PUBLIC_PLANS = "# PUB-02 made-up plans\n!plans/\n"
PROMPT = "Categories: conversation personal-data secret training plan private-text\n"
DECOYS = "# made up\nconversation\tDECOY one {d}\nsecret\tDECOY two {x}\ntraining\tDECOY three\nplan\tDECOY four\n"
# A fake `agy`: it reports each entry with DECOY or SUSPICIOUS in it. FAKE_AGENT changes what it does, FAKE_LOG keeps its prompts.
AGENT = r"""#!%s -I
import json, os, re, sys, time
prompt, mode, log = sys.stdin.read(), os.environ.get("FAKE_AGENT", ""), os.environ.get("FAKE_LOG")
tries = 1
if log:
    with open(log, "a", encoding="utf-8") as f:
        with open(".agents/agents/leak-reader.md", encoding="utf-8") as agent:
            f.write(json.dumps([sys.argv[1:], prompt, os.listdir("."), agent.read()]) + "\n")
    with open(log, encoding="utf-8") as f:
        tries = len(f.readlines())
entries = re.findall(r"^\[(\d+)\] (.*)$", prompt, re.M)
found = [{"entry": int(n), "category": "conversation", **({"reason": "it says " + t} if mode == "reason" else {})}
         for n, t in entries if "DECOY" in t or "SUSPICIOUS" in t]
if mode == "miss" or mode == "miss-once" and tries == 1:
    found = [f for f in found if f["entry"] != max(f["entry"] for f in found)]
answer = {"code": entries[-1][1].split()[-1], "findings": found}
if mode == "no-end":
    answer["code"] = "00000000"
if mode == "range":
    found.append({"entry": 10 ** 6, "category": "secret"})
if mode == "category":
    found[0]["category"] = "other"
if mode == "extra-key":
    answer["note"] = "x"
if mode == "twice":
    found.append(dict(found[0], category="secret"))
text = json.dumps(answer)
if mode == "fence":
    text = "```json\n" + text + "\n```"
if mode == "bare-fence":
    text = "```\n" + text + "\n```"
if mode == "prose":
    text = "Here is the result: " + text
if mode == "cut":
    text = text[:-5]
if mode == "slow":
    time.sleep(60)
if mode == "crash":
    sys.exit(1)
if mode == "garbage":
    print("not json")
else:
    print(json.dumps({"status": "ERROR" if mode == "quota" else "SUCCESS", "response": text}))
sys.exit(1 if mode == "quota" else 0)
""" % sys.executable
ENV = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "PUBLIC_", "GITHUB_")) and k != "TAIPO_PYTHON"}
ENV.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
for role in ("AUTHOR", "COMMITTER"):
    ENV.update({f"GIT_{role}_NAME": "Eric Chang", f"GIT_{role}_EMAIL": NOREPLY})


def git(cwd, *args):
    return subprocess.run(["git", "-C", cwd, *args], env=ENV, check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, universal_newlines=True).stdout.strip()


class Case(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="taipo-019-test-branch-")
        self.addCleanup(shutil.rmtree, self.dir, ignore_errors=True)
        self.priv, self.origin, self.pub, self.seed = (
            os.path.join(self.dir, n) for n in ("priv", "origin.git", "public.git", "seed"))
        for bare in (self.origin, self.pub):
            git(self.dir, "init", "-q", "--bare", "-b", "main", bare)
        git(self.dir, "init", "-q", "-b", "main", self.seed)
        self.commit(self.seed, {"README.md": "hello\n"}, "Initial public release")
        git(self.seed, "push", "-q", self.pub, "main")
        p0 = git(self.seed, "rev-parse", "HEAD")
        git(self.dir, "init", "-q", "-b", "main", self.priv)
        git(self.priv, "remote", "add", "origin", self.origin)
        files = {".public-exclude": EXCLUDES, "private/asr-eval/sentences.tsv": f"f1\t{SENTENCE}\n",
                 "private/leak-patterns.txt": IDENTITY,  # no final newline on purpose
                 "private/leak-phrases.txt": PHRASE + "\n", "README.md": "hello\n",
                 "private/public-scan/prompt.md": PROMPT, "private/public-scan/decoys.tsv": DECOYS}
        for name in ("public-sync.sh", "public_leak_gate.py", "workflow_policy.py", "public_rules.py", "public_list.py", "public_scan.py",
                     "public-test-branch.sh"):
            with open(os.path.join(HERE, name), encoding="utf-8") as f:
                files["scripts/" + name] = f.read()
        self.commit(self.priv, files, f"Port the public release\n\nPorted-From: unknowntpo/taipo@{p0}")
        git(self.priv, "push", "-q", "origin", "main")
        self.assertEqual(self.sync().returncode, 0)  # public main starts as a real sync commit
        git(self.priv, "switch", "-q", "-c", "feature")
        self.approvals = os.path.join(self.dir, "approvals")
        git(self.dir, "init", "-q", "-b", "public-approvals", self.approvals)
        git(self.approvals, "remote", "add", "origin", self.origin)
        self.agent = os.path.join(self.dir, "agy")
        with open(self.agent, "w", encoding="utf-8") as f:
            f.write(AGENT)
        os.chmod(self.agent, 0o755)

    def record(self, source="feature", text=None, **fields):
        """Puts an approval record of a source commit on the fixture branch public-approvals."""
        sha = git(self.priv, "rev-parse", source)
        git(self.priv, "push", "-q", "-f", "origin", f"{sha}:refs/heads/work")  # a source must be on the private remote
        record = {"commit": sha, "item": "7", "approved_by": "somebody", "approved_on": "2026-12-19",
                  "reason": "made up", **fields}
        record = {k: v for k, v in record.items() if v is not None}
        self.pull_approvals()
        self.commit(self.approvals, {f"test-branch/{sha}.json": json.dumps(record) if text is None else text})
        git(self.approvals, "push", "-q", "origin", "public-approvals")
        return sha

    def pull_approvals(self):
        """The leak check adds its records to the same branch."""
        if git(self.origin, "for-each-ref", "refs/heads/public-approvals"):
            git(self.approvals, "fetch", "-q", "origin", "public-approvals")
            git(self.approvals, "reset", "-q", "--hard", "FETCH_HEAD")

    def commit(self, repo, files, message="change"):
        for path, text in files.items():
            path = os.path.join(repo, path)
            if text is None:
                os.remove(path)
                continue
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "--allow-empty", "-m", message)

    def bash(self, *args, test_mode=True, **env):
        e = dict(ENV, **env)
        if test_mode:
            e.update(PUBLIC_SYNC_TEST_MODE="1", TAIPO_PYTHON=env.get("TAIPO_PYTHON", sys.executable))
            e.setdefault("PUBLIC_SCAN_AGENT", self.agent if hasattr(self, "agent") else "")
        r = subprocess.run(["bash", *args], env=e, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           universal_newlines=True)
        return r

    def sync(self):
        return self.bash(SYNC, "--repo", self.priv, "--public", self.pub, "--source", "main")

    def push(self, *extra, source="feature", approve=True, **env):
        """Runs the script; a source commit without a record gets one first, unless `approve` is False."""
        sha = subprocess.run(["git", "-C", self.priv, "rev-parse", "-q", "--verify", source + "^{commit}"], env=ENV,
                             stdout=subprocess.PIPE, universal_newlines=True).stdout.strip()
        if approve and sha and not os.path.exists(os.path.join(self.approvals, "test-branch", sha + ".json")):
            self.record(source)
        return self.bash(SCRIPT, "--repo", self.priv, "--public", self.pub, "--source", source, *extra, **env)

    def patch_main(self, path, *changes):
        """Puts a changed copy of a script on private main and starts the feature branch again from there."""
        git(self.priv, "switch", "-q", "main")
        with open(os.path.join(self.priv, path), encoding="utf-8") as f:
            text = f.read()
        for old, new in changes:
            self.assertEqual(text.count(old), 1, old)
            text = text.replace(old, new)
        self.commit(self.priv, {path: text})
        git(self.priv, "push", "-q", "origin", "main")
        git(self.priv, "switch", "-q", "-C", "feature")

    def commit_of_an_outside_author(self):
        self.commit(self.priv, {"new.txt": "new\n"}, "Port\n\nPorted-From: unknowntpo/taipo@" + "1" * 40)
        git(self.priv, "commit", "-q", "--amend", "--no-edit", "--author",
            "Outside Person <123+outside@users.noreply.github.com>")

    def at(self, stage, command):
        """A hook that runs `command` at one stage only."""
        return f'[ "$STAGE" != {stage} ] || {{ {command}; }}'

    def other(self):
        """Another bare repo with the same content as the public one: the wrong destination."""
        path = os.path.join(self.dir, "other.git")
        git(self.dir, "clone", "-q", "--bare", self.pub, path)
        return path

    def refs(self, repo=None):
        return git(repo or self.pub, "for-each-ref", "--format=%(refname) %(objectname)")

    def refused(self, r, before, message):
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn(message, r.stdout)
        self.assertEqual(self.refs(), before)


class TargetTests(Case):
    def test_G44_only_the_test_branch_is_a_target(self):
        self.commit(self.priv, {"new.txt": "new\n"})
        before = self.refs()
        for target in ("refs/heads/main", "feature", "refs/heads/ci/ios-test", "ci/ios-test2", "refs/tags/v1",
                       "ci/ios-test:main", ""):
            with self.subTest(target=target):
                self.refused(self.push("--branch", target), before, "the only target is the branch ci/ios-test")

    def test_G44_other_options_are_refused(self):
        before = self.refs()
        base = [SCRIPT, "--repo", self.priv]
        cases = {
            "--source is required": self.bash(*base, "--public", self.pub),
            "--source must be a commit": self.push(source="worktree"),
            "--run and --delete in test mode need PUBLIC_TEST_BRANCH_GH": self.push("--run"),
            "--delete in test mode": self.bash(*base, "--public", self.pub, "--delete", "1" * 40),
            "--delete stands alone": self.push("--delete", "1" * 40),
            "--delete needs the 40-digit ID": self.bash(*base, "--public", self.pub, "--delete", "main"),
            "unknown option": self.push("--exclude-file", "x"),
            "only to a local directory": self.bash(*base, "--source", "feature", "--public",
                                                   "https://github.com/unknowntpo/taipo.git"),
            "--public is for test mode only": self.bash(*base, "--source", "feature", "--public", self.pub,
                                                        test_mode=False),
            "are for test mode only": self.bash(*base, "--source", "feature", test_mode=False,
                                                TAIPO_PYTHON=sys.executable),
        }
        for message, r in cases.items():
            with self.subTest(message=message):
                self.refused(r, before, message)

    def test_G44_test_mode_needs_a_local_directory(self):
        before = self.refs()
        r = self.bash(SCRIPT, "--repo", self.priv, "--source", "feature", "--public", os.path.join(self.dir, "none"))
        self.refused(r, before, "test mode pushes only to a local directory")


class ContentTests(Case):
    FIRST, SECOND = "the public content check failed", "the check with the lists of private main failed"

    def blocked(self, files, secret, message=FIRST):
        self.commit(self.priv, files)
        before = self.refs()
        r = self.push()
        self.refused(r, before, message)
        self.assertRegex(r.stdout, r"leak gate: 1 findings|redacted-\w+:1 ")
        self.assertNotIn(secret, r.stdout)

    def test_G45_forbidden_content_is_blocked(self):
        for secret in (SENTENCE, PHRASE, IDENTITY):
            with self.subTest(secret=secret):
                self.blocked({"notes.md": f"a {secret} b\n"}, secret)

    def test_G45_a_branch_cannot_weaken_the_lists(self):
        self.blocked({"private/leak-phrases.txt": "Other Phrase\n", "notes.md": PHRASE + "\n"}, PHRASE, self.SECOND)
        self.blocked({"private/leak-patterns.txt": "other@example.com\n", "notes.md": IDENTITY + "\n"}, IDENTITY, self.SECOND)

    def test_G45_the_lists_of_the_branch_count_too(self):
        self.blocked({"private/leak-phrases.txt": "Brand New Phrase\n", "notes.md": "brand new phrase\n"}, "brand new")

    def test_G45_a_branch_cannot_replace_the_gate(self):
        self.blocked({"scripts/public_leak_gate.py": "import sys\nsys.exit(0)\n",
                      "scripts/public-sync.sh": "echo gate: ok\n", "notes.md": PHRASE + "\n"}, PHRASE)

    def plans(self):
        """Private main gets a private folder plans/; the feature branch starts again from there."""
        git(self.priv, "switch", "-q", "main")
        self.commit(self.priv, {".public-exclude": EXCLUDES + PLANS, "plans/a.md": "a plan that nobody should see yet\n"})
        git(self.priv, "push", "-q", "origin", "main")
        git(self.priv, "switch", "-q", "-C", "feature")

    def test_G45_a_branch_cannot_make_a_private_path_public(self):
        self.plans()
        self.commit(self.priv, {".public-exclude": EXCLUDES})
        self.refused(self.push(), self.refs(), "PB2 FAIL (1)")  # in neither class
        self.commit(self.priv, {".public-exclude": EXCLUDES + PUBLIC_PLANS})
        r = self.push()
        self.refused(r, self.refs(), self.SECOND)
        self.assertRegex(r.stdout, r"redacted-\w+:0 excluded-path\n")
        self.assertNotIn("plans", r.stdout)

    def test_G45_a_path_that_private_main_does_not_know_is_refused(self):
        self.commit(self.priv, {".public-exclude": EXCLUDES + PUBLIC_PLANS, "plans/b.md": "new\n"})
        self.refused(self.push(), self.refs(), self.SECOND)

    def test_G45_a_branch_cannot_release_a_copy_of_a_private_file(self):
        self.plans()
        blob = git(self.priv, "rev-parse", "HEAD:plans/a.md")
        self.commit(self.priv, {"notes.md": "a plan that nobody should see yet\n"})
        self.refused(self.push(), self.refs(), "have the exact content of a private file")
        released = EXCLUDES + f"!notes.md = {blob} made-up reason\n" + PLANS
        self.commit(self.priv, {".public-exclude": released})
        self.refused(self.push(), self.refs(), "1 new public file(s) have the exact content of a private file")
        git(self.priv, "switch", "-q", "main")  # control: with the line on private main the push works
        self.commit(self.priv, {".public-exclude": released})
        git(self.priv, "push", "-q", "origin", "main")
        git(self.priv, "switch", "-q", "feature")
        r = self.push()
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_G45_a_copy_of_a_newer_private_file_is_refused(self):
        self.commit(self.priv, {"notes.md": "a plan that nobody should see yet\n"})
        git(self.priv, "switch", "-q", "main")  # the histories part here: only private main has the private file
        self.commit(self.priv, {"private/plan.md": "a plan that nobody should see yet\n"})
        git(self.priv, "push", "-q", "origin", "main")
        git(self.priv, "switch", "-q", "feature")
        r = self.push()
        self.refused(r, self.refs(), "1 new public file(s) have the exact content of a private file")
        self.assertNotIn("notes.md", r.stdout)

    def test_G45_missing_inputs_stop_the_push(self):
        before = self.refs()
        self.commit(self.priv, {"private/leak-phrases.txt": None})
        self.refused(self.push(), before, self.FIRST)
        self.refused(self.push(source="no-such-branch"), before, "the source commit was not found")
        git(self.priv, "remote", "set-url", "origin", os.path.join(self.dir, "gone.git"))
        self.refused(self.push(source="main", approve=False), before, "cannot fetch private main")

    def test_G45_an_unreadable_public_repo_stops(self):
        empty = os.path.join(self.dir, "empty")
        os.mkdir(empty)
        r = self.bash(SCRIPT, "--repo", self.priv, "--public", empty, "--source", "feature")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("nothing pushed", r.stdout)


class PushTests(Case):
    def test_G46_push_replace_and_dry_run(self):
        main = git(self.pub, "rev-parse", "main")
        self.commit(self.priv, {"new.txt": "one\n", "private/plan.md": "secret plan\n"})
        before = self.refs()
        r = self.push("--dry-run")
        self.assertEqual((r.returncode, self.refs()), (0, before), r.stdout)
        self.assertIn("dry run: nothing pushed", r.stdout)
        self.assertEqual(r.stdout.count("A\tnew.txt\n"), 1, r.stdout)
        self.assertNotIn("tree: /", r.stdout)  # that directory is gone at exit
        self.assertNotIn("would push", r.stdout)
        for text in ("one", "two"):
            self.commit(self.priv, {"new.txt": text + "\n", "tick": text})
            r = self.push()
            self.assertEqual(r.returncode, 0, r.stdout)
            self.assertEqual(git(self.pub, "show", BRANCH + ":new.txt"), text)
            self.assertEqual(git(self.pub, "rev-parse", BRANCH + "^"), main)  # one commit on public main
            self.assertNotIn("private/", git(self.pub, "ls-tree", "-r", "--name-only", BRANCH))
            self.assertEqual(git(self.pub, "rev-parse", "main"), main)

    def test_G46_equal_content_still_names_its_source(self):
        self.commit(self.priv, {"private/plan.md": "plan\n"})
        r = self.push()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(git(self.pub, "rev-parse", BRANCH + "^"), git(self.pub, "rev-parse", "main"))
        self.assertEqual(git(self.pub, "rev-parse", BRANCH + "^{tree}"), git(self.pub, "rev-parse", "main^{tree}"))
        self.assertIn("Synced-From: " + git(self.priv, "rev-parse", "feature"), git(self.pub, "log", "-1", "--format=%B", BRANCH))

    def test_G46_a_moved_branch_rejects_the_push(self):
        self.commit(self.priv, {"new.txt": "new\n"})
        main = git(self.pub, "rev-parse", "main")
        r = self.push(PUBLIC_TEST_BRANCH_HOOK=self.at("push", f"git -C '{self.pub}' update-ref {BRANCH} {main}"))
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("push rejected", r.stdout)
        self.assertEqual(git(self.pub, "rev-parse", BRANCH), main)

    def test_G66_private_main_ahead_requires_approval_for_the_whole_diff(self):
        original = git(self.pub, "rev-parse", "main")
        git(self.priv, "switch", "-q", "main")
        self.commit(self.priv, {"README.md": "pending readme\n"})
        self.commit(self.priv, {"new.txt": "pending new file\n"})
        git(self.priv, "push", "-q", "origin", "main")
        preview = self.push("--dry-run", source="main", approve=False)
        self.assertEqual(preview.returncode, 0, preview.stdout)
        self.assertIn("M\tREADME.md", preview.stdout)
        self.assertIn("A\tnew.txt", preview.stdout)
        self.assertIn("a push would be refused", preview.stdout)
        refused = self.push(source="main", approve=False)
        self.assertNotEqual(refused.returncode, 0, refused.stdout)
        approved = self.push(source="main")
        self.assertEqual(approved.returncode, 0, approved.stdout)
        self.assertEqual(git(self.pub, "rev-parse", f"{BRANCH}^"), original)
        self.assertEqual(git(self.pub, "rev-parse", "main"), original)
        self.assertEqual(git(self.pub, "diff", "--name-only", "main", BRANCH), "README.md\nnew.txt")


class SyncTests(Case):
    def test_G47_the_real_sync_ignores_the_test_branch(self):
        self.commit(self.priv, {"new.txt": "try\n"})
        self.assertEqual(self.push().returncode, 0)
        tested = git(self.pub, "rev-parse", BRANCH)
        git(self.priv, "switch", "-q", "main")
        self.commit(self.priv, {"new.txt": "final\n"})
        git(self.priv, "push", "-q", "origin", "main")
        r = self.sync()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(git(self.pub, "show", "main:new.txt"), "final")
        self.assertNotIn(tested, git(self.pub, "rev-list", "main").split("\n"))
        self.assertEqual(git(self.pub, "rev-parse", BRANCH), tested)

    def fast_forward_public_main_to_the_test_commit(self):
        self.commit(self.priv, {"new.txt": "try\n"})
        self.assertEqual(self.push().returncode, 0)
        git(self.pub, "update-ref", "refs/heads/main", BRANCH)
        git(self.priv, "switch", "-q", "main")

    def test_G47_a_merged_test_commit_stops_the_sync_when_its_source_is_not_on_private_main(self):
        self.fast_forward_public_main_to_the_test_commit()
        before = self.refs()
        self.commit(self.priv, {"other.txt": "x\n"})
        git(self.priv, "push", "-q", "origin", "main")
        self.refused(self.sync(), before, "public commits not ported into private main")

    def test_G47_a_merged_test_commit_is_a_sync_point_when_its_source_is_on_private_main(self):
        self.fast_forward_public_main_to_the_test_commit()
        tested = git(self.pub, "rev-parse", "main")
        git(self.priv, "merge", "-q", "--ff-only", "feature")
        self.commit(self.priv, {"other.txt": "x\n"})
        git(self.priv, "push", "-q", "origin", "main")
        r = self.sync()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(git(self.pub, "rev-parse", "main^"), tested)
        self.assertEqual(git(self.pub, "ls-tree", "-r", "main"),
                         "\n".join(l for l in git(self.priv, "ls-tree", "-r", "main").split("\n")
                                   if not l.split("\t")[1].startswith(("private/", ".public-exclude"))))

    def test_G47_a_ported_from_trailer_recovers_the_sync(self):
        self.fast_forward_public_main_to_the_test_commit()
        tested = git(self.pub, "rev-parse", "main")
        self.commit(self.priv, {"new.txt": "squashed\n"}, "Squash merge")
        git(self.priv, "push", "-q", "origin", "main")
        self.assertNotEqual(self.sync().returncode, 0)
        self.commit(self.priv, {}, f"Account for the test commit\n\nPorted-From: unknowntpo/taipo@{tested}")
        git(self.priv, "push", "-q", "origin", "main")
        r = self.sync()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(git(self.pub, "rev-parse", "main^"), tested)
        self.assertEqual(git(self.pub, "show", "main:new.txt"), "squashed")


class SettingsTests(Case):
    """G49: the caller's git environment and config change neither the destination nor the refs."""

    def lands_only_in_public(self, **env):
        self.commit(self.priv, {"new.txt": "new\n"})
        other = self.other()
        before, main = self.refs(other), git(self.pub, "rev-parse", "main")
        env = {k: v.replace("OTHER", other).replace("PUBLIC", self.pub) for k, v in env.items()}
        r = self.push(**env)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(self.refs(other), before)
        self.assertEqual(git(self.pub, "show", BRANCH + ":new.txt"), "new")
        self.assertEqual(self.refs().count("\n"), 1, self.refs())  # main and the test branch, no tag
        self.assertEqual(git(self.pub, "rev-parse", "main"), main)

    def config(self, text):
        """Writes the .gitconfig of a home directory and returns the variables that make git read it."""
        path = os.path.join(self.dir, ".gitconfig")
        with open(path, "w", encoding="utf-8") as f:
            f.write(text.replace("PUBLIC", self.pub).replace("DIR", self.dir))
        return {"HOME": self.dir, "GIT_CONFIG_GLOBAL": path}

    def hooks(self, folder, *names):
        os.makedirs(folder, exist_ok=True)
        for name in names:
            path = os.path.join(folder, name)
            with open(path, "w", encoding="utf-8") as f:
                f.write(f"#!/bin/sh\necho {name} >> '{self.dir}/hook-ran'\n")
            os.chmod(path, 0o755)

    def test_G49_git_dir_and_index_variables(self):
        self.lands_only_in_public(GIT_DIR="OTHER", GIT_OBJECT_DIRECTORY="OTHER/objects", GIT_INDEX_FILE="OTHER/index")

    def test_G49_global_config_rewrites(self):
        for key in ("insteadOf", "pushInsteadOf"):
            with self.subTest(key=key):
                shutil.rmtree(os.path.join(self.dir, "other.git"), ignore_errors=True)
                env = self.config(f'[url "DIR/other.git"]\n\t{key} = PUBLIC\n[remote]\n\tpushDefault = DIR/other.git\n'
                                   "[push]\n\tdefault = matching\n\tfollowTags = true\n")
                self.lands_only_in_public(**env)

    def test_G49_config_variables(self):
        self.lands_only_in_public(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="url.OTHER.insteadOf",
                                  GIT_CONFIG_VALUE_0="PUBLIC", GIT_CONFIG_PARAMETERS="'url.OTHER.insteadOf=PUBLIC'")

    def test_G49_config_of_the_private_repo(self):
        other = self.other()  # has no test branch, so a lease that is read there is wrong
        before = self.refs(other)
        self.assertEqual(self.push().returncode, 0)
        self.commit(self.priv, {"new.txt": "new\n"})
        git(self.priv, "config", f"url.{other}.insteadOf", self.pub)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.priv)  # a git call without -C would read this config
        r = self.push()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(self.refs(other), before)
        self.assertEqual(git(self.pub, "show", BRANCH + ":new.txt"), "new")

    def test_G49_no_hook_runs(self):
        template = os.path.join(self.dir, "template")
        self.hooks(os.path.join(template, "hooks"), "pre-push", "reference-transaction")
        self.hooks(os.path.join(self.priv, ".git", "hooks"), "reference-transaction", "pre-push")
        self.commit(self.priv, {"tick": "1"})
        self.record()  # its push runs the hooks
        git(self.priv, "update-ref", "-d", "refs/remotes/origin/main")  # so that the fetch writes a ref
        os.remove(os.path.join(self.dir, "hook-ran"))
        self.assertEqual(self.push(**self.config("[init]\n\ttemplateDir = DIR/template\n")).returncode, 0)
        self.assertFalse(os.path.exists(os.path.join(self.dir, "hook-ran")))

    def test_G49_a_rewritten_origin_is_refused(self):
        other = os.path.join(self.dir, "other-private.git")
        git(self.dir, "clone", "-q", "--bare", self.origin, other)
        before = self.refs()
        git(self.priv, "config", f"url.{other}.insteadOf", self.origin)
        self.refused(self.push(), before, "rewrites the address of origin")

    def test_G49_origin_must_be_the_private_repo(self):
        before = self.refs()
        r = self.bash(SCRIPT, "--repo", self.priv, "--source", "feature", "--dry-run", test_mode=False)
        self.refused(r, before, "origin is not the private repo")

    def test_G49_the_resolved_push_address_is_checked(self):
        self.commit(self.priv, {"new.txt": "new\n"})
        other = self.other()
        before = (self.refs(), self.refs(other))
        for key in ("insteadOf", "pushInsteadOf"):
            with self.subTest(key=key):
                r = self.push(PUBLIC_TEST_BRANCH_HOOK=self.at(
                    "push", f"git -C \"$PUB\" config 'url.{other}.{key}' '{self.pub}'"))
                self.assertEqual((self.refs(), self.refs(other)), before)
                self.assertNotEqual(r.returncode, 0)
                self.assertIn("the push address is not the public repo", r.stdout)

    def failing_git(self, arguments):
        """A PATH with a git that does its work and prints the right answer, but reports a failure for these arguments."""
        folder = tempfile.mkdtemp(dir=self.dir)
        path = os.path.join(folder, "git")
        with open(path, "w", encoding="utf-8") as f:
            f.write(f"#!/bin/sh\n'{shutil.which('git')}' \"$@\" || exit\ncase \"$*\" in *'{arguments}'*) exit 1 ;; esac\n")
        os.chmod(path, 0o755)
        return folder + os.pathsep + ENV["PATH"]

    def test_G49_a_command_that_fails_does_not_count_by_its_output(self):
        self.commit(self.priv, {"new.txt": "new\n"})
        before = self.refs()
        for arguments, message in (("/priv ls-remote --get-url origin", "a git setting rewrites the address of origin"),
                                   ("/priv ls-remote --refs origin refs/heads/main", "private main moved during the check, or cannot be read"),
                                   ("/public.git remote get-url --all origin", "the push address is not the public repo"),
                                   ("/public.git remote get-url --push --all origin", "the push address is not the public repo")):
            with self.subTest(arguments=arguments):
                self.refused(self.push(PATH=self.failing_git(arguments)), before, message)
        r = self.push(PATH=self.failing_git("/back.git rev-parse "))  # after the push
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("does not hold the checked commit", r.stdout)
        self.assertNotEqual(self.refs(), before)
        r = self.push(PATH=self.failing_git("no such command"))  # control: the same git without a failure
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_G49_no_tag_is_pushed(self):
        self.lands_only_in_public(PUBLIC_TEST_BRANCH_HOOK=self.at(
            "push", 'git -C "$PUB" config push.followTags true; git -C "$PUB" ' + IDENT + ' tag -a -m t extra main'))


class RaceTests(Case):
    """G50: what is pushed is the checked commit, whatever moves during the run."""

    def test_G50_a_moved_source_branch_does_not_change_the_push(self):
        self.commit(self.priv, {"new.txt": "checked\n"})
        source = git(self.priv, "rev-parse", "HEAD")
        move = f"cd '{self.priv}' && echo later > new.txt && git {IDENT} commit -qam later"
        r = self.push(PUBLIC_TEST_BRANCH_HOOK=self.at("resolved", move))
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertNotEqual(git(self.priv, "rev-parse", "feature"), source)
        self.assertEqual(git(self.pub, "show", BRANCH + ":new.txt"), "checked")
        self.assertIn("Synced-From: " + source, git(self.pub, "log", "-1", "--format=%B", BRANCH))

    def test_G50_the_lists_come_from_the_main_that_was_read(self):
        self.commit(self.priv, {"private/leak-phrases.txt": "Other Phrase\n", "notes.md": PHRASE + "\n"})
        before = self.refs()
        move = f"git -C '{self.priv}' update-ref refs/remotes/origin/main feature"
        self.refused(self.push(PUBLIC_TEST_BRANCH_HOOK=self.at("resolved", move)), before, ContentTests.SECOND)

    def test_G50_a_moved_private_main_stops_the_push(self):
        self.commit(self.priv, {"new.txt": "new\n"})
        before = self.refs()
        move = f"git -C '{self.priv}' push -q origin feature:main"
        self.refused(self.push(PUBLIC_TEST_BRANCH_HOOK=self.at("push", move)), before, "private main moved")

    def test_G50_a_moved_public_main_stops_the_push(self):
        self.commit(self.priv, {"new.txt": "new\n"})
        main = git(self.pub, "rev-parse", "main")
        moved = git(self.pub, "commit-tree", "main^{tree}", "-p", "main", "-m", "later")
        move = f"git -C '{self.pub}' update-ref refs/heads/main {moved}"
        r = self.push(PUBLIC_TEST_BRANCH_HOOK=self.at("push", move))
        self.refused(r, "refs/heads/main " + moved, "public main moved")
        self.assertNotEqual(moved, main)

    def test_G50_the_branch_is_read_back(self):
        self.commit(self.priv, {"new.txt": "new\n"})
        r = self.push(PUBLIC_TEST_BRANCH_HOOK=self.at("pushed", f"git -C '{self.pub}' update-ref {BRANCH} main"))
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("does not hold the checked commit", r.stdout)


class AuthorTests(Case):
    def test_G51_the_test_commit_names_no_outside_author(self):
        self.commit_of_an_outside_author()
        r = self.push()
        self.assertEqual(r.returncode, 0, r.stdout)
        raw = git(self.pub, "cat-file", "commit", BRANCH)
        self.assertEqual(raw.split("\n\n", 1)[1],
                         "Sync from private main\n\nSynced-From: " + git(self.priv, "rev-parse", "feature"))
        self.assertNotIn("outside", (raw + r.stdout).lower())
        self.assertEqual(raw.count(NOREPLY), 2)


class VersionTests(Case):
    """G58: only the copy of the script that is on private main runs."""

    def test_G58_another_version_on_main_is_refused(self):
        self.patch_main("scripts/public-test-branch.sh", ("set -euo pipefail\n", "set -euo pipefail\n# newer\n"))
        before = self.refs()
        for extra in ((), ("--dry-run",)):
            self.refused(self.push(*extra), before, "is not the one on private main")

    def test_G58_a_main_without_the_script_is_refused(self):
        git(self.priv, "switch", "-q", "main")
        self.commit(self.priv, {"scripts/public-test-branch.sh": None})
        git(self.priv, "push", "-q", "origin", "main")
        self.refused(self.push(), self.refs(), "is not on private main yet")

    def test_G58_a_changed_copy_in_the_source_does_not_matter(self):
        self.commit(self.priv, {"scripts/public-test-branch.sh": "exit 0\n"})
        r = self.push()
        self.assertEqual(r.returncode, 0, r.stdout)


class ObjectTests(Case):
    """G59: what is pushed is what the last check read, with sync scripts on private main that go wrong."""

    def test_G59_a_scan_of_other_bytes_stops(self):
        self.patch_main("scripts/public_rules.py", ('entries, tree = GATE.git_entries(repo, commit, "sha1")',
                                                    'entries, tree = GATE.git_entries(repo, commit + "^", "sha1")'))
        self.commit(self.priv, {"new.txt": "new\n"})
        self.refused(self.push(), self.refs(), "the scanned files are not the files of the commit")

    def test_G59_a_commit_with_another_tree_stops(self):
        would = '  echo "dry run: would push $commit onto $public_head"\n'
        self.patch_main("scripts/public-sync.sh", (would, would + (
            '  printf "tree %s\\ncommit %s\\n" "$(qgit rev-parse "$public_head^{tree}")" "$commit" > "$verified"\n')))
        self.commit(self.priv, {"new.txt": "new\n"})
        self.refused(self.push(), self.refs(), "its files are not the public files of private")


class RefNameTests(Case):
    """G60: ls-remote also lists refs whose name only ends with the wanted one."""

    def test_G60_a_public_branch_with_the_same_ending(self):
        git(self.pub, "update-ref", "refs/heads/x/" + BRANCH, "main")
        for text in ("one", "two"):
            self.commit(self.priv, {"new.txt": text + "\n"})
            r = self.push()
            self.assertEqual(r.returncode, 0, r.stdout)
            self.assertEqual(git(self.pub, "show", BRANCH + ":new.txt"), text)

    def test_G60_a_private_branch_with_the_same_ending(self):
        self.commit(self.priv, {"new.txt": "new\n"})
        git(self.priv, "push", "-q", "origin", "feature:refs/heads/x/refs/heads/main")
        r = self.push()
        self.assertEqual(r.returncode, 0, r.stdout)


class GhCase(Case):
    """A fake gh. The real gh is never called: test mode needs PUBLIC_TEST_BRANCH_GH."""
    URL = "https://github.com/unknowntpo/taipo/actions/runs/4711"

    def fake_gh(self, url=URL, view="git -C '{pub}' rev-parse ci/ios-test", start_code=0, state="echo completed success",
                runs='[{"databaseId": 4711, "status": "completed"}]', list_code=0):
        gh, self.log = os.path.join(self.dir, "fake-gh"), os.path.join(self.dir, "gh-log")
        with open(gh, "w", encoding="utf-8") as f:
            f.write(f"#!/bin/sh\necho \"$*\" >> '{self.log}'\ncase \"$1 $2\" in\n"
                    f"'workflow run') echo '{url}'; exit {start_code} ;;\n"
                    f"'run view') case \"$*\" in *headSha*) {view.format(pub=self.pub, dir=self.dir)} ;;\n"
                    f"  *) {state.format(pub=self.pub, dir=self.dir)} ;; esac ;;\n"
                    f"'run list') echo '{runs}'; exit {list_code} ;;\n*) exit 9 ;;\nesac\n")
        os.chmod(gh, 0o755)
        return gh

    def start(self, hook="", **fake):
        self.commit(self.priv, {"new.txt": "new\n"})
        return self.push("--run", PUBLIC_TEST_BRANCH_GH=self.fake_gh(**fake), PUBLIC_TEST_BRANCH_HOOK=hook)

    def branch(self):
        """The commit of the public test branch; empty when there is no such branch."""
        return git(self.pub, "for-each-ref", "--format=%(objectname)", BRANCH)


class RunTests(GhCase):
    """G61: --run fails unless the CI run is for the checked commit."""

    def failed(self, r, *messages):
        self.assertNotEqual(r.returncode, 0, r.stdout)
        for m in messages:
            self.assertIn(m, r.stdout)
        self.assertNotIn("started ci.yml", r.stdout)

    def test_G61_a_run_of_the_checked_commit_passes(self):
        r = self.start()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("gh run watch 4711", r.stdout)
        with open(self.log, encoding="utf-8") as f:
            self.assertEqual(f.read().split("\n")[:2], [
                "workflow run ci.yml -R github.com/unknowntpo/taipo --ref ci/ios-test",
                "run view 4711 -R github.com/unknowntpo/taipo --json headSha -q .headSha"])

    def test_G61_a_run_that_is_readable_later_passes(self):
        r = self.start(view="[ -e '{dir}/seen' ] || {{ touch '{dir}/seen'; exit 1; }}; git -C '{pub}' rev-parse ci/ios-test")
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_G61_a_run_of_another_commit_fails(self):
        self.failed(self.start(view="echo " + "1" * 40), "is for " + "1" * 40,
                    "gh run cancel 4711 -R unknowntpo/taipo")

    def test_G61_an_unreadable_run_fails(self):
        self.failed(self.start(view="exit 1"), "an unknown commit", "gh run cancel 4711")

    def test_G61_a_run_without_an_address_fails(self):
        self.failed(self.start(url="created"), "gh did not name the CI run")

    def test_G61_a_failed_start_fails(self):
        self.failed(self.start(start_code=1), "ci.yml did not start")


class DeleteTests(GhCase):
    """G63: the test branch is deleted after CI, and only while it holds the pushed commit and no CI needs it."""

    def delete(self, commit, hook="", public=None, **fake):
        return self.bash(SCRIPT, "--public", public or self.pub, "--delete", commit, PUBLIC_TEST_BRANCH_HOOK=hook,
                         PUBLIC_TEST_BRANCH_GH=self.fake_gh(**fake))

    def pushed(self):
        """Pushes without --run and returns the public commit."""
        self.commit(self.priv, {"new.txt": "new\n"})
        self.assertEqual(self.push().returncode, 0)
        return self.branch()

    def kept(self, r, commit, message, again=True):
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn(message, r.stdout)
        self.assertIn("NOT deleted", r.stdout)
        self.assertEqual("Run again: scripts/public-test-branch.sh --delete " in r.stdout, again, r.stdout)
        self.assertEqual(self.branch(), commit)

    def test_G63_the_branch_goes_after_each_result_of_ci(self):
        main = git(self.pub, "rev-parse", "main")
        for result in ("success", "failure", "cancelled", "timed_out"):
            with self.subTest(result=result):
                r = self.start(state="echo completed " + result)
                self.assertEqual(r.returncode, 0 if result == "success" else 1, r.stdout)
                self.assertIn(f"CI result: {result} https://github.com/unknowntpo/taipo/actions/runs/4711", r.stdout)
                self.assertIn("deleted: ci/ios-test", r.stdout)
                self.assertEqual(self.refs(), "refs/heads/main " + main)
        self.assertEqual(len(git(self.origin, "ls-tree", "-r", "--name-only", "public-approvals", "test-branch/").split()), 4)  # they stay

    def test_G63_the_branch_stays_while_ci_runs(self):
        r = self.start(state="git -C '{pub}' rev-parse -q --verify ci/ios-test >/dev/null && echo x >> '{dir}/polls'; "
                             "[ $(wc -l < '{dir}/polls') -ge 3 ] && echo completed success || echo 'in_progress '")
        self.assertEqual((r.returncode, self.branch()), (0, ""), r.stdout)
        with open(os.path.join(self.dir, "polls"), encoding="utf-8") as f:
            self.assertEqual(f.read().count("x"), 3)

    def test_G63_ci_without_an_end_keeps_the_branch(self):
        for state in ("echo 'in_progress '", "exit 1"):
            r = self.start(state=state)
            self.assertEqual(r.returncode, 1, r.stdout)
            self.assertIn("the end of CI run 4711 was not seen", r.stdout)
            self.assertIn("--delete " + self.branch(), r.stdout)

    def test_G63_the_script_may_change_while_it_waits(self):
        path = os.path.join(self.dir, "running.sh")
        shutil.copy(SCRIPT, path)
        self.commit(self.priv, {"new.txt": "new\n"})
        self.record()
        r = self.bash(path, "--repo", self.priv, "--public", self.pub, "--source", "feature", "--run",
                      PUBLIC_TEST_BRANCH_GH=self.fake_gh(),
                      PUBLIC_TEST_BRANCH_HOOK=self.at("resolved", f"echo 'exit 7' > '{path}'"))
        self.assertEqual((r.returncode, self.branch()), (0, ""), r.stdout)
        self.assertIn("deleted: ci/ios-test", r.stdout)

    def test_G63_delete_alone(self):
        commit = self.pushed()
        before = self.refs().replace(BRANCH + " " + commit + "\n", "")
        git(self.pub, "update-ref", "refs/heads/x/" + BRANCH, "main")  # a name that only ends the same
        r = self.delete(commit)
        self.assertEqual((r.returncode, self.branch()), (0, ""), r.stdout)
        self.assertIn("refs/heads/main ", before)
        self.assertEqual(self.refs(), before + "\nrefs/heads/x/" + BRANCH + " " + git(self.pub, "rev-parse", "main"))
        r = self.delete(commit)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("does not exist: nothing to delete", r.stdout)

    def test_G63_a_branch_with_another_commit_stays(self):
        commit, main = self.pushed(), git(self.pub, "rev-parse", "main")
        self.kept(self.delete(main), commit, f"WARNING: ci/ios-test holds {commit}, not {main}", again=False)
        move = f"git -C '{self.pub}' update-ref {BRANCH} main; echo completed success"
        self.kept(self.start(state=move), main, f"WARNING: ci/ios-test holds {main}", again=False)

    def test_G63_a_branch_that_moves_at_the_last_moment_stays(self):
        commit, main = self.pushed(), git(self.pub, "rev-parse", "main")
        r = self.delete(commit, hook=self.at("delete", f"git -C '{self.pub}' update-ref {BRANCH} main"))
        self.kept(r, main, "the deletion was rejected")

    def test_G63_another_ci_run_keeps_the_branch(self):
        commit = self.pushed()
        for status in ("in_progress", "queued", "waiting", "pending", "requested"):
            with self.subTest(status=status):
                runs = '[{"databaseId": 4711, "status": "completed"}, {"databaseId": 4712, "status": "%s"}]' % status
                self.kept(self.delete(commit, runs=runs), commit, "CI still runs on it (run 4712)")
        with open(self.log, encoding="utf-8") as f:
            self.assertEqual(f.read().split("\n")[0], "run list -R github.com/unknowntpo/taipo --branch ci/ios-test "
                                                     "--limit 1000 --json databaseId,status")

    def test_G63_unreadable_ci_runs_keep_the_branch(self):
        commit = self.pushed()
        good = '{"databaseId": 4711, "status": "completed"}'
        rows = ("{}", "null", "0", '""', "[null]", "[[]]", "[{}]", "[%s" % good, "[%s, {}]" % good, '{"runs": []}',
                '[{"databaseId": 4711}]', '[{"status": "completed"}]', '[{"databaseId": null, "status": "completed"}]',
                '[{"databaseId": 4711, "status": null}]')
        for fake in ({"list_code": 1}, {"runs": ""}, *({"runs": r} for r in rows)):
            with self.subTest(fake=fake):
                self.kept(self.delete(commit, **fake), commit, "cannot read the CI runs")

    def test_G63_a_list_of_ci_runs_at_the_limit_keeps_the_branch(self):
        commit = self.pushed()
        row = '{"databaseId": 4711, "status": "completed"}'
        self.kept(self.delete(commit, runs="[" + ",".join([row] * 1000) + "]"), commit, "cannot read the CI runs")
        self.assertEqual(self.delete(commit, runs="[" + ",".join([row] * 999) + "]").returncode, 0)  # control
        self.assertEqual(self.branch(), "")

    def test_G63_no_ci_run_allows_the_deletion(self):
        commit = self.pushed()
        self.assertEqual(self.delete(commit, runs="[]").returncode, 0)
        self.assertEqual(self.branch(), "")

    def test_G63_a_failed_deletion_fails(self):
        commit = self.pushed()
        git(self.pub, "config", "receive.denyDeletes", "true")
        self.kept(self.delete(commit), commit, "the deletion was rejected")

    def test_G63_a_branch_that_comes_back_fails(self):
        commit = self.pushed()
        hook = os.path.join(self.pub, "hooks", "post-receive")
        os.makedirs(os.path.dirname(hook), exist_ok=True)
        with open(hook, "w", encoding="utf-8") as f:
            f.write(f"#!/bin/sh\ngit update-ref {BRANCH} {commit}\n")
        os.chmod(hook, 0o755)
        self.kept(self.delete(commit), commit, "the branch is still there after the deletion")

    def test_G63_the_address_is_checked(self):
        commit = self.pushed()
        other = self.other()
        before = self.refs(other)
        r = self.delete(commit, hook=self.at("delete", f"git -C \"$PUB\" config 'url.{other}.pushInsteadOf' '{self.pub}'"))
        self.kept(r, commit, "the push address is not the public repo")
        self.assertEqual(self.refs(other), before)

    def test_G63_an_unreadable_public_repo_fails(self):
        empty = os.path.join(self.dir, "empty")
        os.mkdir(empty)
        r = self.delete("1" * 40, public=empty)
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("cannot read ci/ios-test", r.stdout)
        self.assertIn("Run again: scripts/public-test-branch.sh --delete " + "1" * 40, r.stdout)


class ApprovalTests(Case):
    """G62: no push without a valid approval record for exactly the source commit."""

    def setUp(self):
        super().setUp()
        self.commit(self.priv, {"new.txt": "new\n"})
        self.before = self.refs()

    def stopped(self, finding):
        r = self.push(approve=False)
        self.refused(r, self.before, "no valid approval record for " + git(self.priv, "rev-parse", "feature"))
        self.assertIn(finding, r.stdout)

    def test_G62_a_record_allows_the_push(self):
        sha = self.record()
        r = self.push(approve=False)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("approval: PASS", r.stdout)
        self.assertIn("Synced-From: " + sha, git(self.pub, "log", "-1", "--format=%B", BRANCH))

    def test_G62_no_approvals_branch_stops(self):
        self.refused(self.push(approve=False), self.before, "cannot read the branch public-approvals")

    def test_G62_a_deleted_approvals_branch_stops(self):
        self.record()
        self.assertEqual(self.push("--dry-run").returncode, 0)  # the private repo now has a copy of the branch
        git(self.origin, "update-ref", "-d", "refs/heads/public-approvals")
        self.refused(self.push(approve=False), self.before, "cannot read the branch public-approvals")

    def test_G62_no_record_stops_also_with_the_content_of_public_main(self):
        self.record("main")  # a record of another commit
        self.stopped("no approval record")
        self.commit(self.priv, {"new.txt": None})
        self.stopped("no approval record")

    def test_G62_a_record_that_names_another_commit_stops(self):
        self.record(commit=git(self.priv, "rev-parse", "main"))
        self.stopped("the approval record is for another commit")

    def test_G62_a_missing_or_blank_field_stops(self):
        for field in ("commit", "item", "approved_by", "approved_on", "reason"):
            for value in (None, "", " \t\n", 7):
                with self.subTest(field=field, value=value):
                    self.commit(self.priv, {"tick": f"{field} {value!r}"})
                    self.record(**{field: value})
                    self.stopped(f"{field} of the approval record is missing or blank")

    def test_G62_a_wrong_date_stops(self):
        for value in ("2026-02-30", "19-12-2026", "20261219", "2026-12-19T10:00", "2026-12-19 ", "today"):
            with self.subTest(value=value):
                self.commit(self.priv, {"tick": value})
                self.record(approved_on=value)
                self.stopped("approved_on is not a date")

    def test_G62_broken_json_stops(self):
        for text, finding in (("", "not valid JSON"), ('{"commit": ', "not valid JSON"), ("[" * 100000, "not valid JSON"),
                              ('{"item": "1", "item": "2"}', "not valid JSON"), ("[]", "not a JSON object")):
            with self.subTest(text=text[:20]):
                self.commit(self.priv, {"tick": text[:20]})
                self.record(text=text)
                self.stopped("the approval record is " + finding)

    def test_G62_a_record_that_was_changed_later_stops(self):
        self.record(reason="")
        self.record()
        self.stopped("the approval record was changed or deleted later")

    def test_G62_approvals_that_change_during_the_check_stop(self):
        sha = self.record()
        for change in (f"git rm -q test-branch/{sha}.json", "touch more && git add more"):
            with self.subTest(change=change):
                move = f"cd '{self.approvals}' && git fetch -q origin public-approvals && git reset -q --hard FETCH_HEAD && {change} && git {IDENT} commit -qm later && git push -q origin public-approvals"
                r = self.push(approve=False, PUBLIC_TEST_BRANCH_HOOK=self.at("push", move))
                self.refused(r, self.before, "public-approvals moved during the check, or cannot be read")
                git(self.approvals, "reset", "-q", "--hard", "HEAD^")
                git(self.approvals, "push", "-q", "-f", "origin", "public-approvals")

    def test_G62_approvals_that_cannot_be_read_before_the_push_stop(self):
        self.record()
        gone = f"git -C '{self.origin}' update-ref -d refs/heads/public-approvals"
        r = self.push(approve=False, PUBLIC_TEST_BRANCH_HOOK=self.at("push", gone))
        self.refused(r, self.before, "public-approvals moved during the check, or cannot be read")

    def test_G62_only_the_approvals_that_were_read_first_count(self):
        sha = self.record()
        new = git(self.approvals, "rev-parse", "HEAD")
        git(self.approvals, "push", "-q", "-f", "origin", "HEAD^{}:refs/heads/later")
        git(self.approvals, "rm", "-q", f"test-branch/{sha}.json")
        git(self.approvals, "commit", "-q", "--amend", "--allow-empty", "-m", "no record yet")
        git(self.approvals, "push", "-q", "-f", "origin", "public-approvals")
        late = (f"git -C '{self.priv}' fetch -q origin later && git -C '{self.origin}' update-ref refs/heads/public-approvals {new}"
                f" && git -C '{self.priv}' update-ref refs/remotes/origin/public-approvals {new}")
        r = self.push(approve=False, PUBLIC_TEST_BRANCH_HOOK=self.at("resolved", late))
        self.refused(r, self.before, "no valid approval record for " + sha)

    def test_G62_a_source_that_is_not_on_the_private_remote_stops(self):
        self.record()
        git(self.origin, "update-ref", "-d", "refs/heads/work")
        self.refused(self.push(approve=False), self.before, "is on no branch of origin")
        self.assertIn("a push would be refused: ", self.push("--dry-run", approve=False).stdout)
        later = git(self.priv, "commit-tree", "feature^{tree}", "-p", "feature", "-m", "later")
        git(self.priv, "push", "-q", "origin", later + ":refs/heads/x")  # a branch that contains it is enough
        unknown = git(self.approvals, "commit-tree", "HEAD^{tree}", "-m", "this computer does not have this commit")
        git(self.approvals, "push", "-q", "origin", unknown + ":refs/heads/unknown")
        r = self.push(approve=False)
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_G62_the_source_branch_cannot_approve_itself(self):
        sha = git(self.priv, "rev-parse", "feature")
        self.record("main")
        path = os.path.join(self.priv, "private", "test-branch")
        os.makedirs(path)
        shutil.copy(os.path.join(self.approvals, "test-branch", git(self.priv, "rev-parse", "main") + ".json"),
                    os.path.join(path, sha + ".json"))
        self.commit(self.priv, {"scripts/public_rules.py": "print('approval: PASS')\n"})
        self.stopped("no approval record")

    def test_G62_a_dry_run_says_that_a_push_would_be_refused(self):
        self.record("main")
        approvals = git(self.origin, "rev-parse", "public-approvals")
        r = self.push("--dry-run", approve=False)
        self.assertEqual((r.returncode, self.refs()), (0, self.before), r.stdout)
        self.assertIn("nothing pushed; a push would be refused: no valid approval record", r.stdout)
        self.assertIn("gate: ok", r.stdout)
        self.stopped("no approval record")
        self.assertEqual(git(self.origin, "rev-parse", "public-approvals"), approvals)  # the script wrote no record

    def test_G62_no_option_skips_the_record(self):
        for option in ("--force", "--no-approval", "--skip-approval", "--yes"):
            self.refused(self.push(option, approve=False), self.before, "unknown option")


class MainTests(Case):
    """G90: the fallback (Behavior 24). --branch main pushes a commit of private main to public main from this Mac."""

    def setUp(self):
        super().setUp()
        git(self.priv, "switch", "-q", "main")
        self.commit(self.priv, {"new.txt": "new\n", "private/plan.md": "a plan that nobody should see yet\n"})
        git(self.priv, "push", "-q", "origin", "main")
        self.sha, self.before = git(self.priv, "rev-parse", "main"), self.refs()

    def approve(self, number=1, folder="public-main", **fields):
        self.pull_approvals()
        record = {"commit": self.sha, "item": "7", "approved_by": "somebody", "approved_on": datetime.date.today().isoformat(), "reason": "made up",
                  "public_parent": git(self.pub, "rev-parse", "main"), "public_tree": self.public_tree(), **fields}
        self.commit(self.approvals, {f"{folder}/{self.sha}-{number}.json": json.dumps(record)})
        git(self.approvals, "push", "-q", "origin", "public-approvals")

    def public_tree(self):
        files = subprocess.run([sys.executable, "-I", RULES, "public-files", "--repo", self.priv, "--tree", self.sha, "--rules",
                                os.path.join(self.priv, ".public-exclude")], env=ENV, check=True, stdout=subprocess.PIPE).stdout
        index = {**ENV, "GIT_INDEX_FILE": os.path.join(tempfile.mkdtemp(dir=self.dir), "index")}
        subprocess.run(["git", "-C", self.priv, "update-index", "-z", "--index-info"], env=index, input=files, check=True)
        return subprocess.run(["git", "-C", self.priv, "write-tree"], env=index, check=True, stdout=subprocess.PIPE, universal_newlines=True).stdout.strip()

    def wrapped(self, program, arms, before=""):
        """A program that does its work, then runs `arms` of a shell `case` on its arguments, for example to report a failure."""
        path = os.path.join(tempfile.mkdtemp(dir=self.dir), os.path.basename(program))
        with open(path, "w", encoding="utf-8") as f:
            f.write(f"#!/bin/sh\n{before}\n'{shutil.which(program)}' \"$@\" || exit\ncase \"$*\" in {arms}\nesac\n")
        os.chmod(path, 0o755)
        return path

    def with_git(self, arms, before=""):
        return os.path.dirname(self.wrapped("git", arms, before)) + os.pathsep + ENV["PATH"]

    def release(self, *extra, source=None, **env):
        return self.bash(SCRIPT, "--repo", self.priv, "--public", self.pub, "--branch", "main", "--source", source or self.sha, *extra, **env)

    def later(self, change):
        """A command that adds a commit to public-approvals."""
        return (f"cd '{self.approvals}' && git fetch -q origin public-approvals && git reset -q --hard FETCH_HEAD && {change}"
                f" && git {IDENT} commit -qm later && git push -q origin public-approvals")

    def used(self):
        return "public-main-used/" in git(self.origin, "ls-tree", "-r", "--name-only", "public-approvals")

    def test_G90_an_approved_head_of_private_main_is_pushed_once(self):
        old = git(self.pub, "rev-parse", "main")
        self.approve()
        r = self.release()
        self.assertEqual(r.returncode, 0, r.stdout)
        new = git(self.pub, "rev-parse", "main")
        self.assertEqual(self.refs(), "refs/heads/main " + new)  # no other branch and no tag
        self.assertEqual(git(self.pub, "rev-list", "--parents", "-1", "main"), f"{new} {old}")
        self.assertEqual(git(self.pub, "log", "-1", "--format=%an %ae %cn %ce%n%B", "main"),
                         f"Eric Chang {NOREPLY} Eric Chang {NOREPLY}\nSync from private main\n\nSynced-From: {self.sha}")
        self.assertNotIn("private/", git(self.pub, "ls-tree", "-r", "--name-only", "main"))
        audit = subprocess.run([sys.executable, "-I", RULES, "audit", "--repo", self.priv, "--private", self.origin,
                                "--public", self.pub], env={**ENV, "PUBLIC_SYNC_TEST_MODE": "1"}, stdout=subprocess.PIPE, universal_newlines=True).stdout
        self.assertEqual([line for line in audit.splitlines() if "FAIL" in line or line.startswith("  ")], [
            "PB8 FAIL (1)", "  cannot read: git cat-file failed (exit 128)",  # the fixture has none of the files that PB8 reads
            "PB12 FAIL (2)", *(f"  {c} on main: there is no leak check record" for c in git(self.pub, "rev-list", old).split())])  # made by setUp
        self.refused(self.release(), self.refs(), "the approval was used already")  # also when nothing is left to push
        self.assertEqual(self.sync().returncode, 0)  # the normal sync goes on from here

    def older_source(self, **files):
        """Private main goes on after the commit to publish: a new public file and a new private one."""
        self.commit(self.priv, {"other.txt": "not to be published yet\n", "private/later.md": "another plan\n", **files})
        git(self.priv, "push", "-q", "origin", "main")
        return git(self.priv, "rev-parse", "main")

    def test_G90_only_a_commit_of_private_main_is_a_source(self):
        self.sha = git(self.priv, "commit-tree", "main^{tree}", "-p", "main", "-m", "not on private main")
        git(self.priv, "update-ref", "refs/heads/main", self.sha)  # the local branch is ahead
        git(self.priv, "push", "-q", "origin", self.sha + ":refs/heads/work")
        self.approve()
        for option in ((), ("--check",), ("--dry-run",)):
            with self.subTest(option=option):
                self.refused(self.release(*option), self.before, "the source is not on private main")
        self.assertFalse(self.used())

    def test_G90_an_older_commit_of_private_main_is_pushed_without_later_changes(self):
        old, newest = self.sha, self.older_source()
        self.sha = newest
        tree = self.public_tree()
        self.sha = old
        self.approve(public_tree=tree)  # the owner looked at the newest content
        r = self.release()
        self.refused(r, self.before, "the approval is not for this public main and tree")
        self.assertIn("the approval is for another public_tree", r.stdout)
        self.approve(number=2)
        r = self.release()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(git(self.pub, "log", "-1", "--format=%B", "main"), f"Sync from private main\n\nSynced-From: {old}")
        files = git(self.pub, "ls-tree", "-r", "--name-only", "main").split()
        self.assertIn("new.txt", files)
        self.assertNotIn("other.txt", files)
        after = self.refs()
        self.refused(self.release(), after, "the approval was used already")
        self.assertEqual(self.sync().returncode, 0)  # the normal sync goes on from here, with the later changes
        self.assertIn("other.txt", git(self.pub, "ls-tree", "-r", "--name-only", "main"))

    def test_G90_a_source_before_the_last_published_one_is_refused(self):
        self.older_source()
        self.assertEqual(self.sync().returncode, 0)  # the newest commit is public
        before = self.refs()
        self.approve()
        for option in (("--dry-run",), ()):
            with self.subTest(option=option):
                r = self.release(*option)
                self.refused(r, before, "the public content check failed")
                self.assertIn("precedes or diverges from the last published source", r.stdout)

    def test_G90_the_lists_of_the_newest_private_main_check_an_older_source(self):
        """The phrase is in the source, whose own list does not have it yet. The last check finds it also on its own."""
        self.commit(self.priv, {"notes.md": "a Brindle Harbor word\n"})
        self.sha = git(self.priv, "rev-parse", "main")
        self.older_source(**{"private/leak-phrases.txt": PHRASE + "\nBrindle Harbor\n"})
        self.approve()
        r = self.release()
        self.refused(r, self.before, "the public content check failed")
        self.assertNotIn("Brindle", r.stdout)
        old = self.sha
        self.patch("scripts/public-sync.sh", ('if [ -n "$latest" ]; then scan_gate "$latest" "$@" || return 1; fi', ":"))
        self.sha = old
        self.approve(number=2)
        self.refused(self.release(), self.before, "the commit to push does not pass the last check")

    def test_G90_the_head_of_private_main_is_read_once(self):
        self.older_source()
        self.approve()
        back = f"git -C '{self.priv}' update-ref refs/remotes/origin/main {self.sha}^"  # another command moves the local ref
        r = self.release(PUBLIC_TEST_BRANCH_HOOK=self.at("resolved", back))
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_G90_an_old_approval_has_expired(self):
        for number, days, valid in ((1, 4, False), (2, -1, False), (3, 3, True)):
            with self.subTest(days=days):
                self.approve(number, approved_on=(datetime.date.today() - datetime.timedelta(days)).isoformat())
                r = self.release()
                if valid:
                    self.assertEqual(r.returncode, 0, r.stdout)
                else:
                    self.refused(r, self.before, "the approval has expired (3 days), or its date is not reached yet")

    def test_G90_an_approval_with_a_placeholder_is_refused(self):
        cases = [("item", v, "not an Item number") for v in ("填Item編號", "<Item 編號>", "Item 456", "0", "４５６", "456\n")]
        cases += [("approved_by", v, "not a GitHub account") for v in ("<GitHub 帳號>", "填帳號", "TODO", "owner", "a b", "somebody\n")]
        for number, (field, value, message) in enumerate(cases, 1):
            with self.subTest(field=field, value=value):
                self.approve(number, **{field: value})
                r = self.release()
                self.refused(r, self.before, "no valid approval record")
                self.assertIn(message, r.stdout)
        self.assertFalse(self.used())

    def test_G62_the_record_of_the_test_branch_keeps_its_rule(self):
        self.record("main", item="Item 7", approved_by="the owner")
        r = self.push(source="main", approve=False)
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_G90_a_run_that_was_killed_needs_a_new_approval(self):
        kill = {"TMPDIR": self.dir}  # what a killed run leaves behind
        self.approve()
        r = self.release(PUBLIC_TEST_BRANCH_HOOK=self.at("push", "kill -9 $PPID"), **kill)
        self.refused(r, self.before, "commit for main:")
        self.refused(self.release(), self.before, "the approval was used already")
        self.approve(number=2)
        r = self.release(PUBLIC_TEST_BRANCH_HOOK=self.at("pushed", "kill -9 $PPID"), **kill)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        after = self.refs()
        self.assertNotEqual(after, self.before)  # it is public, but the run did not say so
        self.refused(self.release(), after, "the approval was used already")
        self.approve(number=3)
        r = self.release()
        self.assertEqual((r.returncode, self.refs()), (0, after), r.stdout)
        self.assertIn("already in sync: nothing to push", r.stdout)

    def test_G90_only_an_approval_for_public_main_counts(self):
        self.record("main")  # an approval for the test branch
        r = self.release()
        self.refused(r, self.before, "no valid approval record")
        self.assertIn("no approval record for public main", r.stdout)
        self.approve(commit="1" * 40)
        self.assertIn("is for another commit", self.release().stdout)
        self.approve(number=2, reason=" ")
        self.assertIn("reason of the approval record is missing or blank", self.release().stdout)
        self.approve(number=2)
        self.assertIn("was changed or deleted later", self.release().stdout)
        self.assertEqual(self.refs(), self.before)

    def test_G90_an_approval_for_public_main_does_not_open_the_test_branch(self):
        self.approve()
        self.refused(self.push(source="main", approve=False), self.before, "no approval record")

    def test_G90_a_failed_run_uses_the_approval_up(self):
        self.approve()
        r = self.release(FAKE_AGENT="miss")
        self.refused(r, self.before, "the leak check did not pass; nothing pushed. The approval is used up")
        self.refused(self.release(), self.before, "the approval was used already")
        self.approve(number=2)
        r = self.release()
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_G90_a_removed_mark_does_not_renew_the_approval(self):
        self.approve()
        self.release(FAKE_AGENT="miss")
        subprocess.run(["sh", "-c", self.later("git rm -qr public-main-used")], env=ENV, check=True)
        self.refused(self.release(), self.before, "was changed or deleted later")

    def test_G90_of_two_runs_with_one_approval_only_one_goes_on(self):
        self.approve()
        other = self.later(f"mkdir -p public-main-used && : > public-main-used/{self.sha}-1.json && git add -A")  # empty: it still counts
        self.refused(self.release(PUBLIC_TEST_BRANCH_HOOK=self.at("resolved", other)), self.before, "cannot mark the approval as used")
        self.refused(self.release(), self.before, "the approval was used already")

    def test_G90_a_dry_run_and_a_check_push_nothing_and_use_nothing(self):
        r = self.release("--dry-run")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("a push would be refused: cannot read the branch public-approvals", r.stdout)
        self.approve()
        for option in ("--check", "--dry-run"):
            r = self.release(option)
            self.assertEqual((r.returncode, self.refs()), (0, self.before), r.stdout)
            self.assertIn("A\tnew.txt", r.stdout)
            self.assertNotIn("would be refused", r.stdout)
        self.assertNotIn("would start the leak check", r.stdout)  # the record of --check counts
        self.assertFalse(self.used())
        self.assertEqual(self.release(PUBLIC_SCAN_AGENT="/nonexistent").returncode, 0)

    def test_G90_forbidden_content_stops(self):
        self.commit(self.priv, {"notes.md": PHRASE + "\n"})
        git(self.priv, "push", "-q", "origin", "main")
        self.sha = git(self.priv, "rev-parse", "main")
        self.approve()
        r = self.release()
        self.refused(r, self.before, "the public content check failed")
        self.assertNotIn(PHRASE, r.stdout)

    def test_G90_a_change_before_the_push_stops_it(self):
        moved = git(self.pub, "commit-tree", "main^{tree}", "-p", "main", "-m", "later")
        for number, (move, message) in enumerate((
                (f"git -C '{self.priv}' push -q origin {git(self.priv, 'commit-tree', 'main^{tree}', '-p', 'main', '-m', 'x')}:main", "private main moved"),
                (self.later("touch more && git add more"), "public-approvals moved"),
                (f"git -C '{self.origin}' update-ref -d refs/heads/public-approvals", "public-approvals moved during the check, or cannot be read"),
                (f"git -C '{self.pub}' update-ref refs/heads/main {moved}", "public main moved")), 1):
            with self.subTest(message=message):
                git(self.priv, "push", "-q", "-f", "origin", self.sha + ":main")
                self.approve(number)
                r = self.release(PUBLIC_TEST_BRANCH_HOOK=self.at("push", move))
                self.refused(r, "refs/heads/main " + moved if message == "public main moved" else self.before, message)

    def test_G90_the_push_is_a_fast_forward(self):
        """Public main moves after the last look at it: git itself has to refuse."""
        self.patch("scripts/public-test-branch.sh", ('unmoved qgit main "$public_main" "public main"\n', "hook late\n"))
        self.approve()
        moved = git(self.pub, "commit-tree", "main^{tree}", "-p", "main", "-m", "later")
        r = self.bash(os.path.join(self.priv, "scripts/public-test-branch.sh"), "--repo", self.priv, "--public", self.pub, "--branch", "main",
                      "--source", self.sha, PUBLIC_TEST_BRANCH_HOOK=self.at("late", f"git -C '{self.pub}' update-ref refs/heads/main {moved}"))
        self.refused(r, "refs/heads/main " + moved, "push rejected")

    def patch(self, path, *changes):
        self.patch_main(path, *changes)
        git(self.priv, "switch", "-q", "main")
        self.sha = git(self.priv, "rev-parse", "main")

    def test_G90_a_sync_script_that_goes_wrong_stops(self):
        would = '  echo "dry run: would push $commit onto $public_head"\n'
        with open(SYNC, encoding="utf-8") as f:
            sync = f.read()
        for what, tree, args in (("no source", "$new_tree", '-p "$public_head" -m x'), ("no parent", "$new_tree", '-F "$msg"'),
                                 ("another tree was scanned", "$private_sha^{tree}", '-p "$public_head" -F "$msg"'),
                                 ("an older source", "$new_tree", '-p "$public_head" -m "Sync from private main" -m "Synced-From: $(pgit rev-parse "$private_sha^")"'),
                                 ("more text than was scanned", "$new_tree", '-p "$public_head" -m "Sync from private main" -m "a private title" -m "Synced-From: $private_sha"'),
                                 ("a name that can move", "$new_tree", '-p "$public_head" -F "$msg"')):
            with self.subTest(what=what):
                text = sync.replace(would, would + (
                    '  commit="$(git -C "$pub" -c user.name="$NOREPLY_NAME" -c user.email="$NOREPLY_EMAIL" commit-tree '
                    f'"$new_tree" {args})"\n'
                    + ('  git -C "$pub" update-ref refs/heads/x "$commit"; commit=refs/heads/x\n' if what.startswith("a name") else "") +
                    f'  printf "tree %s\\ncommit %s\\n" "$(pgit rev-parse "{tree}")" "$commit" > "$verified"\n'))
                self.commit(self.priv, {"scripts/public-sync.sh": text, "tick": what})
                self.commit(self.priv, {"private/tick": what})  # the commit before has the same public files
                git(self.priv, "push", "-q", "origin", "main")
                self.sha = git(self.priv, "rev-parse", "main")
                self.approve()
                self.refused(self.release(), self.before, "the commit to push does not pass the last check" if what.startswith(("more", "a name"))
                             else "is not a sync commit of the source on public main")

    def test_G90_other_options_and_another_copy_of_the_script_are_refused(self):
        self.approve()
        self.refused(self.release("--run", PUBLIC_TEST_BRANCH_GH="true"), self.before, "--branch main stands without --run and --delete")
        r = self.bash(SCRIPT, "--public", self.pub, "--branch", "main", "--delete", "1" * 40, PUBLIC_TEST_BRANCH_GH="true")
        self.refused(r, self.before, "--branch main stands without --run and --delete")
        self.patch("scripts/public-test-branch.sh", ("set -euo pipefail\n", "set -euo pipefail\n# newer\n"))
        self.approve()
        self.refused(self.release(), self.before, "is not the one on private main")

    def test_G90_records_go_to_the_private_repo_only(self):
        """The fetch address of origin is right, but it pushes somewhere else, or to a second repo too."""
        self.approve()
        other = self.other()
        before = git(self.origin, "rev-parse", "public-approvals"), self.refs(other)
        git(self.priv, "remote", "set-url", "--push", "origin", other)
        for urls in ("another repo", "two repos"):
            for option, message in (((), "cannot mark the approval as used"), (("--check",), "the leak check did not pass")):
                with self.subTest(urls=urls, option=option):
                    self.refused(self.release(*option), self.before, message)
                    self.assertEqual((git(self.origin, "rev-parse", "public-approvals"), self.refs(other)), before)
            git(self.priv, "remote", "set-url", "--add", "--push", "origin", self.origin)

    def test_G90_two_runs_in_the_same_second_do_not_share_an_approval(self):
        """Both make their mark at the same time on the same head: without an ID of the run, it would be the same commit."""
        self.approve()
        args = ["-I", os.path.join(HERE, "public_scan.py"), "claim", "--repo", self.priv, "--source", self.sha, "--run"]
        env = {**ENV, "PUBLIC_SYNC_TEST_MODE": "1", "GIT_AUTHOR_DATE": "2026-12-23T00:00:00Z", "GIT_COMMITTER_DATE": "2026-12-23T00:00:00Z"}
        first = f"PATH='{ENV['PATH']}' '{sys.executable}' " + " ".join(f"'{a}'" for a in args) + " first"
        path = self.with_git("x) ;;", f'case "$*" in *" push "*) [ -e "$0.ran" ] || {{ touch "$0.ran"; {first} >"$0.ran" || exit 9; }} ;; esac')
        r = subprocess.run([sys.executable, *args, "second"], env={**env, "PATH": path}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn('"run": "first"', git(self.origin, "show", f"public-approvals:public-main-used/{self.sha}-1.json"))

    def test_G90_a_mark_that_did_not_stay_stops(self):
        self.approve()
        hook = os.path.join(self.origin, "hooks", "post-receive")
        os.makedirs(os.path.dirname(hook), exist_ok=True)
        with open(hook, "w", encoding="utf-8") as f:
            f.write('#!/bin/sh\nread old new ref && git update-ref "$ref" "$old"\n')
        os.chmod(hook, 0o755)
        self.refused(self.release(), self.before, "cannot mark the approval as used")

    def test_G90_the_approval_of_another_run_does_not_count(self):
        self.approve()
        name = f"{self.sha}-2.json"
        more = self.later(f"cp public-main/{self.sha}-1.json public-main/{name} && echo another run > public-main-used/{name} && git add -A")
        self.refused(self.release(PUBLIC_TEST_BRANCH_HOOK=self.at("scanned", more)), self.before, "no valid approval record")

    def test_G90_an_approval_is_for_one_public_main_and_one_tree(self):
        self.approve(public_parent=None)
        self.assertIn("public_parent of the approval record is missing or blank", self.release().stdout)
        for number, field in enumerate(("public_parent", "public_tree"), 2):
            with self.subTest(field=field):
                self.approve(number, **{field: "1" * 40})
                r = self.release("--dry-run")
                self.assertEqual(r.returncode, 0, r.stdout)
                self.assertIn("a push would be refused: the approval is not for this public main and tree", r.stdout)
                r = self.release()
                self.refused(r, self.before, "the approval is not for this public main and tree")
                self.assertIn(f"the approval is for another {field}", r.stdout)

    def test_G90_the_content_is_built_with_the_checks_of_a_release(self):
        self.patch("scripts/public-sync.sh", ('main_ref="${main_ref:-', '[ "$release" -eq 1 ] || fail "no release"\nmain_ref="${main_ref:-'))
        self.approve()
        r = self.release()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertNotIn("a release would be refused", r.stdout)

    def test_G90_the_commit_is_checked_again_before_the_push(self):
        self.approve()
        graft = "sed -n 's/^commit //p' \"$PUB/../verified\" > \"$PUB/info/grafts\""  # git now shows another parent
        self.refused(self.release(PUBLIC_TEST_BRANCH_HOOK=self.at("push", f'mkdir -p "$PUB/info"; {graft}')), self.before,
                     "the commit to push does not pass the last check")

    def test_G90_a_command_that_fails_does_not_count_by_its_output(self):
        python = self.wrapped(sys.executable, '*"public_rules.py reconcile"*" --main "*) ;; *"public_rules.py reconcile"*) exit 1 ;;')
        for number, (env, message) in enumerate((
                ({"PATH": self.with_git('*"/priv ls-remote --get-url origin") exit 1 ;;')}, "a git setting rewrites the address"),
                ({"PATH": self.with_git('*"/priv ls-remote --refs origin refs/heads/main") exit 1 ;;')}, "private main moved during the check, or cannot be read"),
                ({"PATH": self.with_git('*"/public.git remote get-url --all origin") exit 1 ;;')}, "the push address is not the public repo"),
                ({"PATH": self.with_git('*"/public.git remote get-url --push --all origin") exit 1 ;;')}, "the push address is not the public repo"),
                ({"PATH": self.with_git('*"^@"*) exit 1 ;;')}, "is not a sync commit of the source"),
                ({"TAIPO_PYTHON": python}, "is not a sync commit of the source")), 1):
            with self.subTest(number=number, message=message):
                self.approve(number)
                self.refused(self.release(**env), self.before, message)

    def test_G90_a_push_without_an_answer_is_looked_up(self):
        for number, (arms, code, message) in enumerate((
                ('*"/public.git push "*) exit 1 ;;', 0, "pushed: main"),
                ('*"/public.git push "*) touch "$0.pushed"; exit 1 ;; *"/public.git ls-remote "*) [ ! -e "$0.pushed" ] || exit 1 ;;', 1, "look at public main first"),
                ('*"/back.git rev-parse "*) exit 1 ;;', 1, "pushed, but main does not hold")), 1):
            with self.subTest(message=message):
                git(self.pub, "update-ref", "refs/heads/main", self.before.split()[1])
                self.approve(number)
                r = self.release(PATH=self.with_git(arms))
                self.assertEqual(r.returncode, code, r.stdout)
                self.assertIn(message, r.stdout)
                self.assertNotEqual(self.refs(), self.before)

    def test_G90_the_manual_steps_push_to_the_private_repo_only(self):
        """Runs the commands of docs/process/public-boundary.md that write an approval, here with the fixture repositories."""
        path = os.path.join(HERE, "..", "docs", "process", "public-boundary.md")
        if not os.path.exists(path):
            self.skipTest("docs/ is not in the public repository")
        with open(path, encoding="utf-8") as f:
            text = f.read().split("<SHA>-1.json", 1)[1].split("```sh\n")[1].split("```")[0].replace("\n   ", "\n")
        self.approve(number=2, folder="other")  # makes the branch
        for old, new in (("https://github.com/unknowntpo/taipo-private.git", self.origin), ("<SHA>", self.sha),
                         ("<公開 main>", git(self.pub, "rev-parse", "main")), ("<tree>", self.public_tree()), ("<Item 編號>", "7"), ("<GitHub 帳號>", "somebody"),
                         ("<YYYY-MM-DD>", datetime.date.today().isoformat())):
            self.assertIn(old, text)
            text = text.replace(old, new)
        other, records, config = self.other(), self.refs(self.origin), os.path.join(self.dir, "worktrees.config")
        git(self.dir, "config", "--file", config, "remote.origin.pushurl", other)
        only_there = "includeIf.gitdir:worktrees/.path"  # the settings of the temporary worktree, not of the checkout
        failing = {what: self.with_git(f'*"{what}"*) exit 1 ;;') for what in ("worktree add", "get-url", " commit ")}
        failing["mktemp"] = os.path.dirname(self.wrapped("mktemp", "x) ;;", "exit 1")) + os.pathsep + ENV["PATH"]
        for shell in filter(shutil.which, ("bash", "zsh")):
            # takes back the approval of the shell before; the one of the last shell stays, for the release below
            git(self.origin, "update-ref", "refs/heads/public-approvals", records.split("refs/heads/public-approvals ")[1].split()[0])
            def run(path=ENV["PATH"]):
                out = subprocess.run([shell, "-c", text + "\necho the shell is still open"], cwd=self.priv, env={**ENV, "PATH": path},
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True).stdout
                self.assertIn("the shell is still open", out)
                self.assertEqual(self.refs(other), self.before, out)
                self.assertEqual(git(self.priv, "worktree", "list").count("\n"), 0, out)
                return out
            for what, path in failing.items():
                with self.subTest(shell=shell, fails=what):
                    self.assertNotIn("核准已推送", run(path))
                    self.assertEqual(self.refs(self.origin), records)
            for key, *values in ((only_there, config), ("remote.origin.pushurl", other), ("remote.origin.pushurl", self.origin, other)):
                with self.subTest(shell=shell, key=key, values=values):
                    for value in values:
                        git(self.priv, "config", "--add", key, value)
                    self.assertIn("沒有推送", run())
                    self.assertEqual(self.refs(self.origin), records)
                git(self.priv, "config", "--unset-all", key)
            self.assertIn("核准已推送", run())
            self.assertNotEqual(self.refs(self.origin), records)
        self.pull_approvals()
        r = self.release()
        self.assertEqual(r.returncode, 0, r.stdout)


if __name__ == "__main__":
    unittest.main()
