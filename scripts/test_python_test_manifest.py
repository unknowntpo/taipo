#!/usr/bin/env python3
"""Spec 019 Behavior 20 (G67): unit tests for scripts/python_test_manifest.py and its list.

Run: python3 -I scripts/test_python_test_manifest.py
"""
import ast
import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True  # no scripts/__pycache__ (it embeds the local path; leak gate G19)
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


M, PL = load("python_test_manifest"), load("public_list")
FILE = "scripts/test_made_up.py"
SUITE = """\
import sys
import unittest
class ATests(unittest.TestCase):
    def test_one(self):
        print("noise", file=sys.stderr)
    def test_two(self):
        \"\"\"A description, which unittest prints instead of the name.\"\"\"
        for i in range(2):
            with self.subTest(i=i):
                self.assertLess(i, 2)
class BTests(unittest.TestCase):
    def test_three(self):
        print("skipped: made up", file=sys.stderr)
if __name__ == "__main__":
    unittest.main()
"""
ENTRY = {"cases": ["ATests.test_one", "ATests.test_two", "BTests.test_three"]}
ONE = '        print("noise", file=sys.stderr)\n'
SHA = "0123456789abcdef" * 2 + "01234567"
RUN = 51000000001
LINUX = {"commit": SHA, "run": RUN, "attempt": 1, "job": "public-boundary"}  # where a record is made
MAC = {**LINUX, "job": "core"}


class Case(unittest.TestCase):
    def folder(self, text):
        d = tempfile.TemporaryDirectory(prefix="taipo-manifest-")
        self.addCleanup(d.cleanup)
        os.mkdir(os.path.join(d.name, "scripts"))
        with open(os.path.join(d.name, FILE), "w", encoding="utf-8") as f:
            f.write(text)
        return d.name

    def run_suite(self, text=SUITE, entry=ENTRY, public=False, **kwargs):
        """(problems, what was printed) of `run` on a made-up test file."""
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            found = M.run(FILE, {FILE: entry}, self.folder(text), public, **{"source": LINUX, **kwargs})
        return found, out.getvalue()


