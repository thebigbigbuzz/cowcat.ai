#!/usr/bin/env python3
"""U0 Task 15: run the cowcat.ai transcript benchmark and record results.

Runs the built binary's --transcript-bench flag, parses its JSON lines, and
writes dist/transcript_bench.json. Exits 0 on success, 1 if the binary is
missing or the output is unparseable.
"""
import argparse
import json
import os
import subprocess
import sys
from pathlib import Path


def find_binary() -> Path:
    default_path = Path(".build/debug/CowcatAI")
    if default_path.exists():
        return default_path.resolve()
    for p in Path(".build").glob("**/CowcatAI"):
        if p.is_file() and os.access(p, os.X_OK):
            return p.resolve()
    return default_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Run cowcat.ai transcript benchmarks.")
    parser.add_argument("--binary", type=Path, default=None,
                        help="Path to the CowcatAI executable")
    args = parser.parse_args()

    binary_path = args.binary if args.binary else find_binary()
    if not binary_path.exists():
        print(f"Error: binary not found at {binary_path}; build first "
              "(swift build).", file=sys.stderr)
        return 1

    print(f"Running benchmark using binary: {binary_path}")
    try:
        result = subprocess.run(
            [str(binary_path), "--transcript-bench"],
            capture_output=True, text=True, check=True)
    except subprocess.CalledProcessError as e:
        print(f"Error: benchmark exited {e.returncode}", file=sys.stderr)
        if e.stderr:
            print(e.stderr, file=sys.stderr)
        return 1

    runs = []
    for line in result.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            data = json.loads(line)
        except json.JSONDecodeError:
            continue
        if "entries" in data:
            runs.append(data)

    if not runs:
        print("Error: no valid JSON benchmark results in output.", file=sys.stderr)
        print("Raw stdout:\n" + result.stdout, file=sys.stderr)
        return 1

    payload = {"schema": 1, "binary": str(binary_path), "runs": runs}
    dist_dir = Path("dist")
    dist_dir.mkdir(parents=True, exist_ok=True)
    out = dist_dir / "transcript_bench.json"
    with open(out, "w") as f:
        json.dump(payload, f, indent=2)

    print(f"\nWrote {out}\n")
    print(f"{'Entries':<10} | {'Median (ms)':<12} | {'P95 (ms)':<10} "
          f"| {'Rebuild (ms)':<12} | Mode")
    print("-" * 68)
    for r in runs:
        print(f"{r['entries']:<10} | {r['median_frame_ms']:<12.2f} "
              f"| {r['p95_frame_ms']:<10.2f} | {r['rebuild_ms']:<12.2f} "
              f"| {r.get('mode', 'n/a')}")
    return 0


if __name__ == "__main__":
    sys.exit(main())