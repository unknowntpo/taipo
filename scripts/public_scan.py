#!/usr/bin/env python3
"""Spec 019 Behavior 21: the leak check of a public tree before it is pushed: a comparison with private/ and a reading by a model.

  public_scan.py ensure --repo PRIVATE --store STORE --tree TREE --base COMMIT --source COMMIT --main COMMIT
                                    a step of scripts/public-test-branch.sh: finds the record of TREE, or makes the check and
                                    writes one. Exit 0 only when TREE passed.
  public_scan.py decide --tree TREE --group ID [--group ID] --by NAME --reason TEXT
                                    writes down that the owner agreed to publish the findings of a group
  public_scan.py claim --repo PRIVATE --source COMMIT
                                    a step of scripts/public-test-branch.sh --branch main: marks the approval as used

What is read: every line of the public files, unless the same text stood in the same file on public main or in a tree that
passed before. A text that moves to another file is read again there. A line that is left out is counted under a named
reason. Two checks, in this order:
  overlap  a run of HAN_RUN Chinese characters that also stands in a text file under private/. It runs on this computer.
           An HTML file is compared a second time without its inline tags, so <span> or <wbr> inside a sentence hides nothing.
           Until the owner has decided on each finding, nothing is sent to the model.
  model    the lines go into the prompt in parts, with made-up private lines (private/public-scan/decoys.tsv) at random
           places. The model has no tools, so it cannot follow a text that asks it to do something. An answer that is not
           exactly the expected JSON, or that misses a made-up line, is asked for once more; then the check fails.
           The model can overlook something. The record names the model that was asked for; nothing proves which one answered.

The records are on the branch public-approvals; scripts/public_rules.py (ScanRecords) reads and judges them. A record counts
only for the same program, prompt and private files (scan_inputs). For a finding, records and output have its category, public
file and line, and never its text, a private file name or words of the model. Any error means: no record, no push. There
is no option to leave the check out.
Test mode (PUBLIC_SYNC_TEST_MODE=1) takes a fake model (PUBLIC_SCAN_AGENT) and only a local directory as origin.
Standard library only. Python 3.9+.
"""
import argparse
import bisect
import concurrent.futures
import datetime
import hashlib
import html
import html.parser
import json
import os
import random
import re
import secrets
import signal
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # -I drops the script directory
import public_leak_gate as GATE  # noqa: E402
import public_rules as R  # noqa: E402
from public_rules import Unreadable, git  # noqa: E402

PROMPT, DECOYS = R.SCAN_PROMPT, R.SCAN_DECOY_FILE
PRIVATE_URLS = ("https://github.com/unknowntpo/taipo-private.git", "https://github.com/unknowntpo/taipo-private",
                "git@github.com:unknowntpo/taipo-private.git")
BRANCH = R.APPROVALS[len("refs/heads/"):]
TEST_MODE = os.environ.get("PUBLIC_SYNC_TEST_MODE") == "1"

HAN_RUN = 8  # measured 2026-12-23, see Behavior 21: shorter runs are mostly common words and labels
HAN = re.compile("[\u3400-\u4dbf\u4e00-\u9fff\U00020000-\U0003ffff]+")
PAGE = (".html", ".htm", ".xhtml")
# Tags that end a paragraph. Every other tag stands inside a sentence, also one that is not known here: more text is joined, not less.
BLOCKS = frozenset("""address article aside audio blockquote body button canvas caption center col colgroup dd details dialog dir div dl dt
    fieldset figcaption figure footer form h1 h2 h3 h4 h5 h6 head header hgroup hr html iframe legend li main menu nav noscript object ol
    optgroup option p pre script search section select style summary table tbody td template textarea tfoot th thead title tr ul
    video""".split())
