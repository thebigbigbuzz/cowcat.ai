#!/usr/bin/env python3
"""Regression tests for the release privacy sweep."""

import contextlib
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("scan_release_privacy.py")
SPEC = importlib.util.spec_from_file_location("scan_release_privacy", SCRIPT)
privacy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(privacy)

CODESIGN = """Executable=/tmp/cowcat.ai.app/Contents/MacOS/cowcat.ai
Identifier=ai.cowcat.app
Format=app bundle with Mach-O thin (arm64)
CodeDirectory v=20500 size=99380 flags=0x10000(runtime) hashes=3098+7 location=embedded
Authority=Developer ID Application: ALEX MORGAN DOE (AB12CD34EF)
Authority=Developer ID Certification Authority
Authority=Apple Root CA
TeamIdentifier=AB12CD34EF
"""

PKGUTIL = """Status: signed by a developer certificate issued by Apple for distribution
Signed with a trusted timestamp on: 2026-12-21 00:22:00 +0000
Certificate Chain:
  1. Developer ID Installer: ALEX MORGAN DOE (AB12CD34EF)
     Expires: 2027-12-21 00:00:00 +0000
  2. Developer ID Certification Authority
  3. Apple Root CA
"""


def git_repo(path):
    subprocess.run(["git", "init", "-q", str(path)], check=True)
    subprocess.run(["git", "-C", str(path), "config", "commit.gpgsign", "false"], check=True)


def commit(path, message, email):
    env = dict(os.environ, GIT_AUTHOR_EMAIL=email, GIT_COMMITTER_EMAIL=email,
               GIT_AUTHOR_NAME="T", GIT_COMMITTER_NAME="T")
    subprocess.run(["git", "-C", str(path), "commit", "-q", "--allow-empty",
                    "-m", message], check=True, env=env)


def run_main(argv):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        code = privacy.main(argv)
    return code, out.getvalue()


class SigningIdentityTests(unittest.TestCase):
    def test_reads_developer_id_application_from_codesign(self):
        self.assertEqual(
            privacy.parse_signing_identities(CODESIGN),
            [("Application", "ALEX MORGAN DOE", "AB12CD34EF")],
        )

    def test_reads_developer_id_installer_from_pkgutil(self):
        self.assertEqual(
            privacy.parse_signing_identities(PKGUTIL),
            [("Installer", "ALEX MORGAN DOE", "AB12CD34EF")],
        )

    def test_unsigned_output_yields_nothing(self):
        self.assertEqual(privacy.parse_signing_identities("code object is not signed at all"), [])

    def test_personal_name_fails_without_an_allowlist(self):
        findings = privacy.signing_findings(privacy.parse_signing_identities(CODESIGN), set())
        self.assertEqual(len(findings), 1)
        kind, _, count, sample = findings[0]
        self.assertEqual((kind, count), ("signing_identity", 1))
        self.assertIn("ALEX MORGAN DOE", sample)
        self.assertIn("AB12CD34EF", sample)

    def test_allowlisted_identity_passes_case_insensitively(self):
        identities = privacy.parse_signing_identities(CODESIGN)
        self.assertEqual(privacy.signing_findings(identities, {"alex morgan doe"}), [])

    def test_allowlist_reads_flags_and_environment(self):
        previous = os.environ.get(privacy.ALLOWED_SIGNERS_ENV)
        os.environ[privacy.ALLOWED_SIGNERS_ENV] = "Big Buzz LLC, Other Org"
        try:
            allowed = privacy.allowed_signing_identities(["--flag-name"])
        finally:
            if previous is None:
                del os.environ[privacy.ALLOWED_SIGNERS_ENV]
            else:
                os.environ[privacy.ALLOWED_SIGNERS_ENV] = previous
        self.assertIn("big buzz llc", allowed)
        self.assertIn("other org", allowed)
        self.assertIn("--flag-name", allowed)

    def test_org_name_differs_from_personal_name(self):
        findings = privacy.signing_findings(privacy.parse_signing_identities(CODESIGN),
                                            {"big buzz llc"})
        self.assertEqual(len(findings), 1)


