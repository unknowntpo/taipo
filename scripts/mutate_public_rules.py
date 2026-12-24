#!/usr/bin/env python3
"""Spec 019 G56: mutation test of the public boundary rules. Each mutant breaks one check on purpose in a temporary
copy; a test of the boundary rules or workflow policy must then fail. Run: python3 -I scripts/mutate_public_rules.py [--jobs N]

A mutant is caught only by a failed assertion of a test of its rule. A test that ends in an ERROR (any exception), or a
traceback of a script that the sync started, means that the change broke the code instead of the rule: INVALID.
The run fails when the unchanged copy does not pass, when a change does not apply exactly once, when a mutant is invalid
or survives, or when a rule has no mutant. The private checkout also gets mutants of the real .public-exclude, which
`public_rules.py check` must catch.
"""
import argparse
import concurrent.futures
import glob
import importlib.util
import os
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
RULES, PATHS, SYNC, GATE = "public_rules.py", "public_list.py", "public-sync.sh", "public_leak_gate.py"
SUITE = "test_public_rules.py"
WORKFLOW_SUITE = "test_workflow_policy.py"
WORKFLOW = ".github/workflows/public-sync.yml"
COPIED = [RULES, PATHS, SYNC, GATE, SUITE, "workflow_policy.py"]
LIST = ".public-exclude"
FONT = "site/assets/fonts/noto-sans-tc-taipo.woff2"  # the one pinned binary; a PB10 test reads the real file