# What a reader does not see: a line end of the source with the plain spaces around it, soft hyphens, characters without a width, marks of
# direction and variants. A space that was asked for (&nbsp;, U+3000) stays, so it keeps two words apart.
UNSEEN = re.compile("[ \t\r\f]*\n[ \t\r\n\f]*|"
                    "[\u00ad\u034f\u061c\u180b-\u180f\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufe00-\ufe0f\ufeff\U000e0000-\U000e0fff]")
REFERENCE = re.compile("&(#[0-9]+;?|#[xX][0-9a-fA-F]+;?|[^\t\n\f <&#;]{1,32};?)")  # as html.unescape reads them
PART_BYTES = 80_000
ENTRY_CHARS = 2000  # a longer line becomes several entries; nothing is cut off
JOBS = 3
TIMEOUT = 300  # seconds for one answer
AGENT = "leak-reader"
# `tools: []` leaves the model without file, command and web tools; excludeDefaultComponents also drops the user's own rules.
AGENT_FILE = f"""---
name: {AGENT}
description: Reads the text in the prompt and answers in JSON.
tools: []
excludeDefaultComponents: true
mainAgent: true
subagent: false
commandExecutionPolicy: "off"
---
You read the text in the prompt and answer with one JSON object. You have no tools.
"""
# A second lock, should a later version of the program give the agent a tool again.
SETTINGS = json.dumps({"permissions": {"deny": [f"{a}(*)" for a in ("command", "read_file", "write_file", "read_url", "mcp")]}})

KNOWN, REPEATED = "the same text was in this file before, public or passed", "the same new line is in this file twice"
ZHUYIN, LOCK, BINARY = "zhuyin table, computed again from the public zh.tsv", "checksum or registry line of Cargo.lock", "binary file, checked by PB10"
ZHUYIN_SOURCE = "Sources/TaipoCore/Resources/zh.tsv"
ZHUYIN_TABLES = {f"contracts/hsb-golden/zhuyin-{n}.tsv" for n in ("readings", "exact", "homophones")}
LOCK_FILES = {"linux/rust/Cargo.lock", "rust/taipo-core-ffi/Cargo.lock", "rust/taipo-shared-primitives-ffi/Cargo.lock"}
LOCK_LINE = re.compile(r'checksum = "[0-9a-f]{64}"|source = "registry\+https://github\.com/rust-lang/crates\.io-index"')


class Failed(Exception):
    """The check could not be completed. The text is safe to print."""


# MARK: what is new

def text_of(data):
    return next(GATE.text_decodings(data), None) if GATE.is_text(data) else None


def blobs(store, ids):
    try:
        return GATE.cat_batch(store, sorted(ids), "blob", "sha1")
    except GATE.GitError as e:
        raise Unreadable(f"git {e}") from e


def files_of(store, tree):
    """{path: blob id}; a link counts as a file with its target as text."""
    return {p: meta.split()[2] for p, meta in R.tree_entries(store, tree).items()}


def passed_files(store, records):
    """The public files of every tree that passed before, computed again from its private source."""
    for tree, source in records.passed().items():
        try:
            files = R.public_files(store, source)
        except Unreadable:  # its source is not on this computer: more lines are read, not fewer
            continue
        if GATE.tree_id([(os.fsencode(p), *meta.split()[::2]) for p, meta in files.items()], "sha1") == tree:
            yield {p: meta.split()[2] for p, meta in files.items()}


def zhuyin_line(line, pairs):
    """Is this line of a zhuyin table nothing but pairs of keys and characters of the public word list, and a weight?"""
    cells = line.split("\t")
    if len(cells) < 2 or not all(cells):
        return False
    if (cells[1].replace("_", " "), cells[0]) in pairs:
        return all((keys.replace("_", " "), cells[0]) in pairs for keys in cells[1:])
    return all((cells[0], c) in pairs for c in cells[1]) and all(re.fullmatch(r"-\d+(\.\d+)?", w) for w in cells[2:]) and len(cells) < 4


