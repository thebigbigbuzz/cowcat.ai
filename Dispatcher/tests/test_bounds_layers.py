"""Layered dispatcher bounds: per-family envelopes, rolling minute rate limits,
and the duplicate-request loop guard.

Direct module tests cover the pure admission logic against fixture state; the
subprocess tests exercise the loop guard through the real `openai-call` path
against the local OpenAI stub (no network, no tokens spent).
"""
import contextlib
import io
import importlib.util
import json
import os
import shutil
import sys
import tempfile
import time
import unittest
from datetime import datetime, timedelta

from test_router import _Harness, StubServer

ROUTER = os.path.join(os.path.dirname(__file__), "..", "router.py")
spec = importlib.util.spec_from_file_location("router_bounds_under_test", ROUTER)
router = importlib.util.module_from_spec(spec)
sys.modules["router_bounds_under_test"] = router
spec.loader.exec_module(router)


class _TempHome(unittest.TestCase):
    """Isolate router config/state paths in a temp home per test."""

    PATCHED = ("HOME_DIR", "CONFIG_PATH", "STATE_DIR", "STATE_PATH",
               "LOCK_PATH", "LEASE_PATH", "SKILL_DIR")

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="bounds-layers-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self._saved = {}
        paths = {
            "HOME_DIR": self.tmp,
            "CONFIG_PATH": os.path.join(self.tmp, "config.json"),
            "STATE_DIR": os.path.join(self.tmp, "state"),
            "STATE_PATH": os.path.join(self.tmp, "state", "usage.json"),
            "LOCK_PATH": os.path.join(self.tmp, "state", "state.lock"),
            "LEASE_PATH": os.path.join(self.tmp, "state", "leases.json"),
            "SKILL_DIR": self.tmp,
        }
        for name in self.PATCHED:
            self._saved[name] = getattr(router, name)
            setattr(router, name, paths[name])

    def tearDown(self):
        for name, value in self._saved.items():
            setattr(router, name, value)

    def write_config(self, bounds):
        with open(router.CONFIG_PATH, "w", encoding="utf-8") as f:
            json.dump({"api_key": "test-key", "bounds": bounds}, f)


GENEROUS = {
    "daily_requests": 400,
    "hourly_requests": 80,
    "requests_per_minute": 100,
    "daily_tokens": 1000000,
    "tokens_per_minute": 10000000,
    "monthly_spend_usd": 5.0,
    "duplicate_limit": 3,
}


class PerFamilyEnvelopeTest(_TempHome):
    def test_one_family_burn_does_not_lock_out_another(self):
        self.write_config(GENEROUS)
        day = router.pacific_today()
        st = {"days": {day: {"families": {
            "gemini-flash-lite": {
                "requests": 246, "input_tokens": 450000, "output_tokens": 500000,
                "call_times": [], "by_class": {
                    "gemini": {"requests": 246, "in": 450000, "out": 500000}}},
            "open-net": {
                "requests": 14, "input_tokens": 300000, "output_tokens": 10000,
                "call_times": [], "by_class": {
                    "huggingface": {"requests": 14, "in": 300000, "out": 10000}}},
        }}}}
        hot = router.bounds_snapshot(st, "gemini-flash-lite", est_tokens=60000,
                                     klass="gemini")
        self.assertFalse(hot["ok"])
        self.assertIn("daily token cap reached", hot["reason"])
        self.assertEqual(hot["used"]["family_tokens_today"], 950000)
        self.assertEqual(hot["used"]["tokens_today"], 1260000)
        cold = router.bounds_snapshot(st, "open-net", est_tokens=2000,
                                      klass="huggingface")
        self.assertTrue(cold["ok"], cold["reason"])
        self.assertEqual(cold["used"]["family_tokens_today"], 310000)

    def test_family_override_applies_only_to_that_family(self):
        cfg = dict(GENEROUS)
        cfg["families"] = {"open-net": {"daily_requests": 2}}
        self.write_config(cfg)
        day = router.pacific_today()
        st = {"days": {day: {"families": {
            "open-net": {"requests": 3, "input_tokens": 10, "output_tokens": 5,
                         "call_times": [], "by_class": {
                             "huggingface": {"requests": 3, "in": 10, "out": 5}}},
            "gemini-flash": {"requests": 3, "input_tokens": 10, "output_tokens": 5,
                             "call_times": [], "by_class": {
                                 "gemini": {"requests": 3, "in": 10, "out": 5}}},
        }}}}
        open_snap = router.bounds_snapshot(st, "open-net", klass="huggingface")
        self.assertFalse(open_snap["ok"])
        self.assertIn("daily request cap reached", open_snap["reason"])
        gem_snap = router.bounds_snapshot(st, "gemini-flash", klass="gemini")
        self.assertTrue(gem_snap["ok"], gem_snap["reason"])

    def test_monthly_spend_stays_shared(self):
        cfg = dict(GENEROUS)
        cfg["monthly_spend_usd"] = 1.0
        self.write_config(cfg)
        day = router.pacific_today()
        st = {"days": {day: {"families": {
            "gemini-flash": {"requests": 1, "input_tokens": 10, "output_tokens": 5,
                             "call_times": [], "cost_usd": 1.5,
                             "by_class": {"gemini": {
                                 "requests": 1, "in": 10, "out": 5,
                                 "cost_usd": 1.5}}},
        }}}}
        snap = router.bounds_snapshot(st, "open-net", klass="huggingface")
        self.assertFalse(snap["ok"])
        self.assertIn("monthly spend cap reached", snap["reason"])


