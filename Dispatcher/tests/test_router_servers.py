"""Dispatcher regression tests: primary server reservation and accounting.

Split from the monolithic test_router.py by domain; shared fixtures
live in _router_support.py.
"""

import json
import os
import shutil
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

from _router_support import (  # noqa: F401
    load_router_module,
    _Harness,
)



class PrimaryServerReservationTest(_Harness):
    PRIMARY = "llamaswap:jaspurr:qwen4-35b"
    WORKER = "llamaswap:jaspurr:tiel-coder-35b"
    OTHER = "llamaswap:fatbob:muse-glimmer-1.5-30b-coder"

    def setUp(self):
        super().setUp()
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy", "paid_enabled": True,
                       "llamaswap": {"servers": [
                           {"id": "jaspurr", "base_url": "http://127.0.0.1:1",
                            "key_env": "LLAMASWAP_JASPURR_KEY"},
                           {"id": "fatbob", "base_url": "http://127.0.0.1:1",
                            "key_env": "LLAMASWAP_FATBOB_KEY"}]},
                       "llamaswap_keys": {"jaspurr": "k", "fatbob": "k"}}, f)
        with open(self.registry) as f:
            reg = json.load(f)
        reg["llamaswap"] = {"models": [
            {"id": self.PRIMARY, "name": self.PRIMARY,
             "api_model": "qwen4-35b", "server": "jaspurr",
             "family": "llamaswap", "tier": "free", "privacy": "lan",
             "capability_class": "strong", "max_concurrency": 1},
            {"id": self.WORKER, "name": self.WORKER,
             "api_model": "tiel-coder-35b", "server": "jaspurr",
             "family": "llamaswap", "tier": "free", "privacy": "lan",
             "capability_class": "strong", "max_concurrency": 2},
            {"id": self.OTHER, "name": self.OTHER,
             "api_model": "muse-glimmer-1.5-30b-coder", "server": "fatbob",
             "family": "llamaswap", "tier": "free", "privacy": "lan",
             "capability_class": "strong", "max_concurrency": 1}]}
        with open(self.registry, "w") as f:
            json.dump(reg, f)

    def _dispatch(self, env=None):
        p = self.run_router("dispatch", "--task", "review this code",
                            "--complexity", "high", "--json", env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_submit_refuses_worker_on_primary_server(self):
        p = self.run_router("queue", "submit", "--model", self.WORKER,
                            "--prompt", "review", "--no-start", "--json",
                            env={"MODEL_ROUTER_PRIMARY_MODEL": self.PRIMARY})
        self.assertNotEqual(p.returncode, 0)
        err = json.loads(p.stderr)
        self.assertEqual(err.get("error"), "model_reserved")
        self.assertIn("reserved for the primary", err.get("detail", ""))

    def test_submit_allows_other_server_and_records_primary(self):
        p = self.run_router("queue", "submit", "--model", self.OTHER,
                            "--prompt", "review", "--no-start", "--json",
                            env={"MODEL_ROUTER_PRIMARY_MODEL": self.PRIMARY})
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        stored = json.loads(self.run_router(
            "queue", "get", "--id", jid, "--json").stdout)
        self.assertEqual(stored.get("primary_model"), self.PRIMARY)

    def test_submit_allows_primary_server_when_primary_elsewhere(self):
        p = self.run_router("queue", "submit", "--model", self.WORKER,
                            "--prompt", "review", "--no-start", "--json",
                            env={"MODEL_ROUTER_PRIMARY_MODEL":
                                 "models/gemini-3.1-flash-lite"})
        self.assertEqual(p.returncode, 0, p.stderr)

    def test_submit_drops_reserved_fallback(self):
        p = self.run_router(
            "queue", "submit", "--model", self.OTHER,
            "--fallback-models",
            self.WORKER + ",local:lmstudio-community/Qwen3-14B-MLX-4bit",
            "--prompt", "review", "--no-start", "--json",
            env={"MODEL_ROUTER_PRIMARY_MODEL": self.PRIMARY})
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        stored = json.loads(self.run_router(
            "queue", "get", "--id", jid, "--json").stdout)
        self.assertEqual(stored["model_chain"][1:],
                         ["local:lmstudio-community/Qwen3-14B-MLX-4bit"])

    def test_interact_refuses_explicit_worker_on_primary_server(self):
        p = self.run_router("interact", "--task", "review",
                            "--model", self.WORKER, "--no-start", "--json",
                            env={"MODEL_ROUTER_PRIMARY_MODEL": self.PRIMARY})
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(json.loads(p.stderr).get("error"), "model_reserved")

    def test_dispatch_never_recommends_primary_server(self):
        r = self._dispatch(env={"MODEL_ROUTER_PRIMARY_MODEL": self.PRIMARY})
        self.assertNotEqual(r["primary"]["model"], self.WORKER)
        self.assertNotEqual(r["primary"]["model"], self.PRIMARY)
        for cand in ([r["primary"]] + (r.get("fallbacks") or [])):
            self.assertFalse(cand["model"].startswith("llamaswap:jaspurr:"),
                             "no worker candidate may share the primary server")
        rejected = r.get("rejected") or {}
        self.assertIn("primary model's llama-swap server",
                      rejected.get(self.WORKER, ""))

    def test_dispatch_allows_primary_server_when_primary_elsewhere(self):
        r = self._dispatch(env={"MODEL_ROUTER_PRIMARY_MODEL":
                                "models/gemini-3.1-flash-lite"})
        rejected = r.get("rejected") or {}
        self.assertNotIn("primary model's llama-swap server",
                         rejected.get(self.WORKER, ""))


class PrimaryServerUnitTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.mkdtemp(prefix="router-primary-unit-")
        self.addCleanup(shutil.rmtree, tmp, True)
        self.mod = load_router_module(tmp, "rt_pres_" + os.urandom(4).hex())

    def test_primary_llamaswap_server_extraction(self):
        self.assertEqual(
            self.mod._primary_llamaswap_server("llamaswap:jaspurr:qwen4-35b"),
            "jaspurr")
        self.assertIsNone(self.mod._primary_llamaswap_server(
            "models/gemini-3.1-flash-lite"))
        self.assertIsNone(self.mod._primary_llamaswap_server(
            "local:lmstudio-community/Qwen3-14B-MLX-4bit"))

    def test_primary_server_membership(self):
        entry = {"server": "jaspurr"}
        self.assertTrue(self.mod._is_primary_llamaswap_server(
            "llamaswap", entry, "llamaswap:jaspurr:qwen4-35b"))
        self.assertFalse(self.mod._is_primary_llamaswap_server(
            "llamaswap", {"server": "fatbob"}, "llamaswap:jaspurr:qwen4-35b"))
        self.assertFalse(self.mod._is_primary_llamaswap_server(
            "lmstudio-local", {"server": "jaspurr"},
            "llamaswap:jaspurr:qwen4-35b"))

    def test_autoswitch_skips_primary_server(self):
        job = {"primary_model": "llamaswap:jaspurr:qwen4-35b",
               "privacy": "wan-allowed"}
        self.assertFalse(self.mod._autoswitch_eligible(
            job, "llamaswap:jaspurr:tiel-coder-35b", "llamaswap",
            {"server": "jaspurr", "privacy": "lan"}))
        self.assertTrue(self.mod._autoswitch_eligible(
            job, "llamaswap:fatbob:muse", "llamaswap",
            {"server": "fatbob", "privacy": "lan"}))


if __name__ == "__main__":
    unittest.main()
