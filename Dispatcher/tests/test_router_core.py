"""Dispatcher regression tests: core routing, policy, and registry.

Split from the monolithic test_router.py by domain; shared fixtures
live in _router_support.py.
"""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
try:
    from _support import clean_env
except ImportError:  # package-style import
    from ._support import clean_env
from datetime import datetime, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

from _router_support import (  # noqa: F401
    StubServer,
    seed_local_inventory,
    _GetServer,
    _ModelsStub,
)



class RouterTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-test-")
        self.router = os.path.join(self.tmp, "router.py")
        self.registry = os.path.join(self.tmp, "registry.json")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        shutil.copy(os.path.join(ROOT, "registry.json"), self.registry)
        # Fixture cloud model so these tests never depend on the live catalog
        # (stale cloud IDs are retired by design when the local server rejects
        # them; the openai-adapter/queue tests still need one selectable model).
        with open(self.registry) as f:
            reg = json.load(f)
        cloud = reg.setdefault("lmstudio-cloud", {}).setdefault("models", [])
        if not any(m.get("id") == "cloud:test/fixture-model" for m in cloud):
            cloud.append({"id": "cloud:test/fixture-model",
                          "api_model": "test/fixture-model",
                          "tier": "paid", "family": "lmstudio-cloud",
                          "capabilities": {"text": True, "stream": True},
                          "privacy": "hosted", "max_concurrency": 2,
                          "capability_class": "strong"})
        with open(self.registry, "w") as f:
            json.dump(reg, f)
        # These tests exercise the paid cloud adapter/queue paths, so the
        # shared paid toggle (default off) is enabled in their sandbox only.
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy", "paid_enabled": True}, f)
        seed_local_inventory(self.tmp)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def set_api_base(self, port):
        with open(self.router) as f:
            text = f.read()
        text = text.replace(
            'API_BASE = "https://generativelanguage.googleapis.com/v1beta/models"',
            'API_BASE = "http://127.0.0.1:%d/v1beta/models"' % port)
        with open(self.router, "w") as f:
            f.write(text)

    def set_registry(self, **changes):
        with open(self.registry) as f:
            data = json.load(f)
        data.update(changes)
        with open(self.registry, "w") as f:
            json.dump(data, f, indent=2)

    def run_router(self, *args, timeout=30, env=None):
        run_env = clean_env()
        run_env.setdefault("COWCAT_AI_LOCAL_INVENTORY_FIXTURE", "1")
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, self.router] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def test_open_net_model_points_at_openai_call(self):
        """`call` is the gemini path; open-net ids must say so, not 'unknown'."""
        p = self.run_router("call", "--model", "open:huggingface:Qwen/Qwen3-14B",
                            "--prompt", "hi")
        self.assertNotEqual(p.returncode, 0, p.stdout)
        self.assertIn("openai-call", p.stderr)

    def test_capability_prompt_is_compact(self):
        p = self.run_router("capabilities", "--prompt")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertLessEqual(len(p.stdout), 1200, p.stdout)
        self.assertIn("dispatcher_interact", p.stdout)
        self.assertNotIn("Available models:", p.stdout)
        # Variable verbosity: the model is told to keep the user oriented
        # while working, not to stay silent through delegations.
        self.assertIn("Match verbosity to the task", p.stdout)
        self.assertIn("follow along", p.stdout)
        # Workers are plain model calls: the prompt must say so and explain
        # how to send files (path inside the workspace / memory ref), because
        # agents otherwise tell a worker to open files or paste empty packets.
        self.assertIn("no tools, shell or filesystem", p.stdout)
        self.assertIn("raise max_prompt_chars", p.stdout)
        self.assertIn("inside this workspace folder", p.stdout)

    def test_mobile_flag_is_accepted_everywhere(self):
        """Every command that can spend tokens takes --mobile."""
        for command in ("call", "stream", "openai-call", "dispatch", "interact"):
            p = self.run_router(command, "--help")
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("--mobile", p.stdout, command)

    def test_mobile_mode_caps_output_and_asks_for_terse_replies(self):
        with StubServer(mode="openai") as server:
            p = self.run_router("openai-call", "--model", "cloud:test/fixture-model",
                                "--prompt", "hi", "--mobile", "--json",
                                env={"LMSTUDIO_BASE_URL":
                                     "http://127.0.0.1:%d/v1" % server.port})
            self.assertEqual(p.returncode, 0, p.stderr)
            body = json.loads(server.last_body)
            self.assertEqual(body["max_tokens"], 700)
            self.assertEqual(body["messages"][0]["role"], "system")
            self.assertIn("Mobile mode", body["messages"][0]["content"])
            self.assertLessEqual(len(body["messages"][0]["content"]), 400)

    def test_mobile_env_has_the_same_effect_as_the_flag(self):
        with StubServer(mode="openai") as server:
            p = self.run_router("openai-call", "--model", "cloud:test/fixture-model",
                                "--prompt", "hi", "--json",
                                env={"COWCAT_AI_MOBILE_MODE": "1",
                                     "LMSTUDIO_BASE_URL":
                                     "http://127.0.0.1:%d/v1" % server.port})
            self.assertEqual(p.returncode, 0, p.stderr)
            body = json.loads(server.last_body)
            self.assertEqual(body["max_tokens"], 700)

    def test_desktop_call_is_unchanged(self):
        with StubServer(mode="openai") as server:
            p = self.run_router("openai-call", "--model", "cloud:test/fixture-model",
                                "--prompt", "hi", "--json",
                                env={"LMSTUDIO_BASE_URL":
                                     "http://127.0.0.1:%d/v1" % server.port})
            self.assertEqual(p.returncode, 0, p.stderr)
            body = json.loads(server.last_body)
            self.assertIsNone(body.get("max_tokens"))
            self.assertEqual([m["role"] for m in body["messages"]], ["user"])

    def test_mobile_mode_does_not_cap_lan_or_llamaswap(self):
        """A LAN/LM Link model keeps its own output limit in phone mode."""
        with StubServer(mode="openai") as server:
            env = {"LMSTUDIO_BASE_URL":
                   "http://127.0.0.1:%d/v1" % server.port,
                   "COWCAT_AI_WAKE_LOCAL_MODELS": "0"}
            # LM Link / local model through the local OpenAI adapter.
            p = self.run_router(
                "openai-call", "--model",
                "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                "--prompt", "hi", "--mobile", "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            body = json.loads(server.last_body)
            self.assertNotIn("max_tokens", body,
                             "a LAN/LM Link model must not get a default cap")
            self.assertIn("Mobile mode",
                          body["messages"][0]["content"])
            # llama-swap LAN route.
            with open(os.path.join(self.tmp, "config.json"), "w") as f:
                json.dump({"api_key": "dummy", "paid_enabled": True,
                           "llamaswap": {"servers": [{
                               "id": "lanbox",
                               "base_url":
                                   "http://127.0.0.1:%d" % server.port,
                               "key_env": "LLAMASWAP_TEST_KEY"}]},
                           "llamaswap_keys": {"lanbox": "test-key"}}, f)
            with open(self.registry) as f:
                reg = json.load(f)
            reg["llamaswap"] = {"models": [{
                "id": "llamaswap:lanbox:qwen-test",
                "name": "llamaswap:lanbox:qwen-test",
                "api_model": "qwen-test", "server": "lanbox",
                "family": "llamaswap", "tier": "free",
                "capability_class": "strong", "privacy": "lan",
                "max_concurrency": 1}]}
            with open(self.registry, "w") as f:
                json.dump(reg, f)
            p = self.run_router(
                "openai-call", "--model", "llamaswap:lanbox:qwen-test",
                "--prompt", "hi", "--mobile", "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertNotIn("max_tokens", json.loads(server.last_body),
                             "a llama-swap LAN model must not get a default cap")

    def test_dispatch_in_mobile_mode_is_latency_sensitive(self):
        p = self.run_router("dispatch", "--task", "rename a variable", "--json",
                            "--mobile", env={"COWCAT_AI_WAKE_LOCAL_MODELS": "0"})
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertTrue(payload["mobile"])
        self.assertTrue(payload["latency_sensitive"])

    def test_missing_registry_error_names_path(self):
        os.remove(self.registry)
        p = self.run_router("dispatch", "--task", "summarize", "--json",
                            env={"COWCAT_AI_WAKE_LOCAL_MODELS": "0"})
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("registry", p.stderr)
        self.assertIn(self.registry, p.stderr)

    def test_dispatch_reports_local_wake(self):
        d = json.loads(self.run_router(
            "dispatch", "--task", "summarize this document", "--json",
            env={"COWCAT_AI_WAKE_LOCAL_MODELS": "0"}).stdout)
        self.assertEqual(d.get("local_wake"), {"status": "disabled"})

    def test_sync_local_cli_feeds_list(self):
        fake = os.path.join(self.tmp, "lms")
        rows = [{"type": "llm", "modelKey": "mini-4b", "path": "p/mini-4b",
                 "deviceIdentifier": "dev-1", "paramsString": "4B",
                 "maxContextLength": 8192, "vision": False,
                 "trainedForToolUse": True}]
        link = {"deviceIdentifier": "me", "deviceName": "Here",
                "peers": [{"deviceIdentifier": "dev-1", "deviceName": "Mini",
                            "status": "connected"}]}
        with open(fake, "w") as f:
            f.write("#!/usr/bin/env python3\nimport json, sys\n"
                    "if sys.argv[1:3] == ['ls', '--json']:\n"
                    "    print(json.dumps(%r))\n"
                    "elif sys.argv[1:4] == ['link', 'status', '--json']:\n"
                    "    print(json.dumps(%r))\n" % (rows, link))
        os.chmod(fake, 0o755)
        # This test exercises the real sync path, so opt out of the default
        # fixture inventory declared by run_router.
        env = {"LMS_BIN": fake, "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": ""}
        p = self.run_router("sync-local", "--force", "--json", env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        result = json.loads(p.stdout)
        self.assertEqual(result["count"], 1)
        listed = json.loads(self.run_router(
            "list", "--json", env=env).stdout)
        ids = [row["model"].get("id") for row in listed]
        self.assertIn("local:dev-1:mini-4b", ids)

    def test_openai_call_wakes_local_server(self):
        marker = os.path.join(self.tmp, "wake-attempted")
        fake = os.path.join(self.tmp, "lms")
        with open(fake, "w") as f:
            f.write("#!/bin/sh\ntouch %s\nexit 0\n" % marker)
        os.chmod(fake, 0o755)
        self.run_router(
            "openai-call", "--model", "cloud:test/fixture-model",
            "--prompt", "hi", "--json", timeout=60,
            env={"LMS_BIN": fake,
                 "LMSTUDIO_BASE_URL": "http://127.0.0.1:9/v1",
                 "COWCAT_AI_WAKE_LOCAL_MODELS": "1"})
        self.assertTrue(os.path.exists(marker),
                        "openai-call must try to start the local server")

    def test_unknown_model_exits_6(self):
        p = self.run_router("call", "--model", "models/gemini-3.9-ultra",
                            "--prompt", "hi")
        self.assertEqual(p.returncode, 6, p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "unknown_model")

    def test_stream_rejects_non_gemini_models_clearly(self):
        p = self.run_router("stream", "--model", "cloud:test/fixture-model",
                            "--prompt", "hi")
        self.assertEqual(p.returncode, 6, p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "session_managed_model")
        p = self.run_router("stream", "--model",
                            "open:huggingface:Qwen/Qwen3", "--prompt", "hi")
        self.assertEqual(p.returncode, 6, p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "wrong_verb")

    def test_corrupt_idempotency_state_fails_closed_for_stream(self):
        os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
        with open(os.path.join(self.tmp, "state", "idempotency.json"), "w") as f:
            f.write("not json")
        p = self.run_router("stream", "--model",
                            "models/gemini-flash-lite-latest",
                            "--prompt", "hi")
        self.assertEqual(p.returncode, 6, p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "state_corrupt")

    def _wait_idem_pending(self, timeout=10.0):
        """Wait until a call has registered its in-flight idempotency key."""
        path = os.path.join(self.tmp, "state", "idempotency.json")
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                with open(path, encoding="utf-8") as fh:
                    items = json.load(fh).get("items") or {}
                if any(it.get("status") == "pending" for it in items.values()):
                    return
            except (OSError, ValueError):
                pass
            time.sleep(0.02)
        self.fail("timed out waiting for the in-flight idempotency record")

    def test_idempotency_single_flight(self):
        with StubServer(delay=0.5) as server:
            self.set_api_base(server.port)
            base = [sys.executable, self.router, "call", "--model",
                    "models/gemini-3.5-flash", "--prompt", "same",
                    "--idempotency-key", "K"]
            a = subprocess.Popen(base, cwd=self.tmp, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True,
                                 env=clean_env())
            self._wait_idem_pending()
            b = subprocess.run(base, cwd=self.tmp, capture_output=True,
                               text=True, timeout=30, env=clean_env())
            out_a, err_a = a.communicate(timeout=30)
            self.assertEqual(a.returncode, 0, err_a)
            self.assertEqual(b.returncode, 7, b.stderr)
            self.assertEqual(server.count, 1)
            self.assertEqual(json.loads(b.stderr)["error"], "idempotency")

    def test_idempotency_wait_replays(self):
        with StubServer(delay=0.5) as server:
            self.set_api_base(server.port)
            first = subprocess.Popen(
                [sys.executable, self.router, "call", "--model",
                 "models/gemini-3.5-flash", "--prompt", "same",
                 "--idempotency-key", "W", "--json"],
                cwd=self.tmp, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, env=clean_env())
            self._wait_idem_pending()
            second = self.run_router("call", "--model", "models/gemini-3.5-flash",
                                     "--prompt", "same", "--idempotency-key", "W",
                                     "--wait", "--json")
            first.communicate(timeout=30)
            self.assertEqual(second.returncode, 0, second.stderr)
            payload = json.loads(second.stdout)
            self.assertTrue(payload["cached"])
            self.assertEqual(server.count, 1)

    def test_429_classifier(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        daily = '{"error":{"message":"quota per_day exceeded"}}'
        tpm = '{"error":{"message":"free_tier input_token_count retry in 9s"}}'
        self.assertEqual(mod._classify_http(429, daily), "definite")
        self.assertEqual(mod._classify_http(429, tpm), "transient")
        self.assertEqual(mod._classify_http(429, '{"error":{"message":"slow"}}'),
                         "definite")
        self.assertEqual(mod._classify_http(429, '{"error":{"message":"slow"}}',
                                            retry_after="5"), "transient")

    def test_retry_after_parsing(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        self.assertEqual(mod._retry_after_seconds("7", ""), 7.0)
        self.assertEqual(mod._retry_after_seconds("bogus", ""), None)
        self.assertEqual(mod._retry_after_seconds(
            None, '{"error":{"details":[{"retryDelay":"12.5s"}]}}'), 12.5)
        self.assertEqual(mod._retry_after_seconds(
            None, '{"error":{"message":"Please retry in 9s."}}'), 9.0)
        self.assertEqual(mod._retry_after_seconds(None, "no hint"), None)
        self.assertEqual(mod._retry_after_seconds("0.1", ""), 0.5)

    def test_paid_tier_limits_activate_with_billing(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with open(self.registry) as f:
            reg = json.load(f)
        free = mod.effective_limits(reg, "gemini-flash-lite")
        self.assertEqual((free["rpm"], free["rpd"]), (15, 500))
        reg["billing_active"] = True
        paid = mod.effective_limits(reg, "gemini-flash-lite")
        self.assertEqual((paid["rpm"], paid["rpd"]), (4000, 150000))
        flash = mod.effective_limits(reg, "gemini-flash")
        self.assertEqual((flash["rpm"], flash["rpd"]), (1000, 10000))
        # Families without paid_* keep their configured limits.
        self.assertEqual(mod.effective_limits(reg, "gemma4-api")["rpm"], 30)

    def test_log_provider_and_unknown_model(self):
        p = self.run_router("log", "--family", "gemini-flash",
                            "--tokens-in", "1000000", "--tokens-out", "0",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["provider"], "gemini")
        self.assertAlmostEqual(payload["notional_usd"], 0.75, places=4)
        bad = self.run_router("log", "--model", "Kimi-K3.1-Pro",
                              "--tokens-in", "1")
        self.assertEqual(bad.returncode, 6, bad.stderr)

    def test_tpm_refusal(self):
        with open(self.registry) as f:
            data = json.load(f)
        data["quota_limits"]["gemini-flash-lite"]["tpm_input"] = 100
        with open(self.registry, "w") as f:
            json.dump(data, f, indent=2)
        p = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                            "--prompt", "x" * 1000)
        self.assertEqual(p.returncode, 2, p.stderr)
        self.assertIn("Token rate limit hit", p.stderr)
        # A single request above the TPM budget can never fit a window: --wait
        # must fail fast instead of sleeping out five retry windows.
        t0 = time.time()
        w = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                            "--prompt", "x" * 1000, "--wait")
        self.assertEqual(w.returncode, 2, w.stderr)
        self.assertIn("more than the 100/min budget", w.stderr)
        self.assertLess(time.time() - t0, 5.0)

    def test_duplicate_announce_blocks(self):
        first = self.run_router("announce", "--event", "start",
                                "--task", "dup", "--workspace", "A")
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.run_router("announce", "--event", "start",
                                 "--task", "dup", "--workspace", "B")
        self.assertEqual(second.returncode, 3, second.stderr)
        forced = self.run_router("announce", "--event", "start",
                                 "--task", "dup", "--workspace", "B", "--force")
        self.assertEqual(forced.returncode, 0, forced.stderr)

    def test_http_path_guard(self):
        bad = self.run_router("http", "--path", "https://evil.example/x")
        self.assertEqual(bad.returncode, 6, bad.stderr)
        self.assertEqual(json.loads(bad.stderr)["error"], "path")



    def test_queue_fallback_rotation(self):
        with StubServer(mode="fail_once") as server:
            self.set_api_base(server.port)
            p = self.run_router("queue", "submit", "--model",
                                "models/gemini-flash-lite-latest",
                                "--fallback-models", "models/gemini-3.5-flash",
                                "--prompt", "fallback test", "--no-start",
                                "--retry-backoff", "0.2", "--max-attempts", "3",
                                "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            job_id = json.loads(p.stdout)["id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2", timeout=60)
            self.assertEqual(run.returncode, 0, run.stderr)
            got = self.run_router("queue", "get", "--id", job_id, "--json")
            payload = json.loads(got.stdout)
            self.assertEqual(payload["status"], "succeeded", payload.get("error"))
            self.assertEqual(payload["model"], "models/gemini-3.5-flash")
            self.assertEqual(server.count, 2)

    def test_month_spend_is_not_pruned_on_read(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        os.makedirs(mod.STATE_DIR, exist_ok=True)
        days = {}
        for day in range(1, 11):
            days["2026-12-%02d" % day] = {
                "families": {"gemini-flash": {"cost_usd": 0.5}},
                "decisions": []}
        with open(mod.STATE_PATH, "w") as f:
            json.dump({"version": 1, "days": days}, f)
        state = mod.load_state()
        self.assertEqual(len(state["days"]), 10,
                         "load_state must not prune the month's ledger")
        self.assertAlmostEqual(mod.month_spend(state, "2026-12-20"), 5.0,
                               places=4)

    def test_blacklist_matches_registry_prefix(self):
        add = self.run_router("blacklist", "--add", "--model",
                              "gemini-flash-latest")
        self.assertEqual(add.returncode, 0, add.stderr)
        d = self.run_router("dispatch", "--task", "hello", "--json")
        self.assertEqual(d.returncode, 0, d.stderr)
        payload = json.loads(d.stdout)
        self.assertNotEqual(payload["primary"]["model"],
                            "models/gemini-flash-latest")
        self.assertEqual(payload["rejected"].get("models/gemini-flash-latest"),
                         "blacklisted")

    def test_blacklist_keeps_manual_choice_but_blocks_delegation(self):
        add = self.run_router("blacklist", "--add", "--model",
                              "models/gemini-3.5-flash")
        self.assertEqual(add.returncode, 0, add.stderr)
        # The user-facing catalog still lists it, flagged manual-only.
        listed = json.loads(self.run_router("list", "--json").stdout)
        row = next(r for r in listed
                   if (r["model"].get("name") or r["model"].get("id"))
                   == "models/gemini-3.5-flash")
        self.assertTrue(row["manual_only"], row)
        # Delegated paths refuse it: queue submit and interact.
        submit = self.run_router("queue", "submit", "--model",
                                 "models/gemini-3.5-flash", "--prompt", "x",
                                 "--no-start", "--json")
        self.assertEqual(submit.returncode, 6, submit.stderr)
        self.assertEqual(json.loads(submit.stderr)["error"],
                         "model_blacklisted")
        inter = self.run_router("interact", "--task", "t", "--model",
                                "models/gemini-3.5-flash", "--no-start",
                                "--json")
        self.assertEqual(inter.returncode, 6, inter.stderr)
        self.assertEqual(json.loads(inter.stderr)["error"],
                         "model_blacklisted")
        # Fallback chains drop the blacklisted candidate silently.
        ok = self.run_router("queue", "submit", "--model",
                             "cloud:test/fixture-model",
                             "--fallback-models", "models/gemini-3.5-flash",
                             "--prompt", "x", "--no-start", "--json")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        job = json.loads(ok.stdout)
        self.assertEqual(job["model_chain"], ["cloud:test/fixture-model"])

    def test_blacklisted_queued_job_fails_instead_of_running(self):
        submit = self.run_router("queue", "submit", "--model",
                                 "cloud:test/fixture-model",
                                 "--prompt", "x", "--no-start",
                                 "--workspace", "BlkWS", "--json")
        self.assertEqual(submit.returncode, 0, submit.stderr)
        job_id = json.loads(submit.stdout)["id"]
        add = self.run_router("blacklist", "--add", "--model",
                              "cloud:test/fixture-model")
        self.assertEqual(add.returncode, 0, add.stderr)
        self.run_router("queue", "run", "--workers", "1",
                        "--idle-timeout", "0.2", timeout=60)
        got = json.loads(self.run_router(
            "queue", "get", "--id", job_id, "--json",
            env={"MODEL_ROUTER_WORKSPACE": "BlkWS"}).stdout)
        self.assertEqual(got["status"], "failed", got)
        self.assertIn("dispatcher blacklist", got["error"])

    def test_llamaswap_size_classification_uses_boundaries(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        self.assertEqual(mod.llswap_meta("qwen2.5-13b-instruct")
                         ["capability_class"], "standard")
        self.assertEqual(mod.llswap_meta("qwen2.5-3b-instruct")
                         ["capability_class"], "lite")
        self.assertEqual(mod.llswap_meta("qwen3-30b-a3b")
                         ["capability_class"], "strong")

    def test_llamaswap_vision_survives_null_architecture(self):
        # llama-swap often returns architecture:null / no input_modalities even
        # for real VLMs; the inventory must still mark such a model as
        # vision-capable (via its curated "vision" strength), while a text-only
        # model stays non-vision.
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        mod._llamaswap_allowed_servers = lambda servers=None: [
            {"id": "jaspurr", "base_url": "http://x"}]
        mod._llamaswap_key = lambda s: "k"
        mod._llamaswap_pick_url = lambda s: "http://x"
        mod._llamaswap_catalog = lambda url, key: [
            {"id": "gemma-4-26b-vision", "architecture": None,
             "input_modalities": None, "capabilities": {}},
            {"id": "qwen4-35b",
             "architecture": {"input_modalities": ["text"]},
             "capabilities": {}},
            {"id": "toolbox", "capabilities": {
                "function_calling": True, "structured_outputs": False}},
        ]
        entries = {e["id"]: e for e in mod.llamaswap_inventory_entries()}
        self.assertTrue(
            entries["llamaswap:jaspurr:gemma-4-26b-vision"]
            ["capabilities"]["vision"])
        self.assertFalse(
            entries["llamaswap:jaspurr:qwen4-35b"]
            ["capabilities"]["vision"])
        # Omitted metadata is unknown, not a hard rejection.
        gemma = entries["llamaswap:jaspurr:gemma-4-26b-vision"]
        self.assertIsNone(gemma["capabilities"]["tools"])
        self.assertIsNone(gemma["capabilities"]["json"])
        self.assertEqual(gemma["capability_sources"]["tools"], "unknown")
        toolbox = entries["llamaswap:jaspurr:toolbox"]
        self.assertTrue(toolbox["capabilities"]["tools"])
        self.assertFalse(toolbox["capabilities"]["json"])
        self.assertEqual(toolbox["capability_sources"]["tools"],
                         "provider_metadata")

    def test_manifest_reports_token_exhaustion(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        os.makedirs(mod.STATE_DIR, exist_ok=True)
        today = mod.pacific_today()
        with open(mod.STATE_PATH, "w") as f:
            json.dump({"version": 1, "days": {today: {
                "families": {"gemini-flash": {"requests": 1,
                                              "input_tokens": 2000000}},
                "decisions": []}}}, f)
        p = self.run_router("capabilities", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        manifest = json.loads(p.stdout)
        row = next(m for m in manifest["models"]
                   if m["id"] == "models/gemini-flash-latest")
        self.assertFalse(row["available"])
        self.assertIn("daily_token_quota_exhausted",
                      row["unavailable_reasons"])

    def test_queue_batch_creates_jobs_per_payload_and_model(self):
        payload_dir = os.path.join(self.tmp, "payloads")
        os.makedirs(payload_dir, exist_ok=True)
        for name in ("1.md", "2.md"):
            with open(os.path.join(payload_dir, name), "w") as f:
                f.write("review " + name)
        p = self.run_router(
            "queue", "batch", "--payload-dir", payload_dir,
            "--pattern", "*.md",
            "--model", "models/gemini-flash-lite-latest",
            "--model", "models/gemini-3.5-flash",
            "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["count"], 4)
        self.assertEqual(out["payloads"], 2)
        self.assertEqual(len({j["id"] for j in out["jobs"]}), 4)
        self.assertEqual({j["payload"] for j in out["jobs"]}, {"1.md", "2.md"})
        self.assertEqual({j["model"] for j in out["jobs"]},
                         {"models/gemini-flash-lite-latest",
                          "models/gemini-3.5-flash"})

    def test_queue_claim_respects_model_capacity(self):
        with open(self.registry) as f:
            reg = json.load(f)
        for m in reg["gemini"]["models"]:
            if m.get("name") == "models/gemini-flash-lite-latest":
                m["max_concurrency"] = 1
        with open(self.registry, "w") as f:
            json.dump(reg, f, indent=2)
        for prompt in ("one", "two"):
            p = self.run_router("queue", "submit", "--model",
                                "models/gemini-flash-lite-latest",
                                "--prompt", prompt, "--no-start", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        first = mod._queue_claim()
        self.assertIsNotNone(first)
        second = mod._queue_claim()
        self.assertIsNone(second,
                          "a second job for a single-slot model must wait")

    def test_llamaswap_server_capacity_override(self):
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"llamaswap": {"servers": [
                {"id": "s1", "base_url": "http://127.0.0.1:9",
                 "max_concurrency": 2}]}}, f)
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        reg = {"llamaswap": {"models": [
            {"id": "llamaswap:s1:a", "name": "llamaswap:s1:a",
             "server": "s1", "max_concurrency": 1}]}}
        key, cap = mod._capacity_key(reg, "llamaswap:s1:a")
        self.assertEqual(key, "llamaswap:s1")
        self.assertEqual(cap, 2,
                         "a server config override must raise its slot count")

    def test_capacity_key_shares_server_slots(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        reg = {"llamaswap": {"models": [
            {"id": "llamaswap:s1:a", "name": "llamaswap:s1:a",
             "server": "s1", "max_concurrency": 1},
            {"id": "llamaswap:s1:b", "name": "llamaswap:s1:b",
             "server": "s1", "max_concurrency": 1},
        ]}}
        key_a, cap_a = mod._capacity_key(reg, "llamaswap:s1:a")
        key_b, cap_b = mod._capacity_key(reg, "llamaswap:s1:b")
        self.assertEqual(key_a, key_b,
                         "models on one llama-swap server share one slot")
        self.assertEqual((cap_a, cap_b), (1, 1))

    def test_queue_autoswitch_rerank_on_model_error(self):
        """A retryable model error re-dispatches the payload to a new model
        immediately (no backoff wait), records the switch and keeps the job."""
        with StubServer(mode="fail_once") as server:
            self.set_api_base(server.port)
            p = self.run_router("queue", "submit", "--model",
                                "models/gemini-flash-lite-latest",
                                "--prompt", "autoswitch test",
                                "--dispatch-task", "autoswitch test",
                                "--fallback-models", "models/gemini-flash-latest",
                                "--no-start", "--retry-backoff", "30",
                                "--max-attempts", "2", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            job_id = json.loads(p.stdout)["id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2", timeout=240)
            self.assertEqual(run.returncode, 0, run.stderr)
            got = self.run_router("queue", "get", "--id", job_id, "--json")
            payload = json.loads(got.stdout)
            self.assertEqual(payload["status"], "succeeded", payload.get("error"))
            self.assertNotEqual(payload["model"],
                                "models/gemini-flash-lite-latest")
            self.assertEqual(payload.get("autoswitches"), 1)
            messages = [e.get("message", "") for e in payload.get("events", [])]
            self.assertTrue(any("autoswitch" in m for m in messages), messages)
            self.assertIn("models/gemini-flash-lite-latest",
                          payload.get("tried_models") or [])

    def test_autoswitch_respects_privacy_domain(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        job = {"sensitive": False, "privacy": "this-device",
               "model": "models/gemini-flash-lite-latest",
               "model_chain": [], "dispatch_task": "private work"}
        choice = mod._autoswitch_choose(job, ["models/gemini-flash-lite-latest"])
        if choice:
            self.assertNotEqual(choice[1], "gemini")
        sensitive_job = dict(job, sensitive=True)
        self.assertEqual(mod._autoswitch_privacy(sensitive_job), "this-device")
        self.assertTrue(mod.autoswitch_enabled(job))
        self.assertFalse(mod.autoswitch_enabled({"autoswitch": False}))
        self.assertFalse(mod.autoswitch_enabled({}, {"COWCAT_AI_AUTOSWITCH": "0"}))

    def test_dispatch_exclude_skips_model(self):
        first = self.run_router("dispatch", "--task", "write code",
                                "--complexity", "high", "--json")
        self.assertEqual(first.returncode, 0, first.stderr)
        primary = json.loads(first.stdout)["primary"]["model"]
        again = self.run_router("dispatch", "--task", "write code",
                                "--complexity", "high", "--exclude", primary,
                                "--json")
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertNotEqual(json.loads(again.stdout)["primary"]["model"], primary)

    def test_queue_submit_run_two_workers(self):
        with StubServer() as server:
            self.set_api_base(server.port)
            ids = []
            for prompt in ("one", "two"):
                p = self.run_router("queue", "submit", "--model",
                                    "models/gemini-flash-lite-latest",
                                    "--prompt", prompt, "--no-start", "--json")
                self.assertEqual(p.returncode, 0, p.stderr)
                ids.append(json.loads(p.stdout)["id"])
            run = self.run_router("queue", "run", "--workers", "2",
                                  "--idle-timeout", "0.2", timeout=60)
            self.assertEqual(run.returncode, 0, run.stderr)
            for job_id in ids:
                got = self.run_router("queue", "get", "--id", job_id, "--json")
                payload = json.loads(got.stdout)
                self.assertEqual(payload["status"], "succeeded", payload.get("error"))
            self.assertEqual(server.count, 2)

    def test_queue_idempotency_dedupe(self):
        first = self.run_router("queue", "submit", "--model",
                                "models/gemini-flash-lite-latest",
                                "--prompt", "same", "--no-start", "--json",
                                "--idempotency-key", "QK")
        second = self.run_router("queue", "submit", "--model",
                                 "models/gemini-flash-lite-latest",
                                 "--prompt", "same", "--no-start", "--json",
                                 "--idempotency-key", "QK")
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(json.loads(first.stdout)["id"],
                         json.loads(second.stdout)["id"])
        self.assertTrue(json.loads(second.stdout)["deduplicated"])

    def test_queue_cancel_and_retry(self):
        submitted = self.run_router("queue", "submit", "--model",
                                    "models/gemini-flash-lite-latest",
                                    "--prompt", "cancel me", "--no-start", "--json")
        job_id = json.loads(submitted.stdout)["id"]
        cancel = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(cancel.returncode, 0, cancel.stderr)
        got = self.run_router("queue", "get", "--id", job_id, "--json")
        self.assertEqual(json.loads(got.stdout)["status"], "cancelled")
        retry = self.run_router("queue", "retry", "--id", job_id, "--no-start")
        self.assertEqual(retry.returncode, 0, retry.stderr)
        got = self.run_router("queue", "get", "--id", job_id, "--json")
        self.assertEqual(json.loads(got.stdout)["status"], "queued")

    def test_queue_rejects_unknown_model(self):
        p = self.run_router("queue", "submit", "--model", "unknown-model",
                            "--prompt", "x", "--no-start")
        self.assertEqual(p.returncode, 6, p.stderr)



    def test_log_session_usage_estimate(self):
        import sqlite3
        projects = os.path.join(self.tmp, "lmstudio-projects")
        project = os.path.join(projects, "proj-1")
        os.makedirs(os.path.join(project, ".internal"))
        with open(os.path.join(project, "project.json"), "w") as f:
            json.dump({"name": "TestProject"}, f)
        db = os.path.join(project, ".internal", "ng-sessions.sqlite")
        conn = sqlite3.connect(db)
        conn.execute("create table sessions (session_id text primary key, session_name text, committed_head_entry_id text, session_json text, updated_timestamp integer)")
        conn.execute("create table chat_entries (id text primary key, previous_id text, entry_json text)")
        user = {"message": {"role": "user", "parts": [{"type": "text", "text": "u" * 400}]}}
        assistant = {"message": {"role": "assistant", "parts": [{"type": "text", "text": "a" * 800}]}}
        conn.execute("insert into chat_entries values (?,?,?)", ("e1", None, json.dumps(user)))
        conn.execute("insert into chat_entries values (?,?,?)", ("e2", "e1", json.dumps(assistant)))
        conn.execute("insert into sessions values (?,?,?,?,?)", ("abcd1234", "Commodore", "e2", "{}", 1))
        conn.commit(); conn.close()
        p = self.run_router("log", "--session", "TestProject/abcd1234",
                            "--model", "cloud:test", "--json",
                            env={"BIONIC_PROJECTS_DIR": projects})
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["tokens_in"], 100)
        self.assertEqual(payload["tokens_out"], 200)
        self.assertTrue(payload["session"]["estimated"])


    def test_feedback_task_class_scoping(self):
        model = "models/gemini-flash-lite-latest"
        p = self.run_router("feedback", "--model", model,
                            "--success", "false", "--quality", "2",
                            "--task-class", "code")
        self.assertEqual(p.returncode, 0, p.stderr)
        p = self.run_router("quality", "--json")
        payload = json.loads(p.stdout)
        row = payload["gemini-flash-lite-latest"]
        self.assertIn("code", row["by_task_class"])
        self.assertEqual(row["by_task_class"]["code"]["avg_quality"], 2.0)


    def test_interact_gemini_events_and_inbox(self):
        with StubServer() as server:
            self.set_api_base(server.port)
            p = self.run_router("interact", "--task", "async gemini task",
                                "--model", "models/gemini-flash-lite-latest",
                                "--no-start", "--workspace", "AsyncWS")
            self.assertEqual(p.returncode, 0, p.stderr)
            payload = json.loads(p.stdout)
            job_id = payload["interaction_id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2", timeout=60)
            self.assertEqual(run.returncode, 0, run.stderr)
            updates = self.run_router("queue", "updates", "--id", job_id, "--json",
                                      env={"MODEL_ROUTER_WORKSPACE": "AsyncWS"})
            events = json.loads(updates.stdout)["events"]
            self.assertGreaterEqual(len(events), 2)
            inbox = self.run_router("queue", "inbox", "--workspace", "AsyncWS",
                                    "--json")
            rows = json.loads(inbox.stdout)["notifications"]
            self.assertTrue(any(r["job_id"] == job_id and r["state"] == "succeeded"
                                for r in rows))

    def test_interact_lmstudio_openai_adapter(self):
        with StubServer(mode="openai") as server:
            p = self.run_router(
                "interact", "--task", "async cloud task",
                "--model", "cloud:test/fixture-model",
                "--no-start", "--workspace", "AsyncCloud",
                env={"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port})
            self.assertEqual(p.returncode, 0, p.stderr)
            job_id = json.loads(p.stdout)["interaction_id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2", timeout=60,
                                  env={"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port})
            self.assertEqual(run.returncode, 0, run.stderr)
            got = self.run_router("queue", "get", "--id", job_id, "--json",
                                  env={"MODEL_ROUTER_WORKSPACE": "AsyncCloud"})
            payload = json.loads(got.stdout)
            self.assertEqual(payload["status"], "succeeded", payload.get("error"))
            self.assertEqual(payload["result"]["reply"], "openai-ok")
            self.assertEqual(payload["provider"], "lmstudio-cloud")

    def test_openai_call_returns_reasoning_content(self):
        with StubServer(mode="openai_reasoning") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router("openai-call", "--model",
                                "cloud:test/fixture-model",
                                "--prompt", "hi", "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            payload = json.loads(p.stdout)
            self.assertEqual(payload["reply"], "openai-ok")
            self.assertEqual(payload["reasoning"], "step one\nstep two")

    def test_openai_truncated_reasoning_recovers_when_uncapped(self):
        """A reasoning model that truncates before emitting content is retried
        with a wider budget when the caller did not request a cap."""
        with StubServer(mode="openai_truncated_then_ok") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router("openai-call", "--model",
                                "cloud:test/fixture-model",
                                "--prompt", "hi", "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            payload = json.loads(p.stdout)
            self.assertEqual(payload["reply"], "retried-ok")
            self.assertEqual(server.max_tokens_seen, [None, 512])

    def test_openai_truncated_reasoning_respects_explicit_cap(self):
        """An explicit --max-output-tokens budget must never be doubled."""
        with StubServer(mode="openai_truncated_then_ok") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router("openai-call", "--model",
                                "cloud:test/fixture-model",
                                "--prompt", "hi", "--max-output-tokens", "40",
                                "--json", env=env)
            self.assertEqual(p.returncode, 1, p.stderr)
            self.assertEqual(json.loads(p.stderr)["error"], "truncated")
            self.assertEqual(server.max_tokens_seen, [40])

    def test_openai_truncated_reasoning_respects_mobile_default_cap(self):
        """The mobile hosted default cap is a budget too; do not widen it."""
        with StubServer(mode="openai_truncated_then_ok") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router("openai-call", "--model",
                                "cloud:test/fixture-model",
                                "--prompt", "hi", "--mobile", "--json",
                                env=env)
            self.assertEqual(p.returncode, 1, p.stderr)
            self.assertEqual(json.loads(p.stderr)["error"], "truncated")
            self.assertEqual(server.max_tokens_seen, [700])

    def test_openai_empty_content_fails_retryably(self):
        """Zero-length content must not be reported as a successful call."""
        with StubServer(mode="openai_empty") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router("openai-call", "--model",
                                "cloud:test/fixture-model",
                                "--prompt", "hi", "--json", env=env)
            self.assertEqual(p.returncode, 1, p.stderr)
            self.assertEqual(json.loads(p.stderr)["error"], "empty_reply")

    def test_openai_truncated_content_is_flagged(self):
        """A non-empty answer cut off at the token limit is still usable, but
        it must be labelled so the caller never treats half an answer as whole."""
        with StubServer(mode="openai_length_content") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router("openai-call", "--model",
                                "cloud:test/fixture-model",
                                "--prompt", "hi", "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            payload = json.loads(p.stdout)
            self.assertEqual(payload["reply"], "partial answer")
            self.assertTrue(payload.get("truncated"), payload)
            self.assertTrue(any("truncat" in w.lower()
                                for w in payload.get("warnings") or []), payload)

    def test_gemini_max_tokens_is_flagged(self):
        with StubServer(mode="gemini_max_tokens") as server:
            self.set_api_base(server.port)
            p = self.run_router("call", "--model",
                                "models/gemini-flash-lite-latest",
                                "--prompt", "hi", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            payload = json.loads(p.stdout)
            self.assertEqual(payload["reply"], "partial answer")
            self.assertTrue(payload.get("truncated"), payload)
            self.assertTrue(any("truncat" in w.lower()
                                for w in payload.get("warnings") or []), payload)

    def test_queue_empty_reply_is_failed_not_succeeded(self):
        """The queue must surface a silent provider as a failure so the issuing
        model is never told an empty answer succeeded."""
        with StubServer(mode="openai_empty") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router(
                "interact", "--task", "async cloud task",
                "--model", "cloud:test/fixture-model",
                "--max-attempts", "1", "--no-start",
                "--workspace", "AsyncEmpty", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            payload = json.loads(p.stdout)
            self.assertEqual(payload["status"], payload["state"])
            job_id = payload["interaction_id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2", timeout=120, env=env)
            self.assertEqual(run.returncode, 0, run.stderr)
            got = json.loads(self.run_router(
                "queue", "get", "--id", job_id, "--json",
                env={"MODEL_ROUTER_WORKSPACE": "AsyncEmpty"}).stdout)
            self.assertEqual(got["status"], "failed", got)
            self.assertIn("empty_reply", got["error"])

    def test_interact_accepts_json_flag(self):
        """RouterClient.interact always passes --json, so the parser must accept
        it. Without this the Swift API failed with 'unrecognized arguments'."""
        p = self.run_router("interact", "--task", "contract check",
                            "--no-start", "--json", "--workspace", "ContractWS")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertTrue(json.loads(p.stdout)["interaction_id"])

    def test_queue_records_fitness_automatically(self):
        """The queue is the sensor: a finished job must write observed outcomes
        without anyone calling `feedback`."""
        with StubServer(mode="openai") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router("interact", "--task", "summarize this text",
                                "--prompt", "summarize this text",
                                "--model", "cloud:test/fixture-model",
                                "--max-attempts", "1", "--no-start",
                                "--workspace", "FitWS", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.run_router("queue", "run", "--workers", "1", "--idle-timeout", "0.2",
                            timeout=90, env=env)
            path = os.path.join(self.tmp, "state", "fitness.json")
            self.assertTrue(os.path.exists(path), "queue wrote no fitness record")
            with open(path) as f:
                data = json.load(f)
            entry = data["models"]["cloud:test/fixture-model"]
            agg = entry["classes"]["summarization"]
            self.assertEqual(agg["n"], 1, entry)
            self.assertEqual(agg["ok"], 1, entry)
            self.assertFalse(entry["events"][-1]["empty"])
            self.assertIsNotNone(entry["events"][-1]["latency_s"])

    def test_failed_job_records_failure(self):
        """A rejected provider must count against the model, not be forgotten."""
        with StubServer(mode="openai_empty") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port}
            p = self.run_router("interact", "--task", "write a Swift function",
                                "--model", "cloud:test/fixture-model",
                                "--max-attempts", "1", "--no-start",
                                "--workspace", "FitFail", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.run_router("queue", "run", "--workers", "1", "--idle-timeout", "0.2",
                            timeout=90, env=env)
            with open(os.path.join(self.tmp, "state", "fitness.json")) as f:
                data = json.load(f)
            agg = data["models"]["cloud:test/fixture-model"]["classes"]["code"]
            self.assertEqual(agg["n"], 1, agg)
            self.assertEqual(agg["ok"], 0, agg)

    def test_dispatch_exposes_observed_fitness_and_load(self):
        """Every candidate must carry what the dispatcher has observed about it
        and how queued it is — selection has to be explainable."""
        d = json.loads(self.run_router(
            "dispatch", "--task", "summarize this document",
            "--policy", "balanced", "--json").stdout)
        cands = [d["primary"]] + d.get("fallbacks", [])
        self.assertTrue(cands)
        for cand in cands:
            self.assertIn("observed", cand)
            self.assertIn("queue_load", cand)
            for key in ("n", "success", "empty_rate", "truncation_rate"):
                self.assertIn(key, cand["observed"])

    def test_policy_profile_and_capability_filter(self):
        p = self.run_router("dispatch", "--task",
                            "write a Swift function and tests",
                            "--policy", "best_quality", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["policy"], "best_quality")
        self.assertEqual(payload["profile"]["task_class"], "code")
        self.assertIn("primary", payload)
        tools = self.run_router("dispatch", "--task", "use a tool to fetch data",
                                "--needs", "tools", "--policy", "best_quality",
                                "--json")
        self.assertEqual(tools.returncode, 0, tools.stderr)
        payload = json.loads(tools.stdout)
        self.assertTrue(payload["primary"]["strengths"])  # structured capability record

    def test_circuit_breaker_excludes_failing_model(self):
        model = "models/gemini-flash-lite-latest"
        for _ in range(4):
            p = self.run_router("feedback", "--model", model,
                                "--success", "false", "--quality", "1")
            self.assertEqual(p.returncode, 0, p.stderr)
        p = self.run_router("dispatch", "--task", "summarize a document",
                            "--policy", "balanced", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        chosen = [payload["primary"]["model"]] + [f["model"] for f in payload["fallbacks"]]
        self.assertNotIn(model, chosen)
        with open(os.path.join(self.tmp, "state", "circuits.json")) as f:
            circuits = json.load(f)
        self.assertIn(model.replace("models/", ""), circuits["models"])

    def test_private_only_policy(self):
        # Private-only dispatch needs a reachable local server; stub it so the
        # test does not depend on LM Studio running on the test machine.
        with _GetServer() as lms:
            p = subprocess.run(
                [sys.executable, self.router, "dispatch", "--task",
                 "private local analysis", "--policy", "private", "--json"],
                cwd=self.tmp, capture_output=True, text=True, timeout=60,
                env=dict(os.environ,
                         COWCAT_AI_LOCAL_INVENTORY_FIXTURE="1",
                         COWCAT_AI_WAKE_LOCAL_MODELS="0",
                         LMSTUDIO_BASE_URL="http://127.0.0.1:%d/v1" % lms.port))
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["primary"]["privacy"], "local")

    def test_json_contracts(self):
        status = self.run_router("status", "--json")
        self.assertEqual(status.returncode, 0, status.stderr)
        self.assertEqual(json.loads(status.stdout)["schema"], 1)
        cost = self.run_router("cost", "--json")
        self.assertEqual(json.loads(cost.stdout)["schema"], 1)
        optimize = self.run_router("optimize", "--json")
        self.assertEqual(json.loads(optimize.stdout)["schema"], 1)
        announce = self.run_router("announce", "--event", "start",
                                   "--task", "json", "--json")
        self.assertTrue(json.loads(announce.stdout)["task_id"])

    def test_stream_reconciles_alias(self):
        with StubServer(mode="stream") as server:
            self.set_api_base(server.port)
            p = self.run_router("stream", "--model", "models/gemini-3.5-flash",
                                "--prompt", "hi")
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("Hello", p.stdout)
            with open(os.path.join(self.tmp, "state", "usage.json")) as f:
                usage = json.load(f)
            families = list(usage["days"].values())[0]["families"]
            self.assertEqual(families["gemini-flash-lite"]["requests"], 1)
            self.assertEqual(families.get("gemini-flash", {}).get("requests", 0), 0)

    def test_free_tier_warning_silent_for_own_hardware(self):
        """Own-hardware free tiers are exempt: local/LAN models are free
        because the user owns them, not because a provider caps them. The
        hosted free-tier warning fired on 95/200 recent routes (local models
        included) and drowned out real warnings."""
        # Hermetic: point LM Studio at a local /v1/models stub so the test
        # never depends on a server running on the CI machine.
        with _ModelsStub() as stub:
            p = self.run_router(
                "dispatch", "--task", "write a Swift function and tests",
                "--complexity", "high", "--json",
                env={"LMSTUDIO_BASE_URL":
                     "http://127.0.0.1:%d/v1" % stub.port})
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["primary"]["provider"], "lmstudio-local")
        self.assertNotIn(
            "high-complexity task routed to a free-tier model; verify quality",
            payload.get("warnings") or [])

    def test_free_tier_warning_still_fires_for_hosted_standard(self):
        """A hosted free-tier model below strong class on a high-complexity
        task must still warn (the suppression must be narrow)."""
        with open(self.registry) as f:
            reg = json.load(f)
        reg["lmstudio-local"]["models"] = []
        reg["gemini"]["models"] = [
            m for m in reg["gemini"]["models"]
            if m.get("capability_class") != "strong"]
        with open(self.registry, "w") as f:
            json.dump(reg, f)
        with open(os.path.join(self.tmp, "state", "local_inventory.json"),
                  "w") as f:
            json.dump({"schema": 1,
                       "generated": "2026-01-01T00:00:00+00:00",
                       "hash": "fixture", "entries": []}, f)
        p = self.run_router(
            "dispatch", "--task", "write a Swift function and tests",
            "--complexity", "high", "--json",
            env={"LMSTUDIO_BASE_URL": "http://127.0.0.1:1/v1"})
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["primary"]["provider"], "gemini")
        self.assertEqual(payload["primary"]["capability_class"], "standard")
        self.assertIn(
            "high-complexity task routed to a free-tier model; verify quality",
            payload.get("warnings") or [])

    def test_observed_very_slow_model_loses_primary(self):
        """A model whose observed p95 latency is many minutes must lose
        primary: the old capped latency term let a 20+ min p95 LAN model keep
        winning jobs that then hit worker_timeout."""
        model = "local:lmstudio-community/Qwen3-14B-MLX-4bit"
        now = datetime.now(timezone.utc).isoformat()

        def write_fitness(latency_s):
            events = [{"ts": now, "task_class": "code", "ok": True,
                       "latency_s": latency_s, "empty": False,
                       "truncated": False, "retries": 0}
                      for _ in range(5)]
            os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
            with open(os.path.join(self.tmp, "state", "fitness.json"), "w") as f:
                json.dump({"version": 1, "models": {model: {
                    "events": events,
                    "classes": {"code": {
                        "n": 5, "ok": 5, "empty": 0, "truncated": 0,
                        "retries": 0, "latencies": [latency_s] * 5}}}}}, f)

        # Hermetic: a local /v1/models stub stands in for LM Studio so the
        # test routes to local models even on a CI machine with no server.
        with _ModelsStub() as stub:
            base_env = {"LMSTUDIO_BASE_URL":
                        "http://127.0.0.1:%d/v1" % stub.port}

            def dispatch_primary():
                p = self.run_router("dispatch", "--task",
                                    "write a Swift function and tests",
                                    "--complexity", "high", "--json",
                                    env=base_env)
                self.assertEqual(p.returncode, 0, p.stderr)
                return json.loads(p.stdout)

            # Fast observed p95 (the success bonus outweighs the latency
            # term): the model keeps primary.
            write_fitness(2.0)
            self.assertEqual(dispatch_primary()["primary"]["model"], model)
            # 25-minute observed p95: it must no longer be primary.
            write_fitness(1500.0)
            self.assertNotEqual(dispatch_primary()["primary"]["model"],
                                model)


class DevicePolicyTest(unittest.TestCase):
    """Local device policy merge: the machine-local cowcat.ai policy file
    (shared with the app) adds exclusion rules on top of registry defaults,
    and no tracked file may hardcode a deployment's device names."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-policy-test-")
        self.router = os.path.join(self.tmp, "router.py")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        shutil.copy(os.path.join(ROOT, "registry.json"),
                    os.path.join(self.tmp, "registry.json"))
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)
        # The router hides local models that no connected device serves, so the
        # fixture must declare its own inventory — otherwise the answer depends
        # on which models happen to be installed on the machine running tests.
        registry = json.load(open(os.path.join(self.tmp, "registry.json")))
        entries = [{"id": m.get("id"), "api_model": m.get("api_model"),
                    "family": "lmstudio-local", "tier": "free"}
                   for m in (registry.get("lmstudio-local") or {}).get("models", [])
                   if m.get("api_model")]
        os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
        with open(os.path.join(self.tmp, "state", "local_inventory.json"), "w") as f:
            json.dump({"schema": 1,
                       "generated": datetime.now(timezone.utc).astimezone().isoformat(),
                       "hash": "fixture", "entries": entries}, f)
        self.policy = os.path.join(self.tmp, "device-policy.json")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)
        os.environ.pop("COWCAT_AI_DEVICE_POLICY", None)

    def use_policy(self, data=None, raw=None):
        os.environ["COWCAT_AI_DEVICE_POLICY"] = self.policy
        if raw is not None:
            with open(self.policy, "w") as f:
                f.write(raw)
        elif data is not None:
            with open(self.policy, "w") as f:
                json.dump(data, f)

    def run_router(self, *args, env=None):
        # Keep the fixture inventory authoritative: without this the router
        # would refresh it from whatever is installed on the host machine.
        run_env = dict(os.environ, COWCAT_AI_LOCAL_INVENTORY_FIXTURE="1",
                       COWCAT_AI_WAKE_LOCAL_MODELS="0")
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, self.router] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=30,
            env=run_env)

    def local_rows(self):
        p = self.run_router("list", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        rows = json.loads(p.stdout)
        out = []
        for r in rows:
            if r["provider"] != "lmstudio-local":
                continue
            m = r["model"]
            out.append({"model": m.get("name") or m.get("id"), "raw": m})
        return out

    def test_missing_local_policy_uses_registry_defaults(self):
        # No policy file at all: registry defaults apply, nothing crashes.
        self.assertFalse(os.path.exists(self.policy))
        self.assertTrue(self.local_rows())

    def test_identifier_exclusion_by_model_id(self):
        rows = self.local_rows()
        target = next(r for r in rows if r["model"].startswith("local:"))
        segment = target["model"].split(":")[1]
        self.use_policy({"version": 1,
                         "excluded_devices": [{"identifier": segment,
                                               "name_pattern": ""}],
                         "peers": []})
        remaining = {r["model"] for r in self.local_rows()}
        self.assertNotIn(target["model"], remaining)
        # At least one other free local model must remain selectable.
        self.assertTrue(remaining, "identifier exclusion removed every local model")

    def test_name_pattern_matches_case_insensitively(self):
        rows = self.local_rows()
        victim = next((r for r in rows if "nemotron" in r["model"].lower()), None)
        self.assertIsNotNone(victim, "registry lost its nemotron fixture model")
        self.use_policy({"version": 1,
                         "excluded_devices": [{"identifier": "",
                                               "name_pattern": "NEMOTRON"}],
                         "peers": []})
        remaining = {r["model"] for r in self.local_rows()}
        self.assertNotIn(victim["model"], remaining)

    def test_corrupt_local_policy_does_not_crash(self):
        self.use_policy(raw="{ not json")
        for args in (("list", "--json"), ("capabilities",),
                     ("dispatch", "--task", "code")):
            p = self.run_router(*args)
            self.assertEqual(p.returncode, 0,
                             "%s crashed on corrupt policy: %s" % (args, p.stderr))

    def test_no_device_names_in_tracked_files(self):
        listing = subprocess.run(["git", "-C", ROOT, "ls-files"],
                                 capture_output=True, text=True, timeout=30)
        self.assertEqual(listing.returncode, 0, listing.stderr)
        offenders = []
        for rel in listing.stdout.splitlines():
            if rel in ("tests/test_router_core.py",
                       "tests/test_router_providers.py"):
                continue  # these modules name the forbidden strings themselves
            path = os.path.join(ROOT, rel)
            try:
                with open(path, encoding="utf-8", errors="ignore") as f:
                    low = f.read().lower()
            except OSError:
                continue
            if "testdevicea" in low or "testdeviceb" in low:
                offenders.append(rel)
        self.assertEqual(offenders, [],
                         "tracked files still hardcode device names: %s" % offenders)


class RegistrySyncTest(unittest.TestCase):
    """Live-catalog reconciliation: eligibility filters, family heuristics,
    deterministic merge, and probe-driven retirement. No network access."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-sync-test-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        self.registry = os.path.join(self.tmp, "registry.json")
        with open(self.registry, "w") as f:
            json.dump({"updated": "2026-01-01",
                       "gemini": {"models": [
                           {"name": "models/keep-flash", "tier": "free",
                            "family": "gemini-flash"},
                           {"name": "models/old-flash", "tier": "free",
                            "family": "gemini-flash"},
                           {"name": "models/gone-lite", "tier": "free",
                            "family": "gemini-flash-lite"}],
                           "note": "fixture"}},
                      f)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)
        spec = importlib.util.spec_from_file_location(
            "router_sync_under_test", self.router)
        self.mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.mod)

    @staticmethod
    def live(name, methods=("generateContent",), ctx=1048576):
        return {"name": name, "inputTokenLimit": ctx,
                "outputTokenLimit": 65536,
                "supportedGenerationMethods": list(methods)}

    def read_registry(self):
        with open(self.registry) as f:
            return json.load(f)

    def test_eligibility_filters_non_chat_models(self):
        ok = self.mod._registry_eligible
        self.assertTrue(ok("models/gemini-3.5-flash"))
        self.assertTrue(ok("models/gemma-4-26b-a4b-it"))
        for bad in ("models/gemini-3.8-flash-tts", "models/gemini-4-live",
                    "models/nano-banana-pro-preview", "models/lyria-4",
                    "models/gemini-omni-flash-preview"):
            self.assertFalse(ok(bad), bad)

    def test_generate_url_accepts_both_prefixes(self):
        url = self.mod._generate_content_url
        self.assertEqual(url("models/gemini-3.5-flash"),
                         self.mod.API_BASE + "/gemini-3.5-flash:generateContent")
        self.assertEqual(url("gemini-3.5-flash"),
                         self.mod.API_BASE + "/gemini-3.5-flash:generateContent")

    def test_family_heuristics(self):
        guess = self.mod._guess_family
        self.assertEqual(guess("models/gemini-3.5-flash-lite"), "gemini-flash-lite")
        self.assertEqual(guess("models/gemini-3.5-flash"), "gemini-flash")
        self.assertEqual(guess("models/gemini-3.1-pro-preview"), "gemini-pro")
        self.assertEqual(guess("models/gemma-4-31b-it"), "gemma4-api")

    def test_merge_adds_removes_and_retires(self):
        live = [self.live("models/keep-flash"),
                self.live("models/new-flash"),
                self.live("models/x-tts")]  # never eligible
        result = self.mod._merge_registry(live, {}, None, None)
        self.assertIn("models/new-flash", result["added"])
        self.assertNotIn("models/x-tts", result["added"])
        self.assertIn("models/old-flash", result["removed"])
        self.assertIn("models/gone-lite", result["removed"])
        # Discoveries are served through the merged view (registry + overlay),
        # not written into the signed registry.
        reg = self.mod.load_registry_strict()
        names = [m["name"] for m in reg["gemini"]["models"]]
        self.assertIn("models/new-flash", names)
        self.assertIn("models/keep-flash", names)
        self.assertNotIn("models/old-flash", names)
        retired = [r["name"] for r in reg["gemini"]["retired"]]
        self.assertIn("models/old-flash", retired)
        new = next(m for m in reg["gemini"]["models"]
                   if m["name"] == "models/new-flash")
        self.assertEqual(new["family"], "gemini-flash")
        self.assertEqual(new["tier"], "free")
        self.assertEqual(new["context"], 1048576)
        # The signed registry itself stays byte-unchanged (static policy).
        signed = self.read_registry()
        self.assertEqual([m["name"] for m in signed["gemini"]["models"]],
                         ["models/keep-flash", "models/old-flash",
                          "models/gone-lite"])
        self.assertEqual(signed["updated"], "2026-01-01")
        self.assertEqual(self.mod.load_discovery_overlay()["updated"],
                         self.mod.pacific_today())

    def test_merge_honors_probe_not_found_and_quota(self):
        live = [self.live("models/keep-flash"),
                self.live("models/gemini-9.9-pro-test")]
        probes = {"models/keep-flash": {"status": 404, "kind": "not_found"},
                  "models/gemini-9.9-pro-test": {"status": 429, "kind": "quota"}}
        result = self.mod._merge_registry(live, probes, None, None)
        self.assertIn("models/keep-flash", result["removed"])
        self.assertIn("models/gemini-9.9-pro-test", result["added"])
        reg = self.mod.load_registry_strict()
        new = next(m for m in reg["gemini"]["models"]
                   if m["name"] == "models/gemini-9.9-pro-test")
        self.assertEqual(new["tier"], "gated")
        self.assertEqual(new["capability_class"], "strong")

    def test_merge_dry_run_writes_nothing(self):
        live = [self.live("models/new-flash")]
        result = self.mod._merge_registry(live, {}, None, None, dry_run=True)
        self.assertIn("models/new-flash", result["added"])
        self.assertTrue(result["dry_run"])
        reg = self.read_registry()
        self.assertEqual([m["name"] for m in reg["gemini"]["models"]],
                         ["models/keep-flash", "models/old-flash",
                          "models/gone-lite"])
        self.assertEqual(reg["updated"], "2026-01-01")

    def test_assist_model_selection(self):
        reg = {"gemini": {"models": [
            {"name": "models/gemini-3.5-flash", "tier": "free"},
            {"name": "models/gemini-3.6-flash", "tier": "free"},
            {"name": "models/gemini-3.5-flash-lite", "tier": "free"},
            {"name": "models/gemini-3.1-pro-preview", "tier": "gated"}]}}
        probes = {"models/gemini-3.6-flash": {"status": 429, "kind": "quota"}}
        self.assertEqual(self.mod._pick_assist_model(reg, probes, "auto"),
                         "models/gemini-3.5-flash")
        self.assertEqual(self.mod._pick_assist_model(reg, {}, "gemini-3.6-flash"),
                         "models/gemini-3.6-flash")
        # Newly discovered working flash models are valid candidates even when
        # the current registry has none usable (busy/gated).
        extra = [{"name": "models/gemini-3.6-flash"}]
        ok_probes = {"models/gemini-3.6-flash": {"status": 200, "kind": "ok"}}
        self.assertEqual(
            self.mod._pick_assist_model(reg, ok_probes, "auto", extra),
            "models/gemini-3.6-flash")


class TokenBudgetTest(unittest.TestCase):
    """Gemini free tier also caps *input tokens per day* (1M for flash); the
    dispatcher must refuse before calling and must route around exhausted
    families instead of surfacing provider 429s to the user."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-budget-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        shutil.copy(os.path.join(ROOT, "registry.json"),
                    os.path.join(self.tmp, "registry.json"))
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)
        seed_local_inventory(self.tmp)
        spec = importlib.util.spec_from_file_location(
            "router_budget_under_test", self.router)
        self.mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.mod)

    def exhaust(self, family="gemini-flash", tokens=1_000_000):
        os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
        today = self.mod.pacific_today()
        state = {"version": 1, "days": {today: {"families": {
            family: {"requests": 4, "input_tokens": tokens,
                     "output_tokens": 64, "call_times": [],
                     "token_times": []}}}}}
        with open(os.path.join(self.tmp, "state", "usage.json"), "w") as f:
            json.dump(state, f)

    def test_check_quota_refuses_daily_token_budget(self):
        state = {"version": 1, "days": {self.mod.pacific_today(): {
            "families": {"gemini-flash": {"requests": 4,
                                           "input_tokens": 999_999,
                                           "call_times": [],
                                           "token_times": []}}}}}
        ok, reason, _ = self.mod.check_quota(
            state, "gemini-flash",
            {"rpd": 20, "tpd_input": 1_000_000}, input_tokens=5_000)
        self.assertFalse(ok)
        self.assertIn("Tokens exhausted until", reason)

    def test_call_refuses_before_network(self):
        self.exhaust()
        p = subprocess.run(
            [sys.executable, self.router, "call", "--model",
             "models/gemini-flash-latest", "--prompt", "hi"],
            cwd=self.tmp, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("Tokens exhausted until", p.stderr)
        self.assertLess(len(p.stderr), 220, "warning must stay short for the UI")

    def test_dispatch_skips_exhausted_family(self):
        self.exhaust()
        with _GetServer() as lms:  # local models must look reachable
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % lms.port,
                   "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": "1",
                   "COWCAT_AI_WAKE_LOCAL_MODELS": "0"}
            p = subprocess.run(
                [sys.executable, self.router, "dispatch", "--task",
                 "summarize this paragraph", "--complexity", "low", "--json"],
                cwd=self.tmp, capture_output=True, text=True, timeout=60,
                env=dict(os.environ, **env))
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        rejected = payload.get("rejected") or {}
        self.assertTrue(any("daily budget exhausted" in str(v)
                            for v in rejected.values()))
        self.assertNotEqual(payload["primary"]["provider"], "gemini",
                            "exhausted Gemini family must not be primary")


class PaidToggleTest(unittest.TestCase):
    """Shared paid toggle: default off, one setting for every instance, and
    the escalation ladder free → free-complex → paid → paid-complex."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-paid-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        self.registry = os.path.join(self.tmp, "registry.json")
        self.config = os.path.join(self.tmp, "config.json")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        shutil.copy(os.path.join(ROOT, "registry.json"), self.registry)
        with open(self.config, "w") as f:
            json.dump({"api_key": "dummy"}, f)  # no paid_enabled -> default off
        seed_local_inventory(self.tmp)

    def run_router(self, *args, env=None):
        full_env = dict(os.environ)
        full_env.setdefault("COWCAT_AI_LOCAL_INVENTORY_FIXTURE", "1")
        full_env.setdefault("COWCAT_AI_WAKE_LOCAL_MODELS", "0")
        if env:
            full_env.update(env)
        return subprocess.run([sys.executable, self.router] + list(args),
                              cwd=self.tmp, capture_output=True, text=True,
                              timeout=60, env=full_env)

    def test_default_is_off(self):
        p = self.run_router("paid", "status", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertFalse(payload["paid_enabled"])
        self.assertEqual(payload["ladder"],
                         ["free", "free-complex", "paid", "paid-complex"])

    def test_toggle_is_shared_across_processes_and_0600(self):
        p = self.run_router("paid", "enable", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        # A separate invocation (another app instance) sees the change at once.
        q = self.run_router("paid", "status", "--json")
        self.assertTrue(json.loads(q.stdout)["paid_enabled"])
        mode = os.stat(self.config).st_mode & 0o777
        self.assertEqual(mode, 0o600)
        r = self.run_router("paid", "disable", "--json")
        self.assertFalse(json.loads(r.stdout)["paid_enabled"])

    def test_dispatch_excludes_primary_model(self):
        with _GetServer() as lms:
            p = self.run_router(
                "dispatch", "--task", "summarize this paragraph",
                "--complexity", "low", "--json",
                env={"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % lms.port,
                     "MODEL_ROUTER_PRIMARY_MODEL": "models/gemini-3.1-flash-lite"})
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertNotEqual(payload["primary"]["model"],
                            "models/gemini-3.1-flash-lite",
                            "the conversation model must not receive subtasks")
        rejected = payload.get("rejected") or {}
        self.assertTrue(any("primary conversation model" in str(v)
                            for v in rejected.values()))

    def test_dispatch_excludes_paid_when_off(self):
        p = self.run_router("dispatch", "--task", "write a http server",
                            "--complexity", "low", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        primary = payload["primary"]
        self.assertEqual(primary["tier"], "free")
        rejected = payload.get("rejected") or {}
        self.assertTrue(any("paid disabled" in str(v) for v in rejected.values()),
                        "paid models should be rejected with a paid-disabled reason")

    def test_dispatch_prefers_local_models_first(self):
        with _GetServer() as lms:
            p = self.run_router("dispatch", "--task",
                                "summarize this paragraph",
                                "--complexity", "low", "--json",
                                env={"LMSTUDIO_BASE_URL":
                                     "http://127.0.0.1:%d/v1" % lms.port})
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["primary"]["provider"], "lmstudio-local",
                         "locally available LM models must be preferred first")

    def test_dispatch_excludes_offline_lmstudio(self):
        p = self.run_router("dispatch", "--task", "summarize this paragraph",
                            "--complexity", "low", "--json",
                            env={"LMSTUDIO_BASE_URL": "http://127.0.0.1:1/v1"})
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertNotEqual(payload["primary"]["provider"], "lmstudio-local")
        rejected = payload.get("rejected") or {}
        self.assertTrue(any("offline" in str(v) for v in rejected.values()))

    def test_dispatch_prefers_free_over_paid_when_on(self):
        self.run_router("paid", "enable", "--json")
        p = self.run_router("dispatch", "--task", "write a http server",
                            "--complexity", "low", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["primary"]["tier"], "free",
                         "free models must outrank paid ones (ladder order)")


if __name__ == "__main__":
    unittest.main()
