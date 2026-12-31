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

from _router_support import _Harness, StubServer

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
    "requests_per_minute": 100,
    "daily_tokens": 1000000,
    "tokens_per_minute": 10000000,
    "monthly_spend_usd": 5.0,
    "duplicate_limit": 3,
}


class TokenRateCapacityTest(_TempHome):
    def test_global_token_rate_has_no_arbitrary_default_cap(self):
        # The dispatcher is a router, not an inference engine with a fixed
        # token throughput. Large-context requests must not inherit a generic
        # TPM ceiling; request/daily/spend bounds remain independent.
        self.write_config({"daily_tokens": 2000000})
        bounds = router.bounds_config()
        self.assertIsNone(bounds["tokens_per_minute"])
        state = {"days": {router.pacific_today(): {"families": {}}}}
        for family in ("copilot", "gemini-flash", "open-net"):
            snap = router.bounds_snapshot(state, family, est_tokens=500000)
            self.assertTrue(snap["ok"], (family, snap["reason"]))

    def test_known_provider_family_tpm_override_still_enforces_limit(self):
        self.write_config({"daily_tokens": 2000000,
                           "families": {"copilot": {
                               "tokens_per_minute": 800000}}})
        state = {"days": {router.pacific_today(): {"families": {}}}}
        fits = router.bounds_snapshot(state, "copilot", est_tokens=700000)
        blocked = router.bounds_snapshot(state, "copilot", est_tokens=900000)
        self.assertTrue(fits["ok"], fits["reason"])
        self.assertFalse(blocked["ok"])
        self.assertIn("token rate limit reached", blocked["reason"])

    def test_explicit_global_token_rate_bound_still_applies(self):
        self.write_config({"tokens_per_minute": 250000,
                           "daily_tokens": 2000000})
        state = {"days": {router.pacific_today(): {"families": {}}}}
        snap = router.bounds_snapshot(state, "gemini-flash", est_tokens=500000)
        self.assertFalse(snap["ok"])
        self.assertIn("token rate limit reached", snap["reason"])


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

    def test_hourly_requests_are_not_capped(self):
        # Hourly usage is reported for visibility only: neither the default
        # nor an explicit config value may refuse a call on an hourly window.
        self.assertNotIn("hourly_requests", router.DEFAULT_BOUNDS)
        cfg = dict(GENEROUS)
        cfg["hourly_requests"] = 1
        self.write_config(cfg)
        now = datetime.now(router.PACIFIC)
        stamps = [(now - timedelta(minutes=i)).isoformat() for i in range(1, 6)]
        st = {"days": {router.pacific_today(): {"families": {
            "open-net": {"requests": 5, "input_tokens": 10, "output_tokens": 5,
                         "call_times": stamps, "by_class": {
                             "huggingface": {"requests": 5, "in": 10, "out": 5,
                                             "call_times": stamps}}},
        }}}}
        snap = router.bounds_snapshot(st, "open-net", klass="huggingface")
        self.assertTrue(snap["ok"], snap["reason"])
        self.assertEqual(snap["used"]["family_requests_hour"], 5)
        self.assertNotIn("hourly_requests", snap["caps"])

    def test_zero_daily_token_cap_means_unlimited(self):
        # bounds.daily_tokens = 0 lifts the daily token cap (like
        # daily_requests = 0); it must not become a hard stop that refuses
        # every call. Per-minute limits stay in force.
        cfg = dict(GENEROUS)
        cfg["daily_tokens"] = 0
        self.write_config(cfg)
        day = router.pacific_today()
        st = {"days": {day: {"families": {
            "open-net": {"requests": 5, "input_tokens": 2_000_000,
                         "output_tokens": 50_000, "call_times": [],
                         "by_class": {"huggingface": {
                             "requests": 5, "in": 2_000_000, "out": 50_000}}},
        }}}}
        snap = router.bounds_snapshot(st, "open-net", est_tokens=500,
                                      klass="huggingface")
        self.assertTrue(snap["ok"], snap["reason"])
        self.assertEqual(snap["caps"]["daily_tokens"], 0)

    def test_zero_daily_request_cap_means_unlimited(self):
        # Same rule for the request envelope: 0 is unlimited, not "never call".
        cfg = dict(GENEROUS)
        cfg["daily_requests"] = 0
        self.write_config(cfg)
        day = router.pacific_today()
        st = {"days": {day: {"families": {
            "open-net": {"requests": 5, "input_tokens": 10, "output_tokens": 5,
                         "call_times": [], "by_class": {
                             "huggingface": {"requests": 5, "in": 10, "out": 5}}},
        }}}}
        snap = router.bounds_snapshot(st, "open-net", est_tokens=100,
                                      klass="huggingface")
        self.assertTrue(snap["ok"], snap["reason"])
        self.assertEqual(snap["caps"]["daily_requests"], 0)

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


