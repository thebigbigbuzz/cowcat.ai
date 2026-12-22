#!/usr/bin/env python3
"""Static inventory of interactive elements + accessibility/shortcut audit."""
import json, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Sources", "CowcatAI")
if not os.path.isdir(SRC):
    print(f"UI audit: source directory not found: {SRC}", file=sys.stderr)
    sys.exit(2)

patterns = {
    "labeled_button": re.compile(r'Button\s*\(\s*"([^"]+)"'),
    "closure_button": re.compile(r'Button\s*\{'),
    "menu": re.compile(r'\bMenu\s*\{'),
    "textfield": re.compile(r'TextField\s*\(\s*"'),
    "picker": re.compile(r'\bPicker\s*\(\s*"'),
    "toggle": re.compile(r'\bToggle\s*\('),
    "slider": re.compile(r'\bSlider\s*\('),
    "stepper": re.compile(r'\bStepper\s*\('),
    "link": re.compile(r'(?<!LM )\bLink\s*\('),
    "tap_gesture": re.compile(r'\.onTapGesture'),
    "shortcut": re.compile(r'\.keyboardShortcut\("([^"]+)"[^)]*modifiers:\s*\[([^\]]*)\]'),
}
accessibility = re.compile(r'\.(accessibilityLabel|help|accessibilityHint)\s*\(')

counts = {k: 0 for k in patterns}
unlabeled = []
shortcuts = {}
for root, _, files in os.walk(SRC):
    for name in files:
        if not name.endswith(".swift"):
            continue
        path = os.path.join(root, name)
        lines = open(path, encoding="utf-8", errors="ignore").read().splitlines()
        for i, line in enumerate(lines):
            for key in ("closure_button", "menu", "toggle", "slider", "stepper",
                        "link", "tap_gesture"):
                if patterns[key].search(line):
                    counts[key] += 1
                    if key in ("toggle", "slider", "stepper") and re.search(
                            r'(Toggle|Slider|Stepper)\s*\(\s*"', line):
                        continue
                    span = 60 if key == "menu" else 20
                    window = "\n".join(lines[i:i + span])
                    labeled = (accessibility.search(window)
                               or "} label:" in window
                               or "Label(" in window)
                    if key == "toggle" and "Text(" in window:
                        labeled = True
                    if not labeled:
                        unlabeled.append({"file": os.path.relpath(path, ROOT),
                                          "line": i + 1, "kind": key,
                                          "text": line.strip()[:120]})
            for key in ("labeled_button", "textfield", "picker"):
                if patterns[key].search(line):
                    counts[key] += 1
            m = patterns["shortcut"].search(line)
            if m:
                counts["shortcut"] += 1
                key = (m.group(1), " ".join(m.group(2).split()))
                shortcuts.setdefault(key, []).append(
                    {"file": os.path.relpath(path, ROOT), "line": i + 1})

duplicates = {f"{k[0]} [{k[1]}]": v for k, v in shortcuts.items() if len(v) > 1}
report = {
    "schema": 1,
    "counts": counts,
    "total_interactables": sum(v for k, v in counts.items() if k != "shortcut"),
    "unlabeled": unlabeled,
    "duplicate_shortcuts": duplicates,
}
out = os.path.join(ROOT, "dist", "ui_audit.json")
os.makedirs(os.path.dirname(out), exist_ok=True)
json.dump(report, open(out, "w"), indent=2)

print("UI interactable inventory")
for k, v in counts.items():
    print(f"  {k:16s} {v}")
print(f"  total (excl. shortcuts): {report['total_interactables']}")
print(f"  unlabeled icon/gesture controls: {len(unlabeled)}")
for u in unlabeled[:12]:
    print(f"    {u['file']}:{u['line']} {u['kind']} {u['text']}")
print(f"  duplicate shortcuts: {len(duplicates)}")
for k, v in list(duplicates.items())[:8]:
    print(f"    {k}: {[x['file']+':'+str(x['line']) for x in v]}")
print(f"-> {out}")
if report["total_interactables"] == 0:
    print("UI audit: scanned no interactive controls; refusing an empty pass", file=sys.stderr)
    sys.exit(2)
sys.exit(0 if not duplicates and not unlabeled else 1)