class New:
    """The new lines of a public tree: `lines` = [(path, number, text)], and how many were left out for which reason.
    Only the same text in the same file counts as known: a decision about one file says nothing about another one."""

    def __init__(self, store, tree, base, records):
        files, before = files_of(store, tree), {}  # before: {path: the blobs that this file had}
        for known in [files_of(store, base), *passed_files(store, records)]:
            for path, blob in known.items():
                before.setdefault(path, set()).add(blob)
        changed = {p: blob for p, blob in files.items() if blob not in before.get(p, ())}
        words_at = {ZHUYIN_SOURCE: files[ZHUYIN_SOURCE]} if ZHUYIN_SOURCE in files else {}
        data = blobs(store, {*changed.values(), *words_at.values(), *(b for p in changed for b in before.get(p, ()))})
        pairs = {tuple(line.split("\t")[:2]) for blob in words_at.values() for line in (text_of(data[blob]) or "").split("\n")}
        self.files = sorted(changed)
        self.known_text = {}  # {path: the texts that this file had}
        self.lines, self.total, self.skipped = [], 0, {}
        self.pages = {}  # {path: the whole text of a new or changed HTML file}
        for path in self.files:
            self.known_text[path] = [t for t in (text_of(data[blob]) for blob in before.get(path, ())) if t is not None]
            known, seen = {line.strip() for text in self.known_text[path] for line in text.split("\n")}, set()
            if path not in before:  # the name of a new file is published too
                self.total += 1
                self.lines.append((path, 0, path))
            text = text_of(data[changed[path]])
            if text is None:
                self.skip(BINARY)
                continue
            if path.lower().endswith(PAGE):
                self.pages[path] = text
            for number, line in enumerate(text.split("\n"), 1):
                line = line.strip()
                if not line:
                    continue
                if line in known:
                    self.skip(KNOWN)
                elif line in seen:
                    self.skip(REPEATED)
                elif path in ZHUYIN_TABLES and zhuyin_line(line, pairs):
                    self.skip(ZHUYIN)
                elif path in LOCK_FILES and LOCK_LINE.fullmatch(line):
                    self.skip(LOCK)
                else:
                    seen.add(line)
                    self.total += 1
                    self.lines.append((path, number, line))

    def skip(self, reason):
        self.total += 1
        self.skipped[reason] = self.skipped.get(reason, 0) + 1


# MARK: the comparison with private/

def han_runs(text):
    """The windows of HAN_RUN Chinese characters in each line."""
    for run in HAN.findall(text):
        for i in range(len(run) - HAN_RUN + 1):
            yield run[i:i + HAN_RUN]


class Page(html.parser.HTMLParser):
    """The text of an HTML file by paragraph: [[(text, where it starts and ends in the source)]]. Comments and attributes are no
    part of a sentence."""

    def __init__(self, source):
        super().__init__(convert_charrefs=True)
        self.rows, self.paragraphs, self.text = [0, *(m.end() for m in re.finditer("\n", source))], [[]], None
        self.feed(source)
        self.close()

    def handle_starttag(self, tag, attrs=()):
        if tag in BLOCKS:
            self.paragraphs.append([])

    def handle_endtag(self, tag):
        self.handle_starttag(tag)

    def handle_data(self, data):
        self.text = data

    def updatepos(self, i, j):
        """The parser calls this after each part, with where that part stood."""
        if self.text is not None:
            row, column = self.getpos()
            start = self.rows[row - 1] + column
            self.paragraphs[-1].append((self.text, start, start + j - i))
            self.text = None
        return super().updatepos(i, j)


def places_of(text, source, start):
    """Where each character of a text starts in the source. A character reference has one place, whatever it stands for."""
    if text == source:
        return range(start, start + len(source))
    places, end = [], 0
    for m in REFERENCE.finditer(source):
        read, whole = html.unescape(m.group()), m.group()
        same = next((n for n in range(len(read)) if read[len(read) - n - 1] != whole[-n - 1]), len(read))  # "&nbsp" may run into the next word
        places += [*range(start + end, start + m.start()), *[start + m.start()] * (len(read) - same), *range(start + m.end() - same, start + m.end())]
        end = m.end()
    places += range(start + end, start + len(source))
    if len(places) != len(text):
        raise AssertionError("a text is not where the parser says")
    return places