class RunTests(Case):
    def test_G67_the_listed_cases_pass(self):
        found, out = self.run_suite()
        self.assertEqual(found, [])
        name = f"linux {FILE} *"
        start, record = out.splitlines()
        self.assertEqual(start, "@@python-suite-start " + name)
        self.assertTrue(record.startswith("@@python-suite {"))
        self.assertEqual(json.loads(record[len("@@python-suite "):]), {
            **LINUX, "suite": name, "public": False, "ran": 3, "ok": True, "cases": dict.fromkeys(ENTRY["cases"], "passed")})

    def test_G67_one_class_for_a_named_caller(self):
        found, out = self.run_suite(test_class="ATests", caller="g1MadeUp()")
        self.assertEqual(found, [])
        record = json.loads(out.splitlines()[1][len("@@python-suite "):])
        self.assertEqual((record["suite"], record["ran"], sorted(record["cases"])), (f"g1MadeUp() {FILE} ATests", 2, ENTRY["cases"][:2]))
        self.assertEqual(self.run_suite(test_class="CTests"), ([f"{FILE} has no listed class CTests"], ""))
        self.assertEqual(self.run_suite(caller="a b"), (["the caller or the class is not a name"], ""))

    def test_G67_a_record_names_its_source(self):
        github = {"GITHUB_ACTIONS": "true", "GITHUB_RUN_ID": str(RUN), "GITHUB_RUN_ATTEMPT": "2", "GITHUB_JOB": "core"}
        for env, want in ((github, {"run": RUN, "attempt": 2, "job": "core"}),
                          ({**github, "GITHUB_ACTIONS": ""}, {"run": 0, "attempt": 0, "job": "local"})):
            with self.subTest(want=want), mock.patch.dict(os.environ, env):
                record = json.loads(self.run_suite(source=None)[1].splitlines()[1][len("@@python-suite "):])
                self.assertEqual({key: record[key] for key in want}, want)
                self.assertRegex(record["commit"], "^[0-9a-f]{40}$")

    def test_G67_a_case_that_runs_twice_fails(self):
        twice = SUITE.replace('if __name__', """def load_tests(loader, tests, pattern):
    return unittest.TestSuite([tests, loader.loadTestsFromTestCase(BTests)])
if __name__""")
        found, out = self.run_suite(twice)
        self.assertEqual(found, ["a case ran twice"])
        self.assertIn('"ok": false', out)

    def test_G67_a_missing_an_extra_or_a_skipped_case_fails(self):
        skip = '        self.skipTest("made up")\n'
        cases = {
            "removed": (SUITE.replace("def test_one", "def one"), "listed but did not run: ATests.test_one"),
            "added": (SUITE.replace("class BTests", "    def test_new(self):\n        pass\nclass BTests"),
                      "ran but is not listed: ATests.test_new"),
            "skipped": (SUITE.replace(ONE, skip), "skipped, and the skip is not listed: ATests.test_one"),
            "decorator": (SUITE.replace("    def test_one", '    @unittest.skip("made up")\n    def test_one'),
                          "skipped, and the skip is not listed: ATests.test_one"),
            "one-subtest": (SUITE.replace("self.assertLess(i, 2)", 'self.skipTest("x") if i else None'),
                            "skipped, and the skip is not listed: ATests.test_two"),
            "failed": (SUITE.replace(ONE, "        self.fail()\n"), "failed, not passed: ATests.test_one"),
            "one-subtest-failed": (SUITE.replace("(i, 2)", "(i, 1)"), "failed, not passed: ATests.test_two"),
            "expected-failure": (SUITE.replace("    def test_one", "    @unittest.expectedFailure\n    def test_one").replace(
                ONE, "        self.fail()\n"), "failed, not passed: ATests.test_one"),
        }
        for name, (text, message) in cases.items():
            with self.subTest(name=name):
                self.assertNotEqual(text, SUITE)
                found, out = self.run_suite(text)
                self.assertEqual(found, [message])
                self.assertIn('"ok": false', out)

    def test_G67_a_class_that_skips_or_fails_as_a_whole_fails(self):
        for body in ('raise unittest.SkipTest("made up")', "raise ValueError"):
            with self.subTest(body=body):
                found, _ = self.run_suite(SUITE.replace("class BTests(unittest.TestCase):\n",
                                                        f"class BTests(unittest.TestCase):\n    @classmethod\n    def setUpClass(cls):\n        {body}\n"))
                self.assertIn("listed but did not run: BTests.test_three", found)
                self.assertTrue(any("outside a case" in p for p in found), found)

    def test_G67_a_listed_skip_is_only_for_a_public_checkout(self):
        entry = {**ENTRY, "skips": {"public": {"ATests.test_one": "public-copy"}}}
        skips = SUITE.replace(ONE, '        self.skipTest("made up")\n')
        self.assertEqual(self.run_suite(skips, entry, public=True)[0], [])
        self.assertEqual(self.run_suite(skips, entry)[0], ["skipped, and the skip is not listed: ATests.test_one"])
        self.assertEqual(self.run_suite(SUITE, entry, public=True)[0], ["passed, not skipped: ATests.test_one"])

    def test_G67_the_command_line_fails_for_a_file_that_is_not_listed(self):
        r = subprocess.run([sys.executable, "-I", os.path.join(HERE, "python_test_manifest.py"), "run", FILE],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 1)
        self.assertIn("is not in the list", r.stderr)

    def test_G67_no_list_or_an_unclear_repository_fails(self):
        with self.assertRaises(M.ManifestError):
            M.load(os.path.join(self.folder(SUITE), "none.json"))
        with mock.patch.dict(os.environ, TAIPO_REPOSITORY="made-up"), self.assertRaises(M.ManifestError):
            M.run(FILE, {FILE: ENTRY}, self.folder(SUITE))


