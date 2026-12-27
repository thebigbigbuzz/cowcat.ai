"""Token accounting: session-managed turns must count requests, tokens,
workspaces and token windows exactly once.

The app splits a session-managed turn into `authorize` (books the request) and
a post-turn `log --tokens-only` (adds the provider's real usage). These tests
pin that the two halves add up without double counting, that the per-class
buckets and rolling token window get the same numbers, and that a family with
no configured quota (copilot) does not report a made-up 20 requests/day
allowance.
"""
import importlib.util
import json
import os
import shutil
import tempfile
import unittest

from _router_support import _Harness

ROUTER = os.path.join(os.path.dirname(__file__), "..", "router.py")


class UsageAccountingTest(_Harness):
    def _usage(self):
        with open(os.path.join(self.tmp, "state", "usage.json")) as f:
            return json.load(f)

    def _status(self):
        p = self.run_router("status", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_authorize_then_tokens_only_counts_once(self):
        p = self.run_router("authorize", "--family", "copilot",
                            "--model", "gpt-4.1", "--tokens", "120",
                            "--workspace", "ws-alpha", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        p = self.run_router("log", "--family", "copilot", "--model", "gpt-4.1",
                            "--tokens-in", "100", "--tokens-out", "40",
                            "--workspace", "ws-alpha", "--tokens-only", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        status = self._status()
        fam = status["families"]["copilot"]
        self.assertEqual(fam["requests"], 1)
        self.assertEqual(fam["input_tokens"], 100)
        self.assertEqual(fam["output_tokens"], 40)
        self.assertFalse(fam["quota_configured"])
        self.assertIsNone(fam["rpd"])
        self.assertIsNone(fam["percent"])
        self.assertIsNone(fam["tpd_input"])
        self.assertEqual(status["workspaces"]["ws-alpha"],
                         {"requests": 1, "in": 100, "out": 40})

    def test_tokens_only_fills_class_bucket_and_token_window(self):
        p = self.run_router("authorize", "--family", "copilot",
                            "--model", "gpt-4.1", "--workspace", "ws-alpha",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        p = self.run_router("log", "--family", "copilot", "--model", "gpt-4.1",
                            "--tokens-in", "100", "--tokens-out", "40",
                            "--workspace", "ws-alpha", "--tokens-only", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        days = self._usage()["days"]
        fe = next(iter(days.values()))["families"]["copilot"]
        self.assertEqual(len(fe["call_times"]), 1)
        self.assertEqual([e["n"] for e in fe["token_times"]], [100])
        provider = fe["by_class"]["provider"]
        self.assertEqual(provider["requests"], 1)
        self.assertEqual(provider["in"], 100)
        self.assertEqual(provider["out"], 40)
        self.assertEqual([e["n"] for e in provider["token_times"]], [100])

    def test_log_without_lease_books_request_and_tokens(self):
        # Routing off: the app never asked for a lease, so its post-turn log
        # must book the request itself (previously the ledger showed tokens
        # with zero requests).
        p = self.run_router("log", "--family", "copilot", "--model", "gpt-4.1",
                            "--tokens-in", "60", "--tokens-out", "20",
                            "--workspace", "ws-beta", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["requests"], 1)
        self.assertEqual(payload["cost_usd"], 0.0)
        self.assertEqual(payload["notional_usd"], 0.0)
        status = self._status()
        fam = status["families"]["copilot"]
        self.assertEqual(fam["requests"], 1)
        self.assertEqual(fam["input_tokens"], 60)
        self.assertEqual(fam["output_tokens"], 20)
        self.assertEqual(status["workspaces"]["ws-beta"],
                         {"requests": 1, "in": 60, "out": 20})

    def test_inventory_model_tokens_land_in_local_class(self):
        os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
        with open(os.path.join(self.tmp, "state", "local_inventory.json"),
                  "w") as f:
            json.dump({"version": 1, "entries": [{
                "api_model": "qwen-live-14b", "id": "qwen-live-14b",
                "privacy": "local"}]}, f)
        p = self.run_router("authorize", "--family", "lmstudio-local",
                            "--model", "qwen-live-14b", "--workspace",
                            "ws-local", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        p = self.run_router("log", "--family", "lmstudio-local",
                            "--model", "qwen-live-14b", "--tokens-in", "80",
                            "--tokens-out", "30", "--workspace", "ws-local",
                            "--tokens-only", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        days = self._usage()["days"]
        fe = next(iter(days.values()))["families"]["lmstudio-local"]
        self.assertEqual(fe["by_class"]["local"]["requests"], 1)
        self.assertEqual(fe["by_class"]["local"]["in"], 80)
        self.assertEqual(fe["by_class"]["local"]["out"], 30)

    def test_gemini_reports_token_allotment_percent(self):
        p = self.run_router("log", "--family", "gemini-flash-lite",
                            "--tokens-in", "250000", "--tokens-out", "1000",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        fam = self._status()["families"]["gemini-flash-lite"]
        self.assertEqual(fam["rpd"], 500)
        self.assertEqual(fam["percent"], 0)
        self.assertEqual(fam["tpd_input"], 1000000)
        self.assertEqual(fam["input_percent"], 25)
        self.assertTrue(fam["quota_configured"])


class SettleTokenWindowTest(unittest.TestCase):
    def test_settle_success_replaces_admission_estimate(self):
        tmp = tempfile.mkdtemp(prefix="router-usage-")
        self.addCleanup(shutil.rmtree, tmp, True)
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_usage_" + os.urandom(4).hex(), ROUTER)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        day = mod.pacific_today()
        ts = "2026-01-01T00:00:00+00:00"
        mod.save_json(mod.STATE_PATH, {"version": 1, "days": {day: {"families": {
            "gemini-flash": {"requests": 1, "input_tokens": 0,
                             "output_tokens": 0, "call_times": [ts],
                             "token_times": [{"ts": ts, "n": 900}]}}}}})
        mod.save_reservations({"version": 1, "next": 2, "items": {
            "r1": {"id": "r1", "family": "gemini-flash", "model": "gemini-x",
                   "ws": "ws", "day": day, "started": ts, "status": "pending",
                   "attempts": 0, "tier": "free", "token_ts": ts,
                   "estimated_input_tokens": 900}}})
        mod.settle_success("r1", 250, 75, 0.0, 0.0, 1.2, "gemini-x")
        fe = mod.load_state()["days"][day]["families"]["gemini-flash"]
        self.assertEqual(fe["input_tokens"], 250)
        self.assertEqual(fe["output_tokens"], 75)
        self.assertEqual([e["n"] for e in fe["token_times"]], [250])


if __name__ == "__main__":
    unittest.main()