# (rule, what is broken, file, old text, new text). The old text must occur exactly once.
MUTANTS = [
    ("G64", "a main push triggers the publish workflow", WORKFLOW,
     "    tags: ['public-*']", "    branches: [main]\n    tags: ['public-*']"),
    ("G64", "every tag triggers the publish workflow", WORKFLOW, "['public-*']", "['*']"),
    ("G64", "manual dispatch enters the publish job", WORKFLOW,
     "github.event_name == 'push' && github.event.created",
     "(github.event_name == 'workflow_dispatch' || github.event_name == 'push')"),
    ("G64", "manual dispatch runs without dry run", WORKFLOW, "--dry-run --release", "--release"),
    ("G64", "an existing tag run can be retried", WORKFLOW, " && github.run_attempt == '1'", ""),
    ("G64", "the deploy key stays in the environment", WORKFLOW, "unset PUBLIC_DEPLOY_KEY", ":"),
    ("G64", "the deploy key file keeps its permissions", WORKFLOW, 'chmod 600 "$key"', ":"),
    ("G64", "the deploy key file is not cleaned up", WORKFLOW, "trap 'rm -f \"$key\"' EXIT", ":"),
    ("G64", "Sync does not pass the tag ref", WORKFLOW, ' --tag-ref "$GITHUB_REF"', ""),
    ("G64", "SSH skips strict host verification", WORKFLOW, "StrictHostKeyChecking=yes", "StrictHostKeyChecking=no"),
    ("G64", "a new run cancels an active sync", WORKFLOW, "cancel-in-progress: false", "cancel-in-progress: true"),
    ("G64", "Sync uses HEAD in place of the event SHA", WORKFLOW,
     ' --tag-ref "$GITHUB_REF" --source "$GITHUB_SHA"', ' --tag-ref "$GITHUB_REF" --source HEAD'),
    ("G65", "the script accepts a retry", SYNC, '[ "${GITHUB_RUN_ATTEMPT:-}" = 1 ]', "true"),
    ("G65", "the script does not recheck private refs before pushing", SYNC,
     '|| fail "$changed changed; get approval and use a new tag"', "|| true"),
    ("G65", "a source outside main can be published", SYNC,
     'pgit merge-base --is-ancestor "$private_sha" "$main_sha"', "true"),
    ("G65", "the publish tag prefix is optional", SYNC, "^refs/tags/public-[a-z0-9]+", "^refs/tags/[a-z0-9]+"),
    ("G65", "the tag can point away from the event SHA", SYNC, '[ "$tag_sha" = "$private_sha" ]', "true"),
    ("G65", "an earlier source counts as the latest source", RULES,
     "if base not in history.private_commits:", "if False:"),
    ("G66", "an older release ignores the current scan lists", SYNC,
     'if [ -n "$latest" ]; then scan_gate "$latest" "$@" || return 1; fi', ":"),
    ("G66", "an older release ignores private copies from main", SYNC,
     '[ ! -s "$latest/copies" ] || fail "new public files match private files on main"', ":"),
    # PB1: the list
    ("PB1", "reason is optional", PATHS, "            if not reason:\n", "            if False:\n"),
    ("PB1", "entry without a rule ID is accepted", PATHS, '            problem("no rule ID above this entry")\n', "            pass\n"),
    ("PB1", "an entry of the other class is accepted", PATHS, 'elif rule.startswith("PUB") != public:', "elif False:"),
    ("PB1", "rule ID may repeat", PATHS, "if rule in reasons:", "if False:"),
    ("PB1", "mistyped header is accepted", PATHS, "            if rule:  # a mistyped", "            if False:  # a mistyped"),
    ("PB1", "`*` is accepted", PATHS, r'FORBIDDEN = set("*?[]!\\")', r'FORBIDDEN = set("?[]!\\")'),
    ("PB1", "`?` is accepted", PATHS, r'FORBIDDEN = set("*?[]!\\")', r'FORBIDDEN = set("*[]!\\")'),
    ("PB1", "`[` and `]` are accepted", PATHS, r'FORBIDDEN = set("*?[]!\\")', r'FORBIDDEN = set("*?!\\")'),
    ("PB1", "a second `!` is accepted", PATHS, r'FORBIDDEN = set("*?[]!\\")', r'FORBIDDEN = set("*?[]\\")'),
    ("PB1", "a backslash is accepted", PATHS, r'FORBIDDEN = set("*?[]!\\")', 'FORBIDDEN = set("*?[]!")'),
    ("PB1", "every leading `!` is dropped", PATHS, "line[public:].partition(", 'line.lstrip("!").partition('),
    ("PB1", "an invisible character is accepted", PATHS, "(path.isprintable() and not", "(not"),
    ("PB1", "an empty entry or part is accepted", PATHS, 'p not in ("", ".", "..")', 'p not in (".", "..")'),
    ("PB1", "`..` is accepted", PATHS, 'p not in ("", ".", "..")', 'p not in ("", ".")'),
    ("PB1", "a space at the end is accepted", PATHS, "all(p == p.strip() and p not", "all(p not"),
    ("PB1", "a link line of any form is accepted", PATHS, "(special and not (public and", "(False and not (public and"),
    ("PB1", "required private entries are not checked", PATHS, "for p in REQUIRED_PRIVATE if p not in private]", "for p in []]"),
    ("PB1", "docs/ may become public", PATHS, '"docs/", "AGENTS.md")', '"AGENTS.md")'),
    ("PB1", "AGENTS.md may become public", PATHS, '"docs/", "AGENTS.md")', '"docs/")'),
    ("PB1", "a wildcard is reported for private entries only", PATHS, "if not is_literal(path) or", "if not (public or is_literal(path)) or"),
    ("PB1", "the sync does not stop at a problem of the list", RULES, 'TREE_RULES = ["PB1", "PB2", "PB3"]', 'TREE_RULES = ["PB2", "PB3"]'),
    ("PB1", "a given list is ignored", RULES, "text = read_file(self.rules)", "text = read_file(os.path.join(self.repo, LIST))"),
    ("PB1", "a symlink is accepted as a comparison list", RULES, "if not data.private_files.get(p, True)]", "if False]"),
    ("PB1", "only the list itself must be a regular file", RULES, "for p in (LIST, CORPUS, PATTERNS, PHRASES)", "for p in (LIST,)"),
    ("PB1", "a symlink of a commit is accepted", RULES, 'p: meta.startswith("100")', "p: True"),
    ("PB1", "a symlink of the checkout is accepted", RULES, "os.path.isfile(full) and not os.path.islink(full)", "os.path.isfile(full)"),
    ("PB1", "a listed link may have any target", PATHS, "if not (result.rule(target, public=True) or", "if False and not (result.rule(target, public=True) or"),
    ("PB1", "only a private target is refused", PATHS, 'if not (result.rule(target, public=True) or result.rule(target + "/", public=True)):', 'if result.rule(target, public=False) or result.rule(target + "/", public=False):'),
    ("PB1", "the link target is not normalized", PATHS, "posixpath.normpath(posixpath.join(posixpath.dirname(path), result.links[path]))", "posixpath.join(posixpath.dirname(path), result.links[path])"),
    ("PB1", "a released file needs no reason", PATHS, r"([0-9a-f]{40}) \S.*", r"([0-9a-f]{40}).*"),
    # PB2: every path is classified, in every mode of the sync
    ("PB2", "files not yet in git are skipped", RULES, '"-co", "--exclude-standard"', '"-c"'),
    ("PB2", "list lets one more path through", RULES, "for p in unclassified(data.private_files, data.list)]", "for p in unclassified(data.private_files, data.list) if not p.startswith(\"plans/\")]"),
    ("PB2", "letter case is ignored", PATHS, "(path.startswith(entry) if entry.endswith(\"/\") else path == entry)", "(path.lower().startswith(entry.lower()) if entry.endswith(\"/\") else path.lower() == entry.lower())"),
    ("PB2", "a file entry covers longer names", PATHS, "else path == entry)", "else path.startswith(entry))"),
    ("PB2", "empty private repository counts as a pass", RULES, '        if not files:\n            raise Unreadable("the private repository has no files")\n', ""),
    ("PB2", "unreadable data counts as a pass", RULES, 'findings = [f"cannot read: {e}"]', "findings = []"),
    ("PB2", "several findings count as a pass", RULES, "        if findings:\n            failed", "        if len(findings) == 1:\n            failed"),
    ("PB2", "sync does not run the rules", SYNC, 'rules check --repo "$repo" --tree "$tree"', 'true check --repo "$repo" --tree "$tree"'),
    ("PB2", "sync ignores the exit code", SYNC, '|| fail "public boundary (paths', '|| echo "public boundary (paths'),
    ("PB2", "sync checks HEAD instead of the source", SYNC, '--repo "$repo" --tree "$tree" --rules', '--repo "$repo" --tree HEAD --rules'),
    ("PB2", "sync skips the rules when git cannot find the list", SYNC, 'rules check --repo "$repo" --tree "$tree"', '! pgit cat-file -e "$tree:.public-exclude" 2>/dev/null || rules check --repo "$repo" --tree "$tree"'),
    ("PB2", "sync goes on after a failed git command", SYNC, '[ "$rc" -eq 0 ] || fail "$name failed (exit $rc; git diagnostics hidden)"', ":"),
    ("PB2", "a git failure inside a test is ignored", SYNC, 'if [ "$new_tree" = "$public_tree" ]; then', 'if [ "$new_tree" = "$(step "read it" qgit rev-parse "$public_head^{tree}")" ]; then'),
    ("PB2", "sync goes on when the public history cannot be read", SYNC, '[ "$rc" -eq 0 ] || fail "read the public history', '[ "$rc" -eq 0 ] || echo "read the public history'),
    ("PB2", "the gate does not check the paths again", GATE, "if (not paths.rule(rel, public=True) or any(", "if (any("),
    ("PB2", "the gate refuses private paths only", GATE, "if (not paths.rule(rel, public=True) or any(", "if (paths.rule(rel, public=False) or any("),
    ("PB2", "the sync publishes every file", RULES, "tree_entries(repo, source).items() if paths.rule(p, public=True)}", "tree_entries(repo, source).items()}"),
    ("PB2", "script ignores its own exit code", RULES, "    sys.exit(main())", "    main()"),
    ("PB2", "sync log shows the path", RULES, "for finding in [] if redact else findings:", "for finding in findings:"),
    # PB3: one class, one name
    ("PB3", "overlapping entries are accepted", RULES, "data.list.overlaps() + public_list", "public_list"),
    ("PB3", "only paths with a dot are compared", PATHS, "                if a == b or a.startswith", '                if "." in path and (a == b) or "." in path and a.startswith'),
    ("PB3", "only the first entry may contain the other", PATHS, ' or b.startswith(a + "/"):', ":"),
    ("PB3", "letter case is ignored nowhere", PATHS, '.casefold())', ")"),
    ("PB3", "Unicode form is not normalized", PATHS, 'unicodedata.normalize("NFC", unicodedata.normalize("NFD", part).casefold())', "part.casefold()"),
    ("PB3", "lower case instead of case folding", PATHS, ".casefold())", ".lower())"),
    ("PB3", "the same name in two spellings is accepted", RULES, " + public_list.collisions(p for p in data.private_files if data.list.rule(p, public=True))", ""),
    ("PB3", "folders in two spellings are accepted", PATHS, "for i in range(1, len(parts) + 1):", "for i in range(len(parts), len(parts) + 1):"),
    ("PB3", "the sync does not check it", RULES, 'TREE_RULES = ["PB1", "PB2", "PB3"]', 'TREE_RULES = ["PB1", "PB2"]'),
    # PB4, PB5: every public branch
    ("PB4", "list lets one more path through", RULES, "if data.list.rule(path, public=False)]", 'if data.list.rule(path, public=False) and path != "docs/plan.md"]'),
    ("PB4", "only main is read", RULES, "in sorted(self.public_branches.items()):\n            entries", 'in [("main", self.public_branches["main"])]:\n            entries'),
    ("PB4", "main is not read", RULES, "                files.setdefault(file, []).append(branch)", '                _ = branch == "main" or files.setdefault(file, []).append(branch)'),
    ("PB4", "failure is only a warning", RULES, "            failed += 1\n", '            failed += rule != "PB4"\n'),
    ("PB4", "failed git command counts as empty output", RULES, "            findings = CHECKS[rule](data)\n        except Unreadable as e:\n            findings = [", '            findings = CHECKS[rule](data)\n        except Unreadable as e:\n            findings = [] if "git" in str(e) else ['),
    ("PB4", "public repository without main counts as a pass", RULES, '            raise Unreadable("the public repository has no branch main")', '            listed = {"main": "0" * 40}'),
    ("PB4", "an empty public main counts as a pass", RULES, 'if branch == "main" and not entries:', "if False:"),
    ("PB4", "a branch that appears during the audit is missed", RULES, "            if fetched == listed:\n", "            if True:\n"),
    ("PB4", "a branch that only appears is missed", RULES, "            if fetched == listed:\n", "            if listed.items() <= fetched.items():\n"),
    ("PB4", "the second difference is accepted too", RULES, '            raise Unreadable("the public branches changed while they were read; run the audit again")', "            pass"),
    ("PB4", "a difference is not read again", RULES, "for _ in range(2):", "for _ in range(1):"),
    ("PB4", "a branch that only moves is missed", RULES, "            if fetched == listed:\n", "            if fetched.keys() == listed.keys():\n"),
    ("PB4", "the sync does not compare with private files", SYNC, '[ "$ncopies" -eq 0 ] ||', "true ||"),
    ("PB4", "only the last private commit is compared", RULES, '"--no-abbrev", *sources, "--")', '"--no-abbrev", "-1", *sources, "--")'),
    ("PB4", "changes of a merge are not compared", RULES, '"-z", "-m", "--root"', '"-z", "--root"'),
    ("PB4", "a path that no entry names is not compared", RULES, "if blob in wanted and not paths.rule(path, public=True):", "if blob in wanted and paths.rule(path, public=False):"),
    ("PB4", "a released file covers every path", RULES, "and paths.released.get(p) != blob}", "and blob not in paths.released.values()}"),
    ("PB4", "a released path covers every content", RULES, "and paths.released.get(p) != blob}", "and p not in paths.released}"),
    ("PB4", "a release has no effect", RULES, " and paths.released.get(p) != blob}", "}"),
    ("PB4", "small files are compared too", RULES, "COPY_MIN_BYTES = 32", "COPY_MIN_BYTES = 0"),
    ("PB4", "larger files are not compared", RULES, "COPY_MIN_BYTES = 32", "COPY_MIN_BYTES = 64"),
    ("PB4", "the audit does not compare other branches", RULES, "commit, main, data.list)]", "main, main, data.list)]"),
    ("PB4", "the audit does not read private text", RULES, "    return findings + gate.findings[before:]", "    return findings"),
    ("PB4", "the audit does not read file names", RULES, "        gate.path_rules(where, path)\n", ""),
    ("PB4", "fragments are compared line by line", GATE, "flat, starts = flatten(lines, normalize)", 'flat, starts = flatten([line + "\\0" for line in lines], normalize)'),
    ("PB4", "missing comparison lists are accepted", RULES, 'raise Unreadable(f"the comparison lists ({type(e).__name__})") from e', "return GATE.Gate([], set(), [])"),
    ("PB4", "audit always exits with 0", RULES, "        return code\n", "        return 0\n"),
    ("PB5", "only main is read", RULES, "in sorted(self.public_branches.items()):\n            entries", 'in [("main", self.public_branches["main"])]:\n            entries'),
    ("PB5", "every exit code is 0", RULES, "return 1 if failed else 0", "return 0"),
    # PB6, PB7: the history of public main, the same for the audit and the sync
    ("PB6", "only the newest commit is read", RULES, 'self.public_branches["main"]).split()', 'self.public_branches["main"]).split()[:1]'),
    ("G91", "only the name is compared", GATE, "not public_list.is_approved(lines[first - 1], approved)", "not any(phrase in alnum(a) for a in approved)"),
    ("G91", "a line with more text than the approved line passes", PATHS, "return line.rstrip() in approved", "return any(a in line for a in approved)"),
    ("G91", "only letters and digits of the line are compared", PATHS, "return line.rstrip() in approved", "return alnum(line) in map(alnum, approved)"),
    ("G91", "a phrase may run into the next line", GATE, "if first != last or not public_list", "if not public_list"),
    ("G91", "a line is approved in every file", GATE, "self.allowed.get(rel, ())", "sum(self.allowed.values(), [])"),
    ("G91", "a line that one commit approves is enough", PATHS, "all(l in other for other in lists)", "any(l in other for other in lists)"),
    ("PB6", "other files are accepted", RULES, "if f\"tree {GATE.tree_id(records, 'sha1')}\" != header[0]:", "if False:"),
    ("PB6", "an executable file counts as the same file", RULES, "        records = [(os.fsencode(p), *meta.split()[::2]) for p, meta in files.items()]\n        if f\"tree {GATE.tree_id(records, 'sha1')}\" != header[0]:",
     "        records = {p: meta.split()[2] for p, meta in files.items()}\n        if records != {p: meta.split()[2] for p, meta in tree_entries(self.store, commit).items()}:"),
    ("PB6", "commit outside private main is accepted", RULES, "if source not in self.private_commits:", "if source is None:"),
    ("PB6", "another author is accepted", RULES, 'for field in ("author", "committer"):', 'for field in ("committer",):'),
    ("PB6", "another committer is accepted", RULES, 'for field in ("author", "committer"):', 'for field in ("author",):'),
    ("PB6", "a merge is accepted", RULES, 'for line in header) != 1:', 'for line in header) < 1:'),
    ("PB6", "another title is accepted", RULES, 'if message[:2] != [SYNC_TITLE, ""]:', 'if message[1:2] != [""]:'),
    ("PB6", "a missing blank line is accepted", RULES, 'if message[:2] != [SYNC_TITLE, ""]:', 'if message[:1] != [SYNC_TITLE]:'),
    ("PB6", "no sync commit counts as a pass", RULES, "if not findings and not data.has_sync:", "if False:"),
    ("PB6", "files without a class are accepted", RULES, "if unclassified(tree_entries(self.store, source), paths):", "if False:"),
    ("PB6", "a later list without public entries counts as old", RULES, 'if not git(self.store, "log", "-1", "--format=%H", "-G^!", source, "--", LIST):', "if not any(public for _, public, _ in list_of(self.store, source).entries):"),
    ("PB6", "old sync commits are read as new ones", RULES, 'if not git(self.store, "log", "-1", "--format=%H", "-G^!", source, "--", LIST):', "if False:"),
    ("PB6", "a second Synced-From is ignored", RULES, "if len(values) == 1 and", "if values and"),
    ("PB7", "Ported-From on any private branch is accepted", RULES, 'value in self.trailers("Ported-From", self.tip)]', 'value in [f"{PUBLIC_SLUG}@{c}" for c in git(self.store, "rev-list", "--all").split()]]'),
    ("PB7", "a line of the body counts as ported", RULES, 'value in self.trailers("Ported-From", self.tip)]', 'value in re.findall("^Ported-From: (.*)$", git(self.store, "log", "--format=%B", self.tip), re.M)]'),
    ("PB7", "more text after the full id is accepted", RULES, 're.fullmatch(f"{PUBLIC_SLUG}@({SHA})", value)', 're.match(f"{PUBLIC_SLUG}@({SHA})", value)'),
    ("PB7", "the sync ignores commits that were not ported", RULES, "return 3 if foreign else 0", "return 0"),
    # PB8: the table
    ("PB8", "rule without a check is accepted", RULES, "for r in sorted(set(rows) - set(CHECKS))]", "for r in []]"),
    ("PB8", "check without a rule is accepted", RULES, "for r in sorted(set(CHECKS) - set(rows))]", "for r in []]"),
    ("PB8", "another check name is accepted", RULES, "if checks != [CHECKS[rule].__name__]:", "if False:"),
    ("PB8", "missing test is accepted", RULES, "if not found or set(named) != found:", "if False:"),
    ("PB8", "the required private entries are not compared", RULES, "if required != [list(public_list.REQUIRED_PRIVATE)]:", "if False:"),
    ("PB8", "a repeated row is accepted", RULES, "not all(cells) or cells[0] in rows:", "not all(cells):"),
    ("PB8", "a test outside the table is accepted", RULES, "if not found or set(named) != found:", "if not found or not set(named) <= found:"),
    ("PB8", "a test that does not run is accepted", RULES, 'if re.search(r"skip|expectedFailure", source, re.I):', "if False:"),
    ("PB8", "the audit reads the table of the checkout", RULES, "    def text(self, path):\n        if self.private and not self.rules:", "    def text(self, path):\n        if False:"),
    ("PB8", "unreadable data counts as a pass", RULES, 'findings = [f"cannot read: {e}"]', "findings = []"),
    # PB9: symlinks
    ("PB9", "sync gate accepts every link", GATE, "if not is_listed_link(rel, e.data, paths):", "if False:"),
    ("PB9", "only targets with .. or ./ at the start are checked", RULES, "if link and not GATE", 'if link and target.startswith((b"..", b"./")) and not GATE'),
    ("PB9", "every target of a listed path is accepted", GATE, "return rel in paths.links and os.fsencode(paths.links[rel]) == target", "return rel in paths.links"),
    ("PB9", "a listed target is accepted at every path", GATE, "return rel in paths.links and os.fsencode(paths.links[rel]) == target", "return target in map(os.fsencode, paths.links.values())"),
    ("PB9", "a longer target is accepted", GATE, "os.fsencode(paths.links[rel]) == target", "target.startswith(os.fsencode(paths.links[rel]))"),
    ("PB9", "only main is read", RULES, "in sorted(self.public_branches.items()):\n            entries", 'in [("main", self.public_branches["main"])]:\n            entries'),
    # PB10: binary data
    ("PB10", "UTF-16 counts as text again", GATE, 'for enc in ("utf-8", "cp950"):', 'for enc in ("utf-8", "utf-16-le", "cp950"):'),
    ("PB10", "UTF-16 with a byte order mark counts as text again", GATE, 'for enc in ("utf-8", "cp950"):', 'for enc in ("utf-8", "cp950") + (("utf-16",) if data[:2] == b"\\xff\\xfe" else ()):'),
    ("PB10", "small files are not checked", RULES, "if not link and GATE.is_unlisted_binary", "if not link and len(content) > 128 and GATE.is_unlisted_binary"),
    ("PB10", "sync gate accepts binary data", GATE, "if gate.file_rules(where, rel, e.data) and is_unlisted_binary(rel, e.data):", "if gate.file_rules(where, rel, e.data) and False:"),
    ("PB10", "an unused image format is accepted as text", GATE, '"jpg jpeg gif ico', '"jpg jpeg ico'),
    ("PB10", "the site font passes with any content", GATE, "return hashlib.sha256(data).hexdigest() not in PINNED_BINARIES[rel]", "return False"),
    ("PB10", "only one of the approved fonts passes", GATE, "hexdigest() not in PINNED_BINARIES[rel]", "hexdigest() not in sorted(PINNED_BINARIES[rel])[:1]"),
    ("PB10", "the site font passes in other letter case", GATE, "    if rel in PINNED_BINARIES:\n        return hashlib.sha256(data).hexdigest() not in PINNED_BINARIES[rel]\n",
     "    if rel.lower() in PINNED_BINARIES:\n        return hashlib.sha256(data).hexdigest() not in PINNED_BINARIES[rel.lower()]\n"),
    ("PB10", "the site font passes at every path", GATE, "    if rel in PINNED_BINARIES:\n        return hashlib.sha256(data).hexdigest() not in PINNED_BINARIES[rel]\n",
     "    if hashlib.sha256(data).hexdigest() in set().union(*PINNED_BINARIES.values()):\n        return False\n"),
    ("PB10", "Big5 text is refused", GATE, 'for enc in ("utf-8", "cp950"):', 'for enc in ("utf-8",):'),
    # PB12: the leak check records
    ("PB12", "no public commit needs a record", RULES, "for commit, branch in scanned_commits(data).items():", "for commit, branch in ():"),
    ("PB12", "only the newest commit of public main needs a record", RULES,
     'commits = {c: "main" for c in git(data.store, "rev-list", main, *(["--not", *old] if old else [])).split()}', 'commits = {main: "main"} if main not in old else {}'),
    ("PB12", "other branches need no record", RULES, "commits.update({c: branch for branch, c in data.public_branches.items() if c not in known})", "pass"),
    ("PB12", "the commits before the rule need a record", RULES, "old = [SCAN_START] if SCAN_START in", "old = [] if SCAN_START in"),
    ("PB12", "a record for another tree counts", RULES, 'if r.get("tree") != tree:', "if False:"),
    ("PB12", "a record of any model counts", RULES, 'if r.get("model") != SCAN_MODEL and not', "if False and not"),
    ("PB12", "a missed made-up line passes", RULES, ' or decoys.get("caught") != decoys["planted"]:', ":"),
    ("PB12", "a finding without a decision passes", RULES, 'return [f for f in findings if', 'return [f for f in [] if'),
    ("PB12", "a decision does not count", RULES, 'released |= set(record["findings"])', "pass"),
    ("PB12", "a decision without a name counts", RULES, 'for k in ("tree", "group", "approved_by", "reason")', 'for k in ("tree", "group", "reason")'),
    ("PB12", "a changed record counts and is not reported", RULES, "self.changed = set(changed_records(repo, ref, *folders))", "self.changed = set()"),
    # PB11: the test branch
    ("PB11", "source on private main needs no record", RULES, "problems = record_findings(data.store, data.approvals, source) +", 'problems = (record_findings(data.store, data.approvals, source) if git(data.store, "rev-list", "-1", source, "--not", data.private_main) else []) +'),
    ("PB11", "commit without a source is accepted", RULES, '["it does not name one source commit"]', "[]"),
    ("PB11", "other files are accepted", RULES, "[history.sync_problem(commit)] if p]", "[None] if p]"),
    ("PB11", "other author or header is accepted", RULES, "if people != [", "if False and people != ["),
    ("PB11", "other message is accepted", RULES, 'if message != [SYNC_TITLE, "", f"Synced-From: {source}", ""]:', "if False:"),
    ("PB11", "only the start of the message is read", RULES, 'if message != [SYNC_TITLE, "", f"Synced-From: {source}", ""]:', 'if message[:2] != [SYNC_TITLE, ""]:'),
    ("PB11", "the path list of the source is not checked", RULES, "for rule in TREE_RULES if CHECKS[rule](lists)]", "for rule in []]"),
    ("PB11", "an empty comparison list of the source is accepted", RULES, "    new_gate(repo, [source], folder)  # fails", "    # fails"),
    ("PB11", "a second commit on the branch is accepted", RULES, 'if git(repo, "rev-list", "-1", f"{commit}^@", "--not", public_main):', "if False:"),
    ("PB11", "the parent must be the head of public main", RULES, 'if git(repo, "rev-list", "-1", f"{commit}^@", "--not", public_main):', 'if f"parent {public_main}" not in header:'),
    ("PB11", "the branch is compared with the new public main", RULES, "commit, f\"{commit}^\", paths)", "commit, public_main, paths)"),
    ("PB11", "PB4 compares it with the new public main too", RULES, "        if branch == TEST_BRANCH:\n", "        if False:\n"),
    ("PB11", "the content is not checked", RULES, "return findings + gate.findings\n", "return findings\n"),
    ("PB11", "copies of a private file are accepted", RULES, "    if copies:\n", "    if False:\n"),
    ("PB11", "only the history of the source is compared", RULES, "private_copies(repo, [private_main, source], commit", "private_copies(repo, [source], commit"),
    ("PB11", "missing record is accepted", RULES, 'return [f"{source}: no approval record"]', "return []"),
    ("PB11", "deleted test branch is a failure", RULES, "    if head is None:\n        return findings\n", "    if head is None:\n        return [\"no test branch\"]\n"),
    ("PB11", "records are not checked without a test branch", RULES, "    if head is None:\n        return findings\n", "    if head is None:\n        return []\n"),
    ("PB11", "broken JSON is accepted", RULES, 'return [f"{source}: the approval record is not valid JSON"]', "return []"),
    ("PB11", "JSON that is not an object is accepted", RULES, 'return [f"{source}: the approval record is not a JSON object"]', "return []"),
    ("PB11", "blank field is accepted", RULES, " or not record[field].strip()]", "]"),
    ("PB11", "record of another commit is accepted", RULES, 'if record["commit"] != source:', "if False:"),
    ("PB11", "impossible date is accepted", RULES, 'datetime.date.fromisoformat(record["approved_on"])', "pass"),
    ("PB11", "changed record is accepted", RULES, '"--diff-filter=a"', '"--diff-filter=D"'),
    ("PB11", "deleted record is accepted", RULES, '"--diff-filter=a"', '"--diff-filter=M"'),
    ("PB11", "unreadable approvals branch counts as empty", RULES, """raise Unreadable(f"the branch {APPROVALS[len('refs/heads/'):]} of the private repository") from e""", 'return "refs/private/main"'),
]
# (what is changed in the real list, old, new, the rules that must fail; none = a person has to notice).
LIST_MUTANTS = [
    ("private entry docs/ removed", "\ndocs/\n", "\n", ["PB1", "PB2"], ""),
    ("docs/ moved to the public class", "\ndocs/\n", "\n# PUB-99 moved\n!docs/\n# PRV-98 rest\n", ["PB1"], ""),
    ("AGENTS.md moved to the public class", "\nAGENTS.md\n", "\n# PUB-99 moved\n!AGENTS.md\n# PRV-98 rest\n", ["PB1"], ""),
    ("docs/ public as well", "\n!Sources/\n", "\n!Sources/\n!docs/\n", ["PB3"], ""),
    ("docs/ public in another spelling", "\n!Sources/\n", "\n!Sources/\n!Docs/\n", ["PB3"], ""),
    ("private entry public-sync.yml removed", "\n.github/workflows/public-sync.yml\n", "\n", ["PB1", "PB2"], ""),
    ("reason of PRV-03 removed", "# PRV-03 ", "# ", ["PB1"], ""),
    ("wildcard in an entry", "\n!Sources/\n", "\n!Sources/\n!new*\n", ["PB1"], ""),
    ("the allowed symlink removed", "TaipoVoiceHelperProtocol -> ../../../Sources/TaipoVoiceHelperProtocol\n", "TaipoVoiceHelperProtocol2 -> x\n", ["PB9"], ""),
    ("the allowed symlink gets another target", " -> ../../../Sources/", " -> ../../../Packages/", ["PB9"], ""),
    ("the allowed symlink gets a private target", " -> ../../../Sources/", " -> ../../../docs/", ["PB1", "PB9"], ""),
    ("linux/ARCHITECTURE.md moved to the public class", "\nlinux/ARCHITECTURE.md\n", "\n# PUB-99 moved\n!linux/ARCHITECTURE.md\n# PRV-98 rest\n", [],
     "it is not a required private entry, so the list is valid; the owner decides this, visible in the diff"),
]


