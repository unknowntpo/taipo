#!/usr/bin/env python3
"""Spec 019 Behavior 19: the rules of the public boundary, as checks that anyone with the private repository can run.

  python3 -I scripts/public_rules.py check                 this checkout: PB1-PB3, PB8-PB10 (private CI)
  python3 -I scripts/public_rules.py check --tree TREE     one Git tree: PB1-PB3 (scripts/public-sync.sh, whose gate checks PB9, PB10)
  python3 -I scripts/public_rules.py audit [--rules FILE]  every rule, against every branch of the public repository
  python3 -I scripts/public_rules.py public-files, reconcile, copies   steps of scripts/public-sync.sh
  python3 -I scripts/public_rules.py approval, test-commit             steps of scripts/public-test-branch.sh

Every command only reads: the audit fetches into a temporary repository and deletes it. Each rule prints one line,
`PBn PASS` or `PBn FAIL`, and one line per finding. The exit code is 0 only when every rule passes. Data that cannot
be read is a FAIL, never a PASS.

The list of public and private paths is .public-exclude; scripts/public_list.py is its only reader.

The rules themselves (what, why, which check, which test) are the table in docs/process/public-boundary.md, which
PB8 compares with CHECKS below. scripts/mutate_public_rules.py breaks each check on purpose and expects a test to fail.
"""
import argparse
import datetime
import functools
import json
import os
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # -I drops the script directory
import public_leak_gate as GATE  # noqa: E402
import public_list  # noqa: E402
from public_list import LIST  # noqa: E402

TABLE = "docs/process/public-boundary.md"
TESTS = "scripts/test_public_rules.py"
REQUIRED_LINE = "不可移除的私有項目："
PUBLIC_URL = "https://github.com/unknowntpo/taipo.git"
PUBLIC_SLUG = "unknowntpo/taipo"
SYNC_TITLE = "Sync from private main"
SYNC_NAME = "Eric Chang"
# The first three public commits. Private main ported them on 2026-10-28 (b58c3374) and names them by 7 digits only.
PORTED_BY_SHORT_ID = {"9de17d6bf49a12fab344c5765eeb42fd9c07b410", "26cc003f1f1d45686eb37347b612b6cd7a94f86d",
                      "2debe2a3e65180fbd174a88db9b38c9c5b1d43b0"}
SHA = r"[0-9a-f]{40}"
TEST_BRANCH = "ci/ios-test"
APPROVALS = "refs/heads/public-approvals"
RECORDS = "test-branch/"
RECORD_FIELDS = ("commit", "item", "approved_by", "approved_on", "reason")
CORPUS, PATTERNS, PHRASES = "private/asr-eval/sentences.tsv", "private/leak-patterns.txt", "private/leak-phrases.txt"
# Smaller files (empty, `{}`, one short line) are the same in many places by chance, so they say nothing about where
# they came from. The smallest private file had 55 bytes on 2026-12-19. The text rules of the gate read them anyway.
COPY_MIN_BYTES = 32


class Unreadable(Exception):
    """Data that a rule needs is missing: the rule fails."""


def git(repo, *args):
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")}
    env["GIT_TERMINAL_PROMPT"] = "0"
    r = subprocess.run(["git", "-C", repo, *args], env=env, capture_output=True)
    if r.returncode != 0:
        raise Unreadable(f"git {args[0]} failed (exit {r.returncode})")
    return r.stdout.decode("utf-8", "surrogateescape")


# MARK: what the rules read