class DailyTokenCapToggleTest(_TempHome):
    """Settings can switch the daily token cap off per model class or all."""

    def _state(self, families):
        return {"days": {router.pacific_today(): {"families": families}}}

    def test_per_class_off_frees_that_class_only(self):
        cfg = dict(GENEROUS)
        cfg["daily_token_caps"] = {"gemini": False}
        self.write_config(cfg)
        st = self._state({
            "gemini-flash": {
                "requests": 5, "input_tokens": 0, "output_tokens": 0,
                "call_times": [], "by_class": {
                    "gemini": {"requests": 5, "in": 2_000_000,
                               "out": 50_000}}},
            "open-net": {
                "requests": 5, "input_tokens": 0, "output_tokens": 0,
                "call_times": [], "by_class": {
                    "huggingface": {"requests": 5, "in": 2_000_000,
                                    "out": 50_000}}},
        })
        gem = router.bounds_snapshot(st, "gemini-flash", est_tokens=500,
                                     klass="gemini")
        self.assertTrue(gem["ok"], gem["reason"])
        self.assertFalse(gem["daily_token_cap_enabled"])
        self.assertEqual(gem["used"]["family_tokens_capped"], 0)
        hf = router.bounds_snapshot(st, "open-net", est_tokens=500,
                                    klass="huggingface")
        self.assertFalse(hf["ok"])
        self.assertIn("daily token cap reached", hf["reason"])
        self.assertTrue(hf["daily_token_cap_enabled"])

    def test_global_off_disables_every_class_still_enforces_other_caps(self):
        cfg = dict(GENEROUS)
        cfg["daily_token_caps"] = {"all": False}
        self.write_config(cfg)
        hot_tokens = self._state({"gemini-flash": {
            "requests": 5, "input_tokens": 0, "output_tokens": 0,
            "call_times": [], "by_class": {
                "gemini": {"requests": 5, "in": 2_000_000,
                           "out": 50_000}}}})
        snap = router.bounds_snapshot(hot_tokens, "gemini-flash",
                                      est_tokens=100, klass="gemini")
        self.assertTrue(snap["ok"], snap["reason"])
        self.assertFalse(snap["daily_token_cap_enabled"])
        # The request cap is a separate bound and must stay in force.
        hot_requests = self._state({"gemini-flash": {
            "requests": 400, "input_tokens": 0, "output_tokens": 0,
            "call_times": [], "by_class": {
                "gemini": {"requests": 400, "in": 10, "out": 10}}}})
        snap_req = router.bounds_snapshot(hot_requests, "gemini-flash",
                                          est_tokens=0, klass="gemini")
        self.assertFalse(snap_req["ok"])
        self.assertIn("daily request cap reached", snap_req["reason"])

    def test_mixed_open_net_counts_only_capped_classes(self):
        cfg = dict(GENEROUS)
        cfg["daily_tokens"] = 1_000_000
        cfg["daily_token_caps"] = {"huggingface": False}
        self.write_config(cfg)
        st = self._state({"open-net": {
            "requests": 10, "input_tokens": 0, "output_tokens": 0,
            "call_times": [], "by_class": {
                "huggingface": {"requests": 5, "in": 2_000_000,
                                 "out": 0},
                "groq": {"requests": 5, "in": 600_000, "out": 0},
            }}})
        snap = router.bounds_snapshot(st, "open-net", est_tokens=400_000,
                                      klass="groq")
        self.assertEqual(snap["used"]["family_tokens_capped"], 600_000)
        self.assertFalse(snap["ok"])
        self.assertIn("daily token cap reached", snap["reason"])
        # Disabling the remaining class clears the token gate entirely.
        cfg["daily_token_caps"]["groq"] = False
        self.write_config(cfg)
        snap2 = router.bounds_snapshot(st, "open-net", est_tokens=400_000,
                                       klass="groq")
        self.assertTrue(snap2["ok"], snap2["reason"])
        self.assertEqual(snap2["used"]["family_tokens_capped"], 0)

    def test_check_quota_skips_tpd_only_when_that_class_is_off(self):
        self.write_config({"daily_token_caps": {"gemini": False}})
        day = router.pacific_today()
        st = {"days": {day: {"families": {"gemini-flash": {
            "requests": 5, "input_tokens": 0, "output_tokens": 0,
            "by_class": {"gemini": {"requests": 5, "in": 10_000,
                                     "out": 0}}}}}}}
        limits = {"tpd_input": 1000, "rpd": 100}
        ok, reason, _ = router.check_quota(st, "gemini-flash", limits,
                                           input_tokens=500, klass="gemini")
        self.assertTrue(ok, reason)
        # Request/day quota is not a daily-token cap and must still refuse.
        ok_req, reason_req, _ = router.check_quota(
            st, "gemini-flash", {"tpd_input": 1000, "rpd": 5},
            input_tokens=500, klass="gemini")
        self.assertFalse(ok_req)
        self.assertIn("Requests exhausted", reason_req)
        # Re-enabling the class restores the token check.
        self.write_config({"daily_token_caps": {"gemini": True}})
        ok_on, reason_on, _ = router.check_quota(
            st, "gemini-flash", limits, input_tokens=500, klass="gemini")
        self.assertFalse(ok_on)
        self.assertIn("Tokens exhausted", reason_on)

    def test_mixed_family_status_is_not_wholly_off_when_one_class_remains(self):
        self.write_config({"daily_token_caps": {"huggingface": False}})
        fe = {"by_class": {
            "huggingface": {"requests": 1, "in": 100, "out": 0},
            "groq": {"requests": 1, "in": 100, "out": 0},
        }}
        self.assertTrue(router._family_daily_token_cap_enabled(
            router.bounds_config(), "open-net", fe))
        self.write_config({"daily_token_caps": {"huggingface": False,
                                                 "groq": False}})
        self.assertFalse(router._family_daily_token_cap_enabled(
            router.bounds_config(), "open-net", fe))

    def test_master_switch_preserves_per_class_values(self):
        self.write_config({"daily_token_caps": {"all": False,
                                                 "gemini": False}})
        snap = router.daily_token_caps_snapshot(router.bounds_config())
        self.assertFalse(snap["all"])
        self.assertFalse(snap["values"]["gemini"])
        self.assertTrue(snap["values"]["copilot"])
        self.assertFalse(router.daily_token_cap_enabled(
            router.bounds_config(), "gemini-flash", "gemini"))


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
    def test_bounds_daily_token_cap_cli_writes_and_validates(self):
        p = self.run_router("bounds", "--daily-token-cap", "gemini=off",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr[:400])
        report = json.loads(p.stdout)
        self.assertFalse(report["daily_token_caps"]["values"]["gemini"])
        self.assertTrue(report["daily_token_caps"]["values"]["copilot"])
        with open(os.path.join(self.tmp, "config.json")) as f:
            cfg = json.load(f)
        self.assertIs(cfg["bounds"]["daily_token_caps"]["gemini"], False)

        p2 = self.run_router("bounds", "--daily-token-cap", "all=off",
                             "--daily-token-cap", "gemini=on", "--json")
        self.assertEqual(p2.returncode, 0, p2.stderr[:400])
        report2 = json.loads(p2.stdout)
        self.assertFalse(report2["daily_token_caps"]["all"])
        self.assertTrue(report2["daily_token_caps"]["values"]["gemini"])

        bad_target = self.run_router("bounds", "--daily-token-cap",
                                     "nope=off")
        self.assertNotEqual(bad_target.returncode, 0)
        self.assertIn("bad_daily_token_cap", bad_target.stderr)
        bad_value = self.run_router("bounds", "--daily-token-cap",
                                    "gemini=maybe")
        self.assertNotEqual(bad_value.returncode, 0)
        self.assertIn("bad_daily_token_cap", bad_value.stderr)

    def test_status_and_manifest_honour_class_cap_switches(self):
        p0 = self.run_router("bounds", "--daily-token-cap", "gemini=off",
                             "--json")
        self.assertEqual(p0.returncode, 0, p0.stderr[:400])
        p = self.run_router("status", "--json")
        self.assertEqual(p.returncode, 0, p.stderr[:400])
        report = json.loads(p.stdout)
        self.assertFalse(report["daily_token_caps"]["values"]["gemini"])
        self.assertFalse(
            report["families"]["gemini-flash"]["daily_token_cap_enabled"])

        # With the token cap off, an exhausted Gemini token ledger must not
        # mark the model unavailable; the request quota still decides.
        config_path = os.path.join(self.tmp, "config.json")
        with open(config_path) as f:
            cfg = json.load(f)
        cfg["bounds"] = {"daily_token_caps": {"gemini": False}}
        with open(config_path, "w") as f:
            json.dump(cfg, f)
        os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
        with open(os.path.join(self.tmp, "state", "usage.json"), "w") as f:
            json.dump({"version": 1, "days": {
                router.pacific_today(): {
                    "families": {"gemini-flash": {
                        "requests": 1, "input_tokens": 2_000_000}},
                    "decisions": []}}}, f)
        cap = self.run_router("capabilities", "--json")
        self.assertEqual(cap.returncode, 0, cap.stderr[:400])
        manifest = json.loads(cap.stdout)
        row = next(m for m in manifest["models"]
                   if m["id"] == "models/gemini-flash-latest")
        self.assertNotIn("daily_token_quota_exhausted",
                         row["unavailable_reasons"])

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