class ListTests(unittest.TestCase):
    """The list is public, so it may hold nothing but names that are already in public test files."""

    def test_G67_the_format_has_no_room_for_other_text(self):
        good = {FILE: {"cases": ["ATests.test_one"]}}
        self.assertEqual(M.parse(json.dumps(good)), good)
        bad = {
            "private-path": {"private/x/test_a.py": {"cases": ["ATests.test_one"]}},
            "docs-path": {**good, "docs/test_a.py": {"cases": ["ATests.test_one"]}},
            "parent-path": {"scripts/../private/test_a.py": {"cases": ["ATests.test_one"]}},
            "home-path": {FILE: {"cases": ["/made/up/home"]}},
            "free-text": {FILE: {"cases": ["ATests.test_one because of a plan"]}},
            "not-ascii": {FILE: {"cases": ["ATests.test_企鵝"]}},
            "reason": {FILE: {"cases": ["ATests.test_one"], "reason": "made up"}},
            "comment": {"_comment": "made up", **good},
            "no-cases": {FILE: {"cases": []}},
            "twice": {FILE: {"cases": ["ATests.test_one", "ATests.test_one"]}},
            "subtest": {FILE: {"cases": ["ATests.test_one (i=1)"]}},
            "skip-of-an-unknown-case": {FILE: {"cases": ["ATests.test_one"], "skips": {"public": {"ATests.test_two": "public-copy"}}}},
            "skip-with-a-sentence": {FILE: {"cases": ["ATests.test_one"], "skips": {"public": {"ATests.test_one": "a made-up plan is missing"}}}},
            "skip-of-another-repository": {FILE: {"cases": ["ATests.test_one"], "skips": {"other": {}}}},
            "skip-as-a-list": {FILE: {"cases": ["ATests.test_one"], "skips": ["ATests.test_one"]}},
            "commit": {FILE: {"cases": ["ATests.test_one"], "commit": SHA}},
            "empty": {},
        }
        for name, data in bad.items():
            with self.subTest(name=name), self.assertRaises(M.ManifestError):
                M.parse(json.dumps(data))
        with self.assertRaises(M.ManifestError):
            M.parse('{"scripts/test_a.py": {"cases": ["ATests.test_one"]}, "scripts/test_a.py": {"cases": ["ATests.test_two"]}}')

    def test_G67_every_name_is_in_a_public_file(self):
        paths = None
        if os.path.exists(os.path.join(ROOT, PL.LIST)):  # the private repository
            with open(os.path.join(ROOT, PL.LIST), encoding="utf-8") as f:
                paths = PL.parse(f.read())
            self.assertFalse(paths.rule("private/x.py", public=True))
        for file, entry in M.load().items():
            with self.subTest(file=file):
                if paths:
                    self.assertTrue(paths.rule(file, public=True))
                with open(os.path.join(ROOT, file), encoding="utf-8") as f:
                    tree = ast.parse(f.read())
                names = {f"{c.name}.{d.name}" for c in tree.body if isinstance(c, ast.ClassDef)
                         for d in c.body if isinstance(d, ast.FunctionDef)}
                self.assertEqual(set(entry["cases"]) - names, set())

    def test_G67_every_test_file_is_listed(self):
        self.assertEqual(M.file_problems(M.load()), [])
        with tempfile.TemporaryDirectory(prefix="taipo-manifest-") as d:
            for file in M.OTHER_FILES | {FILE, "scripts/test_new.py", "scripts/helper.py"}:
                open(os.path.join(d, os.path.basename(file)), "w").close()
            self.assertEqual(M.file_problems({FILE: ENTRY}, d), ["a test file that is not listed: scripts/test_new.py"])
            os.remove(os.path.join(d, "test_new.py"))
            os.remove(os.path.join(d, os.path.basename(FILE)))
            self.assertEqual(M.file_problems({FILE: ENTRY}, d), [f"listed, but there is no such file: {FILE}"])

    def test_G67_every_suite_of_core_is_listed(self):
        with open(os.path.join(ROOT, "Tests/TaipoDevTests/PublicSyncTests.swift"), encoding="utf-8") as f:
            source = f.read()
        used = {"scripts/" + name for name in re.findall(r'"(test_\w+\.py)"', source)}
        self.assertEqual(M.LINUX_ONLY, {"scripts/test_public_scan.py"})
        self.assertEqual(used & M.LINUX_ONLY, set())
        self.assertEqual(used | M.LINUX_ONLY, set(M.load()))
        self.assertEqual(M.CORE_SUITES, core_suites(source))
        for _, file, test_class in M.CORE_SUITES:
            self.assertTrue(M.cases_of(M.load()[file], test_class), (file, test_class))


    def test_G67_a_file_only_for_linux_is_still_expected_there(self):
        manifest = M.load()
        for file in M.LINUX_ONLY:
            self.assertIn(f"linux {file} *", M.expected_suites(manifest, core=False))
            self.assertEqual([s for s in M.expected_suites(manifest, core=True) if file in s], [])
            missing = M.side_problems("linux", [], M.expected_suites(manifest, core=False))
            self.assertIn(f"linux: 0 records, not 1: linux {file} *", missing)


