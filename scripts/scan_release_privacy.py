#!/usr/bin/env python3
"""Pre-upload privacy sweep for a cowcat.ai build.

Fails (exit 1) on provider API keys, private keys, user home paths, emails,
real LM Link device identifiers, or known device/host names in the app files,
the executable, or the bundle metadata. Upstream CPython/Tk runtime files are
excluded from PII checks (their author emails and /Users/Barney examples are
upstream), but are still scanned for real secrets.

Also fails on a code-signing identity that is not allow-listed. macOS publishes
the certificate's common name to every user who opens the app, so an individual
Developer ID ships the developer's legal name inside the signed bundle and its
notarization ticket, and `Contents/_CodeSignature/` is opaque to the byte sweep.
The identity is therefore read from `codesign`/`pkgutil` rather than the files.

`--git-history <repo>` checks commit author and committer addresses across all
refs for personal addresses, because a clean tree does not imply a clean
`git log`.

Usage: scan_release_privacy.py cowcat.ai.app | dist/cowcat.ai-<v>.pkg [--json]
       scan_release_privacy.py cowcat.ai.app --allow-signing-identity NAME
       scan_release_privacy.py --git-history . [--json]

Env:   COWCAT_ALLOWED_SIGNING_IDENTITIES="Name One,Name Two" (comma separated)
"""
import collections
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

SECRETS = {
    "google_api_key": re.compile(rb"AIza[0-9A-Za-z_\-]{35}"),
    "openai_sk": re.compile(rb"\bsk-[A-Za-z0-9]{20,}"),
    "github_token": re.compile(rb"(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"),
    "slack_token": re.compile(rb"xox[baprs]-[A-Za-z0-9-]{10,}"),
    "aws_key": re.compile(rb"AKIA[0-9A-Z]{16}"),
    "private_key": re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    "jwt": re.compile(rb"eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\."),
}
PII = {
    "user_home": re.compile(rb"/Users/([A-Za-z0-9._-]+)"),
    "email": re.compile(rb"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"),
    "device_id": re.compile(rb"\b[0-9a-f]{32}\b"),
    # Generic deployment patterns only: never embed real device/user names
    # (those are themselves the PII this scanner exists to catch).
    "device_name": re.compile(rb"(?:\b[A-Za-z0-9][A-Za-z0-9._-]*\.lan\b|\b[A-Za-z0-9][A-Za-z0-9._-]*\.ts\.net\b)"),
}
ALLOW_HANDLE_FILE = "Contents/Resources/legal/THIRD-PARTY.md"  # public project URL
ALLOWED_SIGNERS_ENV = "COWCAT_ALLOWED_SIGNING_IDENTITIES"
ALLOWED_LOGINS_ENV = "COWCAT_ALLOWED_GITHUB_LOGINS"
# Leaf certificate lines from `codesign -dv` ("Authority=Developer ID ...") and
# from `pkgutil --check-signature` ("1. Developer ID Installer: ...").
SIGNING_IDENTITY = re.compile(
    r"^\s*(?:\d+\.\s*)?(?:Authority=)?Developer ID (Application|Installer):"
    r" (.+?) \(([A-Z0-9]{10})\)\s*$",
    re.MULTILINE,
)
# Addresses that carry no personal identity. `@local` is not here on purpose:
# it still names a person, while localhost/example.invalid are placeholders. A
# bare `@users.noreply.github.com` is GitHub's placeholder, but the
# `<id>+<login>@users.noreply.github.com` form echoes the account's (possibly
# renamed) login, which can be a real name, so that form is checked separately.
IMPERSONAL_ADDRESS = re.compile(
    r"(?:^noreply@github\.com$|^[^@+]+@users\.noreply\.github\.com$"
    r"|^[^@\s]+@(?:localhost|example\.invalid)$)",
    re.IGNORECASE,
)
GITHUB_NOREPLY_LOGIN = re.compile(
    r"^(?:\d+\+)?([^@+]+)@users\.noreply\.github\.com$", re.IGNORECASE)
USAGE = (
    "usage: scan_release_privacy.py <cowcat.ai.app|.pkg> [--json]"
    " [--allow-signing-identity NAME]...\n"
    "       scan_release_privacy.py --git-history [<repo>] [--json]"
    " [--allow-github-login LOGIN]...\n"
    "env: %s=Name One,Name Two\n"
    "     %s=login1,login2\n" % (ALLOWED_SIGNERS_ENV, ALLOWED_LOGINS_ENV)
)


