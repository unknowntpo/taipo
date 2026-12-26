#!/usr/bin/env python3
"""Spec 019 Behavior 20 (G67): which Python test cases must run, and do Linux and the Mac agree on each of them?

Usage:
  python3 -I scripts/python_test_manifest.py run scripts/test_x.py [--class C] [--caller NAME]   run one suite and check its cases
  python3 -I scripts/python_test_manifest.py update                   write the list again from the test files
  python3 -I scripts/python_test_manifest.py compare --sha SHA --run ID --jobs JSON --linux LOG [--linux LOG] --mac LOG

`run` fails when a test fails, a listed case did not run, a case that is not listed ran, or a case was skipped that is
not listed as skipped here. CI starts it on Linux; PublicSyncTests.swift starts it in core. On stdout it prints a start
line and, after the tests, one record: a line of JSON with its source (commit, run, attempt, job) and the result of every case.
`compare` reads the job logs of one CI run: public-boundary and site-checks for Linux, core for the Mac. It refuses by
default: each expected suite must be there exactly once, as one complete record, with exactly the listed cases and each
in the one state that the list allows. Nothing is merged. Every record must come from the commit SHA that the jobs checked
out (for a pull request the merge commit), from run ID, and from the latest execution of its job, which must have passed.
JSON is `gh api "repos/OWNER/REPO/actions/runs/ID/jobs?filter=all&per_page=100"`, saved when the run is over.
Records made outside GitHub Actions have the job "local", and are always refused.

The list, scripts/python-test-manifest.json, is public. It holds only the paths of public test files and the class and
method names in them, and fixed skip codes; parse() refuses anything else. Per file:
  cases  every case, as Class.test_name
  skips  {"private": {case: code}, "public": {case: code}}: the cases that are skipped in that repository
Standard library only. Python 3.10+.
"""
import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
import unittest