class RollingRateLimitTest(_TempHome):
    def setUp(self):
        super().setUp()
        cfg = dict(GENEROUS)
        cfg["requests_per_minute"] = 2
        cfg["tokens_per_minute"] = 1000
        self.write_config(cfg)
        self.now = datetime.now(router.PACIFIC)

    def _state(self, family="open-net", **entry):
        base = {"requests": 0, "input_tokens": 0, "output_tokens": 0,
                "call_times": [], "token_times": [], "by_class": {}}
        base.update(entry)
        return {"days": {router.pacific_today(): {
            "families": {family: base}}}}

    def _ago(self, seconds):
        return (self.now - timedelta(seconds=seconds)).isoformat()

    def test_requests_per_minute_blocks_burst_per_family(self):
        st = self._state(requests=2, call_times=[self._ago(10), self._ago(5)],
                         by_class={"huggingface": {"requests": 2, "in": 0, "out": 0}})
        snap = router.bounds_snapshot(st, "open-net", klass="huggingface")
        self.assertFalse(snap["ok"])
        self.assertIn("request rate limit reached", snap["reason"])
        self.assertIn("3 of 2 requests/min", snap["reason"])
        self.assertGreater(snap["retry_after_s"], 0)
        # Another family has its own minute window.
        other = router.bounds_snapshot(
            {"days": {router.pacific_today(): {"families": {
                "gemini-flash": {"requests": 2, "input_tokens": 0,
                                 "output_tokens": 0, "call_times": [],
                                 "by_class": {"gemini": {
                                     "requests": 2, "in": 0, "out": 0}}}}}}},
            "gemini-flash", klass="gemini")
        self.assertTrue(other["ok"], other["reason"])
        self.assertEqual(other["used"]["family_requests_min"], 0)

    def test_old_calls_age_out_of_minute_window_but_not_hour(self):
        st = self._state(requests=2, call_times=[self._ago(90), self._ago(70)],
                         by_class={"huggingface": {"requests": 2, "in": 0, "out": 0}})
        snap = router.bounds_snapshot(st, "open-net", klass="huggingface")
        self.assertTrue(snap["ok"], snap["reason"])
        self.assertEqual(snap["used"]["family_requests_min"], 0)
        self.assertEqual(snap["used"]["family_requests_hour"], 2)

    def test_tokens_per_minute_blocks_before_daily_cap(self):
        ts = self._ago(5)
        st = self._state(requests=1, input_tokens=900, call_times=[ts],
                         token_times=[{"ts": ts, "n": 900}],
                         by_class={"huggingface": {"requests": 1, "in": 900, "out": 0}})
        snap = router.bounds_snapshot(st, "open-net", est_tokens=200,
                                      klass="huggingface")
        self.assertFalse(snap["ok"])
        self.assertIn("token rate limit reached", snap["reason"])
        self.assertIn("1100 of 1000 tokens/min", snap["reason"])
        self.assertGreater(snap["retry_after_s"], 0)
        # A smaller request still fits under the minute budget.
        ok = router.bounds_snapshot(st, "open-net", est_tokens=100,
                                    klass="huggingface")
        self.assertTrue(ok["ok"], ok["reason"])

    def test_zero_rate_cap_means_zero(self):
        cfg = dict(GENEROUS)
        cfg["requests_per_minute"] = 0
        self.write_config(cfg)
        snap = router.bounds_snapshot(self._state(), "open-net",
                                      klass="huggingface")
        self.assertFalse(snap["ok"])
        self.assertIn("request rate limit reached", snap["reason"])


