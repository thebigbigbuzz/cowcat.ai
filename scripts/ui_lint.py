#!/usr/bin/env python3
import os
import re
import sys
import json
import argparse
from pathlib import Path

RULES = [
    "hex-color-in-chrome",
    "preferred-color-scheme-dark",
    "custom-app-bar",
]

# Files that define, test, or report on the rules themselves (not chrome).
SELF_FILES = {"UIComplianceSelfTest.swift", "TranscriptBench.swift",
              "ShellState.swift"}

ALLOWLIST_DARK = {"ShortcutsView.swift", "RouterDashboardView.swift"}

def check_line(filename, line_num, line_content):
    violations = []

    # Check per-line suppression
    suppressed_rules = set()
    supp_match = re.search(r'//\s*ui-lint:\s*allow\s+([a-z0-9-]+)', line_content)
    if supp_match:
        suppressed_rules.add(supp_match.group(1))

    # Rule: hex-color-in-chrome
    if "Color(hex:" in line_content:
        if filename != "SheetChrome.swift":
            if "hex-color-in-chrome" not in suppressed_rules:
                violations.append("hex-color-in-chrome")

    # Rule: preferred-color-scheme-dark
    if ".preferredColorScheme(.dark)" in line_content:
        if filename not in ALLOWLIST_DARK:
            if "preferred-color-scheme-dark" not in suppressed_rules:
                violations.append("preferred-color-scheme-dark")

    # Rule: custom-app-bar
    if filename == "ContentView.swift":
        if re.search(r'struct \w*AppBar\b', line_content) or "AppBarAction(" in line_content:
            if "custom-app-bar" not in suppressed_rules:
                violations.append("custom-app-bar")

    return violations

def is_sheet_line(line_content):
    return ".sheet(" in line_content

def run_lint(root_path):
    root = Path(root_path)
    sources_dir = root / "Sources"

    by_rule = {r: 0 for r in RULES}
    sheet_count = 0
    all_violation_strings = []

    if sources_dir.exists():
        for path in sources_dir.rglob("*.swift"):
            filename = path.name
            if filename in SELF_FILES:
                continue
            try:
                with open(path, "r", encoding="utf-8") as f:
                    for idx, line in enumerate(f, 1):
                        stripped = line.rstrip("\r\n")

                        # Sheet count metric
                        if is_sheet_line(stripped):
                            sheet_count += 1

                        # Rule checks
                        vols = check_line(filename, idx, stripped)
                        for r in vols:
                            by_rule[r] += 1
                            rel_path = path.relative_to(root)
                            all_violation_strings.append(f"{rel_path}:{idx}: {r}")
            except Exception:
                pass

    total_violations = sum(by_rule.values())
    return {
        "violations": total_violations,
        "by_rule": by_rule,
        "sheet_count": sheet_count,
        "new": all_violation_strings
    }

def main():
    script_dir = Path(__file__).resolve().parent
    default_root = script_dir.parent

    parser = argparse.ArgumentParser(description="SwiftUI UI Lint Ratchet")
    parser.add_argument("--root", default=str(default_root), help="Path to repo root")
    parser.add_argument("--baseline", default=None, help="Path to baseline JSON file")
    parser.add_argument("--json", action="store_true", help="Print JSON summary output")
    args = parser.parse_args()

    results = run_lint(args.root)

    if args.baseline:
        baseline_data = {"violations": 0, "rules": {}}
        if os.path.exists(args.baseline):
            try:
                with open(args.baseline, "r", encoding="utf-8") as f:
                    baseline_data = json.load(f)
            except Exception:
                pass

        baseline_violations = baseline_data.get("violations", 0)
        actual_violations = results["violations"]

        for v in results["new"]:
            print(v)

        if actual_violations <= baseline_violations:
            sys.exit(0)
        else:
            sys.exit(1)
    else:
        output = {
            "violations": results["violations"],
            "by_rule": results["by_rule"],
            "sheet_count": results["sheet_count"],
            "new": results["new"]
        }
        print(json.dumps(output))
        sys.exit(0)

if __name__ == "__main__":
    main()