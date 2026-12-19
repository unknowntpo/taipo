#!/usr/bin/env python3
"""Spec 019 G52: no public file links to a file that is not public (specs, decisions and research are private).

Run: python3 -I scripts/test_public_docs.py
A private checkout is checked as the public tree that its .public-exclude makes; the public repository as it is.
"""
import os
import posixpath
import re
import subprocess
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)  # -I drops the script directory
import public_list  # noqa: E402

MARKDOWN_LINK = re.compile(r"\]\(<?([^)\s>]+)>?(?:\s+\"[^\"]*\")?\)")
REFERENCE = re.compile(r"^ {0,3}\[[^\]\n]+\]:[ \t]*\n?[ \t]*<?([^\s>]+)>?", re.M)  # [name]: target
SCRIPT_TEXT = re.compile(r"^(?!\s*#).*?\b(docs/[\w./-]+\.md)\b", re.M)  # what a script prints, not its comments
BLOB_LINK = re.compile(r"github\.com/unknowntpo/taipo/(?:blob|tree)/main/([^\s\"'#?)<>]+)")


def checkout_files():
    """Tracked and new files; every file when ROOT is a plain copy without git."""
    r = subprocess.run(["git", "-C", ROOT, "ls-files", "-z", "-co", "--exclude-standard"], capture_output=True, text=True)
    if r.returncode == 0 and os.path.exists(os.path.join(ROOT, ".git")):
        return {p for p in r.stdout.split("\0") if p and os.path.lexists(os.path.join(ROOT, p))}
    return {os.path.relpath(os.path.join(d, f), ROOT) for d, _, files in os.walk(ROOT) for f in files}


def broken_links(files, read):
    """`file -> target` for every repository link in `files` that names nothing in `files`."""
    folders = {posixpath.dirname(p) for p in files}
    folders |= {f[:i] for f in folders for i, c in enumerate(f) if c == "/"} | {""}
    broken = []
    for path in sorted(files):
        if not path.endswith((".md", ".html", ".js", ".swift", ".py", ".sh")) or path == "scripts/test_public_docs.py":
            continue
        text = read(path)
        targets = [posixpath.normpath(t) for t in BLOB_LINK.findall(text)]
        if path.endswith(".md"):
            for target in MARKDOWN_LINK.findall(text) + REFERENCE.findall(text):
                if not re.match(r"[a-z][a-z0-9+.-]*:|#", target, re.I):
                    targets.append(posixpath.normpath(posixpath.join(posixpath.dirname(path), target.split("#")[0])))
        if path.endswith(".sh"):
            targets += SCRIPT_TEXT.findall(text)
        broken += [f"{path} -> {t}" for t in targets if t not in files and t != "." and t not in folders]
    return broken


class PublicDocsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.files = checkout_files()
        cls.public = cls.files
        if not public_list.is_public_copy(ROOT):
            with open(os.path.join(ROOT, public_list.LIST), encoding="utf-8") as f:
                paths = public_list.parse(f.read())
            cls.public = {p for p in cls.files if paths.rule(p, public=True)}

    def test_G52_no_public_file_links_to_a_missing_file(self):
        def read(path):
            with open(os.path.join(ROOT, path), encoding="utf-8", errors="replace") as f:
                return f.read()
        self.assertEqual(broken_links(self.public, read), [])

    def test_G52_the_link_check_finds_a_broken_link(self):
        blob = "https://github.com/unknowntpo/taipo/" + "blob/main/"
        files = {"a/b.md": "[x](../docs/x.md) [ok](c.md#part) [web](https://example.com) [dir](../a) [here](#part)",
                 "a/c.md": "[text][name] [other]\n\n[name]: ../docs/z.md \"title\"\n [other]: <c.md>\n[web]: https://example.com\n",
                 "p.html": f'<a href="{blob}docs/y.md">y</a> <a href="{blob}a/c.md">c</a>',
                 "s.sh": "# see docs/comment.md\ncat <<EOF\nSee docs/setup.md for more.\nEOF\n"}
        self.assertEqual(broken_links(set(files), files.get),
                         ["a/b.md -> docs/x.md", "a/c.md -> docs/z.md", "p.html -> docs/y.md", "s.sh -> docs/setup.md"])


if __name__ == "__main__":
    unittest.main()