class LoopGuardTest(_TempHome):
    def test_fourth_identical_request_refused(self):
        self.write_config({"duplicate_limit": 3, "duplicate_window_s": 120})
        fp = router.request_fingerprint("open-net", "hf/model",
                                        {"prompt": "secret prompt text"})
        for _ in range(3):
            router.enforce_loop_guard("open-net", fp, klass="huggingface")
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            with self.assertRaises(SystemExit) as cm:
                router.enforce_loop_guard("open-net", fp, klass="huggingface")
        self.assertEqual(cm.exception.code, router.EXIT_QUOTA)
        payload = json.loads(err.getvalue())
        self.assertEqual(payload["error"], "loop_guard")
        self.assertEqual(payload["family"], "open-net")
        self.assertEqual(payload["duplicate_count"], 3)
        self.assertEqual(payload["duplicate_limit"], 3)
        self.assertGreater(payload["retry_after_s"], 0)
        # State stores only the opaque hash, never the prompt.
        with open(router.STATE_PATH, encoding="utf-8") as f:
            raw = f.read()
        self.assertNotIn("secret prompt text", raw)
        # A different payload is not blocked.
        other = router.request_fingerprint("open-net", "hf/model",
                                           {"prompt": "a different prompt"})
        router.enforce_loop_guard("open-net", other, klass="huggingface")

    def test_zero_limit_disables_guard(self):
        self.write_config({"duplicate_limit": 0})
        fp = router.request_fingerprint("open-net", "m", "p")
        for _ in range(10):
            router.enforce_loop_guard("open-net", fp, klass="huggingface")
        self.assertFalse(os.path.exists(router.STATE_PATH))

    def test_local_and_lan_stay_exempt(self):
        self.write_config({"duplicate_limit": 1})
        fp = router.request_fingerprint("lmstudio-local", "local/model", "p")
        for _ in range(5):
            router.enforce_loop_guard("lmstudio-local", fp, klass="local")
            router.enforce_loop_guard("lmstudio-local", fp, klass="lan")
        self.assertFalse(os.path.exists(router.STATE_PATH))

    def test_window_expiry_allows_request_again(self):
        self.write_config({"duplicate_limit": 1, "duplicate_window_s": 60})
        fp = router.request_fingerprint("open-net", "m", "p")
        router.enforce_loop_guard("open-net", fp, klass="huggingface")
        st = router.load_json(router.STATE_PATH, {})
        st["recent_requests"]["open-net"][fp] = [time.time() - 61]
        router.save_json(router.STATE_PATH, st)
        router.enforce_loop_guard("open-net", fp, klass="huggingface")

    def test_per_family_override(self):
        self.write_config({
            "duplicate_limit": 3,
            "families": {"open-net": {"duplicate_limit": 1}},
        })
        fp = router.request_fingerprint("open-net", "m", "p")
        router.enforce_loop_guard("open-net", fp, klass="huggingface")
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                router.enforce_loop_guard("open-net", fp, klass="huggingface")
        # The default limit still applies to the other family.
        gfp = router.request_fingerprint("gemini-flash", "m", "p")
        router.enforce_loop_guard("gemini-flash", gfp, klass="gemini")
        router.enforce_loop_guard("gemini-flash", gfp, klass="gemini")

    def test_fingerprint_is_stable_across_key_order(self):
        a = router.request_fingerprint("open-net", "m",
                                       {"messages": [{"content": "x"}], "model": "m"})
        b = router.request_fingerprint("open-net", "m",
                                       {"model": "m", "messages": [{"content": "x"}]})
        self.assertEqual(a, b)
        self.assertNotEqual(
            a, router.request_fingerprint("open-net", "m",
                                          {"model": "m", "messages": [{"content": "y"}]}))