def load_checks():
    spec = importlib.util.spec_from_file_location("public_rules", os.path.join(HERE, RULES))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def every_mutant(checks):
    """The two general mutants of each rule, then the special ones."""
    out = []
    for rule, check in checks.items():
        line = f'    "{rule}": {check.__name__},\n'
        out.append((rule, "rule removed", RULES, line, f'    "{rule}": lambda data: [],\n'))
        out.append((rule, "condition reversed", RULES, line,
                    f'    "{rule}": lambda data: [] if {check.__name__}(data) else ["reversed"],\n'))
    return out + MUTANTS


def run_copy(change=None, rule=None, suite=SUITE, workflow=None):
    """(failing tests, output) of the suite in a fresh copy; `change` = (file, old, new), `rule` limits the tests."""
    with tempfile.TemporaryDirectory(prefix="taipo-mutant-") as d:
        scripts = os.path.join(d, "scripts")
        os.mkdir(scripts)
        for name in COPIED:
            shutil.copy(os.path.join(HERE, name), scripts)
        os.makedirs(os.path.join(d, os.path.dirname(FONT)))
        shutil.copy(os.path.join(ROOT, FONT), os.path.join(d, FONT))
        if workflow is not None:
            wf_dir = os.path.join(d, ".github", "workflows")
            os.makedirs(wf_dir)
            shutil.copy(os.path.join(ROOT, ".github", "workflows", "ci.yml"), wf_dir)
            shutil.copy(os.path.join(HERE, WORKFLOW_SUITE), scripts)
            with open(os.path.join(d, WORKFLOW), "w", encoding="utf-8") as f:
                f.write(workflow)
        if change:
            name, old, new = change
            path = os.path.join(d, name) if name == WORKFLOW else os.path.join(scripts, name)
            with open(path, encoding="utf-8") as f:
                text = f.read()
            if text.count(old) != 1 or old == new:
                return None, f"the change applies {text.count(old)} times, not once"
            with open(path, "w", encoding="utf-8") as f:
                f.write(text.replace(old, new))
            with open(path, encoding="utf-8") as f:
                if f.read() == text:
                    return None, "the file did not change"
        r = subprocess.run([sys.executable, "-W", "ignore", "-I", os.path.join(scripts, suite)] + (["-k", f"test_{rule}_"] if rule else []),
                           capture_output=True, text=True, env=dict(os.environ, TMPDIR=d))
        failing = sorted(set(re.findall(r"^FAIL: (test_\w+)", r.stderr, re.M)))
        crashed = re.search(r"^ERROR: ", r.stderr, re.M) is not None
        for path in glob.glob(os.path.join(d, "**", "diag"), recursive=True):  # the hidden errors of a dry run
            with open(path, encoding="utf-8", errors="replace") as f:
                crashed = crashed or "Traceback (most recent call last)" in f.read()
        ran = re.search(r"^Ran (\d+) test", r.stderr, re.M)
        if crashed or "skipped=" in r.stderr or not ran or int(ran.group(1)) == 0 or (r.returncode != 0) != bool(failing):
            return None, "a test ended in an error or was skipped, or no test ran:\n" + r.stderr[-1500:]
        return failing, r.stderr


