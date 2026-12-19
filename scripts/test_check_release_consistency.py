#!/usr/bin/env python3
"""Spec 019 G34, G54: in a private checkout, check-release-consistency.py requires the private phrase list and the
release checklist (docs/ is private); a public checkout says that it skips the checklist.

Run: python3 -I scripts/test_check_release_consistency.py   (or python3 -m pytest scripts/test_check_release_consistency.py)
Every phrase here is made up.
"""
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
CHECKLIST = "docs/process/release-checklist.md"
ROOT_FILES = ("Package.swift", "Sources/taipo-dev/main.swift")


def load():
    spec = importlib.util.spec_from_file_location("check_release", os.path.join(HERE, "check-release-consistency.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class PrivatePhraseListTests(unittest.TestCase):
    def setUp(self):
        self.cr = load()
        self.root = Path(tempfile.mkdtemp(prefix="taipo-rc-"))
        for rel in self.cr.PUBLIC_TEXT_FILES:
            (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.root / rel).write_text("plain public words\n", encoding="utf-8")
        for rel in ROOT_FILES:
            (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.root / rel).write_text("\n", encoding="utf-8")
        self.repository("public")

    def repository(self, kind):
        patch = mock.patch.dict(os.environ, TAIPO_REPOSITORY=kind)
        patch.start()
        self.addCleanup(patch.stop)

    def phrases(self):
        errors = []
        note = self.cr.check_phrases(self.root, errors)
        return note, [e for e in errors if e.startswith("phrases:")]

    def write_list(self, text):
        self.repository("private")
        path = self.root / self.cr.PRIVATE_PHRASES_FILE
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_G34_public_checkout_uses_public_phrases(self):
        note, errors = self.phrases()
        self.assertEqual(errors, [])
        self.assertIn("public phrases", note)

    def test_G34_private_checkout_without_list_fails(self):
        (self.root / "private").mkdir()
        self.repository("private")
        _, errors = self.phrases()
        self.assertTrue(errors, "a private checkout without the phrase list must fail")

    def test_G34_private_list_with_only_comments_fails(self):
        self.write_list("# nothing here\n   # still nothing\n\n")
        _, errors = self.phrases()
        self.assertTrue(errors)

    def test_G34_private_phrase_is_found_and_never_printed(self):
        self.write_list("# made up\nQuorvex Lattice Set\n")
        _, errors = self.phrases()
        self.assertEqual(errors, [])
        (self.root / "README.md").write_text("intro\nbuilt on quorvex lattice set\n", encoding="utf-8")
        _, errors = self.phrases()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("README.md:2", errors[0])
        self.assertNotIn("quorvex", errors[0].lower())

    def test_G54_public_checkout_says_that_the_checklist_is_skipped(self):
        (self.root / CHECKLIST).unlink()
        errors = []
        note = self.cr.check_phrases(self.root, errors)
        self.assertEqual(errors, [])
        self.assertIn(f"{CHECKLIST} skipped: not in the public repository", note)

    def test_G54_private_checkout_without_the_checklist_fails(self):
        self.write_list("made up entry\n")
        (self.root / CHECKLIST).unlink()
        errors = []
        self.cr.check_phrases(self.root, errors)
        self.assertEqual(errors, [f"missing file: {CHECKLIST}"])

    def test_G54_only_a_stated_public_root_counts_as_public(self):
        """(TAIPO_REPOSITORY, extra files, files left out) -> public, private or an error; never a silent skip."""
        is_public, error = self.cr.public_list.is_public_copy, self.cr.public_list.NotACheckout
        for kind, extra, missing, expected in (
                ("public", [], [], True),
                ("private", ["private/x", ".public-exclude"], [], False),
                ("", ["private/x"], [], False),
                ("", [".public-exclude"], [], False),
                ("", [], [], error),                           # nobody said which repository this is
                ("private", [], [], error),                    # a private checkout that lost its files
                ("public", ["private/x"], [], error),
                ("public", [".public-exclude"], [], error),
                ("other", [], [], error),
                ("public", [], ["Package.swift"], error),      # not the root
                ("public", [], ["Sources/taipo-dev/main.swift"], error)):  # the root of Packages/*
            with self.subTest(kind=kind, extra=extra, missing=missing):
                root = Path(tempfile.mkdtemp(prefix="taipo-rc-"))
                for rel in [*ROOT_FILES, *extra]:
                    if rel not in missing:
                        (root / rel).parent.mkdir(parents=True, exist_ok=True)
                        (root / rel).write_text("\n", encoding="utf-8")
                if expected is error:
                    self.assertRaises(error, is_public, root, kind)
                else:
                    self.assertIs(is_public(root, kind), expected)

    def test_G54_the_checklist_is_still_checked_when_it_is_there(self):
        (self.root / CHECKLIST).write_text("intro\n" + self.cr.FORBIDDEN_PHRASES[0] + "\n", encoding="utf-8")
        _, errors = self.phrases()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(f"{CHECKLIST}:2", errors[0])


if __name__ == "__main__":
    unittest.main()
