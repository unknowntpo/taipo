#!/usr/bin/env python3
"""Spec 019 Behavior 19: the only reader of .public-exclude, and the only test for "is this a public copy".

public-sync.sh (through public_rules.py), public_leak_gate.py and the audit all use parse(). The list is strict on
purpose: a line that is not exactly one of these forms is refused, never interpreted.

  # PRV-01 reason            a header: rule ID and reason, for the entries below it
  private/                   private: exactly this file, or everything below dir/
  # PUB-01 reason
  !Sources/                  public: the same two forms after one `!`
  !Sources/link -> target    the one symlink that may be published at this path, with exactly this target
  !Sources/a = BLOB reason   this file may be published although Git blob BLOB (40 digits) is a private file too

It also reads the @allow lines of the two private phrase lists (split_phrases), for the leak gate and the release check.

Paths are literal: no wildcard, no second `!`, no backslash, no leading `/`, no empty, `.` or `..` part, no space at
the end of a part and no invisible character. Free comments stand above the first header only.
Standard library only. Python 3.10+.
"""
import os
import posixpath
import re
import unicodedata

LIST = ".public-exclude"
# These stay private. To publish one of them, change this line and the rule table in docs/process/public-boundary.md
# (PB8 compares the two), so that the diff shows it.
REQUIRED_PRIVATE = ("private/", ".public-exclude", ".github/workflows/public-sync.yml", "docs/", "AGENTS.md")
# The only files where a phrase of a private list may stand, because a license can require the name of a data source.
# The approved lines are in the private lists, as `@allow FILE LINE`. A new file here needs the approval of the owner.
ATTRIBUTION_FILES = ("NOTICE", "THIRD_PARTY_NOTICES.md")
ALLOW = re.compile(r"@allow (\S+) (.*\S)")
HEADER = re.compile(r"# ((PRV|PUB)-\d{2})(?: (.*))?")
FORBIDDEN = set("*?[]!\\")
ARROW = " -> "
RELEASED = " = "


def is_literal(path):
    parts = path.removesuffix("/").split("/")
    return (path.isprintable() and not FORBIDDEN & set(path) and ARROW not in path and RELEASED not in path
            and all(p == p.strip() and p not in ("", ".", "..") for p in parts))


def fold(path):
    """One spelling for names that a file system may treat as the same: letter case and Unicode form are ignored."""
    return "/".join(unicodedata.normalize("NFC", unicodedata.normalize("NFD", part).casefold())
                    for part in path.removesuffix("/").split("/"))


def alnum(text):
    """Letters and digits only, lowercased: phrases match across spaces, punctuation, comment markers and lines."""
    return "".join(c for c in text.lower() if c.isalnum())


def split_phrases(lines):
    """(phrases, {file: [approved line]}) of the lines of a private phrase list. Every line that starts with `@` must be
    `@allow FILE LINE`: an attribution file, and the whole text of a line that has a listed phrase in it and says more than
    that phrase. The error does not show the line."""
    phrases, allowed = [line for line in lines if not line.startswith("@")], {}
    listed = {alnum(p) for p in phrases} - {""}
    for line in lines:
        if line.startswith("@"):
            m = ALLOW.fullmatch(line)
            if (not m or m[1] not in ATTRIBUTION_FILES or alnum(m[2]) in listed
                    or not any(p in alnum(m[2]) for p in listed)):
                raise ValueError("a line of the private phrase list is not a valid @allow line")
            allowed.setdefault(m[1], []).append(m[2])
    return phrases, allowed


def agreed_allows(texts):
    """The phrase lists of several commits, without the @allow lines that are not in all of them: a branch cannot
    approve a line that private main does not approve."""
    lists = [[line.strip() for line in text.splitlines()] for text in texts]
    return ["\n".join(l for l in lines if not l.startswith("@") or all(l in other for other in lists)) for lines in lists]


def is_approved(line, approved):
    """True only for the exact text of an approved line; white space at the end does not count."""
    return line.rstrip() in approved


