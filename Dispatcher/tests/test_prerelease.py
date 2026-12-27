"""Pre-release adversarial bug-search suite for the cowcat.ai dispatcher.

These tests target failure modes rather than happy paths: malformed CLI input,
corrupt state, invariant violations, duplicate work, scheduling, large payloads,
and the shipped installer's privacy. They reuse the main suite's harness.

Run: python3 -m unittest discover -s Dispatcher/tests
"""
import json
import os
import unittest
from concurrent.futures import ThreadPoolExecutor

from _router_support import _Harness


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
        self.assertIn("state_corrupt", proc.stderr)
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

    # -- cross-workspace lease ------------------------------------------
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
    def test_large_prompt_file_is_accepted(self):
        path = os.path.join(self.tmp, "big.prompt")
        with open(path, "w") as f:
            f.write("word " * 40000)
        proc = self.run_router("queue", "submit", "--model", "models/gemini-flash-latest",
                               "--prompt-file", path, "--no-start", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.run_router("queue", "cancel", "--id", json.loads(proc.stdout)["id"])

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
            if args[0] == "openai-call":
                self.assertEqual(payload["error"], "unknown_model", payload)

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


if __name__ == "__main__":
    unittest.main()
