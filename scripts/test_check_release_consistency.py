#!/usr/bin/env python3
"""Spec 019 G34: in a private checkout, check-release-consistency.py requires the private phrase list.

Run: python3 -I scripts/test_check_release_consistency.py   (or python3 -m pytest scripts/test_check_release_consistency.py)
Every phrase here is made up.
"""
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))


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

    def phrases(self):
        errors = []
        note = self.cr.check_phrases(self.root, errors)
        return note, [e for e in errors if e.startswith("phrases:")]

    def write_list(self, text):
        path = self.root / self.cr.PRIVATE_PHRASES_FILE
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_G34_public_checkout_uses_public_phrases(self):
        note, errors = self.phrases()
        self.assertEqual(errors, [])
        self.assertIn("public phrases", note)

    def test_G34_private_checkout_without_list_fails(self):
        (self.root / "private").mkdir()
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


if __name__ == "__main__":
    unittest.main()
