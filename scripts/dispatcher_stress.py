#!/usr/bin/env python3
"""High-intensity dispatcher exercise: concurrency, ledger integrity, bounds,
queue, failover and corrupt-state recovery. Exit 0 only if every check passes.

Usage: python3 scripts/dispatcher_stress.py [--json dist/dispatcher_stress.json]
"""

from __future__ import annotations

import argparse
import concurrent.futures as cf
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROUTER = os.path.join(ROOT, "Dispatcher", "router.py")


def real_home() -> str:
    env = (os.environ.get("MODEL_ROUTER_HOME") or "").strip()
    if env:
        return os.path.expanduser(env)
    for candidate in ("~/.cowcat.ai/dispatcher",
                      "~/Library/Application Support/cowcat.ai/dispatcher"):
        path = os.path.expanduser(candidate)
        if os.path.isfile(os.path.join(path, "config.json")):
            return path
    return os.path.expanduser("~/.cowcat.ai/dispatcher")


def run(args, home=None, timeout=240, stdin=None):
    env = dict(os.environ)
    if home:
        env["MODEL_ROUTER_HOME"] = home
    started = time.time()
    proc = subprocess.run([sys.executable, ROUTER] + args, capture_output=True,
                          text=True, timeout=timeout, env=env, input=stdin)
    return {
        "code": proc.returncode,
        "out": proc.stdout.strip(),
        "err": proc.stderr.strip(),
        "ms": int((time.time() - started) * 1000),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", default=os.path.join(ROOT, "dist",
                                                   "dispatcher_stress.json"))
    ap.add_argument("--parallel", type=int, default=10)
    args = ap.parse_args()

    home = real_home()
    # Resolve the local model instead of hard-coding an id: the identifier that
    # `openai-call` accepts is the registry id, which depends on how the model
    # was installed (path-qualified) and changes with the machine.
    listing = run(["list", "--json"], home=home)
    local_ids = []
    try:
        for row in json.loads(listing["out"]):
            if row.get("provider") != "lmstudio-local":
                continue
            if row.get("class") != "this-mac":
                continue
            model = row.get("model") or {}
            if model.get("id"):
                local_ids.append((model["id"], model.get("api_model") or model["id"]))
    except Exception:  # noqa: BLE001
        pass
    if not local_ids:
        print("no local model to exercise; run scripts/sync-local first")
        return 2
    local_model, local_api = local_ids[0]

    checks: dict[str, bool] = {}
    detail: dict[str, object] = {}

    # 1. Concurrency: parallel local calls (local tier is exempt, so this tests
    #    the lock and the server, not the quota gate).
    def one(i):
        return run(["openai-call", "--model", local_model,
                    "--prompt", "Reply with exactly: p%d" % i,
                    "--max-output-tokens", "16", "--timeout", "180"],
                   home=home), i

    started = time.time()
    with cf.ThreadPoolExecutor(max_workers=args.parallel) as pool:
        results = list(pool.map(one, range(args.parallel)))
    wall = time.time() - started
    ok = sum(1 for r, _ in results if r["code"] == 0)
    checks["parallel_local_calls"] = ok == args.parallel
    detail["parallel"] = {
        "n": args.parallel, "ok": ok, "wall_s": round(wall, 1),
        "p50_ms": sorted(r["ms"] for r, _ in results)[len(results) // 2],
        "failures": [r["err"][:120] for r, _ in results if r["code"]][:3],
    }

    # 2. Ledger integrity after concurrent writers.
    usage_path = os.path.join(home, "state", "usage.json")
    try:
        usage = json.load(open(usage_path))
        families = list(usage["days"].values())[0]["families"]
        checks["ledger_valid_json"] = True
        checks["ledger_counts_requests"] = families.get("lmstudio-local", {}).get("requests", 0) >= args.parallel
        detail["ledger"] = {k: {"requests": v.get("requests", 0),
                                "in": v.get("input_tokens", 0),
                                "out": v.get("output_tokens", 0),
                                "by_class": list((v.get("by_class") or {}).keys())}
                            for k, v in families.items()}
    except Exception as exc:  # noqa: BLE001
        checks["ledger_valid_json"] = False
        detail["ledger_error"] = str(exc)

    # 3. Bounds still bind under load: zero the caps in a scratch home and
    #    confirm a hosted call is refused while local still proceeds.
    scratch = tempfile.mkdtemp(prefix="dispatcher-stress-")
    try:
        shutil.copytree(home, os.path.join(scratch, "home"),
                        ignore=shutil.ignore_patterns("queue", "*.lock"))
        sh = os.path.join(scratch, "home")
        cfg_path = os.path.join(sh, "config.json")
        cfg = json.load(open(cfg_path))
        cfg["bounds"] = {"daily_requests": 0, "hourly_requests": 0,
                         "daily_tokens": 0, "monthly_spend_usd": 0, "families": {}}
        json.dump(cfg, open(cfg_path, "w"), indent=1)
        os.chmod(cfg_path, 0o600)
        hosted = run(["authorize", "--family", "open-net", "--model", "x", "--json"], home=sh)
        local = run(["authorize", "--family", "lmstudio-local",
                     "--model", local_api, "--json"], home=sh)
        checks["bounds_refuses_hosted"] = hosted["code"] == 2
        checks["bounds_exempts_local"] = local["code"] == 0
        detail["bounds"] = {"hosted": hosted["err"][:120], "local_code": local["code"]}
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    # 4. Corrupt state is quarantined, not fatal.
    scratch = tempfile.mkdtemp(prefix="dispatcher-corrupt-")
    try:
        sh = os.path.join(scratch, "home")
        shutil.copytree(home, os.path.join(sh), dirs_exist_ok=True)
        with open(os.path.join(sh, "state", "usage.json"), "w") as fh:
            fh.write("{ not json")
        res = run(["bounds", "--json"], home=sh)
        quarantined = any(name.startswith("usage.json.corrupt-")
                          for name in os.listdir(os.path.join(sh, "state")))
        checks["corrupt_state_recovers"] = res["code"] == 0 and quarantined
        detail["corrupt"] = {"code": res["code"], "quarantined": quarantined}
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    # 5. Queue: submit two jobs and run them to completion with workers.
    scratch = tempfile.mkdtemp(prefix="dispatcher-queue-")
    try:
        sh = os.path.join(scratch, "home")
        shutil.copytree(home, sh)
        jobs = []
        for i in range(2):
            res = run(["queue", "submit", "--model", local_model,
                       "--prompt", "Reply with exactly: q%d" % i,
                       "--no-start", "--json"], home=sh)
            if res["code"] == 0:
                jobs.append(json.loads(res["out"])["id"])
        runner = run(["queue", "run", "--workers", "2", "--idle-timeout", "20"],
                     home=sh, timeout=300)
        state = json.loads(run(["queue", "status", "--json"], home=sh)["out"] or "{}")
        checks["queue_completes"] = len(jobs) == 2 and runner["code"] == 0
        detail["queue"] = {"jobs": jobs, "status": state}
    except Exception as exc:  # noqa: BLE001
        checks["queue_completes"] = False
        detail["queue_error"] = str(exc)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    # 6. llama-swap JIT: a bogus first candidate must fall through to the real
    #    one and still answer.
    scratch = tempfile.mkdtemp(prefix="dispatcher-failover-")
    try:
        sh = os.path.join(scratch, "home")
        shutil.copytree(home, sh)
        cfg_path = os.path.join(sh, "config.json")
        cfg = json.load(open(cfg_path))
        servers = (cfg.get("llamaswap") or {}).get("servers") or []
        for server in servers:
            if server.get("id") == "jaspurr":
                server["base_url"] = "http://127.0.0.1:9"      # nothing listens
        json.dump(cfg, open(cfg_path, "w"), indent=1)
        os.chmod(cfg_path, 0o600)
        res = run(["openai-call", "--model", "llamaswap:jaspurr:qwen3.5-9b",
                   "--prompt", "Reply with exactly: fo-ok",
                   "--max-output-tokens", "16", "--timeout", "150"], home=sh)
        checks["llamaswap_failover"] = res["code"] == 0 and "fo-ok" in res["out"]
        detail["failover"] = {"code": res["code"], "out": res["out"][-120:]}
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    passed = sum(1 for v in checks.values() if v)
    report = {"checks": checks, "detail": detail,
              "status": "ok" if passed == len(checks) else "error",
              "passed": passed, "total": len(checks)}
    os.makedirs(os.path.dirname(args.json), exist_ok=True)
    json.dump(report, open(args.json, "w"), indent=1)
    for name, value in checks.items():
        print(("PASS  " if value else "FAIL  ") + name)
    print("-> %s (%d/%d)" % (args.json, passed, len(checks)))
    return 0 if passed == len(checks) else 1


if __name__ == "__main__":
    sys.exit(main())
