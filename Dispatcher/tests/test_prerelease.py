"""Pre-release adversarial bug-search suite for the cowcat.ai dispatcher.

These tests target failure modes rather than happy paths: malformed CLI input,
corrupt state, invariant violations, duplicate work, scheduling, large payloads,
and the shipped installer's privacy. They reuse the main suite's harness.

Run: python3 -m unittest discover -s Dispatcher/tests
"""
import json
import os
import subprocess
import sys
import unittest
from concurrent.futures import ThreadPoolExecutor

from test_router import _Harness, ROOT


class PreReleaseBugSearch(_Harness):
    def _json(self, proc):
        try:
            return json.loads(proc.stdout)
        except Exception:
            return {}

    # -- CLI robustness -------------------------------------------------
    def test_cli_fuzz_never_tracebacks(self):
        cases = [
            ["no-such-command"],
            ["call"],
            ["call", "--model", "x", "--prompt-file", "/nonexistent"],
            ["dispatch", "--task"],
            ["queue", "get", "--id", "nope", "--json"],
            ["openai-call", "--model", "nope", "--prompt", "x", "--json"],
            ["list", "--provider", "bogus"],
            ["compact", "--task-days", "-1"],
            ["feedback", "--model", "x", "--quality", "99"],
            ["announce", "--event", "bogus"],
        ]
        for args in cases:
            proc = self.run_router(*args, timeout=20)
            self.assertIn(proc.returncode, range(0, 8),
                          (args, proc.returncode, proc.stderr[:200]))
            self.assertNotIn("Traceback", proc.stderr, args)

    # -- fail-closed state ----------------------------------------------
    def test_corrupt_state_fails_closed_and_quarantines(self):
        state = os.path.join(self.tmp, "state")
        os.makedirs(state, exist_ok=True)
        for name in ("usage.json", "reservations.json", "idempotency.json"):
            with open(os.path.join(state, name), "w") as f:
                f.write("{ not json")
        proc = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                               "--prompt", "x", "--json")
        self.assertEqual(proc.returncode, 6, proc.stderr[:300])
        self.assertNotIn("Traceback", proc.stderr)
        quarantined = [f for f in os.listdir(state) if ".corrupt-" in f]
        self.assertTrue(quarantined, "corrupt state was not quarantined")

    def test_non_utf8_state_fails_closed_and_quarantines(self):
        state = os.path.join(self.tmp, "state")
        os.makedirs(state, exist_ok=True)
        for name in ("usage.json", "reservations.json", "idempotency.json"):
            with open(os.path.join(state, name), "wb") as f:
                f.write(b"\xff\xfe\x00\x01")
        proc = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                               "--prompt", "x", "--json")
        self.assertEqual(proc.returncode, 6, proc.stderr[:300])
        self.assertNotIn("Traceback", proc.stderr)
        quarantined = [f for f in os.listdir(state) if ".corrupt-" in f]
        self.assertTrue(quarantined, "non-UTF8 state was not quarantined")

    def test_corrupt_registry_fails_closed(self):
        with open(self.registry, "w") as f:
            f.write("{ not json")
        proc = self.run_router("list", "--json")
        self.assertEqual(proc.returncode, 6, proc.stderr[:200])
        self.assertNotIn("Traceback", proc.stderr)

    # -- routing invariants ---------------------------------------------
    def test_dispatch_invariants(self):
        proc = self.run_router("dispatch", "--task", "summarize a document", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        primary = data["primary"]["model"]
        fallbacks = [f["model"] for f in data.get("fallbacks", [])]
        self.assertNotIn(primary, fallbacks, "primary must never be a fallback")
        self.assertTrue(data.get("profile", {}).get("task_class"))

    def test_privacy_domain_never_selects_wan(self):
        for domain in ("this-device", "trusted-LAN"):
            proc = self.run_router("dispatch", "--task", "summarize a document",
                                   "--privacy", domain, "--json")
            if proc.returncode != 0:
                continue
            data = json.loads(proc.stdout)
            self.assertEqual(data["primary"]["provider"], "lmstudio-local", domain)

    # -- cross-workspace lease ------------------------------------------
    def test_duplicate_work_gate_cross_workspace(self):
        first = self.run_router("announce", "--event", "start",
                                "--task", "dup-task-prerelease",
                                "--workspace", "A", "--json")
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.run_router("announce", "--event", "start",
                                 "--task", "dup-task-prerelease",
                                 "--workspace", "B", "--json")
        self.assertEqual(second.returncode, 3, second.stderr)
        tid = self._json(first).get("task_id")
        if tid:
            self.run_router("announce", "--event", "finish", "--id", tid,
                            "--workspace", "A", "--json")

    def test_announce_finish_is_owner_only(self):
        started = self.run_router("announce", "--event", "start",
                                  "--task", "owner-task-prerelease",
                                  "--workspace", "A", "--json")
        tid = self._json(started)["task_id"]
        wrong = self.run_router("announce", "--event", "finish", "--id", tid,
                                "--workspace", "B", "--json")
        self.assertEqual(wrong.returncode, 3, wrong.stderr)
        self.run_router("announce", "--event", "finish", "--id", tid,
                        "--workspace", "A", "--json")

    # -- queue hold / payloads ------------------------------------------
    def test_schedule_hold_is_not_claimable(self):
        proc = self.run_router("queue", "submit", "--model", "models/gemini-flash-latest",
                               "--prompt", "x", "--schedule", "at:2099-01-01T00:00:00Z",
                               "--no-start", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        jid = json.loads(proc.stdout)["id"]
        job = self._json(self.run_router("queue", "get", "--id", jid, "--json"))
        self.assertTrue(job.get("run_after"), "held job must carry run_after")
        claim = self.run_router("queue", "claim", "--id", jid, "--json")
        self.assertEqual(claim.returncode, 3, claim.stderr)
        self.run_router("queue", "cancel", "--id", jid)

    def test_large_prompt_file_is_accepted(self):
        path = os.path.join(self.tmp, "big.prompt")
        with open(path, "w") as f:
            f.write("word " * 40000)
        proc = self.run_router("queue", "submit", "--model", "models/gemini-flash-latest",
                               "--prompt-file", path, "--no-start", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.run_router("queue", "cancel", "--id", json.loads(proc.stdout)["id"])

    def test_oversized_task_fails_cleanly(self):
        proc = self.run_router("interact", "--task", "x" * 120000,
                               "--no-start", "--json")
        self.assertNotIn("Traceback", proc.stderr)
        self.assertTrue(proc.returncode in (0, 1, 6), proc.stderr[:200])

    def test_openai_call_unknown_model_is_json_error(self):
        proc = self.run_router("openai-call", "--model", "nope", "--prompt", "x",
                               "--json")
        self.assertEqual(proc.returncode, 6, proc.stderr)
        self.assertIn("unknown_model", proc.stderr + proc.stdout)

    def test_malformed_utf8_prompt_fails_cleanly(self):
        bad = os.path.join(self.tmp, "bad.prompt")
        with open(bad, "wb") as f:
            f.write(b"\xff\xfe\x00bad")
        cases = [
            ["queue", "submit", "--model", "models/gemini-flash-latest",
             "--prompt-file", bad, "--no-start", "--json"],
            ["call", "--model", "models/gemini-flash-lite-latest",
             "--prompt-file", bad, "--json"],
        ]
        for args in cases:
            proc = self.run_router(*args)
            self.assertEqual(proc.returncode, 1, args)
            self.assertNotIn("Traceback", proc.stderr)
            self.assertIn("UTF-8", proc.stderr)

    # -- error contract --------------------------------------------------
    def _last_json(self, text):
        for line in reversed(text.strip().splitlines()):
            line = line.strip()
            if line.startswith("{"):
                try:
                    return json.loads(line)
                except ValueError:
                    continue
        return None

    def test_failure_payload_is_json_schema(self):
        cases = [
            ["openai-call", "--model", "nope", "--prompt", "x", "--json"],
            ["queue", "get", "--id", "nope", "--json"],
        ]
        for args in cases:
            proc = self.run_router(*args)
            self.assertNotEqual(proc.returncode, 0, args)
            payload = self._last_json(proc.stderr)
            self.assertIsNotNone(payload, (args, proc.stderr[-200:]))
            for key in ("error", "code", "detail"):
                self.assertIn(key, payload, (args, payload))

    # -- concurrency -----------------------------------------------------
    def test_concurrent_queue_submits_are_unique(self):
        def submit(i):
            return self.run_router("queue", "submit", "--model",
                                   "models/gemini-flash-latest", "--prompt",
                                   "job-%d" % i, "--no-start", "--json", timeout=30)

        with ThreadPoolExecutor(max_workers=8) as pool:
            procs = list(pool.map(submit, range(8)))
        ids = []
        for proc in procs:
            self.assertEqual(proc.returncode, 0, proc.stderr[:200])
            ids.append(json.loads(proc.stdout)["id"])
        self.assertEqual(len(set(ids)), 8, "concurrent submits reused an id")
        for jid in ids:
            self.run_router("queue", "cancel", "--id", jid)

    # -- shipped artifact hygiene ---------------------------------------
    def test_built_app_is_privacy_clean(self):
        repo = os.path.dirname(ROOT)
        app = os.path.join(repo, "cowcat.ai.app")
        scanner = os.path.join(repo, "scripts", "scan_release_privacy.py")
        if not os.path.isdir(app) or not os.path.exists(scanner):
            self.skipTest("no built cowcat.ai.app")
        proc = subprocess.run([sys.executable, scanner, app],
                              capture_output=True, text=True, timeout=120)
        self.assertEqual(proc.returncode, 0, proc.stdout[-800:])


if __name__ == "__main__":
    unittest.main()