sys.dont_write_bytecode = True  # no scripts/__pycache__ (it embeds the local path; leak gate G19)
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
MANIFEST = os.path.join(HERE, "python-test-manifest.json")
FILE = re.compile(r"scripts/test_[a-z0-9_]+\.py")
CASE = re.compile(r"[A-Z][A-Za-z0-9]*\.test_[A-Za-z0-9_]+")
SKIP_CODES = {"public-copy", "not-darwin", "root-user"}
LINUX = "linux"  # the caller of the suites in ci.yml
START, RECORD = "@@python-suite-start ", "@@python-suite "
SUITE = re.compile(r"[A-Za-z0-9_]+(?:\(\))? scripts/test_[a-z0-9_]+\.py (?:\*|[A-Z][A-Za-z0-9]*)")
RANK = {"no-result": 0, "passed": 1, "skipped": 2, "failed": 3}  # the worst result of a case counts
# What PublicSyncTests.swift starts: (its function, test file, class or "" for the whole file). Some classes run for two functions.
CORE_SUITES = [
    ("g52PublicLinks()", "scripts/test_public_docs.py", ""),
    ("g55PublicBoundary()", "scripts/test_public_rules.py", ""),
    ("g54DocsChecks()", "scripts/test_check_release_consistency.py", "PrivatePhraseListTests"),
    ("g54DocsChecks()", "scripts/test_ci_matrix.py", "SpecListSizeTests"),
    ("g91AllowedNames()", "scripts/test_public_leak_gate.py", "AllowedNameTests"),
    ("g91AllowedNames()", "scripts/test_public_rules.py", "AllowedNameTests"),
    ("g91AllowedNames()", "scripts/test_public_leak_gate.py", "ApprovedLineTests"),
    ("g91AllowedNames()", "scripts/test_public_rules.py", "ApprovedLineTests"),
    ("g91AllowedNames()", "scripts/test_check_release_consistency.py", "PrivatePhraseListTests"),
    ("updateAppcastUnitTests()", "scripts/test_update_appcast.py", ""),
    ("releaseModelUnitTests()", "scripts/test_release_model.py", ""),
    ("g26RequiredExcludes()", "scripts/test_public_leak_gate.py", "RequiredExcludeTests"),
    ("g27PushGuard()", "scripts/test_workflow_policy.py", "TestSwitchTests"),
    ("g30WorkflowPolicy()", "scripts/test_workflow_policy.py", ""),
    ("g30WorkflowPolicy()", "scripts/test_public_leak_gate.py", "WorkflowGateTests"),
    ("g31PrivateAssets()", "scripts/test_public_leak_gate.py", "PrivateAssetTests"),
    ("g32PrivatePhrases()", "scripts/test_public_leak_gate.py", "PrivatePhraseTests"),
    ("g33FixedMessage()", "scripts/test_public_leak_gate.py", "CommitMessageTests"),
    ("g34ReleasePhraseList()", "scripts/test_check_release_consistency.py", ""),
    ("g36PublicMatrixJobs()", "scripts/test_ci_matrix.py", "HasLinuxTests"),
    ("g36PublicMatrixJobs()", "scripts/test_ci_matrix.py", "WorkflowAlignmentTests"),
    ("g36PublicMatrixJobs()", "scripts/test_workflow_policy.py", "PublicMatrixPolicyTests"),
    ("g37Artifacts()", "scripts/test_ci_matrix.py", "ArtifactTests"),
    ("g37Artifacts()", "scripts/test_workflow_policy.py", "PublicMatrixPolicyTests"),
    ("g38MacosCompat()", "scripts/test_ci_matrix.py", "MacosCompatTests"),
    ("g39LinuxPackages()", "scripts/test_ci_matrix.py", "ElfTests"),
    ("g39LinuxPackages()", "scripts/test_ci_matrix.py", "DoctorTests"),
    ("g40SimdProcesses()", "scripts/test_ci_matrix.py", "SimdTests"),
    ("g42IosSimulator()", "scripts/test_ci_matrix.py", "IosSimulatorTests"),
    ("g42IosSimulator()", "scripts/test_ci_matrix.py", "IosResultsTests"),
    ("g42IosSimulator()", "scripts/test_ci_matrix.py", "IosOverlayTests"),
    ("g42IosSimulator()", "scripts/test_ci_matrix.py", "WorkflowAlignmentTests"),
    ("g42IosSimulator()", "scripts/test_workflow_policy.py", "PublicMatrixPolicyTests"),
    ("g44TestBranchTarget()", "scripts/test_public_test_branch.py", "TargetTests"),
    ("g45TestBranchContent()", "scripts/test_public_test_branch.py", "ContentTests"),
    ("g46TestBranchPush()", "scripts/test_public_test_branch.py", "PushTests"),
    ("g47TestBranchAndSync()", "scripts/test_public_test_branch.py", "SyncTests"),
    ("g49TestBranchGitSettings()", "scripts/test_public_test_branch.py", "SettingsTests"),
    ("g50TestBranchRaces()", "scripts/test_public_test_branch.py", "RaceTests"),
    ("g51TestBranchAuthors()", "scripts/test_public_test_branch.py", "AuthorTests"),
    ("g58TestBranchVersion()", "scripts/test_public_test_branch.py", "VersionTests"),
    ("g59TestBranchObject()", "scripts/test_public_test_branch.py", "ObjectTests"),
    ("g60TestBranchRefName()", "scripts/test_public_test_branch.py", "RefNameTests"),
    ("g61TestBranchRun()", "scripts/test_public_test_branch.py", "RunTests"),
    ("g62TestBranchApproval()", "scripts/test_public_test_branch.py", "ApprovalTests"),
    ("g63TestBranchDeletion()", "scripts/test_public_test_branch.py", "DeleteTests"),
]
# Listed files that PublicSyncTests.swift does not start: they run only on Linux, and `compare` expects no record of the Mac.
LINUX_ONLY = {"scripts/test_public_scan.py"}
# Test files outside the public boundary, which PublicSyncTests.swift does not start. Any other scripts/test_*.py must be in the list.
OTHER_FILES = {"scripts/test_check_model_os.py", "scripts/test_ios_archive_backup.py", "scripts/test_ios_key2text_assets.py",
               "scripts/test_ios_simctl_limit.py", "scripts/test_ios_testflight_version.py", "scripts/test_k2t_snapshot_bench.py", "scripts/test_prop_diff.py", "scripts/test_python_test_manifest.py"}


class ManifestError(Exception):
    pass


def _unique(pairs):
    out = dict(pairs)
    if len(out) != len(pairs):
        raise ManifestError("a key is there twice")
    return out