def core_suites(source):
    """What PublicSyncTests.swift starts, read from its text. Any call that is not one of the known forms fails."""
    suites, function, loop = [], None, []
    for line in re.sub(r",\n +", ", ", source).split("\n"):  # a loop list may go on in the next line
        if m := re.match(r"func (\w+)\(", line):
            function, loop = m[1] + "()", []
        elif m := re.match(r"    for \((?:file, testClass)\) in \[(.*)\] \{$", line):
            loop = re.findall(r'\("(\w+\.py)", "(\w+)"\)', m[1])
        elif m := re.match(r"    for testClass in \[(.*)\] \{$", line):
            loop = [("", name) for name in re.findall(r'"(\w+)"', m[1])]
        if "pythonSuite(" not in line or function == "pythonSuite()":
            continue
        if m := re.search(r'pythonSuite\("(\w+\.py)"(?:, "(\w+)")?\)', line):
            found = [(m[1], m[2] or "")]
        elif "pythonSuite(file, testClass)" in line:
            found = loop
        elif m := re.search(r'pythonSuite\("(\w+\.py)", testClass\)', line):
            found = [(m[1], name) for _, name in loop]
        else:
            found = []
        if not found:
            raise AssertionError(f"an unknown form of pythonSuite: {line.strip()}")
        suites += [(function, "scripts/" + file, name) for file, name in found]
    return suites