def redact(b):
    s = b.decode("utf-8", "replace") if isinstance(b, bytes) else str(b)
    return (s[:6] + "...") if len(s) > 6 else s


def parse_signing_identities(text):
    """Return [(kind, common name, team id)] from codesign/pkgutil output."""
    found = []
    for kind, name, team in SIGNING_IDENTITY.findall(text or ""):
        item = (kind, name.strip(), team)
        if item not in found:
            found.append(item)
    return found


def allowed_signing_identities(explicit=()):
    """Names accepted without a finding: flags plus the environment variable."""
    names = list(explicit)
    names += os.environ.get(ALLOWED_SIGNERS_ENV, "").split(",")
    return {n.strip().casefold() for n in names if n.strip()}


def signing_findings(identities, allowed):
    """One finding per Developer ID signer whose legal name is not allow-listed."""
    findings = []
    for kind, name, team in identities:
        if name.casefold() in allowed:
            continue
        findings.append(("signing_identity", "(code signature)", 1,
                         "Developer ID %s: %s (%s)" % (kind, name, team)))
    return findings


def read_signing_identities(target, app):
    """Read Developer ID common names from a .app or a .pkg."""
    commands = [["codesign", "-dv", "--verbose=2", app]]
    if not target.endswith(".app"):
        commands.insert(0, ["pkgutil", "--check-signature", target])
    text = []
    for cmd in commands:
        proc = subprocess.run(cmd, capture_output=True, text=True)
        text.append(proc.stdout)
        text.append(proc.stderr)  # codesign writes its report to stderr
    return parse_signing_identities("\n".join(text))


def allowed_github_logins(explicit=()):
    """Logins whose `<id>+<login>@users.noreply.github.com` form is accepted."""
    names = list(explicit)
    names += os.environ.get(ALLOWED_LOGINS_ENV, "").split(",")
    return {n.strip().casefold() for n in names if n.strip()}


def history_findings(repo, allowed_logins=()):
    """Personal author/committer addresses across every ref of `repo`."""
    proc = subprocess.run(["git", "-C", repo, "log", "--all", "--format=%ae%x00%ce"],
                          capture_output=True, text=True)
    if proc.returncode != 0:
        return [("git_history", repo, 1, (proc.stderr or "not a git repository").strip()[:80])]
    counts = collections.Counter()
    for line in proc.stdout.splitlines():
        # Author and committer are usually the same; count each commit once.
        for address in {a.strip() for a in line.split("\x00") if a.strip()}:
            counts[address] += 1
    findings = []
    for address, count in sorted(counts.items()):
        if IMPERSONAL_ADDRESS.search(address):
            continue
        login = GITHUB_NOREPLY_LOGIN.match(address)
        if login and login.group(1).casefold() in allowed_logins:
            continue
        findings.append(("commit_email", "(git history)", count, redact(address)))
    return findings


def printable_context(data, start, end, radius=6, min_ratio=0.75):
    """True when a match in a Mach-O binary sits inside a text-like run.

    Compiled code and data are high-entropy: random byte sequences can match
    the email or path regex by chance (an x86_64 cross-build produced a stray
    `HFh@X.sP`). Real strings live among printable bytes or NUL terminators;
    a chance hit is surrounded by non-printable bytes."""
    lo = max(0, start - radius)
    hi = min(len(data), end + radius)
    window = data[lo:hi]
    if not window:
        return True
    good = sum(1 for b in window if 32 <= b < 127 or b == 0)
    return good / len(window) >= min_ratio


def scan_file(path, rel, findings):
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        return
    in_python = rel.startswith("Contents/Resources/python/")
    is_sig = rel.startswith("Contents/_CodeSignature/") or rel.endswith(".icns")
    is_binary_dir = rel.startswith("Contents/MacOS/")
    if not is_sig:
        for name, rx in SECRETS.items():
            ms = rx.findall(data)
            if ms:
                findings.append((name, rel, len(ms), redact(ms[0])))
    if in_python or is_sig:
        return
    for name, rx in PII.items():
        if name == "device_name" and rel == ALLOW_HANDLE_FILE:
            continue
        if name == "device_id" and not (rel.endswith("Dispatcher/registry.json") or is_binary_dir):
            continue  # only ids in the shipped registry or executable matter
        if is_binary_dir:
            ms = [m.group() for m in rx.finditer(data)
                  if printable_context(data, m.start(), m.end())]
        else:
            ms = rx.findall(data)
        if ms:
            findings.append((name, rel, len(ms), redact(ms[0])))