def parse(text):
    """The list. Only known keys, test file paths, Python names and skip codes: no free text."""
    try:
        data = json.loads(text, object_pairs_hook=_unique)
    except ValueError as e:
        raise ManifestError("not JSON") from e
    if not isinstance(data, dict) or not data:
        raise ManifestError("no files")
    for file, entry in data.items():
        if not FILE.fullmatch(file):
            raise ManifestError("a file is not scripts/test_*.py")
        if not isinstance(entry, dict) or set(entry) - {"cases", "skips"}:
            raise ManifestError(f"{file}: wrong keys")
        names, skips = entry.get("cases"), entry.get("skips", {})
        if not isinstance(names, list) or not names or not all(isinstance(n, str) and CASE.fullmatch(n) for n in names):
            raise ManifestError(f"{file}: cases holds something that is not Class.test_name, or nothing")
        if names != sorted(set(names)):
            raise ManifestError(f"{file}: cases is not sorted or has a name twice")
        if not isinstance(skips, dict) or set(skips) - {"private", "public"} or not all(isinstance(s, dict) for s in skips.values()):
            raise ManifestError(f"{file}: skips is not {{private: ..., public: ...}}")
        for group in skips.values():
            if set(group) - set(names):
                raise ManifestError(f"{file}: skips names an unknown case")
            if not all(isinstance(code, str) and code in SKIP_CODES for code in group.values()):
                raise ManifestError(f"{file}: a skip reason is not one of the fixed codes")
    return data


def load(path=MANIFEST):
    try:
        with open(path, encoding="utf-8") as f:
            return parse(f.read())
    except OSError as e:
        raise ManifestError("the list cannot be read") from e


def file_problems(manifest, folder=HERE):
    """Test files of the folder that nobody listed, and listed files that are gone."""
    files = {"scripts/" + n for n in os.listdir(folder) if n.startswith("test_") and n.endswith(".py")}
    known = set(manifest) | OTHER_FILES
    return ([f"a test file that is not listed: {f}" for f in sorted(files - known)]
            + [f"listed, but there is no such file: {f}" for f in sorted(known - files)])