class Data:
    """Read on first use. Every property raises Unreadable instead of returning nothing."""

    def __init__(self, repo, tree=None, rules=None, private=None, public=None, scratch=None):
        self.repo, self.tree, self.rules, self.private, self.public = repo, tree, rules, private, public
        self.scratch = scratch

    @functools.cached_property
    def list(self):
        if self.rules:
            text = read_file(self.rules)
        elif self.source:
            text = git(self.repo_of_source, "cat-file", "blob", f"{self.source}:{LIST}")
        else:
            text = read_file(os.path.join(self.repo, LIST))
        return public_list.parse(text)

    @property
    def source(self):
        """The Git tree or commit to classify; None = the files of the checkout."""
        return self.tree or (self.private_main if self.private else None)

    @property
    def repo_of_source(self):
        return self.repo if self.tree else self.store

    @functools.cached_property
    def private_files(self):
        """{path: is a regular file}"""
        if self.source:
            files = {p: meta.startswith("100") for p, meta in tree_entries(self.repo_of_source, self.source).items()}
        else:
            listed = {p: os.path.join(self.repo, p) for p in git(self.repo, "ls-files", "-z", "-co", "--exclude-standard").split("\0") if p}
            files = {p: os.path.isfile(full) and not os.path.islink(full) for p, full in listed.items() if os.path.lexists(full)}
        if not files:
            raise Unreadable("the private repository has no files")
        return dict(sorted(files.items()))

    @property
    def table_from(self):
        """Where PB8 reads the table and the tests: private main for an audit, else the checkout (also to preview a list)."""
        return f"private main {self.private_main}" if self.private and not self.rules else f"the files of the checkout {self.repo}"

    def text(self, path):
        if self.private and not self.rules:
            return git(self.store, "cat-file", "blob", f"{self.private_main}:{path}")
        return read_file(os.path.join(self.repo, path))

    @functools.cached_property
    def gate(self):
        """The text rules of the leak gate with the comparison lists of private main."""
        return new_gate(self.store, [self.private_main], self.scratch)

    @functools.cached_property
    def store(self):
        """A temporary bare repository with private main and every public branch; it borrows the local objects."""
        git(self.scratch, "init", "-q", "--bare", ".")
        objects = git(self.repo, "rev-parse", "--path-format=absolute", "--git-path", "objects").strip()
        with open(os.path.join(self.scratch, "objects", "info", "alternates"), "w", encoding="utf-8") as f:
            f.write(objects + "\n")
        return self.scratch

    @functools.cached_property
    def private_main(self):
        git(self.store, "fetch", "-q", "--no-tags", self.private, "+refs/heads/main:refs/private/main")
        return git(self.store, "rev-parse", "--verify", "refs/private/main^{commit}").strip()

    @functools.cached_property
    def approvals(self):
        try:
            git(self.store, "fetch", "-q", "--no-tags", self.private, f"+{APPROVALS}:refs/private/approvals")
        except Unreadable as e:
            raise Unreadable(f"the branch {APPROVALS[len('refs/heads/'):]} of the private repository") from e
        return "refs/private/approvals"

    @functools.cached_property
    def public_branches(self):
        """{branch: commit} of the public repository. What was fetched must be what its server lists: a branch that
        moves, appears or disappears in between is read again once, then it is a failure."""
        for _ in range(2):
            lines = git(self.store, "ls-remote", "--heads", self.public).splitlines()
            listed = {ref.removeprefix("refs/heads/"): sha for sha, ref in (line.split("\t") for line in lines)}
            git(self.store, "fetch", "-q", "--prune", "--no-tags", self.public, "+refs/heads/*:refs/public/*")
            lines = git(self.store, "for-each-ref", "--format=%(objectname) %(refname)", "refs/public").splitlines()
            fetched = {ref.removeprefix("refs/public/"): sha for sha, ref in (line.split(" ", 1) for line in lines)}
            if fetched == listed:
                break
        else:
            raise Unreadable("the public branches changed while they were read; run the audit again")
        if "main" not in listed:
            raise Unreadable("the public repository has no branch main")
        return listed

    @functools.cached_property
    def public_files(self):
        """{(path, "mode type id"): [branches that have it]}."""
        files = {}
        for branch, commit in sorted(self.public_branches.items()):
            entries = tree_entries(self.store, commit)
            if branch == "main" and not entries:
                raise Unreadable("public main has no files")
            for file in entries.items():
                files.setdefault(file, []).append(branch)
        return files

    @functools.cached_property
    def public_paths(self):
        """{path: [branches that have it]}."""
        paths = {}
        for (path, _), branches in self.public_files.items():
            paths.setdefault(path, set()).update(branches)
        return {path: sorted(branches) for path, branches in sorted(paths.items())}

    @functools.cached_property
    def published(self):
        """[(path, where, is a link, bytes)]: the files of every public branch, or the public files of the checkout."""
        if self.public:
            files = self.public_files
            blobs = {meta.split()[2] for _, meta in files}
            try:
                data = GATE.cat_batch(self.store, sorted(blobs), "blob", "sha1")
            except GATE.GitError as e:
                raise Unreadable(f"git {e}") from e
            return [(path, f"{path} (public branches: {', '.join(branches)})", meta.startswith("120000"), data[meta.split()[2]])
                    for (path, meta), branches in sorted(files.items())]
        files = []
        for path in self.private_files:
            if self.list.rule(path, public=True):
                full = os.path.join(self.repo, path)
                link = os.path.islink(full)
                files.append((path, path, link, os.fsencode(os.readlink(full)) if link else read_bytes(full)))
        return files

    @functools.cached_property
    def foreign_commits(self):
        """{commit: (claims to be a sync, why it is none)} of every commit of public main that is neither a sync commit
        nor ported."""
        history = PublicHistory(self.store, self.private_main)
        commits = git(self.store, "rev-list", self.public_branches["main"]).split()
        problems = {c: history.sync_problem(c) for c in commits}
        self.has_sync = None in problems.values()
        return {c: (history.claims_sync(c), problem) for c, problem in problems.items()
                if problem and c not in history.ported}


