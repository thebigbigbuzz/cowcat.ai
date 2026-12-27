#!/usr/bin/env python3
"""Parallel runner for the dispatcher unittest suite.

The dispatcher tests are subprocess-bound (most CLI cases start a fresh
router.py), so a single process leaves the machine's cores idle. This runner
discovers the same tests as `python3 -m unittest discover -s Dispatcher/tests`,
splits them across worker processes, and prints the usual unittest-style
summary. Serial `unittest discover` remains supported and unchanged.

Usage:
    python3 Dispatcher/tests/run_tests.py [--jobs N] [--pattern GLOB] [-v]
    COWCAT_TEST_JOBS=N python3 Dispatcher/tests/run_tests.py

Each worker runs an independent process over private temp homes, so tests do
not share state; timing-sensitive tests stay spread across workers.
"""
import argparse
import inspect
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest

TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
if TESTS_DIR not in sys.path:
    sys.path.insert(0, TESTS_DIR)


def discover(pattern):
    suite = unittest.TestLoader().discover(
        TESTS_DIR, pattern=pattern, top_level_dir=TESTS_DIR)
    cases = []

    def flatten(items):
        for item in items:
            if isinstance(item, unittest.TestSuite):
                flatten(item)
            else:
                cases.append(item)

    flatten(suite)
    return cases


def estimate_cost(case):
    """Rough per-test weight: subprocess spawns dominate wall time."""
    method = getattr(case, getattr(case, "_testMethodName", ""), None)
    try:
        src = inspect.getsource(method)
    except (OSError, TypeError):
        src = ""
    subs = len(re.findall(
        r"\b(?:run_router|subprocess\.run|Popen|self\.cli|self\._submit|run_cli)\s*\(",
        src))
    loops = len(re.findall(r"\bfor\b", src))
    return 0.4 + 0.35 * subs + 0.1 * loops


def run_worker(ids, pattern, verbosity):
    cases = {case.id(): case for case in discover(pattern)}
    missing = [test_id for test_id in ids if test_id not in cases]
    if missing:
        print("worker could not find: %s" % ", ".join(missing))
        return 1
    suite = unittest.TestSuite([cases[test_id] for test_id in ids])
    result = unittest.TextTestRunner(verbosity=verbosity).run(suite)
    return 0 if result.wasSuccessful() else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--jobs", type=int,
                        default=int(os.environ.get("COWCAT_TEST_JOBS", "0")))
    parser.add_argument("--pattern", default="test_*.py")
    parser.add_argument("-v", "--verbose", action="store_true")
    parser.add_argument("--worker", metavar="SHARD_JSON",
                        help=argparse.SUPPRESS)
    args = parser.parse_args()
    verbosity = 2 if args.verbose else 1

    if args.worker:
        with open(args.worker, encoding="utf-8") as fh:
            ids = json.load(fh)
        sys.exit(run_worker(ids, args.pattern, verbosity))

    cases = discover(args.pattern)
    if not cases:
        print("no tests discovered for pattern %r" % args.pattern)
        return 1

    jobs = args.jobs or min(8, os.cpu_count() or 1)
    jobs = max(1, min(jobs, len(cases)))

    if jobs == 1:
        return run_worker([case.id() for case in cases], args.pattern, verbosity)

    bob = [0.0] * jobs
    shards = [[] for _ in range(jobs)]
    weighted = sorted(((estimate_cost(case), case) for case in cases),
                      key=lambda item: -item[0])
    for cost, case in weighted:
        index = min(range(jobs), key=lambda i: bob[i])
        shards[index].append(case.id())
        bob[index] += cost

    # In-process test helpers read os.environ directly; give every worker the
    # same scrubbed view as _support.clean_env() so a shell that ran the app
    # cannot change test outcomes.
    worker_env = {key: value for key, value in os.environ.items()
                  if not key.startswith(("MODEL_ROUTER_", "COWCAT_AI_"))}
    started = time.time()
    tmpdir = tempfile.mkdtemp(prefix="cowcat-dispatcher-tests-")
    workers = []
    try:
        for index, shard in enumerate(shards):
            if not shard:
                continue
            shard_path = os.path.join(tmpdir, "shard-%d.json" % index)
            with open(shard_path, "w", encoding="utf-8") as fh:
                json.dump(shard, fh)
            proc = subprocess.Popen(
                [sys.executable, os.path.abspath(__file__),
                 "--worker", shard_path, "--pattern", args.pattern]
                + (["-v"] if args.verbose else []),
                stdout=None if args.verbose else subprocess.PIPE,
                stderr=None if args.verbose else subprocess.STDOUT,
                text=True, env=worker_env)
            workers.append((index, proc))
        failed = []
        outputs = {}
        for index, proc in workers:
            out, _ = proc.communicate()
            outputs[index] = out
            if proc.returncode != 0:
                failed.append(index)
    except KeyboardInterrupt:
        for _index, proc in workers:
            if proc.poll() is None:
                proc.kill()
        print("interrupted")
        return 130
    finally:
        for shard in os.listdir(tmpdir):
            try:
                os.unlink(os.path.join(tmpdir, shard))
            except OSError:
                pass
        try:
            os.rmdir(tmpdir)
        except OSError:
            pass

    elapsed = time.time() - started
    if failed:
        for index in failed:
            print("--- worker %d ---" % (index + 1))
            print(outputs.get(index) or "", end="")
        print("FAILED (%d of %d workers; %d tests)" % (len(failed), len(workers), len(cases)))
        return 1
    print("\nRan %d tests in %.3fs\n" % (len(cases), elapsed))
    print("OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