def paragraphs(path, source):
    """[(text, where each character starts in the source)] of an HTML file without its inline tags."""
    try:
        found = [([c for text, _, _ in parts for c in text], [p for text, start, end in parts for p in places_of(text, source[start:end], start)])
                 for parts in Page(source).paragraphs]
    except (AssertionError, NotImplementedError) as e:  # html.parser on broken markup
        raise Failed(f"{path} cannot be read as HTML") from e
    result = []
    for chars, places in found:
        joined = "".join(chars)
        hidden = {i for m in UNSEEN.finditer(joined) for i in range(*m.span())}
        seen = [i for i in range(len(joined)) if i not in hidden]
        result.append(("".join(joined[i] for i in seen), [places[i] for i in seen]))
    return result


def in_markup(source, text, places):
    """{where a window starts in the text: (the window, its source with all tags and spaces)} of a paragraph."""
    return {i: (text[i:i + HAN_RUN], source[places[i]:places[i + HAN_RUN - 1]])
            for m in HAN.finditer(text) for i in range(m.start(), m.end() - HAN_RUN + 1)}


def overlaps(new, store, commits):
    """[finding]: one for each stretch of a new line, or of a paragraph of a changed HTML file, whose Chinese text also stands
    in a file under private/. Text that the same file had before is left out. In a paragraph that is text which stood whole in
    a line of the file, or in the very same markup: whether other markup showed it as one sentence is not known here."""
    ids = {blob for commit in commits for path, blob in files_of(store, commit).items() if path.startswith("private/")}
    private = {window for data in blobs(store, ids).values() for window in han_runs(text_of(data) or "")}
    known = {path: {w for text in texts for w in han_runs(text)} for path, texts in new.known_text.items()}
    texts = [(path, text, [number] * len(text), known[path], ()) for path, number, line in new.lines for text in (GATE.unescape(line),)]
    for path, page in new.pages.items():
        before = {key for old in new.known_text[path] for paragraph in paragraphs(path, old) for key in in_markup(old, *paragraph).values()}
        ends = [m.start() for m in re.finditer("\n", page)]
        for text, places in paragraphs(path, page):
            same = {i for i, key in in_markup(page, text, places).items() if key in before}
            texts.append((path, text, [bisect.bisect_left(ends, p) + 1 for p in places], known[path], same))
    found = []
    for path, text, lines, before, same in texts:
        for match in HAN.finditer(text):
            run, start = match.group(), None
            for i in range(len(run) - HAN_RUN + 2):
                window = run[i:i + HAN_RUN]
                hit = window in private and window not in before and match.start() + i not in same
                if hit and start is None:
                    start = i
                if not hit and start is not None:
                    found.append(finding(path, lines[match.start() + start], run[start:i + HAN_RUN - 1], "overlap"))
                    start = None
    return found


def finding(path, number, text, category):
    """A finding stays the same as long as the file and the text do; the line and the category of the model may change."""
    kind = category if category == "overlap" else "model"
    digest = hashlib.sha256(f"{kind}\0{path}\0{text}".encode("utf-8", "surrogatepass")).hexdigest()
    return {"id": digest, "path": path, "line": number, "category": category}


# MARK: the model

def load_decoys(text):
    decoys = {}
    for line in text.split("\n"):
        if line and not line.startswith("#"):
            category, _, sentence = line.partition("\t")
            if category not in R.CATEGORIES or not sentence.strip():
                raise Failed("a line of the made-up lines is not: category, tab, sentence")
            decoys.setdefault(category, []).append(sentence.strip())
    if len(decoys) < R.SCAN_DECOYS:
        raise Failed(f"the made-up lines need {R.SCAN_DECOYS} categories")
    return decoys


