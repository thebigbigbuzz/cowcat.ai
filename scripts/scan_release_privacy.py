#!/usr/bin/env python3
"""Pre-upload privacy sweep for a cowcat.ai build.

Fails (exit 1) on provider API keys, private keys, user home paths, emails,
real LM Link device identifiers, or known device/host names in the app files,
the executable, or the bundle metadata. Upstream CPython/Tk runtime files are
excluded from PII checks (their author emails and /Users/Barney examples are
upstream), but are still scanned for real secrets.

Usage: scan_release_privacy.py cowcat.ai.app | dist/cowcat.ai-<v>.pkg [--json]
"""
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


def redact(b):
    s = b.decode("utf-8", "replace") if isinstance(b, bytes) else str(b)
    return (s[:6] + "...") if len(s) > 6 else s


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
        ms = rx.findall(data)
        if ms:
            findings.append((name, rel, len(ms), redact(ms[0])))


def find_app(path):
    if path.endswith(".app"):
        return path
    tmp = tempfile.mkdtemp(prefix="cowcat.ai-pkg-scan-")
    dest = os.path.join(tmp, "expanded")  # pkgutil wants a fresh path
    subprocess.run(["pkgutil", "--expand-full", path, dest], check=True,
                   capture_output=True)
    for root, dirs, _ in os.walk(dest):
        for d in dirs:
            if d.endswith(".app"):
                return os.path.join(root, d)
    raise SystemExit("no .app found in package")


def main(argv):
    if not argv:
        print("usage: scan_release_privacy.py <cowcat.ai.app|.pkg> [--json]", file=sys.stderr)
        return 2
    target = argv[0]
    as_json = "--json" in argv
    app = find_app(target)
    contents = os.path.join(app, "Contents")
    findings = []
    scanned = 0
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
    failed = bool(findings)
    if as_json:
        print(json.dumps({"ok": not failed, "scanned": scanned,
                          "findings": [{"kind": k, "path": p, "count": n, "sample": s}
                                       for k, p, n, s in findings]}, indent=2))
    else:
        print("privacy sweep: %d files scanned, %d finding(s)" % (scanned, len(findings)))
        for k, p, n, s in findings:
            print("  FAIL %-14s %-60s x%d  %s" % (k, p, n, s))
        print("RESULT:", "FAIL" if failed else "CLEAN")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
