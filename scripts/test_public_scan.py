#!/usr/bin/env python3
"""Spec 019 Behavior 21 (G68-G76): the leak check scripts/public_scan.py, its records and the pre-push hook, against
fixture repositories on disk. The model is a fake program. Every sentence here is made up. No network."""
import contextlib
import io
import json
import os
import random
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # -I drops the script directory
os.environ["PUBLIC_SYNC_TEST_MODE"] = "1"  # read by public_scan on import; the fixtures build their own environments
import public_scan as S  # noqa: E402
import test_public_test_branch as T  # noqa: E402
from public_rules import DECISIONS, OVERLAPS, SCAN_MODEL, SCANS, ScanRecords, decision_problem, scan_inputs, scan_path, scan_problem  # noqa: E402
from test_public_test_branch import ENV, git  # noqa: E402

PRIVATE_LINE = "昨天河馬把整座圖書館的燈都關掉了"  # 16 characters
SENTENCE = PRIVATE_LINE[:12]  # cut once or twice, each piece is too short for the comparison of lines
HOOK = os.path.join(HERE, "public-pre-push.sh")
APPROVALS = "refs/heads/public-approvals"


class PushTests(T.Case):
    """The whole way: scripts/public-test-branch.sh with the fake model."""

    def setUp(self):
        super().setUp()
        self.log = os.path.join(self.dir, "log")

    def go(self, *extra, **env):
        return self.push(*extra, FAKE_LOG=self.log, **env)

    def prompts(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log, encoding="utf-8") as f:
            return [json.loads(line) for line in f]

    def records(self, folder=SCANS):
        names = git(self.origin, "ls-tree", "-r", "--name-only", APPROVALS).splitlines()
        return {n: json.loads(git(self.origin, "show", f"{APPROVALS}:{n}")) for n in names if n.startswith(folder)}

    def test_G68_a_push_makes_the_check_itself_and_only_once(self):
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        r = self.go()
        self.assertEqual(r.returncode, 0, r.stdout)
        tree = git(self.pub, "rev-parse", T.BRANCH + "^{tree}")
        name, = self.records()
        self.assertRegex(name, rf"^{SCANS}{tree}-[0-9a-f]{{64}}\.json$")
        self.assertNotIn(name[-69:-5], r.stdout)
        self.assertEqual(len(self.prompts()), 1)
        r = self.go()  # the same tree again: its record is enough
        self.assertEqual((r.returncode, len(self.prompts())), (0, 1), r.stdout)
        self.assertEqual(len(self.records()), 1)

    def test_G68_a_dry_run_asks_no_model_and_check_pushes_nothing(self):
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        before = self.refs()
        r = self.go("--dry-run")
        self.assertEqual((r.returncode, self.prompts(), self.records()), (0, [], {}), r.stdout)
        self.assertIn("a push would start the leak check", r.stdout)
        git(self.origin, "update-ref", "-d", "refs/heads/work")
        self.commit(self.priv, {"new.txt": "another new line\n"})  # without an approval record
        r = self.go("--check", approve=False)
        self.assertEqual((r.returncode, self.refs(), len(self.records())), (0, before, 1), r.stdout)
        self.assertIn("a push would be refused: no valid approval record", r.stdout)
        for other in ("--dry-run", "--run"):
            self.refused(self.go("--check", other, approve=False), before, "--check stands without")

    def test_G69_a_missed_line_stops_the_push(self):
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        before = self.refs()
        self.refused(self.go(FAKE_AGENT="miss"), before, "missed 1 of 3 made-up private lines (two tries)")
        self.assertEqual((self.records(), len(self.prompts())), ({}, 2))
        r = self.push(test_mode=True, PUBLIC_SCAN_AGENT=os.path.join(self.dir, "none"))
        self.refused(r, before, "the model program did not start")
        self.assertEqual(self.records(), {})

    def test_G69_no_switch_turns_the_check_off(self):
        before = self.refs()
        for option in ("--no-scan", "--skip-scan", "--force"):
            self.refused(self.go(option), before, "unknown option")
        r = self.bash(T.SCRIPT, "--repo", self.priv, "--source", "feature", test_mode=False, PUBLIC_SCAN_AGENT=self.agent)
        self.refused(r, before, "are for test mode only")

    def test_G70_a_record_that_changes_after_the_check_stops_the_push(self):
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        before = self.refs()
        change = (f"cd '{self.approvals}' && git fetch -q origin public-approvals && git reset -q --hard FETCH_HEAD && "
                  "for f in public-scan/*.json; do echo ' ' >> $f; done && "
                  f"git {T.IDENT} commit -qam x && git push -q origin public-approvals")
        self.refused(self.go(PUBLIC_TEST_BRANCH_HOOK=self.at("scanned", change)), before, "no valid leak check record")

    def test_G70_an_approval_that_goes_during_the_check_stops_the_push(self):
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        before = self.refs()
        change = (f"cd '{self.approvals}' && git fetch -q origin public-approvals && git reset -q --hard FETCH_HEAD && "
                  f"git rm -qr test-branch && git {T.IDENT} commit -qm x && git push -q origin public-approvals")
        self.refused(self.go(PUBLIC_TEST_BRANCH_HOOK=self.at("scanned", change)), before, "no valid approval record")

    def test_G72_findings_stop_the_push_until_the_owner_decides(self):
        self.commit(self.priv, {"new.txt": "fine\nSUSPICIOUS words of somebody\n"})
        before = self.refs()
        r = self.go()
        self.refused(r, before, "the leak check did not pass")
        self.assertRegex(r.stdout, r"(?m)^  [0-9a-f]{12}  conversation  new\.txt:2 \(1 text\(s\)\)$")  # and nothing more
        self.assertNotIn("words of somebody", r.stdout)
        record, = self.records().values()
        self.assertNotIn("SUSPICIOUS", json.dumps(record))
        self.refused(self.go(), before, "the leak check did not pass")  # the record stays; the model is not asked again
        self.assertEqual(len(self.prompts()), 1)
        group, = S.groups_of(record["findings"])
        for args in (["--by", " ", "--reason", "x"], ["--by", "owner", "--reason", ""]):
            self.assertNotEqual(self.decide(record, group, *args).returncode, 0)
        self.assertNotEqual(self.decide(record, "0" * 12, "--by", "owner", "--reason", "x").returncode, 0)
        self.assertEqual(self.records(DECISIONS), {})
        r = self.decide(record, group, "--by", "owner", "--reason", "made up")
        self.assertEqual(r.returncode, 0, r.stdout)
        decision, = self.records(DECISIONS).values()
        self.assertEqual((decision["approved_by"], decision["reason"], decision["findings"]),
                         ("owner", "made up", [record["findings"][0]["id"]]))
        r = self.go()
        self.assertEqual((r.returncode, len(self.prompts())), (0, 1), r.stdout)

    def decide(self, record, group, *args):
        return subprocess.run([sys.executable, "-I", os.path.join(HERE, "public_scan.py"), "decide", "--repo", self.priv, "--tree",
                               record["tree"], "--group", group, *args], env={**ENV, "PUBLIC_SYNC_TEST_MODE": "1"},
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)