def parts_of(lines):
    """[[(path, number, text)]] with at most about PART_BYTES each; every character of every line is in one of them."""
    parts, size, last = [[]], 0, None
    for path, number, line in lines:
        line = re.sub(r"[\x00-\x08\x0b-\x1f\x7f\x85\u2028\u2029]", " ", line)
        for i in range(0, len(line), ENTRY_CHARS):
            if size > PART_BYTES:
                parts.append([])
                size, last = 0, None
            if path != last:
                parts[-1].append((path, 0, f"=== {path}"))
                last = path
            if number:
                parts[-1].append((path, number, line[i:i + ENTRY_CHARS]))
                size += len(line[i:i + ENTRY_CHARS].encode("utf-8", "replace"))
            size += 12
    return [p for p in parts if p]


def plant(part, decoys, rng):
    """The part with one made-up line at a random place in each third: entries, and the positions of the made-up lines."""
    entries, planted = list(part), []
    for third, category in reversed(list(enumerate(rng.sample(sorted(decoys), R.SCAN_DECOYS)))):
        sentence = re.sub(r"\{([dx])\}", lambda m: rng.choice("123456789" if m.group(1) == "d" else "abcdefghjkmnpqrstuvwxyz"),
                          rng.choice(decoys[category]))
        low, high = len(part) * third // R.SCAN_DECOYS, len(part) * (third + 1) // R.SCAN_DECOYS
        at = max(1, rng.randint(low, high))  # never above the first file name
        entries.insert(at, (None, 0, rng.choice(("{}", "// {}", "# {}", '"{}",', "/// {}")).format(sentence)))
        planted = [at] + [p + 1 for p in planted]
    return entries, planted


def ask(prompt, folder):
    """The answer of the model as text."""
    agent = os.environ.get("PUBLIC_SCAN_AGENT") if TEST_MODE else None
    command = [agent or "agy", "--agent", AGENT, "--no-server", "--disable-slash-commands", "--model", R.SCAN_MODEL,
               "--settings", SETTINGS, "--output-format", "json", "--print-timeout", f"{TIMEOUT}s"]
    try:
        process = subprocess.Popen(command, cwd=folder, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                   start_new_session=True)
    except OSError as e:
        raise Failed(f"the model program did not start ({type(e).__name__})") from e
    with process:
        try:
            out, _ = process.communicate(prompt.encode("utf-8", "replace"), timeout=TIMEOUT + 15)
        except subprocess.TimeoutExpired:
            raise Failed("the model did not answer in time") from None
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
    try:
        reply = json.loads(out)
        status, text = reply["status"], reply["response"]
    except (ValueError, KeyError, TypeError):
        raise Failed("the model program gave no result") from None
    if process.returncode != 0 or status != "SUCCESS" or not isinstance(text, str):
        raise Failed("the model could not be reached, or its quota is used up")
    return text


def read_answer(text, code, count):
    """{entry number: category}; Failed when the answer is not exactly what was asked for: one JSON object, nothing around
    it (no Markdown either), and no entry twice."""
    try:
        answer = json.loads(text, object_pairs_hook=R.unique_keys)
        if set(answer) != {"code", "findings"} or answer["code"] != code or not isinstance(answer["findings"], list):
            raise ValueError
        found = {}
        for f in answer["findings"]:
            if set(f) != {"entry", "category"} or type(f["entry"]) is not int or not 0 <= f["entry"] < count \
                    or f["category"] not in R.CATEGORIES or f["entry"] in found:
                raise ValueError
            found[f["entry"]] = f["category"]
        return found
    except (ValueError, TypeError, RecursionError):
        raise Failed("the answer of the model has the wrong form, or it did not read to the end") from None