class MixedClassWindowTest(_TempHome):
    """lmstudio-local mixes exempt on-device models with bounded LM Link peers.

    An exempt class's day count must not cancel (or add to) a bounded class's
    rolling minute/hour window."""

    def test_exempt_day_count_does_not_cancel_bounded_recent_calls(self):
        cfg = dict(GENEROUS)
        cfg["requests_per_minute"] = 2
        self.write_config(cfg)
        now = datetime.now(router.PACIFIC)
        recent = [(now - timedelta(seconds=s)).isoformat() for s in (12, 4)]
        old = [(now - timedelta(hours=2)).isoformat()] * 50
        day = router.pacific_today()
        st = {"days": {day: {"families": {
            "lmstudio-local": {
                "requests": 52, "input_tokens": 600, "output_tokens": 0,
                "call_times": old + recent,
                "token_times": [{"ts": t, "n": 50} for t in old]
                    + [{"ts": t, "n": 100} for t in recent],
                "by_class": {
                    "local": {"requests": 50, "in": 0, "out": 0,
                              "call_times": old},
                    "lmstudio-cloud": {"requests": 2, "in": 200, "out": 0,
                                       "call_times": recent,
                                       "token_times": [{"ts": t, "n": 100}
                                                        for t in recent]},
                },
            },
        }}}}
        snap = router.bounds_snapshot(st, "lmstudio-local",
                                      klass="lmstudio-cloud")
        self.assertFalse(snap["ok"], snap["reason"])
        self.assertIn("request rate limit reached (3 of 2 requests/min)",
                      snap["reason"])
        self.assertEqual(snap["used"]["family_requests_min"], 2)

    def test_exempt_recent_tokens_do_not_block_bounded_tokens(self):
        cfg = dict(GENEROUS)
        cfg["tokens_per_minute"] = 1000
        self.write_config(cfg)
        now = datetime.now(router.PACIFIC)
        recent = [(now - timedelta(seconds=s)).isoformat() for s in (20, 10, 5)]
        day = router.pacific_today()
        st = {"days": {day: {"families": {
            "lmstudio-local": {
                "requests": 3, "input_tokens": 5300, "output_tokens": 0,
                "call_times": recent,
                "token_times": [{"ts": t, "n": 5000} for t in recent]
                    + [{"ts": recent[0], "n": 300}],
                "by_class": {
                    "local": {"requests": 1, "in": 5000, "out": 0,
                              "call_times": recent[:1],
                              "token_times": [{"ts": t, "n": 5000}
                                              for t in recent]},
                    "lmstudio-cloud": {"requests": 1, "in": 300, "out": 0,
                                       "call_times": recent[:1],
                                       "token_times": [{"ts": recent[0],
                                                        "n": 300}]},
                },
            },
        }}}}
        snap = router.bounds_snapshot(st, "lmstudio-local", est_tokens=200,
                                      klass="lmstudio-cloud")
        self.assertTrue(snap["ok"], snap["reason"])
        self.assertEqual(snap["used"]["family_tokens_min"], 300)

    def test_record_call_tracks_per_class_windows(self):
        self.write_config(GENEROUS)
        st = {"days": {}}
        router.record_call(st, "lmstudio-local", 10, 2, klass="local")
        fe = st["days"][router.pacific_today()]["families"]["lmstudio-local"]
        bucket = fe["by_class"]["local"]
        self.assertEqual(len(bucket["call_times"]), 1)
        self.assertEqual(bucket["token_times"][0]["n"], 10)
        since = datetime.now(router.PACIFIC) - timedelta(minutes=1)
        self.assertEqual(router._recent_calls(fe, since), 0)
        self.assertEqual(router._recent_tokens(fe, since), 0)


class LoopGuardCallTest(_Harness):
    """End-to-end: the guard trips before the fourth identical provider call."""

    def setUp(self):
        super().setUp()
        with open(self.registry, encoding="utf-8") as f:
            reg = json.load(f)
        cloud = reg.setdefault("lmstudio-cloud", {}).setdefault("models", [])
        if not any(m.get("id") == "cloud:test/fixture-model" for m in cloud):
            cloud.append({"id": "cloud:test/fixture-model",
                          "api_model": "test/fixture-model",
                          "tier": "paid", "family": "lmstudio-cloud",
                          "capabilities": {"text": True, "stream": True},
                          "privacy": "hosted", "max_concurrency": 2,
                          "capability_class": "strong"})
        with open(self.registry, "w", encoding="utf-8") as f:
            json.dump(reg, f)

    def test_identical_openai_call_loop_is_refused(self):
        with StubServer(mode="openai") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            args = ("openai-call", "--model", "cloud:test/fixture-model",
                    "--prompt", "repeat me", "--json")
            for i in range(3):
                p = self.run_router(*args, env=env)
                self.assertEqual(p.returncode, 0,
                                 "call %d: %s" % (i + 1, p.stderr[:400]))
            self.assertEqual(server.count, 3)
            p = self.run_router(*args, env=env)
            self.assertEqual(p.returncode, router.EXIT_QUOTA, p.stdout)
            err = json.loads(p.stderr)
            self.assertEqual(err["error"], "loop_guard")
            self.assertEqual(err["family"], "lmstudio-cloud")
            self.assertGreater(err["retry_after_s"], 0)
            self.assertEqual(server.count, 3,
                             "the refused 4th call must not reach the provider")
            # A different prompt still goes through.
            p2 = self.run_router("openai-call", "--model",
                                 "cloud:test/fixture-model", "--prompt",
                                 "a different prompt", "--json", env=env)
            self.assertEqual(p2.returncode, 0, p2.stderr[:400])
            self.assertEqual(server.count, 4)


class BoundsCommandTest(_Harness):
    def test_bounds_json_exposes_layered_caps_and_usage(self):
        p = self.run_router("bounds", "--json")
        self.assertEqual(p.returncode, 0, p.stderr[:400])
        report = json.loads(p.stdout)
        fam = report["families"]["open-net"]
        for key in ("requests_per_minute", "tokens_per_minute",
                    "duplicate_limit", "duplicate_window_s"):
            self.assertIn(key, fam["caps"])
        for key in ("family_requests_min", "family_tokens_min",
                    "family_requests_hour"):
            self.assertIn(key, fam["used"])


if __name__ == "__main__":
    unittest.main()
