#!/usr/bin/env python3
"""Run every CI-registered headless app self-test against isolated state.

CI is the flag inventory: adding a registered test there automatically adds it
to the heavyweight local gates. Unlike CI's informational compliance step,
this runner treats every nonzero exit or timeout as a failure and still runs
the remaining flags so one report contains the complete result.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parent.parent
FLAG_PATTERN = re.compile(r"\.build/debug/CowcatAI\s+(--[a-z0-9-]+)")


def discover_flags(ci_text):
    """Return each headless flag once, in CI execution order."""
    flags = []
    for flag in FLAG_PATTERN.findall(ci_text):
        if flag not in flags:
            flags.append(flag)
    return flags


def isolated_environment(root, source=None):
    """Keep every app/router writable root inside one temporary directory."""
    env = dict(source if source is not None else os.environ)
    # An empty router home does not hide inherited provider environment keys.
    # Remove them so an offline self-test cannot accidentally use a real account.
    sensitive_names = {"GH_TOKEN", "GITHUB_TOKEN", "GOOGLE_APPLICATION_CREDENTIALS"}
    for key in list(env):
        if (key in sensitive_names or key.endswith("_API_KEY")
                or key.endswith("_TOKEN") or key.endswith("_SECRET")
                or key.endswith("_CREDENTIALS")):
            env.pop(key, None)
    env.update({
        "COWCAT_AI_WORKSPACE": str(root / "workspace"),
        "COWCAT_AI_MEMORY_ROOT": str(root / "memory"),
        "COWCAT_AI_STORAGE_ROOT": str(root / "storage"),
        "COWCAT_AI_DEVICE_POLICY": str(root / "device-policy.json"),
        "COWCAT_AI_DISABLE_COPILOT": "1",
        "COWCAT_AI_DISABLE_LAN_SCAN": "1",
        "COWCAT_AI_LAN_PEERS": "0",
        "COWCAT_AI_WAKE_LOCAL_MODELS": "0",
        "MODEL_ROUTER_HOME": str(root / "router-home"),
        "MODEL_ROUTER_WORKSPACE": str(root / "router-workspace"),
        "PYTHONDONTWRITEBYTECODE": "1",
        "PYTHONNOUSERSITE": "1",
    })
    for name in ("workspace", "memory", "storage", "router-home", "router-workspace"):
        (root / name).mkdir(parents=True, exist_ok=True)
    return env


def run_selftests(binary, flags, report_path, log_dir, timeout=180):
    """Run all flags, write individual logs and a JSON summary, return it."""
    binary = Path(binary).resolve()
    report_path = Path(report_path).resolve()
    log_dir = Path(log_dir).resolve()
    log_dir.mkdir(parents=True, exist_ok=True)
    report = {}
    for flag in flags:
        with tempfile.TemporaryDirectory(prefix="cowcat-headless-") as temp:
            env = isolated_environment(Path(temp))
            started = time.monotonic()
            try:
                process = subprocess.run(
                    [str(binary), flag], cwd=ROOT, env=env,
                    text=True, capture_output=True, timeout=timeout)
                code = process.returncode
                output = process.stdout + process.stderr
            except subprocess.TimeoutExpired as exc:
                code = 124
                stdout = exc.stdout or ""
                stderr = exc.stderr or ""
                if isinstance(stdout, bytes):
                    stdout = stdout.decode(errors="replace")
                if isinstance(stderr, bytes):
                    stderr = stderr.decode(errors="replace")
                output = stdout + stderr + f"\nTIMEOUT after {timeout:g}s\n"
            except OSError as exc:
                code = 126
                output = f"Could not execute {binary}: {exc}\n"
            seconds = round(time.monotonic() - started, 2)
            log = log_dir / (flag[2:] + ".log")
            log.write_text(output, encoding="utf-8")
            report[flag] = {
                "ok": code == 0,
                "code": code,
                "seconds": seconds,
                "log": str(log),
            }
            print(("PASS" if code == 0 else "FAIL"), flag,
                  f"{seconds:.2f}s", flush=True)
            if code != 0:
                print(output, end="" if output.endswith("\n") else "\n", flush=True)
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    failed = [flag for flag, result in report.items() if not result["ok"]]
    print(f"RESULT {len(flags) - len(failed)}/{len(flags)} passed; failed={failed}",
          flush=True)
    return report


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default=ROOT / ".build/debug/CowcatAI",
                        type=Path, help="debug app binary to exercise")
    parser.add_argument("--ci", default=ROOT / ".github/workflows/ci.yml",
                        type=Path, help="CI workflow supplying the flag inventory")
    parser.add_argument("--report", default=ROOT / "dist/headless-selftests.json",
                        type=Path, help="JSON summary destination")
    parser.add_argument("--log-dir", default=ROOT / "dist/headless-selftests",
                        type=Path, help="directory for per-flag output")
    parser.add_argument("--timeout", type=float, default=180,
                        help="per-test wall-clock limit in seconds (default: 180)")
    args = parser.parse_args(argv)
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    flags = discover_flags(args.ci.read_text(encoding="utf-8"))
    if not flags:
        parser.error(f"no headless self-test flags found in {args.ci}")
    report = run_selftests(args.binary, flags, args.report, args.log_dir,
                           timeout=args.timeout)
    return 1 if any(not result["ok"] for result in report.values()) else 0


if __name__ == "__main__":
    raise SystemExit(main())