def read_part(part, prompt, decoys, folder):
    """(findings, made-up lines that were planted). What a failed first try found is kept."""
    found, problem = {}, None
    for _ in range(2):
        rng, code = random.SystemRandom(), secrets.token_hex(4)
        entries, planted = plant(part, decoys, rng)
        text = "\n".join(f"[{i}] {entry[2]}" for i, entry in enumerate(entries))
        try:
            answer = read_answer(ask(f"{prompt}\n\n{text}\n[{len(entries)}] END {code}\n", folder), code, len(entries))
        except Failed as e:
            problem = str(e)
            continue
        for i, category in answer.items():
            path, number, line = entries[i]
            if path is not None:
                item = finding(path, number, line, category)
                found[item["id"]] = item
        missed = [i for i in planted if i not in answer]
        if not missed:
            return list(found.values()), len(planted)
        problem = f"the model missed {len(missed)} of {len(planted)} made-up private lines"
    raise Failed(f"{problem} (two tries)")


def read_all(lines, prompt, decoys):
    parts, findings, planted = parts_of(lines), [], 0
    with tempfile.TemporaryDirectory(prefix="taipo-public-scan-") as folder:
        os.makedirs(os.path.join(folder, ".agents", "agents"))
        with open(os.path.join(folder, ".agents", "agents", AGENT + ".md"), "w", encoding="utf-8") as f:
            f.write(AGENT_FILE)
        with concurrent.futures.ThreadPoolExecutor(JOBS) as pool:
            jobs = [pool.submit(read_part, part, prompt, decoys, folder) for part in parts]
            try:
                for n, job in enumerate(concurrent.futures.as_completed(jobs), 1):
                    found, count = job.result()
                    findings += found
                    planted += count
                    print(f"leak check: {n} of {len(parts)} parts read", flush=True)
            except Failed:
                for job in jobs:  # one missing part is enough: ask no more
                    job.cancel()
                raise
    return findings, len(parts), planted


# MARK: the records

def origin_of(repo):
    """The records are private: they are read from and pushed to one address, the private repository."""
    url = git(repo, "remote", "get-url", "--all", "origin").strip()
    if not (os.path.isdir(url) if TEST_MODE else url in PRIVATE_URLS):
        raise Failed("origin is not the private repository")
    if git(repo, "remote", "get-url", "--push", "--all", "origin").strip() != url:
        raise Failed("origin pushes to another address than it reads from")
    return url


def fetch_records(repo):
    git(repo, "fetch", "-q", "--no-tags", "origin", f"+{R.APPROVALS}:refs/remotes/origin/{BRANCH}")
    return git(repo, "rev-parse", "--verify", f"refs/remotes/origin/{BRANCH}^{{commit}}").strip()


def add_record(repo, path, record, title):
    """Adds one new file to the branch public-approvals. Nothing on it is ever changed, and it is never force-pushed."""
    origin_of(repo)
    identity = ["-c", f"user.name={R.SYNC_NAME}", "-c", f"user.email={GATE.NOREPLY}", "-c", "commit.gpgsign=false"]
    with tempfile.TemporaryDirectory(prefix="taipo-public-record-") as folder:
        with open(os.path.join(folder, "record"), "w", encoding="utf-8") as f:
            json.dump(record, f, ensure_ascii=False, indent=1)
            f.write("\n")
        blob = git(repo, "hash-object", "-w", "--no-filters", os.path.join(folder, "record")).strip()
        for _ in range(3):  # another record can arrive in between
            head = fetch_records(repo)
            files = R.tree_entries(repo, head)
            if path in files:
                raise Failed("there is a record with this name already")
            files[path] = f"100644 blob {blob}"
            commit = git(repo, *identity, "commit-tree", write_tree(repo, files, folder), "-p", head, "-m", title).strip()
            try:
                git(repo, "-c", "core.hooksPath=/dev/null", "push", "-q", "--no-follow-tags", "origin", f"{commit}:{R.APPROVALS}")
                return fetch_records(repo)
            except Unreadable:
                continue
    raise Failed(f"cannot write to the branch {BRANCH} of the private repository")