def find_app(path):
    """The .app inside `path`, or `path` itself. Refuses anything else clearly."""
    if not os.path.exists(path):
        raise SystemExit("no such file or directory: %s" % path)
    if path.endswith(".app"):
        return path
    if not path.endswith(".pkg"):
        raise SystemExit("expected a .app bundle or a .pkg installer, got %s" % path)
    tmp = tempfile.mkdtemp(prefix="cowcat.ai-pkg-scan-")
    dest = os.path.join(tmp, "expanded")  # pkgutil wants a fresh path
    try:
        subprocess.run(["pkgutil", "--expand-full", path, dest], check=True,
                       capture_output=True)
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or b"").decode("utf-8", "replace")[:200]
        raise SystemExit("could not expand %s: %s" % (path, detail))
    for root, dirs, _ in os.walk(dest):
        for d in dirs:
            if d.endswith(".app"):
                return os.path.join(root, d)
    raise SystemExit("no .app found in package")


def parse_args(argv):
    """Hand-rolled parser: the script must run from a bare python3."""
    target = history = None
    as_json = False
    allow = []
    logins = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--json":
            as_json = True
        elif arg in ("-h", "--help"):
            print(USAGE, end="")
            raise SystemExit(0)
        elif arg == "--allow-signing-identity":
            if i + 1 >= len(argv):
                raise SystemExit("--allow-signing-identity needs a name\n" + USAGE)
            i += 1
            allow.append(argv[i])
        elif arg == "--allow-github-login":
            if i + 1 >= len(argv):
                raise SystemExit("--allow-github-login needs a login\n" + USAGE)
            i += 1
            logins.append(argv[i])
        elif arg == "--git-history":
            if i + 1 < len(argv) and not argv[i + 1].startswith("-"):
                i += 1
                history = argv[i]
            else:
                history = "."
        elif arg.startswith("-"):
            raise SystemExit("unknown option %s\n%s" % (arg, USAGE))
        elif target is None:
            target = arg
        else:
            raise SystemExit("unexpected argument %s\n%s" % (arg, USAGE))
        i += 1
    if target is None and history is None:
        raise SystemExit(USAGE)
    return target, history, as_json, allow, logins


def main(argv):
    target, history, as_json, allow, logins = parse_args(list(argv))
    findings = []
    scanned = 0
    signing = []
    if target is not None:
        app = find_app(target)
        contents = os.path.join(app, "Contents")
        for root, dirs, files in os.walk(contents):
            for f in files:
                p = os.path.join(root, f)
                rel = os.path.relpath(p, app)
                scanned += 1
                scan_file(p, rel, findings)
        # Package metadata (pkg only): identifiers/authors, no app files.
        if not target.endswith(".app"):
            for meta in ("PackageInfo", "Distribution"):
                mp = os.path.join(os.path.dirname(app), "..", meta)
                if os.path.exists(mp):
                    scan_file(os.path.abspath(mp), os.path.basename(mp), findings)
        # The signature is opaque to the byte sweep; read its common names.
        signing = read_signing_identities(target, app)
        findings += signing_findings(signing, allowed_signing_identities(allow))
    if history is not None:
        findings += history_findings(history, allowed_github_logins(logins))
    failed = bool(findings)
    if as_json:
        print(json.dumps({"ok": not failed, "scanned": scanned,
                          "signing": ["Developer ID %s: %s (%s)" % i for i in signing],
                          "findings": [{"kind": k, "path": p, "count": n, "sample": s}
                                       for k, p, n, s in findings]}, indent=2))
    else:
        accepted = allowed_signing_identities(allow)
        for kind, name, team in signing:
            state = "accepted" if name.casefold() in accepted else "NOT ALLOWED"
            print("signing: Developer ID %s: %s (%s) [%s]" % (kind, name, team, state))
        if target is not None:
            print("privacy sweep: %d files scanned, %d finding(s)" % (scanned, len(findings)))
        else:
            print("git history sweep: %d finding(s)" % len(findings))
        for k, p, n, s in findings:
            print("  FAIL %-14s %-60s x%d  %s" % (k, p, n, s))
        if any(k == "signing_identity" for k, _, _, _ in findings):
            print("hint: pass --allow-signing-identity '<name>' or set %s" % ALLOWED_SIGNERS_ENV)
        if any(k == "commit_email" for k, _, _, _ in findings):
            print("hint: real names in GitHub *noreply* logins can be allow-listed with"
                  " --allow-github-login or %s" % ALLOWED_LOGINS_ENV)
        print("RESULT:", "FAIL" if failed else "CLEAN")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
