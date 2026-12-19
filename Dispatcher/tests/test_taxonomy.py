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
                     "mac.local", "box.lan", "::1"):
            self.assertTrue(router._is_private_host(host), host)

    def test_public(self):
        for host in ("8.8.8.8", "172.32.0.1", "example.com", "203.0.113.5", ""):
            self.assertFalse(router._is_private_host(host), host)


class ModelClassTest(unittest.TestCase):
    def test_classes(self):
        self.assertEqual(router.model_class("gemini", {}), "provider")
        self.assertEqual(router.model_class("lmstudio-cloud", {}), "provider")
        self.assertEqual(router.model_class("lmstudio-local", {}), "this-mac")
        self.assertEqual(router.model_class("lmstudio-local", {"device": "Mini.lan"}), "lan")
        self.assertEqual(router.model_class("lmstudio-local", {"privacy": "remote"}), "lan")
        self.assertEqual(
            router.model_class("open-net", {"endpoint": "huggingface"}), "hf")
        self.assertEqual(
            router.model_class("open-net", {"endpoint": "groq"}), "provider")

    def test_llamaswap_follows_host(self):
        lan = {"url": "http://192.168.1.20:8080"}
        wan = {"url": "https://box.example.com"}
        self.assertEqual(router.model_class("llamaswap", {}, lan), "lan")
        self.assertEqual(router.model_class("llamaswap", {}, wan), "provider")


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