def write_tree(repo, files, folder):
    env = {**os.environ, "GIT_INDEX_FILE": os.path.join(folder, "index")}
    lines = "".join(f"{meta}\t{path}\0" for path, meta in files.items())
    for args, data in ((["read-tree", "--empty"], None), (["update-index", "-z", "--index-info"], lines.encode())):
        if subprocess.run(["git", "-C", repo, *args], env=env, input=data, capture_output=True).returncode:
            raise Unreadable(f"git {args[0]} failed")
    r = subprocess.run(["git", "-C", repo, "write-tree"], env=env, capture_output=True)
    if r.returncode:
        raise Unreadable("git write-tree failed")
    return r.stdout.decode().strip()


def groups_of(findings):
    """{group id: [findings]}: what the owner decides at once, the findings of one kind in one file."""
    groups = {}
    for f in findings:
        groups.setdefault((f["path"], f["category"]), []).append(f)
    return {hashlib.sha256("".join(sorted(f["id"] for f in found)).encode()).hexdigest()[:12]: found
            for _, found in sorted(groups.items())}


def show(records, tree, findings):
    """Prints the undecided findings, for the coordinator to pass on to the owner: a fixed code, the public file and lines."""
    left = {f["id"] for f in records.undecided(findings)}
    open_groups = {g: [f for f in found if f["id"] in left] for g, found in groups_of(findings).items()}
    open_groups = {g: found for g, found in open_groups.items() if found}
    print(f"leak check: {len(open_groups)} group(s) of findings need a decision of the owner")
    for group, found in open_groups.items():
        lines = sorted({f["line"] for f in found})
        where = ",".join(map(str, lines[:8])) + (",..." if len(lines) > 8 else "")
        print(f"  {group}  {found[0]['category']}  {found[0]['path']}:{where} ({len(found)} text(s))")
    print("Only the owner decides. After the owner agreed to a group:\n  python3 -I scripts/public_scan.py decide --tree "
          f"{tree} --group ID --by NAME --reason TEXT\nthen run the same command again. To refuse, take the text out.")


def make_record(args, records):
    """The check itself. Failed, before anything goes to the model, when a text that also stands under private/ has no decision."""
    prompt, decoy_text = (git(args.store, "cat-file", "blob", f"{args.main}:{p}") for p in (PROMPT, DECOYS))
    decoys = load_decoys(decoy_text)
    if not all(c in prompt for c in R.CATEGORIES):
        raise Failed("the prompt does not name every category")
    new = New(args.store, args.tree, args.base, records)
    print(f"leak check: {new.total} lines in {len(new.files)} new or changed files, {len(new.lines)} to read")
    for reason, count in sorted(new.skipped.items()):
        print(f"  not read again: {count} ({reason})")
    record = {"tree": args.tree, "base": args.base, "source": args.source, "inputs": records.inputs,
              "model": R.TEST_MODEL if TEST_MODE else R.SCAN_MODEL, "checked_on": datetime.date.today().isoformat()}
    found = in_order(overlaps(new, args.store, [args.main, args.source]))
    if records.undecided(found):
        name = hashlib.sha256("".join(sorted(f["id"] for f in found)).encode()).hexdigest()[:12]
        path = f"{R.OVERLAPS}{args.tree}-{name}.json"
        if path not in records.files:  # decide needs the findings
            add_record(args.repo, path, {**record, "findings": found}, f"Leak check of public tree {args.tree}: stopped")
        show(records, args.tree, found)
        raise Failed("new text also stands in a private file; nothing was sent to the model")
    answers, parts, planted = read_all(new.lines, prompt, decoys)
    return {**record, "parts": parts, "decoys": {"planted": planted, "caught": planted},
            "lines": {"total": new.total, "read": len(new.lines), "left_out": new.skipped}, "findings": in_order(found + answers)}