def _script(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def case_name(test):
    test = getattr(test, "test_case", test)  # a subtest counts for its case
    method = getattr(test, "_testMethodName", None)
    return f"{type(test).__name__}.{method}" if method else None  # None: setUpClass, setUpModule


class Result(unittest.TextTestResult):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.cases, self.stray = {}, []

    def record(self, test, state):
        name = case_name(test)
        if name is None:
            self.stray.append(f"{state} outside a case: {test}")
        elif RANK[state] >= RANK[self.cases.get(name, "no-result")]:
            self.cases[name] = state

    def startTest(self, test):
        super().startTest(test)
        self.record(test, "no-result")

    def addSuccess(self, test):
        super().addSuccess(test)
        self.record(test, "passed")

    def addSkip(self, test, reason):
        super().addSkip(test, reason)
        self.record(test, "skipped")

    def addFailure(self, test, err):
        super().addFailure(test, err)
        self.record(test, "failed")

    def addError(self, test, err):
        super().addError(test, err)
        self.record(test, "failed")

    def addExpectedFailure(self, test, err):
        super().addExpectedFailure(test, err)
        self.record(test, "failed")

    def addUnexpectedSuccess(self, test):
        super().addUnexpectedSuccess(test)
        self.record(test, "failed")

    def addSubTest(self, test, subtest, err):
        super().addSubTest(test, subtest, err)
        if err is not None:
            self.record(test, "failed")


def wanted_state(entry, case, public):
    """The one state that the list allows."""
    return "skipped" if case in entry.get("skips", {}).get("public" if public else "private", {}) else "passed"


def problems(entry, cases, stray, public):
    """What is wrong with the results {case: state} of one file."""
    listed = set(entry["cases"])
    out = [f"listed but did not run: {c}" for c in sorted(listed - set(cases))]
    out += [f"ran but is not listed: {c}" for c in sorted(set(cases) - listed)]
    for case, state in sorted(cases.items()):
        want = wanted_state(entry, case, public)
        if state == "skipped" and want != "skipped":
            out.append(f"skipped, and the skip is not listed: {case}")
        elif state != want:
            out.append(f"{state}, not {want}: {case}")
    return out + stray


def is_public():
    public_list = _script(os.path.join(HERE, "public_list.py"), "public_list")
    try:
        return public_list.is_public_copy(ROOT)
    except public_list.NotACheckout as e:
        raise ManifestError(str(e)) from e


def cases_of(entry, test_class=""):
    return {c for c in entry["cases"] if not test_class or c.split(".")[0] == test_class}


def source_of_run():
    """Where this record is made."""
    r = subprocess.run(["git", "-C", ROOT, "rev-parse", "HEAD"], capture_output=True, text=True)
    commit, env = r.stdout.strip() if r.returncode == 0 else "", os.environ
    if env.get("GITHUB_ACTIONS") != "true":
        return {"commit": commit, "run": 0, "attempt": 0, "job": "local"}
    return {"commit": commit, "run": int(env["GITHUB_RUN_ID"]), "attempt": int(env["GITHUB_RUN_ATTEMPT"]), "job": env["GITHUB_JOB"]}


def suite_name(caller, file, test_class):
    return f"{caller} {file} {test_class or '*'}"


def run(file, manifest=None, root=ROOT, public=None, test_class="", caller=LINUX, source=None):
    """Runs one suite and prints its record. Returns the problems."""
    manifest = load() if manifest is None else manifest
    if file not in manifest:
        return [f"{file} is not in the list"]
    entry = manifest[file]
    listed = cases_of(entry, test_class)
    if not listed:
        return [f"{file} has no listed class {test_class}"]
    name = suite_name(caller, file, test_class)
    if not SUITE.fullmatch(name):
        return ["the caller or the class is not a name"]
    public = is_public() if public is None else public
    source = source_of_run() if source is None else source
    print(START + name, flush=True)
    module = _script(os.path.join(root, file), os.path.splitext(os.path.basename(file))[0])
    loader = unittest.defaultTestLoader
    suite = loader.loadTestsFromTestCase(getattr(module, test_class)) if test_class else loader.loadTestsFromModule(module)
    result = unittest.TextTestRunner(stream=sys.stderr, resultclass=Result).run(suite)
    out = problems({**entry, "cases": listed}, result.cases, result.stray, public)
    if result.testsRun != len(result.cases):
        out.append("a case ran twice")
    if not out and not result.wasSuccessful():
        out = ["unittest reports a failure"]
    record = {**source, "suite": name, "public": public, "ran": result.testsRun, "ok": not out, "cases": result.cases}
    print(RECORD + json.dumps(record, sort_keys=True), flush=True)
    return out


def loaded_cases(file, root=ROOT):
    module = _script(os.path.join(root, file), os.path.splitext(os.path.basename(file))[0])

    def walk(suite):
        for test in suite:
            if isinstance(test, unittest.TestSuite):
                yield from walk(test)
            else:
                yield case_name(test) or str(test)
    return sorted(set(walk(unittest.defaultTestLoader.loadTestsFromModule(module))))


def update(path=MANIFEST):
    """Writes `cases` again for every listed file; skips are edited by hand."""
    data = load(path)
    for file, entry in data.items():
        entry["cases"] = loaded_cases(file)
    text = json.dumps(data, indent=1, ensure_ascii=True) + "\n"
    parse(text)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


# ---------------------------------------------------------------------------------------------------------
# compare: the job logs of GitHub Actions.

LOG_PREFIX = re.compile(r"^(?:[^\t]*\t[^\t]*\t)?\ufeff?\d{4}-\d\d-\d\dT[\d:.]+Z ?")
LINUX_JOBS, MAC_JOBS = ("site-checks", "public-boundary"), ("core",)
FIELDS = {"suite": str, "commit": str, "run": int, "attempt": int, "job": str, "public": bool, "ran": int, "ok": bool, "cases": dict}


def records_of(where, text):
    """The records of one log. Any line with the marker must be a start line or a complete record, in pairs."""
    records, started = [], None
    for number, line in enumerate(text.split("\n"), 1):
        line = LOG_PREFIX.sub("", line.rstrip("\r"))
        if "@@python-suite" not in line:
            continue
        if line.startswith(START) and started is None:
            started = line[len(START):]
            continue
        try:
            record = json.loads(line[len(RECORD):], object_pairs_hook=_unique) if line.startswith(RECORD) else None
        except ValueError:
            record = None
        if (not isinstance(record, dict) or {k: type(v) for k, v in record.items()} != FIELDS or record["suite"] != started
                or not all(isinstance(state, str) and state in RANK for state in record["cases"].values())):
            raise ManifestError(f"{where}: line {number} is not the start or the record that must be there")
        records.append(record)
        started = None
    if started is not None:
        raise ManifestError(f"{where}: a suite has no record: {started}")
    return records


def expected_suites(manifest, core):
    """{suite name: (list entry, its cases)} of one machine."""
    suites = CORE_SUITES if core else [(LINUX, file, "") for file in manifest]
    return {suite_name(*s): (manifest[s[1]], cases_of(manifest[s[1]], s[2])) for s in suites}


def side_problems(where, records, expected):
    """Every way in which the records of one machine are not exactly the expected suites, complete and passed."""
    names = [r["suite"] for r in records]
    out = [f"{where}: {names.count(n)} records, not 1: {n}" for n in sorted(set(names) | set(expected))
           if names.count(n) != 1 or n not in expected]
    for r in records:
        if r["suite"] not in expected:
            continue
        entry, cases = expected[r["suite"]]
        want = {c: wanted_state(entry, c, r["public"]) for c in cases}
        if not r["ok"]:
            out.append(f"{where}: did not pass: {r['suite']}")
        if r["ran"] != len(want):
            out.append(f"{where}: ran {r['ran']} cases, not {len(want)}: {r['suite']}")
        for c in sorted(set(want) | set(r["cases"])):
            have, need = r["cases"].get(c, "absent"), want.get(c, "absent")
            if have != need:
                out.append(f"{where}: {have}, not {need}: {c} in {r['suite']}")
    return out


def attempts_of(text, run_id):
    """{job: the attempt of its latest execution}, from the jobs of all attempts of the run.

    "Re-run failed jobs" lists a job that did not run again under the new attempt too, with a new ID but the old
    started_at. So the first attempt with the same started_at is the one that ran it."""
    out = {}
    try:
        data = json.loads(text)
        jobs = data["jobs"]
        if data["total_count"] != len(jobs) or {j["run_id"] for j in jobs} != {run_id}:
            raise ManifestError("the list of jobs is not complete, or not of this run")
        for name in LINUX_JOBS + MAC_JOBS:
            runs = {j["run_attempt"]: j for j in jobs if j["name"] == name}
            last = runs.get(max(j["run_attempt"] for j in jobs))
            if last is None or last["conclusion"] != "success":
                raise ManifestError(f"the latest execution of {name} did not pass")
            out[name] = min(n for n, j in runs.items() if j["started_at"] == last["started_at"])
    except (ValueError, KeyError, TypeError) as e:
        raise ManifestError("the list of jobs cannot be read") from e
    return out


def compare(manifest, linux_logs, mac_log, sha, run_id, jobs):
    """(problems, number of cases that ran on both). With no problems each case has the listed state on both sides."""
    linux = [r for i, log in enumerate(linux_logs, 1) for r in records_of(f"linux log {i}", log)]
    mac = records_of("mac", mac_log)
    out = side_problems("linux", linux, expected_suites(manifest, core=False))
    out += side_problems("mac", mac, expected_suites(manifest, core=True))
    attempts = attempts_of(jobs, run_id)
    for names, records in ((LINUX_JOBS, linux), (MAC_JOBS, mac)):
        out += [f"not commit {sha}, or not the latest execution of {' or '.join(names)} in run {run_id}: {r['suite']}" for r in records
                if r["job"] not in names or (r["commit"], r["run"], r["attempt"]) != (sha, run_id, attempts[r["job"]])]
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        out.append("the expected commit is not a full SHA")
    if len({r["public"] for r in linux + mac}) != 1:
        out.append("the records are not all of one repository")
    both = {(file, c) for _, file, test_class in CORE_SUITES for c in cases_of(manifest[file], test_class)}
    return out, 0 if out else len(both)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="command", required=True)
    r = sub.add_parser("run")
    r.add_argument("file")
    r.add_argument("--class", dest="test_class", default="")
    r.add_argument("--caller", default=LINUX)
    sub.add_parser("update")
    c = sub.add_parser("compare")
    c.add_argument("--sha", required=True)
    c.add_argument("--run", type=int, required=True)
    c.add_argument("--jobs", required=True)
    c.add_argument("--linux", action="append", required=True)
    c.add_argument("--mac", required=True)
    args = ap.parse_args()
    try:
        if args.command == "update":
            update()
            return 0
        if args.command == "run":
            found = run(args.file, test_class=args.test_class, caller=args.caller)
        else:
            def read(path):
                with open(path, encoding="utf-8", errors="replace") as f:
                    return f.read()
            found, same = compare(load(), [read(p) for p in args.linux], read(args.mac), args.sha, args.run, read(args.jobs))
            print(f"same on Linux and the Mac: {same} cases; problems: {len(found)}")
    except ManifestError as e:
        found = [str(e)]
    for p in found:
        print(f"python test list: {p}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