class PublicHistory:
    """Which public commits are accounted for in private history up to `tip`. The sync (reconcile) and the audit (PB6,
    PB7) both ask here. `store` holds the objects of both repositories."""

    def __init__(self, store, tip):
        self.store, self.tip = store, tip

    @functools.cached_property
    def private_commits(self):
        return set(git(self.store, "rev-list", self.tip).split())

    def trailers(self, key, *log):
        """The values of the trailers as Git reads them: a line of the body is none."""
        return git(self.store, "log", f"--format=%(trailers:key={key},valueonly,unfold)", *log).split("\n")

    @functools.cached_property
    def ported(self):
        found = [re.fullmatch(f"{PUBLIC_SLUG}@({SHA})", value) for value in self.trailers("Ported-From", self.tip)]
        return PORTED_BY_SHORT_ID | {m.group(1) for m in found if m}

    @functools.lru_cache(maxsize=None)
    def raw(self, commit):
        """(header lines, message lines)"""
        header, _, message = git(self.store, "cat-file", "commit", commit).partition("\n\n")
        return header.split("\n"), message.split("\n")

    def claims_sync(self, commit):
        return self.raw(commit)[1][0] == SYNC_TITLE or any(self.trailers("Synced-From", "-1", commit))

    def source(self, commit):
        """The private commit that the one Synced-From of a public commit names, or None."""
        values = [v for v in self.trailers("Synced-From", "-1", commit) if v]
        return values[0] if len(values) == 1 and re.fullmatch(SHA, values[0]) else None

    def published_files(self, source):
        """{path: "mode type id"} that a sync of `source` publishes, or None when a file has no class. Before 2026-12-19
        the list had no public entries and every file that it did not name was public. That reading is only for commits
        before the first public entry."""
        if not git(self.store, "log", "-1", "--format=%H", "-G^!", source, "--", LIST):
            paths = list_of(self.store, source)
            return {p: meta for p, meta in tree_entries(self.store, source).items() if not paths.rule(p, public=False)}
        paths = list_of(self.store, source)
        if unclassified(tree_entries(self.store, source), paths):
            return None
        return public_files(self.store, source, paths)

    def sync_problem(self, commit):
        """None for a sync commit (Behavior 9): by noreply (author and committer), one parent, the fixed title and a
        blank line, one Synced-From trailer in private history, and exactly the public files of that private commit under the
        list it had. A forged Synced-From cannot pass the last test, so no unported change hides behind it."""
        header, message = self.raw(commit)
        for field in ("author", "committer"):
            if [re.sub(r".*<([^<>]*)>[^<>]*", r"\1", line) for line in header if line.startswith(field + " ")] != [GATE.NOREPLY]:
                return f"its {field} is not the sync account"
        if sum(line.startswith("parent ") for line in header) != 1:
            return "it does not have one parent"
        if message[:2] != [SYNC_TITLE, ""]:
            return "it does not have the title of a sync commit"
        source = self.source(commit)
        if source not in self.private_commits:
            return "its Synced-From is not a commit of private main"
        files = self.published_files(source)
        if files is None:
            return f"private {source} has files without a class"
        records = [(os.fsencode(p), *meta.split()[::2]) for p, meta in files.items()]
        if f"tree {GATE.tree_id(records, 'sha1')}" != header[0]:
            return f"its files are not the public files of private {source}"
        return None