def in_order(findings):
    """Each finding once, with its first line."""
    unique = {f["id"]: f for f in sorted(findings, key=lambda f: f["line"], reverse=True)}
    return sorted(unique.values(), key=lambda f: (f["path"], f["line"], f["id"]))


def ensure(args):
    origin_of(args.repo)
    inputs = R.scan_inputs(args.store, args.main, args.source)
    records, path = R.ScanRecords(args.store, fetch_records(args.repo), inputs), R.scan_path(args.tree, inputs)
    if path not in records.files and path not in records.changed:
        head = add_record(args.repo, path, make_record(args, records), f"Leak check of public tree {args.tree}")
        records = R.ScanRecords(args.store, head, inputs)
    problem = records.problem(args.tree)
    if problem:
        try:
            show(records, args.tree, records.scan(path, args.tree)["findings"])
        except ValueError:
            pass  # not a usable record: `problem` says why
        raise Failed(problem)
    print(f"leak check: passed (the record is on {BRANCH})")


def decide(args):
    origin_of(args.repo)
    records, groups = R.ScanRecords(args.repo, fetch_records(args.repo)), {}
    for path in records.paths(args.tree) + records.paths(args.tree, R.OVERLAPS):
        try:
            findings = records.load(path).get("findings")
        except ValueError as e:
            raise Failed(str(e)) from None
        if not isinstance(findings, list) or not all(map(R.finding_is_plain, findings)):
            raise Failed("a record of this tree is not valid")
        groups.update(groups_of(findings))
    if not args.by.strip() or not args.reason.strip():
        raise Failed("--by and --reason must not be blank")
    if not set(args.group) <= set(groups):
        raise Failed("there is no such group in the records of this tree")
    for group in args.group:
        add_record(args.repo, f"{R.DECISIONS}{args.tree}-{group}.json", {
            "tree": args.tree, "group": group, "findings": sorted({f["id"] for f in groups[group]}), "approved_by": args.by,
            "approved_on": datetime.date.today().isoformat(), "reason": args.reason}, f"Owner decision on {group}")
        print(f"decision written: {group} ({len(groups[group])} finding(s)), approved by {args.by}")


def claim(args):
    """Behavior 24. add_record refuses a name that is there already, so only one run can use an approval. The ID of the run
    makes its commit unique: two runs in the same second would write the same commit, and both pushes would pass."""
    name, findings = R.main_approval(args.repo, fetch_records(args.repo), args.source, "unused")
    if findings:
        raise Failed(findings[0])
    head = add_record(args.repo, R.MAIN_USED + name, {"commit": args.source, "used_on": datetime.date.today().isoformat(), "run": args.run},
                      f"Approval used: {name}")
    if R.main_approval(args.repo, head, args.source, args.run)[1]:
        raise Failed("the mark of this run cannot be read back")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="command", required=True)
    ensured, decided, claimed = (sub.add_parser(name) for name in ("ensure", "decide", "claim"))
    claimed.add_argument("--source", required=True)
    claimed.add_argument("--repo", required=True)
    claimed.add_argument("--run", required=True, help="an ID that no other run has")
    ensured.add_argument("--store", required=True, help="a repository with the public tree and the private objects")
    for name in ("base", "source", "main"):
        ensured.add_argument("--" + name, required=True)
    decided.add_argument("--group", required=True, action="append")
    decided.add_argument("--by", required=True, help="GitHub account of the owner who agreed")
    decided.add_argument("--reason", required=True)
    for p in (ensured, decided):
        p.add_argument("--repo", default=os.path.dirname(HERE), help="the private repository")
        p.add_argument("--tree", required=True)
    args = ap.parse_args(argv)
    try:
        if not TEST_MODE and os.environ.get("PUBLIC_SCAN_AGENT"):
            raise Failed("PUBLIC_SCAN_AGENT is for test mode only")
        {"ensure": ensure, "decide": decide, "claim": claim}[args.command](args)
    except (Failed, Unreadable) as e:
        print(f"leak check: FAILED, {e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