class HistoryTests(unittest.TestCase):
    def test_personal_addresses_are_flagged_and_placeholders_are_not(self):
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            git_repo(repo)
            commit(repo, "real name in login",
                   "9999999+old-login@users.noreply.github.com")
            commit(repo, "localhost", "nw@localhost")
            commit(repo, "placeholder", "noreply@example.invalid")
            commit(repo, "bot", "noreply@github.com")
            commit(repo, "bare placeholder", "bot@users.noreply.github.com")
            commit(repo, "hostname", "dev@dev-mac.local")
            commit(repo, "hostname again", "dev@dev-mac.local")

            findings = privacy.history_findings(repo)

        self.assertEqual(sorted(f[2] for f in findings), [1, 2], findings)
        for kind, _, _, _ in findings:
            self.assertEqual(kind, "commit_email")

    def test_noreply_login_is_accepted_only_when_allow_listed(self):
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            git_repo(repo)
            commit(repo, "handle",
                   "9999999+handle@users.noreply.github.com")

            flagged = privacy.history_findings(repo)
            accepted = privacy.history_findings(repo, {"handle"})

        self.assertEqual(len(flagged), 1, flagged)
        self.assertEqual(accepted, [])

    def test_bare_local_domain_still_names_a_person(self):
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            git_repo(repo)
            commit(repo, "bare local", "alex@local")
            findings = privacy.history_findings(repo)
        self.assertEqual([f[0] for f in findings], ["commit_email"])

    def test_clean_history_reports_no_findings(self):
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            git_repo(repo)
            commit(repo, "noreply", "bot@users.noreply.github.com")
            code, output = run_main(["--git-history", str(repo)])
        self.assertEqual(code, 0, output)
        self.assertIn("CLEAN", output)

    def test_history_mode_fails_on_a_personal_address(self):
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            git_repo(repo)
            commit(repo, "leak", "dev@dev-mac.local")
            code, output = run_main(["--git-history", str(repo), "--json"])
        self.assertEqual(code, 1, output)
        self.assertIn("commit_email", output)

    def test_missing_repository_is_a_finding_not_a_crash(self):
        findings = privacy.history_findings("/nonexistent/cowcat-repo")
        self.assertEqual([f[0] for f in findings], ["git_history"])


class InterfaceTests(unittest.TestCase):
    def test_no_arguments_prints_usage(self):
        with self.assertRaises(SystemExit) as raised:
            privacy.parse_args([])
        self.assertIn("usage:", str(raised.exception))

    def test_unknown_option_is_rejected(self):
        with self.assertRaises(SystemExit):
            privacy.parse_args(["--nope"])

    def test_signing_allowlist_flag_consumes_its_value(self):
        target, history, as_json, allow, logins = privacy.parse_args(
            ["app", "--allow-signing-identity", "Big Buzz LLC", "--json"])
        self.assertEqual((target, history, as_json, allow, logins),
                         ("app", None, True, ["Big Buzz LLC"], []))

    def test_login_allowlist_flag_consumes_its_value(self):
        target, history, _, allow, logins = privacy.parse_args(
            ["--git-history", ".", "--allow-github-login", "handle"])
        self.assertEqual((target, history, allow, logins),
                         (None, ".", [], ["handle"]))

    def test_git_history_defaults_to_cwd(self):
        target, history, _, _, _ = privacy.parse_args(["--git-history"])
        self.assertEqual((target, history), (None, "."))

    def test_non_app_target_fails_clearly(self):
        with self.assertRaises(SystemExit) as raised:
            privacy.find_app(str(SCRIPT))
        self.assertIn("expected a .app bundle or a .pkg", str(raised.exception))

    def test_missing_target_fails_clearly(self):
        with self.assertRaises(SystemExit) as raised:
            privacy.find_app("/nonexistent/cowcat.ai.app")
        self.assertIn("no such file", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
