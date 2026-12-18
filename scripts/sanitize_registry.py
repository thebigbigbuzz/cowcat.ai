#!/usr/bin/env python3
"""Write a distribution-safe registry.json.

Drops LM Link device-segmented models (local:<32-hex device>:<model>) so a
public installer never ships real device identifiers. The repository copy is
left untouched (tests use synthetic fixtures); only the bundled copy is cleaned.
"""
import json
import re
import sys

DEVICE = re.compile(r"^local:[0-9a-f]{32}:")


def main(src, dst):
    with open(src, encoding="utf-8") as fh:
        data = json.load(fh)
    local = data.get("lmstudio-local") or {}
    removed = 0
    if isinstance(local.get("models"), list):
        keep = []
        for m in local["models"]:
            if isinstance(m, dict) and DEVICE.match(str(m.get("id", ""))):
                removed += 1
                continue
            keep.append(m)
        local["models"] = keep
    if isinstance(local.get("retired"), list):
        local["retired"] = [m for m in local["retired"]
                            if not (isinstance(m, dict) and DEVICE.match(str(m.get("id", ""))))]
    with open(dst, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    print("sanitized registry: removed %d device-segmented models" % removed)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("usage: sanitize_registry.py <src> <dst>", file=sys.stderr)
        sys.exit(2)
    main(sys.argv[1], sys.argv[2])