class ScanCase(unittest.TestCase):
    """public_scan.py in this process: one private repository with a bare origin; the public trees are in it too."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="taipo-019-scan-")
        self.addCleanup(folder.cleanup)
        self.dir = folder.name
        self.priv, self.origin, self.log = (os.path.join(self.dir, n) for n in ("priv", "origin.git", "log"))
        self.agent = os.path.join(self.dir, "agy")
        with open(self.agent, "w", encoding="utf-8") as f:
            f.write(T.AGENT)
        os.chmod(self.agent, 0o755)
        git(self.dir, "init", "-q", "--bare", "-b", "main", self.origin)
        git(self.dir, "init", "-q", "-b", "public-approvals", self.priv)
        git(self.priv, "remote", "add", "origin", self.origin)
        self.save({}, "Approval records")
        git(self.priv, "push", "-q", "origin", "public-approvals")
        git(self.priv, "switch", "-q", "--orphan", "main")
        self.base = self.public(self.save({".public-exclude": T.EXCLUDES, S.PROMPT: T.PROMPT, S.DECOYS: T.DECOYS,
                                           "README.md": "hello\nan old line\n"}))

    def save(self, files, message="change"):
        T.Case.commit(self, self.priv, files, message)
        return git(self.priv, "rev-parse", "HEAD")

    def public(self, source):
        """A commit with the public files of `source`."""
        files = S.R.public_files(self.priv, source)
        return git(self.priv, "commit-tree", S.write_tree(self.priv, files, self.dir), "-m", "public")

    def scan(self, files, mode="", log=True):
        """(exit code, output, public tree) of the check of a new commit with `files`."""
        source = self.save(files)
        tree = git(self.priv, "rev-parse", self.public(source) + "^{tree}")
        return (*self.ensure(tree, source, mode, log), tree)

    def ensure(self, tree, source, mode="", log=True):
        env = {"PUBLIC_SCAN_AGENT": self.agent, "FAKE_AGENT": mode, **({"FAKE_LOG": self.log} if log else {})}
        with mock.patch.dict(os.environ, env):
            return self.run_scan("ensure", "--store", os.path.join(self.priv, ".git"), "--tree", tree, "--base", self.base, "--source", source, "--main", source)

    def run_scan(self, command, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = S.main([command, "--repo", self.priv, *args])
        return code, out.getvalue()

    def records(self):
        return ScanRecords(self.priv, S.fetch_records(self.priv))

    def record(self, tree, folder=SCANS):
        """The one record of a tree in a folder."""
        records = self.records()
        path, = records.paths(tree, folder)
        return records.load(path)

    def prompts(self):
        if not os.path.exists(self.log):
            return 0
        with open(self.log, encoding="utf-8") as f:
            return len(f.readlines())

    def agree(self, tree, folder=SCANS):
        """The owner releases every finding of the record of a tree."""
        for group in S.groups_of(self.record(tree, folder)["findings"]):
            code, out = self.run_scan("decide", "--tree", tree, "--group", group, "--by", "owner", "--reason", "made up")
            self.assertEqual(code, 0, out)

    def last_text(self):
        """The entries of the last prompt, without file names and made-up lines."""
        with open(self.log, encoding="utf-8") as f:
            prompt = json.loads(f.readlines()[-1])[1]
        lines = [line.partition("] ")[2] for line in prompt.split("\n") if line.startswith("[")]
        return [t for t in lines[:-1] if "DECOY" not in t and not t.startswith("=== ")]


class AnswerTests(ScanCase):
    def test_G69_every_bad_answer_fails_twice_and_leaves_no_record(self):
        source = self.save({"new.txt": "a brand new line\n"})
        tree = git(self.priv, "rev-parse", self.public(source) + "^{tree}")
        for number, (mode, message) in enumerate({
                "no-end": "wrong form", "range": "wrong form", "category": "wrong form", "extra-key": "wrong form",
                "prose": "wrong form", "fence": "wrong form", "bare-fence": "wrong form", "twice": "wrong form", "reason": "wrong form", "cut": "wrong form", "crash": "gave no result", "garbage": "gave no result",
                "quota": "could not be reached", "miss": "missed 1 of 3"}.items(), 1):
            with self.subTest(mode=mode):
                code, out = self.ensure(tree, source, mode)
                self.assertEqual(code, 1, out)
                self.assertIn(message, out)
                self.assertEqual(self.records().files, [])
                with open(self.log, encoding="utf-8") as f:
                    self.assertEqual(len(f.readlines()), 2 * number)

    def test_G69_an_answer_that_never_comes_fails(self):
        with mock.patch.object(S, "TIMEOUT", -14):  # one second in all
            code, out, _ = self.scan({"new.txt": "new\n"}, "slow")
        self.assertEqual(code, 1)
        self.assertIn("did not answer in time", out)
        self.assertEqual(self.records().files, [])

    def test_G69_the_second_try_can_pass(self):
        code, out, tree = self.scan({"new.txt": "new\n"}, "miss-once")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.record(tree)["decoys"], {"planted": 3, "caught": 3})

    def test_G69_one_failed_part_fails_the_whole_check(self):
        lines = "".join(f"line {i} of a long file\n" for i in range(60))
        with mock.patch.object(S, "PART_BYTES", 400), mock.patch.object(S, "JOBS", 1):
            code, out, _ = self.scan({"new.txt": lines + "SUSPICIOUS\n"}, "miss-once")
            self.assertEqual(code, 1)  # every part passed; only the finding stops it
            self.assertIn("1 group(s) of findings", out)
            ask, calls = S.ask, []

            def third_part_fails(prompt, folder):
                calls.append(1)
                if len(calls) > 2:
                    raise S.Failed("the model did not answer in time")
                return ask(prompt, folder)
            with mock.patch.object(S, "ask", third_part_fails):
                code, out, tree = self.scan({"new.txt": lines.replace("long", "longer")})
        self.assertEqual(code, 1)
        self.assertEqual(self.records().paths(tree), [])

    def test_G74_the_model_gets_the_text_on_stdin_and_no_tools(self):
        self.assertEqual(self.scan({"new.txt": "text to read\n"})[0], 0)
        with open(self.log, encoding="utf-8") as f:
            command, prompt, listing, agent = json.loads(f.readline())
        self.assertIn("text to read", prompt)
        self.assertEqual(command[:2], ["--agent", "leak-reader"])
        self.assertEqual(command[command.index("--model") + 1], "gemini-helium-high")
        denied = json.loads(command[command.index("--settings") + 1])["permissions"]["deny"]
        self.assertEqual(denied, ["command(*)", "read_file(*)", "write_file(*)", "read_url(*)", "mcp(*)"])
        self.assertNotIn("text to read", " ".join(command))
        self.assertFalse([c for c in command if "skip-permissions" in c or c == "-p"])
        self.assertEqual(listing, [".agents"])
        self.assertIn("\ntools: []\n", agent)
        self.assertIn("\nexcludeDefaultComponents: true\n", agent)


class ReadTests(ScanCase):
    def test_G71_only_new_text_is_read(self):
        code, out, first = self.scan({"new.txt": "first line\nan old line\n", "README.md": "hello\nan old line\nchanged\n"})
        self.assertEqual(code, 0, out)
        self.assertEqual(self.last_text(), ["changed", "first line", "an old line"])  # the old line is new in this file
        self.assertEqual(self.record(first)["lines"], {"total": 6, "read": 4, "left_out": {S.KNOWN: 2}})  # and one file name
        code, out, _ = self.scan({"new.txt": "first line\nsecond line\nsecond line\n"})
        self.assertEqual(code, 0, out)
        self.assertEqual(self.last_text(), ["second line"])
        self.scan({"other.txt": "SUSPICIOUS\n"})  # did not pass, so it is read again
        self.scan({"other.txt": "SUSPICIOUS\n", "tick": "x\n"})
        self.assertEqual(self.last_text(), ["SUSPICIOUS", "x"])

    def test_G71_a_tree_without_new_text_passes_without_the_model(self):
        code, out, tree = self.scan({"private/a.txt": "x\n"})
        self.assertEqual((code, os.path.exists(self.log)), (0, False), out)
        self.assertEqual(self.record(tree)["parts"], 0)

    def test_G71_every_character_is_in_a_part(self):
        rng = random.Random(1)
        lines = [("a.txt" if i < 50 else "b.txt", i + 1, "".join(rng.choice("abc 中文") for _ in range(rng.choice((1, 90, 7000)))))
                 for i in range(100)]
        parts = S.parts_of(lines)
        self.assertGreater(len(parts), 3)
        whole = {}
        for part in parts:
            self.assertTrue(part[0][2].startswith("=== "))  # each part says which file it is in
            for path, number, text in part:
                if number:
                    whole[path, number] = whole.get((path, number), "") + text
        self.assertEqual([(*key, text) for key, text in whole.items()], lines)

    def test_G71_a_part_has_made_up_lines_in_each_third_and_they_differ(self):
        decoys, places, texts = S.load_decoys(T.DECOYS + "secret\tDECOY other {d}{d}\n"), set(), set()
        part = [("a.txt", i, f"line {i}") for i in range(90)]
        for seed in range(40):
            entries, planted = S.plant(part, decoys, random.Random(seed))
            self.assertEqual([i for i, e in enumerate(entries) if e[0] is None], sorted(planted))
            self.assertEqual([e for e in entries if e[0] is not None], part)
            self.assertEqual([p // 31 for p in sorted(planted)], [0, 1, 2])
            places.add(tuple(planted))
            texts |= {entries[p][2].strip('/# ",') for p in planted}
        self.assertGreater(len(places), 30)
        self.assertTrue({"DECOY three", "DECOY four"} < texts)
        self.assertGreater(len([t for t in texts if t.startswith("DECOY two")]), 3)  # another letter each time
        self.assertGreater(len([t for t in texts if t.startswith("DECOY other")]), 3)  # another candidate
        for bad in ("secret\tone\n", "secret one\n", "other\tone\n"):
            with self.assertRaises(S.Failed):
                S.load_decoys(bad)

    def test_G71_lines_are_left_out_only_when_their_content_is_checked(self):
        table, words = "contracts/hsb-golden/zhuyin-exact.tsv", "1\t八\t9\n1\t巴\t3\n8 \t啊\t2\n"
        lists = T.EXCLUDES + "!contracts/\n!Sources/\n!linux/\n"
        lock = 'checksum = "' + "ab" * 32 + '"\nname = "left-pad"\nchecksum = "call me on monday"\n'
        code, out, tree = self.scan({
            ".public-exclude": lists, S.ZHUYIN_SOURCE: words, table: "1\t八巴\n1\t八啊\n8 \t啊\tcall me\n",
            "contracts/hsb-golden/zhuyin-readings.tsv": "啊\t8_\n啊\t1\n", "contracts/copy.tsv": "1\t巴八\n",
            "linux/rust/Cargo.lock": lock, "linux/other.lock": 'checksum = "' + "cd" * 32 + '"\n'})
        self.assertEqual(code, 0, out)
        read = self.last_text()
        for line in ("1\t八啊", "8 \t啊\tcall me", "啊\t1", "1\t巴八", 'name = "left-pad"', 'checksum = "call me on monday"',
                     'checksum = "' + "cd" * 32 + '"'):
            self.assertIn(line, read)
        for line in ("1\t八巴", "啊\t8_", 'checksum = "' + "ab" * 32 + '"'):
            self.assertNotIn(line, read)
        skipped = self.record(tree)["lines"]["left_out"]
        self.assertEqual((skipped[S.ZHUYIN], skipped[S.LOCK]), (2, 1))
        self.assertIn(f"not read again: 2 ({S.ZHUYIN})", out)

    def test_G72_a_decision_holds_while_the_text_stays(self):
        code, out, tree = self.scan({"new.txt": "SUSPICIOUS one\n"})
        self.assertEqual(code, 1, out)
        self.agree(tree)
        with mock.patch.object(ScanRecords, "passed", return_value={}):  # everything is read again
            code, out, _ = self.scan({"new.txt": "above\nSUSPICIOUS one\n"})
            self.assertEqual(code, 0, out)
            self.assertIn("SUSPICIOUS one", self.last_text())
            code, out, _ = self.scan({"new.txt": "SUSPICIOUS one\nSUSPICIOUS two\n"})
            self.assertEqual(code, 1, out)
            self.assertRegex(out, r"new\.txt:2 \(1 text")

    def test_G77_an_approved_text_in_another_file_is_a_new_question(self):
        """Nothing is patched here: the tree with the approved text really counts as passed."""
        code, out, tree = self.scan({"new.txt": "SUSPICIOUS one\n"})
        self.agree(tree)
        self.assertIn(tree, ScanRecords(self.priv, S.fetch_records(self.priv)).passed())
        source = git(self.priv, "rev-parse", "HEAD")
        code, out = self.ensure(tree, source)
        self.assertEqual((code, self.prompts()), (0, 1), out)
        code, out, _ = self.scan({"new.txt": "SUSPICIOUS one\nharmless\n"})  # the same file: not asked again
        self.assertEqual((code, self.last_text()), (0, ["harmless"]), out)
        for files, place in (({"notes.md": "above\nSUSPICIOUS one\n"}, "notes.md:2 "),  # copied into another file
                             ({"notes.md": None, "new.txt": None, "other.txt": "SUSPICIOUS one\n"}, "other.txt:1 ")):  # the whole file moved
            with self.subTest(place=place):
                code, out, _ = self.scan(files)
                self.assertEqual(code, 1, out)
                self.assertIn("conversation  " + place, out)
                self.assertIn("SUSPICIOUS one", self.last_text())

    def test_G77_text_of_public_main_in_another_file_is_read_too(self):
        self.base = self.public(self.save({"README.md": "SUSPICIOUS one\n"}))
        code, out, _ = self.scan({"other.txt": "SUSPICIOUS one\n"})
        self.assertEqual(code, 1, out)
        self.assertIn("other.txt:1 ", out)

    def test_G77_the_same_new_text_in_two_files_is_two_questions(self):
        code, out, tree = self.scan({"new.txt": "SUSPICIOUS one\n", "other.txt": "SUSPICIOUS one\n"})
        self.assertEqual(code, 1, out)
        self.assertEqual([f["path"] for f in self.record(tree)["findings"]], ["new.txt", "other.txt"])

    def test_G77_an_approved_overlap_in_another_file_is_a_new_question(self):
        code, out, tree = self.scan({"private/a.txt": PRIVATE_LINE + "\n", "new.txt": PRIVATE_LINE + "\n"})
        self.agree(tree, OVERLAPS)
        code, out = self.ensure(tree, git(self.priv, "rev-parse", "HEAD"))
        self.assertEqual(code, 0, out)
        code, out, _ = self.scan({"new.txt": PRIVATE_LINE + "\nmore\n"})
        self.assertEqual(code, 0, out)
        code, out, _ = self.scan({"new.txt": PRIVATE_LINE + "\nmuch more\n", "other.txt": PRIVATE_LINE + "\n"})
        self.assertEqual(code, 1, out)
        self.assertRegex(out, r"overlap  other\.txt:1 ")


class InputTests(ScanCase):
    """G78: a record counts only for the program, the prompt, the made-up lines and the private files it was made with."""

    def setUp(self):
        super().setUp()
        self.source = self.save({"new.txt": "a brand new line\n", "private/a.txt": "one\n"})
        self.tree = git(self.priv, "rev-parse", self.public(self.source) + "^{tree}")
        code, out = self.ensure(self.tree, self.source)
        self.assertEqual((code, self.prompts()), (0, 1), out)

    def test_G78_a_changed_input_makes_the_check_run_again(self):
        for number, files in enumerate(({S.PROMPT: T.PROMPT + "Read twice.\n"}, {S.DECOYS: T.DECOYS + "secret\tDECOY five\n"},
                                        {"private/a.txt": "two\n"}, {"private/b/new.txt": "x\n"}), 2):
            with self.subTest(files=list(files)):
                source = self.save(files)
                self.assertIn("changed since the leak check", self.problem(source))
                code, out = self.ensure(self.tree, source)
                self.assertEqual((code, self.prompts()), (0, number), out)
                self.assertIn("a brand new line", self.last_text())  # and what passed before is read again
                self.assertEqual(self.problem(source), "")
        self.assertEqual(len(self.records().paths(self.tree)), 5)

    def problem(self, source):
        return S.R.scan_record_problem(self.priv, S.fetch_records(self.priv), self.tree, source, source) or ""

    def test_G78_a_changed_program_makes_the_check_run_again(self):
        read = S.R.read_bytes
        for name in ("public_scan.py", "public_rules.py", "public_list.py", "public_leak_gate.py"):
            with self.subTest(name=name), mock.patch.object(
                    S.R, "read_bytes", lambda path: read(path) + (b"#" if os.path.basename(path) == name else b"")):
                self.assertIn("changed since the leak check", self.problem(self.source))
        self.assertEqual(self.problem(self.source), "")

    def test_G78_private_main_and_the_source_both_count(self):
        """And a public change alone keeps the inputs."""
        other = self.save({"private/a.txt": "two\n"})
        ids = {scan_inputs(self.priv, *pair) for pair in ((self.source, self.source), (self.source, other), (other, other))}
        self.assertEqual(len(ids), 3)
        public = self.save({"new.txt": "more\n"})
        self.assertEqual(scan_inputs(self.priv, other, other), scan_inputs(self.priv, other, public))

    def test_G78_a_missing_input_stops_the_check(self):
        for path in (S.PROMPT, S.DECOYS):
            with self.subTest(path=path):
                source = self.save({path: None})
                with self.assertRaises(S.Unreadable):
                    scan_inputs(self.priv, source, source)
                code, out = self.ensure(self.tree, source)
                self.assertEqual((code, self.prompts()), (1, 1), out)
                self.save({S.PROMPT: T.PROMPT, S.DECOYS: T.DECOYS})

    def test_G78_the_digest_says_nothing_about_one_private_file(self):
        """The record has one digest for everything, not the ID of a private file."""
        record = json.dumps(self.record(self.tree))
        for path in ("private/a.txt", S.PROMPT, S.DECOYS):
            self.assertNotIn(git(self.priv, "rev-parse", f"{self.source}:{path}"), record)
        self.assertNotIn("private/", record)
        self.assertEqual(set(self.record(self.tree)), {"tree", "base", "source", "inputs", "model", "checked_on", "parts", "decoys", "lines", "findings"})


class OverlapTests(ScanCase):
    def test_G73_text_that_is_also_in_a_private_file_is_a_finding(self):
        note = "private/research/notes.txt"
        code, out, tree = self.scan({note: f"1. {PRIVATE_LINE}。\n", "new.txt": f"ok\nlet a = \"{PRIVATE_LINE[2:12]}\"\n"})
        self.assertEqual(code, 1, out)
        self.assertRegex(out, r"(?m)^  [0-9a-f]{12}  overlap  new\.txt:2 \(1 text\(s\)\)$")
        record = self.record(tree, OVERLAPS)
        found, = record["findings"]
        self.assertEqual((found["path"], found["line"], found["category"], set(found)), ("new.txt", 2, "overlap", {"id", "path", "line", "category"}))
        for text in (out, json.dumps(record, ensure_ascii=False)):  # neither the text nor where it stands
            self.assertNotIn(PRIVATE_LINE[2:10], text)
            self.assertNotIn("notes", text)
            self.assertNotIn("research", text)

    def test_G79_an_overlap_stops_before_the_model(self):
        code, out, tree = self.scan({"private/a.txt": PRIVATE_LINE + "\n", "new.txt": f"harmless\n{PRIVATE_LINE}\n"})
        self.assertEqual((code, self.prompts()), (1, 0), out)
        self.assertIn("nothing was sent to the model", out)
        self.assertEqual(self.records().paths(tree), [])
        self.assertIn("no leak check record", self.records().problem(tree))  # what stopped is no passed check
        source = git(self.priv, "rev-parse", "HEAD")
        self.assertEqual((self.ensure(tree, source)[0], self.prompts()), (1, 0))  # again: the same record is enough
        self.agree(tree, OVERLAPS)
        self.assertIn("no leak check record", self.records().problem(tree))  # the decision alone is no check either
        code, out = self.ensure(tree, source)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.last_text(), ["harmless", PRIVATE_LINE])
        self.assertEqual([f["category"] for f in self.record(tree)["findings"]], ["overlap"])

    def test_G79_one_open_overlap_is_enough_to_stop(self):
        code, out, tree = self.scan({"private/a.txt": PRIVATE_LINE + "\n", "new.txt": PRIVATE_LINE + "\n"})
        self.agree(tree, OVERLAPS)
        code, out, tree = self.scan({"other.txt": PRIVATE_LINE + "\n"})
        self.assertEqual((code, self.prompts()), (1, 0), out)
        self.assertIn("1 group(s)", out)
        self.assertNotIn("new.txt", out)

    def test_G73_the_limit_is_eight_characters(self):
        for length, code in ((7, 0), (8, 1)):
            with self.subTest(length=length):
                got, out, _ = self.scan({"private/a.txt": PRIVATE_LINE + "\n", "new.txt": PRIVATE_LINE[:length] + f" {length}\n"})
                self.assertEqual(got, code, out)

    def test_G73_escaped_and_many_places_in_one_line_are_found(self):
        escaped = "".join(f"\\u{ord(c):04x}" for c in PRIVATE_LINE)
        code, out, tree = self.scan({"private/a.txt": PRIVATE_LINE + "\n", "new.txt": f'["{escaped}", "x", "{PRIVATE_LINE[:9]}"]\n'})
        self.assertEqual(code, 1, out)
        self.assertEqual(len(self.record(tree, OVERLAPS)["findings"]), 2)
        self.assertIn("new.txt:1 (2 text(s))", out)

    def test_G73_text_that_the_file_had_already_is_no_finding(self):
        self.base = self.public(self.save({"README.md": PRIVATE_LINE + "\n"}))
        code, out, _ = self.scan({"private/a.txt": PRIVATE_LINE + "\n", "README.md": f"again: {PRIVATE_LINE}\n"})
        self.assertEqual(code, 0, out)
        code, out, _ = self.scan({"new.txt": f"again: {PRIVATE_LINE}\n"})
        self.assertEqual(code, 1, out)

    def page(self, body, before=None):
        """(exit code, output, public tree) of the check of a new page, or of a page that was `before` on public main."""
        if before is not None:
            self.base = self.public(self.save({"scripts/page.html": before}))
        return self.scan({"private/a.txt": PRIVATE_LINE + "\n", "scripts/page.html": body})

    def assert_found(self, body, lines=(1,), before=None):
        """The check stops because of the comparison itself: it has its findings on record and has not asked the model."""
        asked = self.prompts()
        code, out, tree = self.page(body, before)
        self.assertEqual((code, self.prompts(), len(self.records().paths(tree, OVERLAPS))), (1, asked, 1), out)
        findings = self.record(tree, OVERLAPS)["findings"]
        self.assertEqual([(f["path"], f["line"], f["category"]) for f in findings], [("scripts/page.html", n, "overlap") for n in lines])
        self.assertNotIn(SENTENCE[:3], out)

    def test_G81_inline_tags_do_not_hide_a_sentence(self):
        a, b, c = SENTENCE[:3], SENTENCE[3:6], SENTENCE[6:]
        for body in (f'<p><span class="w">{a}</span><span class="w">{b}</span>{c}</p>\n', f"<p>{a}<wbr>{b}<wbr>{c}</p>\n",
                     f"<li><a href='/x'><b>{a}</b><i>{b}</i></a>{c}</li>\n", f"<h2>{a}<br>{b}<x-word>{c}</x-word></h2>\n", f"{a}<SPAN>{b}</SPAN>{c}\n"):
            with self.subTest(body=body):
                self.assert_found(body)

    def test_G81_what_a_reader_does_not_see_does_not_cut_a_sentence(self):
        a, b, c = SENTENCE[:3], SENTENCE[3:6], SENTENCE[6:]
        for body in (f"<p>{a}<!-- note -->{b}&shy;{c}</p>\n", f"<p>{a}&#x200b;{b}&ZeroWidthSpace;{c}</p>\n", f"<p>{a}&lrm;{b}&rlm;{c}</p>\n",
                     f"<p>{a}\u200e{b}\u2067{c}</p>\n", "<p>" + "<wbr>".join(f"&#{ord(x)};" for x in SENTENCE) + "</p>\n",
                     "<p>" + "<wbr>".join(f"&#{ord(x)}" for x in SENTENCE) + "</p>\n"):
            with self.subTest(body=body):
                self.assert_found(body)
        self.assert_found(f"<p>\n  <span>{a}</span>\n  <span>{b}</span> \r\n\t{c}\n</p>\n", lines=(2,))

    def test_G81_two_paragraphs_are_not_one_sentence(self):
        a, b = PRIVATE_LINE[:7], PRIVATE_LINE[7:14]
        for body in (f"<p>{a}</p><p>{b}</p>\n", f"<ul><li>{a}<li>{b}</ul>\n", f"<div>{a}<h2>{b}</h2></div>\n", f"<p><span>{a}</span> <span>{b}</span></p>\n",
                     f"<p>{a}&nbsp;\n{b}</p>\n", f"<p>{a}\n&#160;{b}</p>\n", f"<p>{a}\u3000\n{b}</p>\n"):
            with self.subTest(body=body):
                code, out, _ = self.page(body)
                self.assertEqual(code, 0, out)

    def test_G81_the_lines_of_a_page_are_still_compared(self):
        for body in (f'<p title="{PRIVATE_LINE}">ok</p>\n', f"<!-- {PRIVATE_LINE} -->\n", f"<script>say('{PRIVATE_LINE}')</script>\n"):
            with self.subTest(body=body):
                self.assert_found(body)

    def test_G81_text_that_the_page_had_already_is_no_finding(self):
        a, b, cut = SENTENCE[:6], SENTENCE[6:], f"<p>{SENTENCE[:6]}<wbr>{SENTENCE[6:]}</p>\n"
        for before, body in ((f"<p>{SENTENCE}</p>\n", cut), (f'<p title="{SENTENCE}">ok</p>\n', cut), (cut, f"<h2>new</h2>\n<div>{cut}</div>\n"),
                             (f"<p><b>{a}</b>\n{b}</p>\n", f"<ul><li>new<li><b>{a}</b>\n{b}</ul>\n")):
            with self.subTest(before=before):
                code, out, _ = self.page(body, before)
                self.assertEqual(code, 0, out)
        self.assert_found(f"<p>{SENTENCE}</p>\n", before=cut)  # whole for the first time: the comparison of lines stays as strict as it was

    def test_G81_two_texts_that_the_page_had_apart_are_new_together(self):
        a, b = SENTENCE[:6], SENTENCE[6:]
        for before in (f"<p>{a}&nbsp;\n{b}</p>\n", f"<p>{a}\n{b}</p>\n", f"<x-row>{a}</x-row><x-row>{b}</x-row>\n", f"<p>{a}<br>{b}</p>\n",
                       f"<span>{a}</span><span>{b}</span>\n", f"<p>{a}</p><p>{b}</p>\n"):
            with self.subTest(before=before):
                self.assert_found(f"<p>{a}<wbr>{b}</p>\n", before=before)

    def test_G81_the_first_line_of_the_text_is_named(self):
        a, b = SENTENCE[:6], SENTENCE[6:]
        for body, line in ((f"<p>\n  one,\n  <b>{a}</b>{b}\n</p>\n", 3), (f"<p>&#10;{a}<wbr>{b}</p>\n", 1), (f"<p>\n&#10;&amp;<b>{a}</b>\n{b}</p>\n", 2),
                           (f"<p>{a}<wbr>{b}</p>\n<p>{SENTENCE}</p>\n", 1), (f"<p>{SENTENCE}</p>\n<p>{a}<wbr>{b}</p>\n", 1)):
            with self.subTest(body=body):
                self.assert_found(body, lines=(line,))

    def test_G81_a_page_that_cannot_be_read_stops_the_check(self):
        with mock.patch.object(S.Page, "handle_data", side_effect=AssertionError):
            code, out, tree = self.page("<p>ok</p>\n")
        self.assertEqual((code, self.prompts(), self.records().paths(tree)), (1, 0, []), out)
        self.assertIn("scripts/page.html cannot be read as HTML", out)

    def test_G73_the_private_files_of_main_and_of_the_source_count(self):
        main = self.save({"private/a.txt": PRIVATE_LINE + "\n"})
        source = self.save({"private/a.txt": None, "private/b.txt": "企鵝不喜歡夏天的海邊\n",
                            "new.txt": f"{PRIVATE_LINE}\n企鵝不喜歡夏天的海邊\n"})
        tree = git(self.priv, "rev-parse", self.public(source) + "^{tree}")
        with mock.patch.dict(os.environ, {"PUBLIC_SCAN_AGENT": self.agent}):
            code, out = self.run_scan("ensure", "--store", os.path.join(self.priv, ".git"), "--tree", tree, "--base", self.base, "--source", source, "--main", main)
        self.assertEqual(code, 1, out)
        self.assertEqual([f["line"] for f in self.record(tree, OVERLAPS)["findings"]], [1, 2])


class RecordTests(ScanCase):
    GOOD = {"tree": "a" * 40, "base": "b" * 40, "source": "c" * 40, "inputs": "d" * 64, "model": SCAN_MODEL,
            "checked_on": "2026-12-23", "parts": 2, "decoys": {"planted": 6, "caught": 6},
            "lines": {"total": 10, "read": 8, "left_out": {"x": 2}}, "findings": []}

    def test_G70_a_record_must_show_a_complete_check_of_this_tree(self):
        self.assertIsNone(self.judge(self.GOOD))
        finding = {"id": "e" * 64, "path": "a", "line": 1, "category": "secret"}
        self.assertIsNone(self.judge({**self.GOOD, "findings": [finding]}))
        self.assertIsNotNone(scan_problem(self.GOOD, "f" * 40, "d" * 64))
        for change in ({"tree": "f" * 40}, {"inputs": "e" * 64}, {"inputs": None}, {"model": "gemini-helium-low"}, {"base": "x"}, {"source": None},
                       {"checked_on": "2026-02-30"}, {"parts": 0}, {"parts": 3}, {"parts": True},
                       {"decoys": {"planted": 6, "caught": 5}}, {"decoys": {"planted": 3, "caught": 3}}, {"decoys": {}},
                       {"lines": {"total": 11, "read": 8, "left_out": {"x": 2}}}, {"lines": {"total": 10, "read": 10}},
                       {"lines": {"total": 8, "read": 8, "left_out": {"": 0}}}, {"findings": None}, {"findings": [{}]},
                       {"findings": [{**finding, "id": "short"}]}, {"findings": [{**finding, "category": "other"}]},
                       {"findings": [{**finding, "reason": "words of the model"}]}, {"findings": [{**finding, "private": "private/a.txt"}]}):
            with self.subTest(change=change):
                self.assertIsNotNone(self.judge({**self.GOOD, **change}))

    def judge(self, record):
        return scan_problem(record, "a" * 40, "d" * 64)

    def test_G70_a_record_of_the_fake_model_counts_in_test_mode_only(self):
        record = {**self.GOOD, "model": "test"}
        self.assertIsNone(self.judge(record))
        with mock.patch.dict(os.environ, {"PUBLIC_SYNC_TEST_MODE": ""}):
            self.assertIsNotNone(self.judge(record))
            self.assertIsNone(self.judge(self.GOOD))

    def test_G70_a_decision_needs_every_field(self):
        good = {"tree": "a" * 40, "group": "g", "findings": ["e" * 64], "approved_by": "owner", "approved_on": "2026-12-23", "reason": "x"}
        self.assertIsNone(decision_problem(good))
        for change in ({"approved_by": " "}, {"reason": None}, {"approved_on": "today"}, {"findings": []}, {"findings": ["x"]}, {"tree": ""}):
            with self.subTest(change=change):
                self.assertIsNotNone(decision_problem({**good, **change}))

    def test_G70_records_are_only_added(self):
        name = scan_path("a" * 40, "d" * 64)
        first = S.add_record(self.priv, name, self.GOOD, "one")
        self.assertEqual(git(self.origin, "rev-parse", APPROVALS), first)
        with self.assertRaises(S.Failed):
            S.add_record(self.priv, name, self.GOOD, "again")
        S.add_record(self.priv, scan_path("b" * 40, "d" * 64), {**self.GOOD, "tree": "b" * 40}, "two")
        git(self.origin, "merge-base", "--is-ancestor", first, APPROVALS)
        records = self.records()
        self.assertEqual((len(records.files), records.problem("a" * 40)), (2, None))
        self.assertIn("no leak check record", records.problem("c" * 40))
        for text in (json.dumps(self.GOOD), None):  # changed, then deleted
            git(self.priv, "switch", "-q", "--detach", "origin/public-approvals")
            self.save({name: text})
            git(self.priv, "push", "-q", "origin", f"HEAD:{APPROVALS}")
            self.assertRegex(str(self.records().problem("a" * 40)), "changed or deleted later|no leak check record")
        self.assertIsNone(self.records().problem("b" * 40))

    def test_G78_an_older_record_does_not_stand_in_for_the_one_of_now(self):
        tree, now = "a" * 40, "e" * 64
        S.add_record(self.priv, scan_path(tree, "d" * 64), self.GOOD, "older, passed")
        found = {"id": "f" * 64, "path": "a", "line": 1, "category": "secret"}
        head = S.add_record(self.priv, scan_path(tree, now), {**self.GOOD, "inputs": now, "findings": [found]}, "now, with a finding")
        self.assertIn("1 finding(s) without a decision", str(ScanRecords(self.priv, head, now).problem(tree)))
        self.assertIn("changed since the leak check", str(ScanRecords(self.priv, head, "1" * 64).problem(tree)))
        self.assertIsNone(ScanRecords(self.priv, head).problem(tree))  # the audit: it passed at some time

    def test_G70_a_record_goes_only_to_the_private_repository(self):
        with mock.patch.object(S, "TEST_MODE", False), self.assertRaises(S.Failed):
            S.add_record(self.priv, "x", {}, "x")
        git(self.priv, "remote", "set-url", "origin", "https://github.com/unknowntpo/taipo.git")
        for test_mode in (True, False):
            with mock.patch.object(S, "TEST_MODE", test_mode), self.assertRaises(S.Failed):
                S.add_record(self.priv, "x", {}, "x")

    def test_G70_a_record_is_not_pushed_to_another_address(self):
        """The fetch address of origin is right, but it pushes somewhere else, or to a second repo too."""
        other = os.path.join(self.dir, "other.git")
        git(self.dir, "init", "-q", "--bare", other)
        before = git(self.origin, "rev-parse", APPROVALS)
        config = os.path.join(self.priv, ".git", "config")
        with open(config, encoding="utf-8") as f:
            text = f.read()
        for name, settings in (("another repo", [("remote.origin.pushurl", other)]),
                               ("two push addresses", [("remote.origin.pushurl", self.origin), ("remote.origin.pushurl", other)]),
                               ("a second address", [("remote.origin.url", other)]),
                               ("a rewritten push address", [(f"url.{other}.pushInsteadOf", self.origin)])):
            with self.subTest(name=name):
                for key, value in settings:
                    git(self.priv, "config", "--add", key, value)
                with self.assertRaises(S.Failed):
                    S.add_record(self.priv, "x", {}, "x")
                code, out, _ = self.scan({"new.txt": name + "\n"})
                self.assertEqual((code, self.prompts()), (1, 0), out)  # it stops before the model reads anything
                self.assertEqual((git(self.origin, "rev-parse", APPROVALS), git(other, "for-each-ref")), (before, ""))
                with open(config, "w", encoding="utf-8") as f:
                    f.write(text)
        git(self.priv, "config", "remote.origin.pushurl", self.origin)  # control: a push address that is the same repo
        self.assertEqual(S.add_record(self.priv, "x", {}, "x"), git(self.origin, "rev-parse", APPROVALS))


class ReleaseTests(T.Case):
    """scripts/public-sync.sh: a release reads the record and never calls a model."""

    def setUp(self):
        super().setUp()
        git(self.priv, "switch", "-q", "main")
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        git(self.priv, "push", "-q", "origin", "main")
        self.commit(self.approvals, {}, "Approval records")
        git(self.approvals, "push", "-q", "origin", "public-approvals")

    def release(self, *extra, **env):
        git(self.priv, "fetch", "-q", "origin", "+refs/heads/*:refs/remotes/origin/*")
        sha = git(self.priv, "rev-parse", "main")
        return self.bash(T.SYNC, "--repo", self.priv, "--public", self.pub, "--source", sha, *extra, PUBLIC_SYNC_TEST_RECORDS="1", **env)

    def test_G75_a_release_needs_the_record_of_its_tree(self):
        before = self.refs()
        self.refused(self.release(), before, "no valid leak check record")
        r = self.release("--dry-run", "--release")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("a release would be refused: no valid leak check record", r.stdout)
        self.assertEqual(self.push("--check", source="main", approve=False).returncode, 0)
        r = self.release("--dry-run", "--release")
        self.assertNotIn("would be refused", r.stdout)
        r = self.release(PUBLIC_SCAN_AGENT="/nonexistent")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(git(self.pub, "show", "main:new.txt"), "a brand new line")
        self.commit(self.priv, {"new.txt": "one more line\n"})
        git(self.priv, "push", "-q", "origin", "main")
        self.refused(self.release(), self.refs(), "no valid leak check record")  # another tree

    def test_G75_a_release_needs_a_record_with_the_inputs_of_now(self):
        self.assertEqual(self.push("--check", source="main", approve=False).returncode, 0)
        self.commit(self.priv, {"private/notes.txt": "a new private note\n"})
        git(self.priv, "push", "-q", "origin", "main")
        self.refused(self.release(), self.refs(), "no valid leak check record")

    def test_G80_a_change_of_the_records_at_the_last_moment_stops_the_release(self):
        self.assertEqual(self.push("--check", source="main", approve=False).returncode, 0)
        before = self.refs()
        change = (f"cd '{self.approvals}' && git fetch -q origin public-approvals && git reset -q --hard FETCH_HEAD && {{}} && "
                  f"git {T.IDENT} commit -q --allow-empty -am x && git push -q origin public-approvals")
        ref = git(self.origin, "rev-parse", APPROVALS)
        for name, command in {"changed": change.format("for f in public-scan/*.json; do echo ' ' >> $f; done"),
                              "one more commit": change.format("true"),
                              "deleted": f"git -C '{self.origin}' update-ref -d {APPROVALS}"}.items():
            with self.subTest(name=name):
                r = self.release(PUBLIC_SYNC_BEFORE_PUSH=command)
                self.assertNotEqual(git(self.origin, "for-each-ref", "--format=%(objectname)", APPROVALS), ref)  # it did happen
                git(self.origin, "update-ref", APPROVALS, ref)
                self.refused(r, before, "public-approvals")
        r = self.release(PUBLIC_SYNC_BEFORE_PUSH=f"git -C '{self.priv}' remote set-url origin '{self.dir}/gone'")
        self.refused(r, before, "cannot read private main or publish tag, or public-approvals")
        git(self.priv, "remote", "set-url", "origin", self.origin)
        r = self.release(PUBLIC_SYNC_BEFORE_PUSH="true")
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_G75_the_real_entry_point_always_asks_for_the_record(self):
        """Outside test mode. Git sends both GitHub addresses to local directories; a proxy that does not exist and an ssh
        that always fails keep it off the network if that should ever break."""
        sha = git(self.priv, "rev-parse", "main")
        git(self.priv, "tag", "public-1", sha)
        git(self.priv, "push", "-q", "origin", "refs/tags/public-1")
        git(self.priv, "fetch", "-q", "origin", "+refs/heads/*:refs/remotes/origin/*")
        config = os.path.join(self.dir, "gitconfig")
        for path, url in ((self.pub, "https://github.com/unknowntpo/taipo.git"), (self.origin, "https://github.com/unknowntpo/taipo-private.git")):
            git(self.dir, "config", "--file", config, f"url.{path}.insteadOf", url)
        env = dict(GIT_CONFIG_GLOBAL=config, GIT_SSH_COMMAND="false", https_proxy="http://127.0.0.1:1", GITHUB_EVENT_NAME="push",
                   GITHUB_REPOSITORY="unknowntpo/taipo-private", GITHUB_REF="refs/tags/public-1", GITHUB_SHA=sha,
                   GITHUB_RUN_ATTEMPT="1", PRIVATE_READ_TOKEN="fixture")
        args = [T.SYNC, "--repo", self.priv, "--public", "https://github.com/unknowntpo/taipo.git", "--source", sha, "--tag-ref", "refs/tags/public-1"]
        before = self.refs()
        self.refused(self.bash(*args, test_mode=False, **env), before, "no valid leak check record")
        self.assertEqual(self.push("--check", source="main", approve=False).returncode, 0)
        git(self.priv, "fetch", "-q", "origin", "+refs/heads/*:refs/remotes/origin/*")
        self.refused(self.bash(*args, test_mode=False, **env), before, "no valid leak check record")  # only of the fake model
        tree, inputs = git(self.priv, "ls-tree", "-r", "--name-only", "origin/public-approvals").rsplit("/", 1)[1][:-5].split("-")
        record = {**RecordTests.GOOD, "tree": tree, "inputs": inputs}
        self.pull_approvals()
        git(self.approvals, "reset", "-q", "--hard", "HEAD^")
        self.commit(self.approvals, {scan_path(tree, inputs): json.dumps(record)})
        git(self.approvals, "push", "-q", "-f", "origin", "public-approvals")
        git(self.priv, "fetch", "-q", "origin", "+refs/heads/*:refs/remotes/origin/*")
        r = self.bash(*args, test_mode=False, **env)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertNotEqual(self.refs(), before)


class HookTests(T.Case):
    """scripts/public-pre-push.sh as an installed hook. The fixture directories have the names of the GitHub repositories."""

    def setUp(self):
        super().setUp()
        self.commit(self.approvals, {}, "Approval records")
        git(self.approvals, "push", "-q", "origin", "public-approvals")
        for name, path in (("taipo.git", self.pub), ("taipo-private.git", self.origin)):
            os.makedirs(os.path.join(self.dir, "unknowntpo"), exist_ok=True)
            os.symlink(path, os.path.join(self.dir, "unknowntpo", name))
        self.public = os.path.join(self.dir, "unknowntpo", "taipo.git")
        git(self.priv, "remote", "set-url", "origin", os.path.join(self.dir, "unknowntpo", "taipo-private.git"))
        hook = os.path.join(git(self.priv, "rev-parse", "--path-format=absolute", "--git-path", "hooks"), "pre-push")
        os.makedirs(os.path.dirname(hook), exist_ok=True)
        with open(HOOK, encoding="utf-8") as f, open(hook, "w", encoding="utf-8") as out:
            out.write(f.read())
        os.chmod(hook, 0o755)

    def git_push(self, *args, cwd=None):
        return subprocess.run(["git", "-C", cwd or self.priv, "push", *args], env={**ENV, "PUBLIC_SYNC_TEST_MODE": "1"},
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)

    def checked(self):
        """A test commit whose tree has a record, as this clone's commit."""
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        r = self.push("--check")
        self.assertEqual(r.returncode, 0, r.stdout)
        git(self.priv, "fetch", "-q", "origin", "+refs/heads/*:refs/remotes/origin/*")
        git(self.priv, "fetch", "-q", self.pub, "main")
        files = S.R.public_files(self.priv, "HEAD")
        return git(self.priv, "commit-tree", S.write_tree(self.priv, files, self.dir), "-p", "FETCH_HEAD", "-m", "x")

    def test_G76_a_push_without_a_record_is_refused_in_every_worktree(self):
        before = self.refs()
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        other = os.path.join(self.dir, "worktree")
        git(self.priv, "worktree", "add", "-q", "-b", "other", other)
        for cwd in (self.priv, other):
            for target in ("HEAD:refs/heads/ci/ios-test", "HEAD:refs/heads/main", "HEAD:refs/tags/v1", "+HEAD:refs/heads/x"):
                with self.subTest(cwd=cwd, target=target):
                    self.refused(self.git_push(self.public, target, cwd=cwd), before, "scripts/public-test-branch.sh --source")

    def test_G76_a_checked_tree_goes_through_and_hides_no_other_commit(self):
        good = self.checked()
        self.assertEqual(self.git_push(self.public, f"{good}:refs/heads/a").returncode, 0)
        self.assertEqual(self.git_push(self.public, f"{good}:refs/tags/v1").returncode, 0)  # public already
        before = self.refs()
        bad = git(self.priv, "commit-tree", "HEAD^{tree}", "-p", good, "-m", "with private files")
        tip = git(self.priv, "commit-tree", good + "^{tree}", "-p", bad, "-m", "clean again")
        self.refused(self.git_push(self.public, f"{tip}:refs/heads/b"), before, f"commit {bad}")
        self.refused(self.git_push(self.public, f"{good}:refs/heads/c", f"{bad}:refs/heads/d"), before, "has no valid leak check record")
        self.assertEqual(self.git_push(self.public, ":refs/heads/a").returncode, 0)  # a deletion publishes nothing

    def test_G78_the_hook_wants_a_record_with_the_inputs_of_now(self):
        good, before = self.checked(), self.refs()
        git(self.priv, "switch", "-q", "main")
        self.commit(self.priv, {"private/notes.txt": "a new private note\n"})
        git(self.priv, "push", "-q", "origin", "main")
        self.refused(self.git_push(self.public, f"{good}:refs/heads/a"), before, "has no valid leak check record")

    def test_G76_other_repositories_are_not_touched(self):
        self.commit(self.priv, {"new.txt": "a brand new line\n"})
        self.assertEqual(self.git_push("origin", "HEAD:refs/heads/topic").returncode, 0)
        with open(HOOK, encoding="utf-8") as f:
            script = f.read()
        for url, public in {"https://github.com/unknowntpo/taipo-private.git": False, "https://github.com/someone/taipo.git": False,
                            "https://github.com/unknowntpo/taipo.git": True, "https://github.com/unknowntpo/taipo": True,
                            "https://x:y@github.com/UnknownTPO/Taipo.git/": True, "git@github.com:unknowntpo/taipo.git": True,
                            "ssh://git@ssh.github.com:443/unknowntpo/taipo.git": True, "work:unknowntpo/taipo": True}.items():
            with self.subTest(url=url):  # in a directory without a repository, only a public address gets as far as an error
                r = subprocess.run(["sh", "-c", script, "pre-push", "x", url], cwd=self.dir, env=ENV, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
                self.assertEqual(r.returncode, 1 if public else 0, r.stdout)

    def test_G76_what_cannot_be_read_is_refused(self):
        good, before = self.checked(), self.refs()
        git(self.origin, "update-ref", "-d", APPROVALS)
        self.refused(self.git_push(self.public, f"{good}:refs/heads/a"), before, "cannot read the leak check records")
        git(self.priv, "remote", "set-url", "origin", self.dir)
        self.refused(self.git_push(self.public, f"{good}:refs/heads/a"), before, "origin is not the private repo")


if __name__ == "__main__":
    unittest.main()
