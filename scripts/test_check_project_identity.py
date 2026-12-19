#!/usr/bin/env python3
"""Regression tests for the repository identity guard."""

import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("check_project_identity.py")
SPEC = importlib.util.spec_from_file_location("check_project_identity", SCRIPT)
identity = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(identity)


class IdentityGuardTests(unittest.TestCase):
    def test_duplicate_blob_does_not_hide_a_historical_path(self):
        """A duplicate newer blob must not conceal an older retired path."""
        legacy = ("Bell" + "ows").lower()
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            subprocess.run(["git", "init", "-q", str(repo)], check=True)

            def git(*args, stdout=subprocess.DEVNULL):
                return subprocess.run(
                    ["git", "-C", str(repo), *args],
                    check=True,
                    stdout=stdout,
                    text=True,
                ).stdout

            git("config", "user.name", "Identity Test")
            git("config", "user.email", "identity@example.invalid")
            (repo / f"{legacy}.txt").write_text("shared contents\n")
            git("add", f"{legacy}.txt")
            git("commit", "-qm", "add historical path")

            # This name sorts first in the newer tree, so rev-list names the
            # shared blob only by this path and omits the older duplicate.
            (repo / "0aaa.txt").write_text("shared contents\n")
            git("add", "0aaa.txt")
            git("commit", "-qm", "add duplicate path")
            listing = git("rev-list", "--objects", "--all", stdout=subprocess.PIPE)
            self.assertIn(" 0aaa.txt", listing)
            self.assertNotIn(f" {legacy}.txt", listing)

            previous = os.getcwd()
            os.chdir(repo)
            try:
                findings = []
                identity.scan_object_database(findings)
            finally:
                os.chdir(previous)
            self.assertTrue(findings, "the guard missed a duplicate historical path")


if __name__ == "__main__":
    unittest.main()