class CompareTests(Case):
    """Two correct logs, made by `run` itself, and then one single break of them at a time. Every break must fail."""
    ENTRY = {**ENTRY, "skips": {"private": {"ATests.test_one": "not-darwin"}}}
    SUITE = SUITE.replace(ONE, '        self.skipTest("made up")\n')
    CORE = [("g1()", FILE, "ATests"), ("g2()", FILE, "ATests")]  # one class for two callers; BTests runs only on Linux
    STATES = ["passed", "skipped", "failed", "no-result", "absent", "ok", "", None, True, 1, ["passed"]]

    def setUp(self):
        patch = mock.patch.object(M, "CORE_SUITES", self.CORE)
        patch.start()
        self.addCleanup(patch.stop)
        self.good = {"linux": self.linux(), "mac": self.mac(), "jobs": self.jobs({})}

    def jobs(self, *attempts, **changes):
        """The jobs of all attempts, as GitHub lists them. attempts: {job: conclusion} of the jobs that ran again."""
        listed, last = [], {}
        for number, attempt in enumerate(attempts, 1):
            for name in ("site-checks", "public-boundary", "core", "linux"):
                if number == 1 or name in attempt:
                    last[name] = {"started_at": f"2026-12-23T0{number}:00:00Z", "conclusion": attempt.get(name, "success")}
                listed.append({"name": name, "run_id": RUN, "run_attempt": number, **last[name]})
        return json.dumps({"total_count": len(listed), "jobs": listed, **changes})

    def log(self, text, prefix):
        return "".join(f"{prefix}2026-12-23T00:00:02.2520900Z {line}\n" for line in text.splitlines())

    def linux(self, text=None, source=LINUX):
        return self.log("some output\n" + self.run_suite(text or self.SUITE, self.ENTRY, source=source)[1], "public-boundary\tUNKNOWN STEP\t")

    def mac(self, text=None, suites=None, source=MAC):
        return self.log("some output\n" + "".join(self.run_suite(text or self.SUITE, self.ENTRY, caller=caller, test_class=name, source=source)[1]
                                                  for caller, _, name in suites or self.CORE), "")

    def result(self, logs):
        try:
            return M.compare({FILE: self.ENTRY}, [logs["linux"]], logs["mac"], logs.get("sha", SHA), logs.get("run", RUN), logs["jobs"])
        except M.ManifestError as e:
            return [str(e)], 0

    def refused(self, what, **logs):
        with self.subTest(what=what):
            self.assertNotEqual({**self.good, **logs}, self.good, "nothing was broken")
            found, same = self.result({**self.good, **logs})
            self.assertTrue(found)
            self.assertEqual(same, 0)

    def marked(self, side):
        """(all lines, the numbers of the lines that count)"""
        lines = self.good[side].splitlines(True)
        return lines, [i for i, line in enumerate(lines) if "@@" in line]

    def edited(self, side, edit):
        """[(number, the log with record `number` changed by edit)]"""
        lines, marked = self.marked(side)
        for i in marked:
            head, mark, body = lines[i].partition("@@python-suite {")
            if mark:
                record = json.loads("{" + body)
                edit(record)
                yield i, "".join(lines[:i] + [head + "@@python-suite " + json.dumps(record) + "\n"] + lines[i + 1:])

    def test_G67_two_correct_logs_pass(self):
        self.assertEqual(self.result(self.good), ([], 2))
        self.assertEqual([len(self.marked(side)[1]) for side in ("linux", "mac")], [2, 4])
        for side in ("linux", "mac"):  # the helper that breaks records does not break them by itself
            for _, log in self.edited(side, lambda record: None):
                self.assertEqual(self.result({**self.good, side: log}), ([], 2))

    def test_G67_each_line_deleted_repeated_or_cut_is_refused(self):
        for side in ("linux", "mac"):
            lines, marked = self.marked(side)
            for i in marked:
                self.refused((side, i, "deleted"), **{side: "".join(lines[:i] + lines[i + 1:])})
                self.refused((side, i, "repeated"), **{side: "".join(lines[:i + 1] + lines[i:])})
                self.refused((side, i, "end of the log is gone"), **{side: "".join(lines[:i])})
                self.refused((side, i, "text before it"), **{side: "".join(lines[:i] + [lines[i].replace("@@", "x@@")] + lines[i + 1:])})
                self.refused((side, i, "repeated after other text"),
                             **{side: "".join(lines[:i + 1] + [lines[i].replace("@@", "x@@")] + lines[i + 1:])})
                for n in range(lines[i].index("@@"), len(lines[i]) - 1):
                    self.refused((side, i, "cut", n), **{side: "".join(lines[:i] + [lines[i][:n] + "\n"] + lines[i + 1:])})
                for text in ("@@python-suite", "@@python-suite OK", "@@python-suite []", "@@python-suite-end", "@@python-suite-start x"):
                    self.refused((side, i, text), **{side: "".join(lines[:i] + self.log(text, "").splitlines(True) + lines[i:])})

    def test_G67_a_whole_suite_deleted_is_refused(self):
        for side in ("linux", "mac"):
            lines, marked = self.marked(side)
            for i in marked[::2]:
                self.refused((side, i), **{side: "".join(lines[:i] + lines[i + 2:])})

    def test_G67_each_changed_value_is_refused(self):
        def put(key, value):
            return lambda record: record.update({key: value})

        def put_case(name, state):
            return lambda record: record["cases"].update({name: state})

        edits = {f"no {key}": (lambda record, key=key: record.pop(key)) for key in M.FIELDS}
        edits["another key"] = put("note", "x")
        for key, values in {"suite": ["", None, f"g3() {FILE} ATests", f"linux {FILE} ATests", "linux scripts/test_other.py *"],
                            "commit": ["", None, "f" * 40, SHA[:-1]], "run": [0, RUN - 1, str(RUN), None],
                            "attempt": [0, 2, "1", None, True], "job": ["local", "linux", "", None], "public": [True, None, 0, "false"],
                            "ran": [0, 1, 4, -1, None, "2", 2.0, 3.0, True], "ok": [False, None, 1, "true"], "cases": [{}, None, []]}.items():
            edits.update({f"{key} = {value!r}": put(key, value) for value in values})
        edits.update({f"new case {state!r}": put_case("ATests.test_new", state) for state in self.STATES})
        for name, want in (("ATests.test_one", "skipped"), ("ATests.test_two", "passed")):
            edits[f"no {name}"] = lambda record, name=name: record["cases"].pop(name)
            edits.update({f"{name} = {state!r}": put_case(name, state) for state in self.STATES if state != want})
        for what, edit in edits.items():
            broken = {side: list(self.edited(side, edit)) for side in ("linux", "mac")}
            for side, logs in broken.items():
                self.assertEqual(len(logs), {"linux": 1, "mac": 2}[side])
                for i, log in logs:
                    self.refused((side, i, what), **{side: log})
            self.refused(("both", what), linux=broken["linux"][0][1], mac=broken["mac"][0][1])
        for side in ("linux", "mac"):  # the same key or case twice in one record
            for old in ('"ok": true', '"ATests.test_two": "passed"'):
                self.refused((side, "twice", old), **{side: self.good[side].replace(old, f"{old}, {old}", 1)})

    def test_G67_the_same_wrong_commit_everywhere_is_refused(self):
        for commit in ("", SHA[:-1], "HEAD", "f" * 40):
            logs = {side: self.good[side].replace(SHA, commit) for side in ("linux", "mac")}
            self.refused(commit, **logs)
            if len(commit) < 40:
                self.refused((commit, "expected"), sha=commit, **logs)

    def test_G67_records_of_another_source_are_refused(self):
        sources = {"local": {"run": 0, "attempt": 0, "job": "local"}, "old run, same commit": {"run": RUN - 1},
                   "another commit": {"commit": "f" * 40}, "a job that is not the one": {"job": "linux"}}
        for what, change in sources.items():
            linux, mac = self.linux(source={**LINUX, **change}), self.mac(source={**MAC, **change})
            self.refused((what, "linux"), linux=linux)
            self.refused((what, "mac"), mac=mac)
            self.refused((what, "both"), linux=linux, mac=mac)
        self.refused("core as linux", linux=self.linux(source=MAC))
        self.refused("linux as core", mac=self.mac(source=LINUX))

    def test_G67_only_the_latest_execution_of_a_job_counts(self):
        again = {**self.good, "jobs": self.jobs({"core": "failure"}, {"core": "success"})}
        self.good = {**again, "mac": self.mac(source={**MAC, "attempt": 2})}  # only core ran again
        self.assertEqual(self.result(self.good), ([], 2))
        self.refused("core of attempt 1", mac=again["mac"])
        self.refused("linux of attempt 2, which did not run it", linux=self.linux(source={**LINUX, "attempt": 2}))
        self.refused("everything ran again", jobs=self.jobs({}, dict.fromkeys(("core", "site-checks", "public-boundary"), "success")))
        self.good["jobs"] = self.jobs({"core": "failure"}, {"core": "success"}, {"linux": "success"})  # another job ran again later
        self.assertEqual(self.result(self.good), ([], 2))
        for name in ("core", "public-boundary", "site-checks"):
            for state in ("skipped", "failure", "cancelled", None):
                self.refused((name, state), jobs=self.jobs({}, {"core": "success", name: state}))
                self.refused((name, state, "later"), jobs=self.jobs({}, {"core": "success"}, {name: state}))

    def test_G67_a_skipped_core_is_refused(self):
        self.refused("with a complete log", jobs=self.jobs({"core": "skipped"}))
        self.refused("without a log", jobs=self.jobs({"core": "skipped"}), mac="")

    def test_G67_a_list_of_jobs_that_is_not_complete_is_refused(self):
        listed = json.loads(self.good["jobs"])["jobs"]
        for what, jobs in {"empty": "", "no jobs": "{}", "a list": "[]", "no core": self.jobs({}).replace('"core"', '"x"'),
                           "more pages": self.jobs({}, total_count=101), "none": self.jobs({}, jobs=[], total_count=0),
                           "another run": self.jobs({}).replace(str(RUN), str(RUN - 1)),
                           "one of another run": self.jobs({}).replace(str(RUN), str(RUN - 1), 1),
                           "no attempt": self.jobs({}).replace("run_attempt", "x"),
                           "core not in the last attempt": self.jobs({}, jobs=listed + [{**listed[0], "run_attempt": 2}], total_count=5)}.items():
            self.refused(what, jobs=jobs)
        self.refused("another run is expected", run=RUN + 1)

    def test_G67_records_of_two_repositories_are_refused(self):
        self.ENTRY = ENTRY  # no skips, so each record alone is correct for both repositories
        self.good.update(linux=self.linux(SUITE), mac=self.mac(SUITE))
        self.assertEqual(self.result(self.good), ([], 2))
        for side in ("linux", "mac"):
            self.refused(side, **{side: self.good[side].replace('"public": false', '"public": true')})

    def test_G67_a_rerun_or_a_bad_run_of_a_suite_is_refused(self):
        setup = "class {}(unittest.TestCase):\n"
        texts = {"correct": self.SUITE,
                 "failed": SUITE.replace(ONE, "        self.fail()\n"),
                 "not skipped": SUITE,
                 "one case less": self.SUITE.replace("def test_two", "def two"),
                 "one case more": self.SUITE.replace("class BTests", "    def test_new(self):\n        pass\nclass BTests")}
        for name in ("ATests", "BTests"):
            for body in ("raise ValueError", 'raise unittest.SkipTest("x")'):
                texts[f"setUpClass of {name}: {body}"] = self.SUITE.replace(
                    setup.format(name), setup.format(name) + f"    @classmethod\n    def setUpClass(cls):\n        {body}\n")
        for what, text in texts.items():
            bad = {"linux": self.linux(text), "mac": self.mac(text, self.CORE[:1])}
            if "BTests" in what:
                del bad["mac"]  # core does not run it
            for side, log in bad.items():
                good = self.good[side]
                self.refused((side, what, "after"), **{side: good + log})
                self.refused((side, what, "before"), **{side: log + good})
                if what != "correct":
                    self.refused((side, what, "instead"), **{side: log + (self.mac(suites=self.CORE[1:]) if side == "mac" else "")})
        self.refused("a suite that core should not run", mac=self.good["mac"] + self.mac(suites=[("g1()", FILE, "BTests")]))

    def test_G67_a_suite_that_dies_is_refused(self):
        for body in ("raise ValueError", "sys.exit(0)"):
            out = io.StringIO()
            with self.subTest(body=body):
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()), self.assertRaises((ValueError, SystemExit)):
                    M.run(FILE, {FILE: self.ENTRY}, self.folder("import sys\n" + body + "\n"), False, source=LINUX)
                self.refused(body, linux=self.good["linux"] + self.log(out.getvalue(), ""))

    def test_G67_a_log_without_records_is_refused(self):
        for text in ("", "nothing\n", "OK\n"):
            self.refused((text, "linux"), linux=text)
            self.refused((text, "mac"), mac=text)
            self.refused((text, "both"), linux=text, mac=text)
        self.assertTrue(M.compare({FILE: self.ENTRY}, [self.good["linux"]] * 2, self.good["mac"], SHA, RUN, self.good["jobs"])[0])  # one log given twice


if __name__ == "__main__":
    unittest.main()
