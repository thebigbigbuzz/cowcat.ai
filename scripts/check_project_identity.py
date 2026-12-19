#!/usr/bin/env python3
"""Enforce the cowcat.ai repository identity without spelling the retired one."""

import argparse
import os
from pathlib import Path
import subprocess
import sys


LEGACY = ("Bell" + "ows").encode("ascii").lower()


def git(*args, data=None):
    return subprocess.run(
        ["git", *args],
        input=data,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
    ).stdout


def has_legacy(value):
    return LEGACY in value.lower()


def add(findings, message):
    findings.append(message)


def scan_current(findings):
    paths = git("ls-files", "-z").split(b"\0")
    for raw_path in paths:
        if not raw_path:
            continue
        path = Path(os.fsdecode(raw_path))
        if has_legacy(raw_path):
            add(findings, f"tracked path: {path}")
        if path.is_symlink():
            contents = os.readlink(path).encode()
        elif path.is_file():
            contents = path.read_bytes()
        else:
            continue
        if has_legacy(contents):
            add(findings, f"tracked content: {path}")

    for line in git("remote", "-v").splitlines():
        if has_legacy(line):
            add(findings, "remote: " + line.decode("utf-8", "replace"))
    for line in git("for-each-ref", "--format=%(refname)").splitlines():
        if has_legacy(line):
            add(findings, "ref: " + line.decode("utf-8", "replace"))

    required = {
        "README.md": [b"# cowcat.ai\n"],
        "Package.swift": [b'name: "' + b"Cowcat" + b'AI"', b'path: "Sources/CowcatAI"'],
        ".github/workflows/ci.yml": [b"COWCAT_AI_SKILL_DIR", b".build/debug/CowcatAI"],
    }
    for filename, markers in required.items():
        contents = Path(filename).read_bytes()
        for marker in markers:
            if marker not in contents:
                add(findings, f"missing {marker.decode()!r} in {filename}")


def object_listing():
    output = git(
        "cat-file",
        "--batch-all-objects",
        "--batch-check=%(objectname) %(objecttype) %(objectsize)",
    )
    objects = []
    for line in output.splitlines():
        object_id, object_type, size = line.split()
        objects.append((object_id, object_type, int(size)))
    return objects


def scan_object_database(findings):
    objects = object_listing()
    # Tree entries carry path components. Scan them too: rev-list names a
    # duplicate blob only once and can therefore conceal an older path.
    wanted = [(oid, kind) for oid, kind, _ in objects]
    if not wanted:
        return

    request = b"\n".join(oid for oid, _ in wanted) + b"\n"
    result = git("cat-file", "--batch", data=request)
    expected = {oid: kind for oid, kind in wanted}
    offset = 0
    while offset < len(result):
        end = result.index(b"\n", offset)
        header = result[offset:end].split()
        if len(header) != 3:
            raise RuntimeError("invalid git cat-file header")
        object_id, object_type, size = header
        size = int(size)
        start = end + 1
        contents = result[start:start + size]
        if len(contents) != size:
            raise RuntimeError("truncated git cat-file response")
        if expected.get(object_id) != object_type:
            raise RuntimeError("unexpected git cat-file response")
        if has_legacy(contents):
            add(findings, f"{object_type.decode()} object: {object_id.decode()}")
        offset = start + size + 1
        if result[offset - 1:offset] != b"\n":
            raise RuntimeError("invalid git cat-file separator")

    for line in git("rev-list", "--objects", "--all").splitlines():
        if has_legacy(line):
            add(findings, "historical path: " + line.decode("utf-8", "replace"))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--all-refs",
        action="store_true",
        help="also scan every Git object and every historical path",
    )
    args = parser.parse_args()
    findings = []
    scan_current(findings)
    if args.all_refs:
        scan_object_database(findings)
    if findings:
        print(f"identity check failed: {len(findings)} finding(s)")
        for finding in findings[:100]:
            print(finding)
        if len(findings) > 100:
            print(f"... {len(findings) - 100} more")
        return 1
    scope = "all Git objects and refs" if args.all_refs else "current tree and refs"
    print(f"cowcat.ai identity check passed ({scope})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