def read_file(path):
    try:
        with open(path, encoding="utf-8", newline="") as f:  # a carriage return is not hidden
            return f.read()
    except (OSError, UnicodeDecodeError) as e:
        raise Unreadable(f"{os.path.basename(path)}: {type(e).__name__}") from e


def read_bytes(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError as e:
        raise Unreadable(f"{os.path.basename(path)}: {type(e).__name__}") from e


def tree_entries(repo, tree):
    """{path: "mode type id"} of a Git tree."""
    entries = {}
    for record in git(repo, "ls-tree", "-rz", "--full-tree", tree).split("\0"):
        if record:
            meta, path = record.split("\t", 1)
            entries[path] = meta
    return entries


def list_of(repo, source):
    paths = public_list.parse(git(repo, "cat-file", "blob", f"{source}:{LIST}"))
    if paths.unreadable:
        raise Unreadable(f"the list of private {source}")
    return paths


def unclassified(files, paths):
    return [p for p in files if not paths.rule(p, public=False) and not paths.rule(p, public=True)]


def public_files(repo, source, paths=None):
    """{path: "mode type id"}: the files of a private commit that the list (default: its own) names as public."""
    paths = paths or list_of(repo, source)
    return {p: meta for p, meta in tree_entries(repo, source).items() if paths.rule(p, public=True)}


def new_gate(repo, commits, folder):
    """The text rules of the leak gate with the comparison lists of all `commits`, joined in files in `folder`."""
    files = []
    for path in (CORPUS, PATTERNS, PHRASES):
        files.append(os.path.join(folder, os.path.basename(path)))
        with open(files[-1], "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write("\n".join(git(repo, "cat-file", "blob", f"{commit}:{path}") for commit in commits))
    try:
        return GATE.new_gate(files[0], files[1], GATE.load_phrases(files[2]))
    except (GATE.MissingInput, UnicodeDecodeError) as e:
        raise Unreadable(f"the comparison lists ({type(e).__name__})") from e


def private_copies(repo, sources, tree, head, paths):
    """The files of `tree` that public commit `head` does not have yet and that are, byte for byte, a file which was at a
    path that is not public in any private commit up to one of `sources`. A changed text is not found (the owner reads the diff).
    The list can release one file with its blob id. `repo` only borrows the private objects and has no list of cut commits,
    so `git log` fails when a shallow private clone lacks one."""
    known = {meta.split()[2] for meta in tree_entries(repo, head).values()}
    new = {p: meta.split()[2] for p, meta in tree_entries(repo, tree).items()}
    new = {p: blob for p, blob in new.items() if blob not in known and paths.released.get(p) != blob}
    wanted, private = set(new.values()), set()
    # -m --root: every file that a commit, also the first one or a merge, has and one of its parents has not.
    log = iter(git(repo, "log", "--format=", "--raw", "-z", "-m", "--root", "--no-renames", "--no-abbrev", *sources, "--").split("\0"))
    for change in log:
        if change.strip():
            blob, path = change.split()[3], next(log)
            if blob in wanted and not paths.rule(path, public=True):
                private.add(blob)
    private = {blob for blob in private if int(git(repo, "cat-file", "-s", blob)) >= COPY_MIN_BYTES}
    return sorted(p for p, blob in new.items() if blob in private)


# MARK: the test branch

def unique_keys(pairs):
    if len(dict(pairs)) != len(pairs):
        raise ValueError("a key is used twice")
    return dict(pairs)


def record_findings(repo, ref, source):
    """What is wrong with the record of `source`, without any value of the record."""
    path = f"{RECORDS}{source}.json"
    if path not in tree_entries(repo, ref):
        return [f"{source}: no approval record"]
    try:
        record = json.loads(git(repo, "cat-file", "blob", f"{ref}:{path}"), object_pairs_hook=unique_keys)
    except (ValueError, RecursionError):
        return [f"{source}: the approval record is not valid JSON"]
    if not isinstance(record, dict):
        return [f"{source}: the approval record is not a JSON object"]
    findings = [f"{source}: {field} of the approval record is missing or blank" for field in RECORD_FIELDS
                if not isinstance(record.get(field), str) or not record[field].strip()]
    if findings:
        return findings
    if record["commit"] != source:
        findings.append(f"{source}: the approval record is for another commit")
    try:
        if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", record["approved_on"]):
            raise ValueError
        datetime.date.fromisoformat(record["approved_on"])
    except ValueError:
        findings.append(f"{source}: approved_on is not a date like 2026-12-19")
    return findings


def changed_records(repo, ref):
    """Records that a commit of the branch changed or deleted."""
    log = git(repo, "log", "--format=", "--full-history", "-m", "--no-renames", "--diff-filter=a", "--name-only", ref, "--", RECORDS)
    return sorted(set(log.split()))


def approval_findings(repo, ref, source):
    changed = f"{RECORDS}{source}.json" in changed_records(repo, ref)
    return record_findings(repo, ref, source) + ([f"{source}: the approval record was changed or deleted later"] if changed else [])


def test_commit_findings(repo, commit, source, private_main, public_main, paths, folder):
    """What is wrong with a commit for the test branch. scripts/public-test-branch.sh asks before the push, PB11 after it.
    The lists of `source` pass the checks of a sync. The commit is one commit on a commit of public main, its text is the
    fixed one, and its files are the public files of `source`. With the list `paths` of private main, it passes the leak gate and has no copy of a file that is private there or in
    the history of `source`. No finding names a path."""
    lists = Data(repo, tree=source)
    findings = [f"its source fails {rule}" for rule in TREE_RULES if CHECKS[rule](lists)]
    history = PublicHistory(repo, source)  # the source need not be on private main
    findings += [p for p in [history.sync_problem(commit)] if p]
    header, message = history.raw(commit)
    people = [re.sub(r" \d+ [+-]\d{4}$", "", line) for line in header if not line.startswith(("tree ", "parent "))]
    if people != [f"{field} {SYNC_NAME} <{GATE.NOREPLY}>" for field in ("author", "committer")]:
        findings.append("its author, committer or another header is not the one of the sync account")
    if message != [SYNC_TITLE, "", f"Synced-From: {source}", ""]:
        findings.append("its message has other text than the title and Synced-From")
    if git(repo, "rev-list", "-1", f"{commit}^@", "--not", public_main):
        findings.append("its parent is not on public main: the branch may hold one commit only")
    if findings:
        return findings
    new_gate(repo, [source], folder)  # fails when a comparison list of the source is empty or broken
    gate = new_gate(repo, [private_main, source], folder)
    try:
        entries, tree = GATE.git_entries(repo, commit, "sha1")
    except GATE.GitError as e:
        raise Unreadable(f"git {e}") from e
    if f"tree {tree}" != header[0]:
        findings.append("the scanned files are not the files of the commit")
    GATE.scan_meta(gate, git(repo, "cat-file", "commit", commit))
    GATE.scan_entries(gate, entries, paths)
    copies = private_copies(repo, [private_main, source], commit, f"{commit}^", paths)
    if copies:
        findings.append(f"{len(copies)} new public file(s) have the exact content of a private file")
    return findings + gate.findings


# MARK: the rules. Each check returns its findings; an empty list is a PASS.

def check_list(data):
    return data.list.findings + [f"{p}: not a regular file" for p in (LIST, CORPUS, PATTERNS, PHRASES)
                                 if not data.private_files.get(p, True)]


def check_classified(data):
    return [f"no rule: {p}" for p in unclassified(data.private_files, data.list)]


def check_one_class(data):
    return data.list.overlaps() + public_list.collisions(p for p in data.private_files if data.list.rule(p, public=True))


def check_no_private_path(data):
    """Nothing private on any public branch: no private path, no exact copy of a private file, no private text."""
    findings = [f"{data.list.rule(path, public=False)}: {path} (public branches: {', '.join(branches)})"
                for path, branches in data.public_paths.items() if data.list.rule(path, public=False)]
    main = data.public_branches["main"]
    for branch, commit in sorted(data.public_branches.items()):
        if branch == TEST_BRANCH:
            continue  # PB11 compares it with the public main it was built on, which can be older than this one
        findings += [f"{path} (public branches: {branch}): the exact content of a private file"
                     for path in private_copies(data.store, [data.private_main], commit, main, data.list)]
    gate, before = data.gate, len(data.gate.findings)
    for path, where, link, content in data.published:
        gate.path_rules(where, path)
        if link:
            gate.text_rules(where, content.decode("utf-8", "replace"))
        else:
            gate.file_rules(where, path, content)
    return findings + gate.findings[before:]


def check_public_classified(data):
    return [f"no rule: {path} (public branches: {', '.join(data.public_paths[path])})"
            for path in unclassified(data.public_paths, data.list)]


def check_sync_commits(data):
    findings = [f"{commit}: {problem}" for commit, (claims, problem) in data.foreign_commits.items() if claims]
    if not findings and not data.has_sync:
        raise Unreadable("public main has no sync commit")
    return findings


def check_ported_commits(data):
    return [f"{commit}: no Ported-From in private main names this commit"
            for commit, (claims, _) in data.foreign_commits.items() if not claims]


def check_rule_table(data):
    """The table and CHECKS name the same rules and checks, and the table and the test file the same tests."""
    rows = {}
    lines = data.text(TABLE).splitlines()
    required = [re.findall("`([^`]+)`", line) for line in lines if line.startswith(REQUIRED_LINE)]
    if required != [list(public_list.REQUIRED_PRIVATE)]:
        return [f"the line {REQUIRED_LINE!r} and REQUIRED_PRIVATE in scripts/public_list.py name different entries"]
    for line in lines:
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if line.startswith("| PB"):
            if len(cells) != 5 or not all(cells) or cells[0] in rows:
                return [f"{cells[0]}: a row needs a new ID and five filled cells"]
            rows[cells[0]] = (re.findall(r"`(\w+)`", cells[3]), re.findall(r"`(\w+)`", cells[4]))
    findings = [f"{r}: in the table, but no check runs it" for r in sorted(set(rows) - set(CHECKS))]
    findings += [f"{r}: a check without a row in the table" for r in sorted(set(CHECKS) - set(rows))]
    source = data.text(TESTS)
    if re.search(r"skip|expectedFailure", source, re.I):
        findings.append(f"{TESTS}: no test may be left out (a test that does not run proves nothing)")
    tests = re.findall(r"^    def (test_(PB\d+)_\w+)\(", source, re.M)
    for rule in sorted(set(rows) & set(CHECKS)):
        checks, named = rows[rule]
        if checks != [CHECKS[rule].__name__]:
            findings.append(f"{rule}: the table names another check than {CHECKS[rule].__name__}")
        found = {name for name, r in tests if r == rule}
        if not found or set(named) != found:
            findings.append(f"{rule}: the table and {TESTS} name different tests: {sorted(set(named) ^ found)}")
    return findings


def check_links(data):
    return [f"{where}: a symlink that the list does not allow with this target" for path, where, link, target in data.published
            if link and not GATE.is_listed_link(path, target, data.list)]


def check_binaries(data):
    return [f"{where}: not text and not a listed binary file" for path, where, link, content in data.published
            if not link and GATE.is_unlisted_binary(path, content)]


def check_test_branch_approved(data):
    """The test branch is one approved commit that would pass the checks before a push."""
    head = data.public_branches.get(TEST_BRANCH)
    findings = [f"{path}: this record was changed or deleted later" for path in changed_records(data.store, data.approvals)]
    if head is None:
        return findings
    source, problems = PublicHistory(data.store, head).source(head), ["it does not name one source commit"]
    if source:
        git(data.store, "fetch", "-q", "--no-tags", data.private, source)
        problems = record_findings(data.store, data.approvals, source) + test_commit_findings(
            data.store, head, source, data.private_main, data.public_branches["main"], data.list, data.scratch)
    return findings + [f"{head} on {TEST_BRANCH}: {problem}" for problem in problems]


CHECKS = {
    "PB1": check_list,
    "PB2": check_classified,
    "PB3": check_one_class,
    "PB4": check_no_private_path,
    "PB5": check_public_classified,
    "PB6": check_sync_commits,
    "PB7": check_ported_commits,
    "PB8": check_rule_table,
    "PB9": check_links,
    "PB10": check_binaries,
    "PB11": check_test_branch_approved,
}
TREE_RULES = ["PB1", "PB2", "PB3"]
CHECKOUT_RULES = TREE_RULES + ["PB8", "PB9", "PB10"]


def report(rules, data, redact=False):
    """Prints the result of each rule; returns the exit code. `redact` prints counts only (Behavior 16)."""
    failed = 0
    for rule in rules:
        try:
            findings = CHECKS[rule](data)
        except Unreadable as e:
            findings = [f"cannot read: {e}"]
        print(f"{rule} {'FAIL' if findings else 'PASS'}" + (f" ({len(findings)})" if findings else ""))
        if findings:
            failed += 1
            for finding in [] if redact else findings:
                print("  " + finding.encode("utf-8", "backslashreplace").decode("utf-8"))
    print(f"public boundary: {len(rules) - failed} of {len(rules)} rules pass")
    return 1 if failed else 0


def write_public_files(repo, tree, rules):
    """The `git ls-tree -rz` records of the files that the list names as public, for `git update-index --index-info`."""
    for path, meta in public_files(repo, tree, public_list.parse(read_file(rules))).items():
        sys.stdout.buffer.write(os.fsencode(f"{meta}\t{path}\0"))
    return 0


def write_copies(repo, source, tree, head, rules):
    for path in private_copies(repo, [source], tree, head, public_list.parse(read_file(rules))):
        print(path.encode("utf-8", "backslashreplace").decode("utf-8"))
    return 0


def reconcile(repo, source, head):
    """Behavior 8: prints the source of the newest sync commit (or nothing), or fails with the public commits since
    then that were not ported into private history up to `source`."""
    history, foreign = PublicHistory(repo, source), []
    for commit in git(repo, "rev-list", head).split():
        if history.sync_problem(commit) is None:
            break
        foreign += [commit] if commit not in history.ported else []
    else:
        commit = None
    print(" ".join(foreign) if foreign else history.source(commit) if commit else "")
    return 3 if foreign else 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="command", required=True)
    check = sub.add_parser("check")
    check.add_argument("--tree", help="a Git tree or commit instead of the files of the checkout")
    check.add_argument("--redact", action="store_true", help="print counts, not paths")
    audit = sub.add_parser("audit")
    audit.add_argument("--private", help="address of the private repository (default: origin of --repo)")
    audit.add_argument("--public", default=PUBLIC_URL, help="address of the public repository")
    files = sub.add_parser("public-files")
    files.add_argument("--tree", required=True)
    port = sub.add_parser("reconcile")
    copies = sub.add_parser("copies")
    copies.add_argument("--tree", required=True, help="the public tree to push")
    for p in (port, copies):
        p.add_argument("--source", required=True, help="the private commit to publish")
        p.add_argument("--head", required=True, help="the head of public main")
    port.add_argument("--repo", required=True)
    approval, tested = sub.add_parser("approval"), sub.add_parser("test-commit")
    approval.add_argument("--ref", required=True, help="the commit with the records")
    tested.add_argument("--commit", required=True, help="the public commit to check")
    tested.add_argument("--main", required=True, help="the commit of private main, for its lists")
    tested.add_argument("--head", required=True, help="the head of public main")
    for p in (approval, tested):
        p.add_argument("--source", required=True, help="the 40-digit ID of the source commit")
    for p in (check, audit, files, copies):
        p.add_argument("--rules", help=f"a list to use instead of {LIST} of the checkout, tree or private main")
    for p in (check, audit, files, copies, approval, tested):
        p.add_argument("--repo", default=os.path.dirname(HERE))
    args = ap.parse_args(argv)
    if args.command in ("public-files", "reconcile", "copies"):
        try:
            if args.command == "copies":
                return write_copies(args.repo, args.source, args.tree, args.head, args.rules)
            return (write_public_files(args.repo, args.tree, args.rules) if args.command == "public-files"
                    else reconcile(args.repo, args.source, args.head))
        except Unreadable as e:
            print(f"public_rules.py {args.command}: {e}", file=sys.stderr)
            return 1
    if args.command == "check":
        return report(TREE_RULES if args.tree else CHECKOUT_RULES, Data(args.repo, tree=args.tree, rules=args.rules),
                      args.redact)
    if args.command in ("approval", "test-commit"):
        try:
            if args.command == "approval":
                findings = approval_findings(args.repo, args.ref, args.source)
            else:
                with tempfile.TemporaryDirectory(prefix="taipo-test-commit-") as folder:
                    findings = test_commit_findings(args.repo, args.commit, args.source, args.main, args.head,
                                                    list_of(args.repo, args.main), folder)
        except Unreadable as e:
            findings = [f"unreadable: {e}"]
        print("\n".join([f"{args.command}: {'FAIL' if findings else 'PASS'}"] + ["  " + f for f in findings]))
        return 1 if findings else 0
    with tempfile.TemporaryDirectory(prefix="taipo-audit-") as scratch:
        try:
            private = args.private or git(args.repo, "remote", "get-url", "origin").strip()
        except Unreadable as e:
            print(f"public boundary: FAIL, {e}")
            return 1
        data = Data(args.repo, rules=args.rules, private=private, public=args.public, scratch=scratch)
        code = report(list(CHECKS), data)
        try:
            print(f"list: {data.rules or 'private main ' + data.private_main}\nrule table and tests: {data.table_from}")
        except Unreadable as e:
            print(f"rule table and tests: cannot read: {e}")
        print("not checked: tags, pull requests and old commits of the public repository; earlier pushes to "
              f"{TEST_BRANCH}; whether the person in an approval record really agreed; whether an idea should stay "
              f"private ({TABLE})")
        return code


if __name__ == "__main__":
    sys.exit(main())