class PathList:
    def __init__(self):
        self.entries = []    # (path, public, rule)
        self.links = {}      # path -> target
        self.released = {}   # path -> the blob id of a private file that may be published there
        self.unreadable = []  # lines that are not of a known form
        self.findings = []   # every problem of the form, with the unreadable lines

    def rule(self, path, public):
        """The rule ID that puts `path` in this class, or None."""
        for entry, is_public, rule in self.entries:
            if is_public == public and (path.startswith(entry) if entry.endswith("/") else path == entry):
                return rule
        return None

    def overlaps(self):
        """Entries that are the same or contain each other, also when only letter case or Unicode form differs."""
        found = []
        folded = [(fold(path), path, rule) for path, _, rule in self.entries]
        for i, (a, path, rule) in enumerate(folded):
            for b, other, other_rule in folded[i + 1:]:
                if a == b or a.startswith(b + "/") or b.startswith(a + "/"):
                    found.append(f"{rule} and {other_rule}: {path} and {other}")
        return found


def collisions(paths):
    """Files or folders of one tree whose names differ only in letter case or Unicode form."""
    seen, found = {}, set()
    for path in paths:
        parts = path.split("/")
        for i in range(1, len(parts) + 1):
            name = "/".join(parts[:i])
            first = seen.setdefault(fold(name), name)
            if first != name:
                found.add(f"same name: {first} and {name}")
    return sorted(found)


def parse(text):
    result, reasons, rule, link_lines = PathList(), {}, None, {}
    lines = text.split("\n")
    if lines[-1] == "":
        lines.pop()

    def problem(message):
        result.findings.append(f"line {number}: {message}")

    for number, line in enumerate(lines, 1):
        header = HEADER.fullmatch(line)
        if header:
            rule, reason = header.group(1), (header.group(3) or "").strip()
            if rule in reasons:
                problem(f"{rule} is used twice")
            reasons[rule] = reason
            if not reason:
                problem(f"{rule} has no reason")
            continue
        if line.startswith("#"):
            if rule:  # a mistyped header would put its entries under the rule above
                problem("a comment below the first rule must be a rule header")
            continue
        if line == "":
            continue
        public = line.startswith("!")
        path, special, value = line[public:].partition(ARROW if ARROW in line else RELEASED)
        blob = re.fullmatch(r"([0-9a-f]{40}) \S.*", value) if special == RELEASED else None
        if not is_literal(path) or (special and not (public and not path.endswith("/") and value.isprintable() and (
                blob or special == ARROW and value and value == value.strip() and ARROW not in value))):
            problem("not a literal path")
            result.unreadable.append(number)
            continue
        if rule is None:
            problem("no rule ID above this entry")
        elif rule.startswith("PUB") != public:
            problem(f"{rule} and this entry are not of the same class")
        if special:
            known = result.released if blob else result.links
            if path in known:
                problem("a second line for the same file")
            known[path] = blob.group(1) if blob else value
            if not blob:
                link_lines[path] = number
        else:
            result.entries.append((path, public, rule or "no rule"))
    for path, number in link_lines.items():  # its text is published, so it must name a public path of this repository
        target = posixpath.normpath(posixpath.join(posixpath.dirname(path), result.links[path]))
        if not (result.rule(target, public=True) or result.rule(target + "/", public=True)):
            problem("the target of this link is not a public path")
    private = {path for path, public, _ in result.entries if not public}
    result.findings += [f"the private entry {p} is missing" for p in REQUIRED_PRIVATE if p not in private]
    return result


class NotACheckout(Exception):
    """Nobody can tell whether this folder is the private or the public repository."""


def is_public_copy(root, kind=None):
    """True in the public repository, False in the private one; raises NotACheckout when that is not certain.

    Only TAIPO_REPOSITORY=public (ci.yml sets it) makes a checkout public, so a private checkout with missing files
    never counts as one. The same rule is in Sources/taipo-dev/main.swift and IOSSettingsMapTests.swift."""
    kind = os.environ.get("TAIPO_REPOSITORY", "") if kind is None else kind
    root = os.fspath(root)
    if not all(os.path.isfile(os.path.join(root, p)) for p in ("Package.swift", "Sources/taipo-dev/main.swift")):
        raise NotACheckout("this folder is not the root of the Taipo repository")
    private = any(os.path.lexists(os.path.join(root, p)) for p in ("private", LIST))
    if kind == "public" and not private:
        return True
    if kind in ("", "private") and private:
        return False
    raise NotACheckout("set TAIPO_REPOSITORY=public in a checkout of the public repository" if kind == "" else
                       f"TAIPO_REPOSITORY={kind!r} does not fit the files of this checkout")