def list_results():
    """[(text, caught by, problem)] for the mutants of the real list; None in a public checkout."""
    path = os.path.join(ROOT, LIST)
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        text = f.read()
    results = []
    for what, old, new, expected, reason in LIST_MUTANTS:
        with tempfile.NamedTemporaryFile("w", suffix=".list", encoding="utf-8") as f:
            f.write(text.replace(old, new))
            f.flush()
            r = subprocess.run([sys.executable, "-I", os.path.join(HERE, RULES), "check", "--rules", f.name],
                               capture_output=True, text=True)
        failed = re.findall(r"^(PB\d+) FAIL", r.stdout, re.M)
        problem = "" if text.count(old) == 1 else f"the change applies {text.count(old)} times, not once"
        if not problem and (failed != expected or (r.returncode != 0) != bool(expected)):
            problem = f"expected {expected or 'no failure'}, got {failed} and exit {r.returncode}"
        results.append((what, "check: " + ", ".join(failed) if failed else reason, problem))
    return results


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--jobs", type=int, default=min(4, os.cpu_count() or 1))
    jobs = ap.parse_args().jobs
    start, problems = time.time(), []
    module = load_checks()
    failing, output = run_copy()
    if failing is None or failing:
        print(f"the unchanged copy does not pass: {failing}\n{output}")
        return 1
    print(f"unchanged copy: every test passes ({re.search(r'Ran .*', output).group(0)})")
    workflow_path = os.path.join(ROOT, WORKFLOW)
    if os.path.isfile(workflow_path):
        with open(workflow_path, encoding="utf-8") as f:
            workflow = f.read()
    else:
        workflow = runpy.run_path(os.path.join(HERE, WORKFLOW_SUITE))["SYNC"]
    failing, output = run_copy(rule="G64", suite=WORKFLOW_SUITE, workflow=workflow)
    if failing is None or failing:
        print(f"the unchanged workflow does not pass: {failing}\n{output}")
        return 1
    print(f"unchanged workflow policy: every test passes ({re.search(r'Ran .*', output).group(0)})")
    mutants = every_mutant(module.CHECKS)
    print("\n| Rule | Broken on purpose | File | Result | Caught by |\n| --- | --- | --- | --- | --- |")
    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        normal = [pool.submit(run_copy, m[2:5], m[0], WORKFLOW_SUITE, workflow)
                  if m[2] == WORKFLOW else pool.submit(run_copy, m[2:5], m[0]) for m in mutants]
        for (rule, what, name, _, _), future in zip(mutants, normal):
            failing, output = future.result()
            result = "INVALID" if failing is None else "caught" if failing else "SURVIVED"
            if not failing:
                problems.append(f"{rule} {what}: {result} {output if failing is None else ''}")
            print(f"| {rule} | {what} | {name} | {result} | {', '.join(f'`{t}`' for t in failing or [])} |", flush=True)
    listed = list_results()
    if listed is None:
        print(f"skipped: mutants of the real list, {LIST} is not in the public repository")
    for what, caught, problem in listed or []:
        problems += [f"{LIST}, {what}: {problem}"] if problem else []
        print(f"| list | {what} | {LIST} | {'WRONG' if problem else 'caught' if caught.startswith('check: ') else 'not detectable'} | {caught} |")
    problems += [f"{rule}: no mutant" for rule in module.CHECKS if rule not in {m[0] for m in mutants}]
    count = len(mutants) + len(listed or [])
    print(f"\n{count} mutants, {len(problems)} problem(s), {time.time() - start:.0f} s")
    for problem in problems:
        print("PROBLEM " + problem)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
