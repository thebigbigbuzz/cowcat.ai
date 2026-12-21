"""Taxonomy and live-model gates: pure helpers, no lms binary needed."""
import importlib.util
import os
import sys
import unittest

ROUTER = os.path.join(os.path.dirname(__file__), "..", "router.py")
spec = importlib.util.spec_from_file_location("router_under_test", ROUTER)
router = importlib.util.module_from_spec(spec)
sys.modules["router_under_test"] = router
spec.loader.exec_module(router)


class PrivateHostTest(unittest.TestCase):
    def test_private(self):
        for host in ("127.0.0.1", "localhost", "10.1.2.3", "192.168.1.9",
                     "172.16.0.4", "172.31.255.1", "169.254.3.3",
                     "mac.local", "box.lan", "::1", "[::1]", "fe80::1",
                     "fd12:3456::1", "fc00::abcd"):
            self.assertTrue(router._is_private_host(host), host)

    def test_public(self):
        for host in ("8.8.8.8", "172.32.0.1", "example.com", "203.0.113.5", "",
                     "2001:4860:4860::8888"):
            self.assertFalse(router._is_private_host(host), host)


class ModelClassTest(unittest.TestCase):
    def test_classes(self):
        # One class per provider: HF is not singled out and no hosted API is
        # lumped into a catch-all class.
        self.assertEqual(router.model_class("gemini", {}), "gemini")
        self.assertEqual(router.model_class("lmstudio-cloud", {}), "lmstudio-cloud")
        self.assertEqual(router.model_class("lmstudio-local", {}), "local")
        # A linked device is reached through LM Studio's relay, so it is a
        # cloud model, never LAN.
        self.assertEqual(router.model_class("lmstudio-local", {"device": "Mini.lan"}),
                         "lmstudio-cloud")
        self.assertEqual(router.model_class("lmstudio-local", {"privacy": "remote"}), "lan")
        self.assertEqual(
            router.model_class("open-net", {"endpoint": "huggingface"}),
            "huggingface")
        self.assertEqual(
            router.model_class("open-net", {"endpoint": "groq"}), "groq")
        self.assertEqual(
            router.model_class("open-net", {"endpoint": "openrouter"}),
            "openrouter")

    def test_llamaswap_follows_host(self):
        lan = {"url": "http://192.168.1.20:8080"}
        wan = {"url": "https://box.example.com"}
        self.assertEqual(router.model_class("llamaswap", {}, lan), "lan")
        self.assertEqual(router.model_class("llamaswap", {}, wan), "llamaswap")


class LiveModelTest(unittest.TestCase):
    def test_none_never_prunes(self):
        self.assertTrue(router._local_model_live({"api_model": "x"}, None))

    def test_disconnected_peer_is_not_live(self):
        live = {"qwen3-14b-mx"}
        self.assertTrue(router._local_model_live({"api_model": "qwen3-14b-mx"}, live))
        self.assertFalse(router._local_model_live({"api_model": "qwen4-35b"}, live))
        self.assertFalse(router._local_model_live({"id": "local:devicea:foo"}, live))


if __name__ == "__main__":
    unittest.main()


class LocalExemptionTest(unittest.TestCase):
    """Local and LAN-only are own-hardware tiers: never pooled with hosted caps."""

    @staticmethod
    def _state():
        return {"days": {"2026-12-18": {"families": {
            "open-net": {"requests": 5, "input_tokens": 500, "output_tokens": 100,
                         "call_times": [], "by_class": {
                             "provider": {"requests": 5, "in": 500, "out": 100}}},
            "lmstudio-local": {"requests": 40, "input_tokens": 4000,
                               "output_tokens": 1000, "call_times": [], "by_class": {
                                   "this-mac": {"requests": 38, "in": 3900, "out": 990},
                                   "lan": {"requests": 2, "in": 100, "out": 10}}},
        }}}}

    def test_local_is_exempt(self):
        snap = router.bounds_snapshot(self._state(), "lmstudio-local", klass="local")
        self.assertTrue(snap["ok"])
        self.assertEqual(snap.get("exempt"), "local")
        # Legacy state/accounting class id stays exempt too.
        legacy = router.bounds_snapshot(self._state(), "lmstudio-local", klass="this-mac")
        self.assertTrue(legacy["ok"])
        self.assertEqual(legacy.get("exempt"), "local")

    def test_local_and_lan_usage_not_counted_against_shared_caps(self):
        req, tok = router._nonlocal_totals(self._state()["days"]["2026-12-18"]["families"])
        self.assertEqual(req, 5)          # only the hosted provider, never local or lan
        self.assertEqual(tok, 600)

    def test_lan_is_exempt(self):
        snap = router.bounds_snapshot(self._state(), "lmstudio-local", klass="lan")
        self.assertTrue(snap["ok"])
        self.assertEqual(snap.get("exempt"), "lan")

    def test_lan_gets_no_token_cap_when_hosted_caps_are_hit(self):
        state = {"days": {"2026-12-18": {"families": {
            "open-net": {
                "requests": 400, "input_tokens": 400000, "output_tokens": 0,
                "call_times": [], "by_class": {
                    "provider": {"requests": 400, "in": 400000, "out": 0}}}}}}}
        hosted = router.bounds_snapshot(state, "open-net", day="2026-12-18",
                                        klass="provider")
        self.assertFalse(hosted["ok"])
        lan = router.bounds_snapshot(state, "llamaswap", day="2026-12-18",
                                     klass="lan")
        self.assertTrue(lan["ok"])
        self.assertEqual(lan.get("exempt"), "lan")
