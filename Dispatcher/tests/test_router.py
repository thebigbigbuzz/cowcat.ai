"""Regression tests for the model-router P0 hardening.

Run: python3 -m unittest discover -s tests -v
"""

import http.server
import importlib.util
import io
import datetime
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
try:
    from _support import clean_env
except ImportError:  # package-style import
    from ._support import clean_env


from datetime import datetime, timedelta, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class StubServer:
    def __init__(self, mode="call"):
        self.mode = mode
        self.count = 0
        self.last_body = b""
        self.max_tokens_seen = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                outer.count += 1
                raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                outer.last_body = raw
                try:
                    outer.max_tokens_seen.append(
                        json.loads(raw).get("max_tokens"))
                except ValueError:
                    outer.max_tokens_seen.append(None)
                if outer.mode in ("fail_once", "openai_fail_once") \
                        and outer.count == 1:
                    body = b'{"error":{"message":"temporary failure"}}'
                    self.send_response(500)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if outer.mode in ("openai", "openai_fail_once"):
                    body = json.dumps({
                        "model": "stub-openai",
                        "choices": [{"message": {"role": "assistant",
                                                 "content": "openai-ok"},
                                     "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 11, "completion_tokens": 3},
                    }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if outer.mode == "openai_reasoning":
                    body = json.dumps({
                        "model": "stub-openai",
                        "choices": [{"message": {
                            "role": "assistant",
                            "content": "openai-ok",
                            "reasoning_content": "step one\nstep two"},
                            "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 11, "completion_tokens": 3},
                    }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if outer.mode == "openai_empty":
                    body = json.dumps({
                        "model": "stub-openai",
                        "choices": [{"message": {"role": "assistant",
                                                 "content": ""},
                                     "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 11, "completion_tokens": 0},
                    }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if outer.mode == "openai_truncated_then_ok":
                    truncated = outer.count == 1
                    body = json.dumps({
                        "model": "stub-openai",
                        "choices": [{"message": {"role": "assistant",
                                                 "content": ""},
                                     "finish_reason": ("length" if truncated
                                                       else "stop")}],
                        "usage": {"prompt_tokens": 11, "completion_tokens": 40},
                    }).encode()
                    if not truncated:
                        body = json.dumps({
                            "model": "stub-openai",
                            "choices": [{"message": {"role": "assistant",
                                                     "content": "retried-ok"},
                                         "finish_reason": "stop"}],
                            "usage": {"prompt_tokens": 11, "completion_tokens": 3},
                        }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if outer.mode == "openai_length_content":
                    body = json.dumps({
                        "model": "stub-openai",
                        "choices": [{"message": {"role": "assistant",
                                                 "content": "partial answer"},
                                     "finish_reason": "length"}],
                        "usage": {"prompt_tokens": 11, "completion_tokens": 40},
                    }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if outer.mode == "gemini_max_tokens":
                    body = json.dumps({
                        "candidates": [{"content": {"parts": [
                            {"text": "partial answer"}]},
                            "finishReason": "MAX_TOKENS"}],
                        "usageMetadata": {"promptTokenCount": 10,
                                          "candidatesTokenCount": 40},
                        "modelVersion": "gemini-3.5-flash-lite",
                    }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if outer.mode == "stream":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    for obj in [
                        {"candidates": [{"content": {"parts": [{"text": "Hello "}]}}]},
                        {"candidates": [{"content": {"parts": [{"text": "world"}]},
                                          "finishReason": "STOP"}],
                         "usageMetadata": {"promptTokenCount": 12,
                                           "candidatesTokenCount": 2},
                         "modelVersion": "gemini-3.5-flash-lite"},
                    ]:
                        self.wfile.write(("data: " + json.dumps(obj) + "\n\n").encode())
                        self.wfile.flush()
                    return
                time.sleep(0.6)
                body = json.dumps({
                    "candidates": [{"content": {"parts": [{"text": "stub-reply"}]},
                                     "finishReason": "STOP"}],
                    "usageMetadata": {"promptTokenCount": 10,
                                      "candidatesTokenCount": 2},
                    "modelVersion": "gemini-3.5-flash-lite",
                }).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        self.httpd = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *args):
        self.httpd.shutdown()
        self.httpd.server_close()


def seed_local_inventory(tmp):
    """Declare the test machine's local model inventory explicitly.

    Dispatch trusts a verified-empty `lms ls` snapshot (no chat model loaded),
    so a test that expects local models to be routable must declare them
    instead of depending on what happens to be installed on this Mac.
    Pair with COWCAT_AI_LOCAL_INVENTORY_FIXTURE=1 so dispatch's automatic sync
    does not overwrite the fixture."""
    try:
        with open(os.path.join(tmp, "registry.json")) as f:
            registry = json.load(f)
    except (OSError, ValueError):
        return
    entries = [{"id": m.get("id"), "api_model": m.get("api_model"),
                "family": "lmstudio-local", "tier": "free"}
               for m in (registry.get("lmstudio-local") or {}).get("models", [])
               if m.get("api_model")]
    if not entries:
        return
    os.makedirs(os.path.join(tmp, "state"), exist_ok=True)
    with open(os.path.join(tmp, "state", "local_inventory.json"), "w") as f:
        json.dump({"schema": 1,
                   "generated": datetime.now(timezone.utc)
                   .astimezone().isoformat(),
                   "hash": "fixture", "entries": entries}, f)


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

    def test_corrupt_state_fails_closed(self):
        os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
        with open(os.path.join(self.tmp, "state", "usage.json"), "w") as f:
            f.write("not json")
        p = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                            "--prompt", "hi")
        self.assertEqual(p.returncode, 6, p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "state_corrupt")

    def test_idempotency_single_flight(self):
        with StubServer() as server:
            self.set_api_base(server.port)
            base = [sys.executable, self.router, "call", "--model",
                    "models/gemini-3.5-flash", "--prompt", "same",
                    "--idempotency-key", "K"]
            a = subprocess.Popen(base, cwd=self.tmp, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True)
            time.sleep(0.15)
            b = subprocess.run(base, cwd=self.tmp, capture_output=True,
                               text=True, timeout=30)
            out_a, err_a = a.communicate(timeout=30)
            self.assertEqual(a.returncode, 0, err_a)
            self.assertEqual(b.returncode, 7, b.stderr)
            self.assertEqual(server.count, 1)
            self.assertEqual(json.loads(b.stderr)["error"], "idempotency")

    def test_idempotency_wait_replays(self):
        with StubServer() as server:
            self.set_api_base(server.port)
            first = subprocess.Popen(
                [sys.executable, self.router, "call", "--model",
                 "models/gemini-3.5-flash", "--prompt", "same",
                 "--idempotency-key", "W", "--json"],
                cwd=self.tmp, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True)
            time.sleep(0.15)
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
                                  "--idle-timeout", "2", timeout=60)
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
                        "--idle-timeout", "2", timeout=60)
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
        ]
        entries = {e["id"]: e for e in mod.llamaswap_inventory_entries()}
        self.assertTrue(
            entries["llamaswap:jaspurr:gemma-4-26b-vision"]
            ["capabilities"]["vision"])
        self.assertFalse(
            entries["llamaswap:jaspurr:qwen4-35b"]
            ["capabilities"]["vision"])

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

    def test_capacity_errors_are_classified(self):
        spec = importlib.util.spec_from_file_location("router_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        # An offline host is its own class: it gets two short reachability
        # retries and then rotates models, instead of 60 capacity backoffs.
        self.assertFalse(mod._is_capacity_error(
            "llama-swap server 'fatbob' unreachable on every path"))
        self.assertTrue(mod._is_unreachable_error(
            "llama-swap server 'fatbob' unreachable on every path"))
        self.assertTrue(mod._is_capacity_error("HTTP 503 temporarily unavailable"))
        self.assertFalse(mod._is_capacity_error("invalid model name"))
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
                                  "--idle-timeout", "2", timeout=240)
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
                                  "--idle-timeout", "2", timeout=60)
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
                                  "--idle-timeout", "2", timeout=60)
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
                                  "--idle-timeout", "2", timeout=60,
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
                                  "--idle-timeout", "2", timeout=120, env=env)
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
            self.run_router("queue", "run", "--workers", "1", "--idle-timeout", "2",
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
            self.run_router("queue", "run", "--workers", "1", "--idle-timeout", "2",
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
        run_env = dict(os.environ, COWCAT_AI_LOCAL_INVENTORY_FIXTURE="1")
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
            if rel == "tests/test_router.py":
                continue  # this module names the forbidden strings itself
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
                   "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": "1"}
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

    def test_openai_call_refuses_paid_when_off(self):
        with open(self.registry) as f:
            reg = json.load(f)
        reg.setdefault("lmstudio-cloud", {}).setdefault("models", []).append(
            {"id": "cloud:test/fixture-model", "api_model": "test/fixture-model",
             "tier": "paid", "family": "lmstudio-cloud",
             "capabilities": {"text": True}})
        with open(self.registry, "w") as f:
            json.dump(reg, f)
        p = self.run_router("openai-call", "--model", "cloud:test/fixture-model",
                            "--prompt", "hi", "--json")
        self.assertNotEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("paid_disabled", p.stderr)


class _GetServer:
    """Tiny GET server serving a configurable OpenAI-style /models payload."""

    def __init__(self, status=200, ids=("gpt-test", "m2")):
        self.status = status
        self.ids = ids
        self._seen_headers = {}
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                outer._seen_headers = dict(self.headers)
                if outer.status != 200:
                    self.send_response(outer.status)
                    self.end_headers()
                    return
                body = json.dumps({"data": [{"id": i} for i in outer.ids]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        self.httpd = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *args):
        self.httpd.shutdown()
        self.httpd.server_close()


class OpenNetTest(unittest.TestCase):
    """WAN probing for OpenAI-compatible networks, catalog merging, dispatch
    transparency, and stale cloud-ID detection. No external network used."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-opennet-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        shutil.copy(os.path.join(ROOT, "registry.json"),
                    os.path.join(self.tmp, "registry.json"))
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)
        spec = importlib.util.spec_from_file_location(
            "router_opennet_under_test", self.router)
        self.mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.mod)

    @staticmethod
    def endpoint(port, eid="stubnet"):
        return {"id": eid, "name": "Stub", "key_env": "OPEN_NET_TEST_KEY",
                "base_url": "http://127.0.0.1:%d/v1" % port}

    def test_open_net_requires_explicit_enable(self):
        # Open LLM models are hidden behind COWCAT_AI_ENABLE_OPEN_NET=1. The app
        # passes 0 unless the user turns on the Settings toggle, so "api required
        # or not" a disabled run never surfaces or routes to open-net models.
        self.assertFalse(self.mod.open_net_enabled(
            {"COWCAT_AI_ENABLE_OPEN_NET": "0"}))
        # The standalone CLI keeps open-net visible when the variable is absent.
        self.assertTrue(self.mod.open_net_enabled({}))
        self.assertTrue(self.mod.open_net_enabled(
            {"COWCAT_AI_ENABLE_OPEN_NET": "1"}))

    def test_open_net_selectable_requires_key(self):
        # A model is pickable only when the toggle is on AND its endpoint key is
        # present. key_env is a name that is never set elsewhere, and the toggle
        # is set explicitly, so the test does not depend on any shared config.
        keyenv = "COWCAT_AI_TEST_UNSET_KEY_VAR"
        reg = {"open_networks": {"endpoints": [
            {"id": "stubnet", "key_env": keyenv}]},
               "open-net": {"models": [{"id": "open:stubnet:m",
                                          "endpoint": "stubnet"}]}}
        model = reg["open-net"]["models"][0]
        saved = {k: os.environ.get(k) for k in ("COWCAT_AI_ENABLE_OPEN_NET", keyenv)}
        try:
            os.environ.pop(keyenv, None)
            # Toggle off -> hidden, even if a key existed.
            os.environ["COWCAT_AI_ENABLE_OPEN_NET"] = "0"
            self.assertFalse(self.mod.open_net_selectable(reg, model))
            # Toggle on, but no key -> still hidden (api required).
            os.environ["COWCAT_AI_ENABLE_OPEN_NET"] = "1"
            self.assertFalse(self.mod.open_net_selectable(reg, model))
            # Toggle on + key present -> selectable.
            os.environ[keyenv] = "k"
            self.assertTrue(self.mod.open_net_selectable(reg, model))
            # Back off with the key present -> hidden again.
            os.environ["COWCAT_AI_ENABLE_OPEN_NET"] = "0"
            self.assertFalse(self.mod.open_net_selectable(reg, model))
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v

    def test_probe_reports_catalog(self):
        with _GetServer(ids=("beta", "alpha", "alpha")) as s:
            res = self.mod.probe_open_network(self.endpoint(s.port))
        self.assertEqual(res["kind"], "ok")
        self.assertEqual(res["models"], ["alpha", "beta"])

    def test_probe_auth_and_http_errors(self):
        with _GetServer(status=401) as s:
            self.assertEqual(
                self.mod.probe_open_network(self.endpoint(s.port))["kind"], "auth")
        with _GetServer(status=500) as s:
            self.assertEqual(
                self.mod.probe_open_network(self.endpoint(s.port))["kind"], "http_500")

    def test_probe_unreachable(self):
        res = self.mod.probe_open_network(self.endpoint(1, "deadnet"), timeout=1)
        self.assertIn(res["kind"], ("unreachable", "timeout"))

    def test_merge_adds_chat_and_embedding_and_is_idempotent(self):
        os.environ["OPEN_NET_TEST_KEY"] = "dummy"
        self.addCleanup(os.environ.pop, "OPEN_NET_TEST_KEY", None)
        reg = {"open_networks": {"endpoints": [self.endpoint(1)]},
               "open-net": {"models": []}}
        # v1 routes chat AND embedding; unsupported kinds (rerank) are excluded.
        results = {"stubnet": {"kind": "ok",
                                "models": ["m1", "text-embedding-3", "rerank-x", "m2"]}}
        added = self.mod.merge_open_networks(reg, results)
        ids = [m["id"] for m in reg["open-net"]["models"]]
        self.assertIn("open:stubnet:m1", ids)
        self.assertIn("open:stubnet:m2", ids)
        self.assertIn("open:stubnet:text-embedding-3", ids)   # embedding now routed
        self.assertNotIn("open:stubnet:rerank-x", ids)         # unsupported kind excluded
        self.assertEqual(len(added), 3)
        self.assertEqual(self.mod.merge_open_networks(reg, results), [])

    def test_open_net_models_appear_in_catalog(self):
        path = os.path.join(self.tmp, "registry.json")
        with open(path) as f:
            reg = json.load(f)
        # Open-net models are only selectable (and therefore listable) once the
        # endpoint has a key; provide one so the model legitimately appears.
        reg.setdefault("open_networks", {"endpoints": []})["endpoints"].append(
            {"id": "stubnet", "name": "Stub",
             "base_url": "http://127.0.0.1:1/v1",
             "key_env": "COWCAT_AI_TEST_OPENNET_KEY"})
        reg.setdefault("open-net", {"models": []})["models"].append(
            {"id": "open:stubnet:m1", "family": "open-net", "tier": "free",
             "endpoint": "stubnet"})
        with open(path, "w") as f:
            json.dump(reg, f)
        env = dict(os.environ)
        env["COWCAT_AI_TEST_OPENNET_KEY"] = "test"
        p = subprocess.run([sys.executable, self.router, "list", "--json"],
                           cwd=self.tmp, capture_output=True, text=True, timeout=30,
                           env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        providers = {row["provider"] for row in json.loads(p.stdout)}
        self.assertIn("open-net", providers)
        # The app reads open-network models with an explicit provider filter, so
        # open-net must be an accepted choice (it is a registry family).
        filtered = subprocess.run(
            [sys.executable, self.router, "list", "--provider", "open-net", "--json"],
            cwd=self.tmp, capture_output=True, text=True, timeout=30, env=env)
        self.assertEqual(filtered.returncode, 0, filtered.stderr)
        open_rows = json.loads(filtered.stdout)
        self.assertTrue(open_rows)
        self.assertEqual({row["provider"] for row in open_rows}, {"open-net"})
        self.assertIn("open:stubnet:m1",
                      {row["model"]["id"] for row in open_rows})

    def test_redirects_are_refused_and_not_followed(self):
        # Server A redirects to server B; the probe must not contact B (the
        # bearer key must never travel to another host).
        hits = {"b": 0}

        class TargetHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                hits["b"] += 1
                self.send_response(200)
                self.end_headers()

            def log_message(self, *args):
                pass

        class RedirectHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(302)
                self.send_header("Location", "http://127.0.0.1:%d/v1/models"
                                 % target.port)
                self.end_headers()

            def log_message(self, *args):
                pass

        target = http.server.HTTPServer(("127.0.0.1", 0), TargetHandler)
        target.port = target.server_address[1]
        redirect = http.server.HTTPServer(("127.0.0.1", 0), RedirectHandler)
        port = redirect.server_address[1]
        t1 = threading.Thread(target=target.serve_forever, daemon=True)
        t2 = threading.Thread(target=redirect.serve_forever, daemon=True)
        t1.start()
        t2.start()
        try:
            res = self.mod.probe_open_network(self.endpoint(port))
        finally:
            redirect.shutdown()
            target.shutdown()
            redirect.server_close()
            target.server_close()
        self.assertEqual(res["kind"], "redirect")
        self.assertEqual(hits["b"], 0)

    def test_insecure_url_is_refused_without_network(self):
        res = self.mod.probe_open_network(
            {"id": "wan-http", "base_url": "http://example.com/v1"}, timeout=1)
        self.assertEqual(res["kind"], "insecure_url")
        self.assertEqual(res["models"], [])

    def test_merge_skips_endpoints_without_key(self):
        reg = {"open_networks": {"endpoints": [self.endpoint(1)]},
               "open-net": {"models": []}}
        results = {"stubnet": {"kind": "ok", "models": ["m1"]}}
        self.assertEqual(self.mod.merge_open_networks(reg, results), [])
        self.assertEqual(reg["open-net"]["models"], [])

    def test_queue_submit_reports_where_and_why(self):
        p = subprocess.run(
            [sys.executable, self.router, "queue", "submit",
             "--model", "models/gemini-3.5-flash", "--prompt", "hi",
             "--no-start", "--json", "--dispatch-why", "test reason"],
            cwd=self.tmp, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["dispatch"]["why"], "test reason")
        self.assertEqual(payload["dispatch"]["model"], "models/gemini-3.5-flash")
        self.assertEqual(payload["dispatch"]["provider"], "gemini")

    def test_cloud_probe_detects_stale_id(self):
        class _ChatServer:
            def __init__(self):
                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_POST(self):
                        length = int(self.headers.get("Content-Length", 0))
                        req = json.loads(self.rfile.read(length) or b"{}")
                        if "bad" in str(req.get("model", "")):
                            body = json.dumps({"error": {
                                "message": "Invalid model identifier",
                                "code": "model_not_found"}}).encode()
                            self.send_response(400)
                        else:
                            body = json.dumps({"choices": [
                                {"message": {"content": "ok"}}]}).encode()
                            self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)

                    def log_message(self, *args):
                        pass

                self.httpd = http.server.HTTPServer(("127.0.0.1", 0), Handler)
                self.port = self.httpd.server_address[1]
                self.thread = threading.Thread(target=self.httpd.serve_forever,
                                               daemon=True)

            def __enter__(self):
                self.thread.start()
                return self

            def __exit__(self, *args):
                self.httpd.shutdown()
                self.httpd.server_close()

        with _ChatServer() as server:
            os.environ["LMSTUDIO_BASE_URL"] = "http://127.0.0.1:%d/v1" % server.port
            try:
                good = self.mod._probe_cloud_model({"id": "cloud:good/model"})
                bad = self.mod._probe_cloud_model({"id": "cloud:bad/model"})
            finally:
                os.environ.pop("LMSTUDIO_BASE_URL", None)
        self.assertEqual(good["kind"], "ok")
        self.assertEqual(bad["kind"], "not_found")


class KeyStoreTest(unittest.TestCase):
    """The Gemini key is a 0600 file the dispatcher owns: written from stdin
    (never argv), never echoed, and never stored inside the app bundle."""

    SECRET = "AIzaTESTKEY-0123456789-abcdef"

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-key-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        self.registry = os.path.join(self.tmp, "registry.json")
        self.config = os.path.join(self.tmp, "config.json")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        shutil.copy(os.path.join(ROOT, "registry.json"), self.registry)
        with open(self.config, "w") as f:
            json.dump({"api_key": "", "paid_enabled": True}, f)

    def run_router(self, *args, env=None, stdin=None):
        full_env = dict(os.environ)
        full_env.pop("GEMINI_API_KEY", None)
        if env:
            full_env.update(env)
        return subprocess.run([sys.executable, self.router] + list(args),
                              cwd=self.tmp, capture_output=True, text=True,
                              input=stdin, timeout=30, env=full_env)

    def status(self, env=None):
        p = self.run_router("key", "status", "--json", env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_set_status_clear_roundtrip(self):
        p = self.run_router("key", "set", "--json", stdin=self.SECRET)
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertTrue(payload["stored"])
        self.assertEqual(payload["path"], self.config)
        self.assertNotIn(self.SECRET, p.stdout + p.stderr,
                         "the key must never be echoed")
        self.assertEqual(os.stat(self.config).st_mode & 0o777, 0o600)
        with open(self.config) as f:
            cfg = json.load(f)
        self.assertEqual(cfg["api_key"], self.SECRET)
        self.assertTrue(cfg["paid_enabled"], "key set must not drop other settings")

        status = self.status()
        self.assertTrue(status["configured"])
        self.assertEqual(status["source"], "config")
        self.assertNotIn(self.SECRET, json.dumps(status))

        cleared = self.run_router("key", "clear", "--json")
        self.assertEqual(cleared.returncode, 0, cleared.stderr)
        self.assertFalse(self.status()["configured"])
        self.assertEqual(os.stat(self.config).st_mode & 0o777, 0o600)

    def test_env_override_is_reported(self):
        self.run_router("key", "set", "--json", stdin=self.SECRET)
        status = self.status(env={"GEMINI_API_KEY": "AIzaFROMENVIRONMENT"})
        self.assertTrue(status["configured"])
        self.assertEqual(status["source"], "env")
        self.assertTrue(status["env_override"])
        self.assertNotIn("AIzaFROMENVIRONMENT", json.dumps(status))

    def test_empty_and_multiline_keys_are_rejected(self):
        for bad in ("", "   \n", "line-one\nline-two"):
            p = self.run_router("key", "set", "--json", stdin=bad)
            self.assertNotEqual(p.returncode, 0, "accepted %r" % bad)
            self.assertIn(json.loads(p.stderr)["error"],
                          ("empty_key", "bad_key"))
        self.assertFalse(self.status()["configured"])

    def test_status_when_unconfigured(self):
        status = self.status()
        self.assertFalse(status["configured"])
        self.assertEqual(status["source"], "none")


class HomePathTest(unittest.TestCase):
    """One canonical support folder. The pre-rename cowcat.ai folder is
    merged once and archived, never deleted, and never allowed to shadow the
    canonical history."""

    def load_router(self):
        spec = importlib.util.spec_from_file_location(
            "router_home_%d" % id(self), os.path.join(ROOT, "router.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_canonical_paths_are_cowcat_ai(self):
        mod = self.load_router()
        # Credentials/state live in the secure home (~/.cowcat.ai), never Documents.
        self.assertTrue(mod.APP_HOME.endswith(".cowcat.ai/dispatcher"), mod.APP_HOME)
        self.assertTrue(mod.PRE_MOVE_HOME.endswith(
            "Library/Application Support/cowcat.ai/dispatcher"),
            mod.PRE_MOVE_HOME)
        # Pre-rename legacy data lives under the old product name; it must still
        # be migrated (the de-bionic rename must not collapse this to cowcat.ai).
        self.assertTrue(mod.PRE_RENAME_HOME.endswith(
            "Library/Application Support/BionicMetal/dispatcher"),
            mod.PRE_RENAME_HOME)
        self.assertTrue(mod.DEVICE_POLICY_PATH.endswith(
            ".cowcat.ai/device-policy.json"), mod.DEVICE_POLICY_PATH)

    def write(self, path, data):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            json.dump(data, f)

    def test_dot_home_yields_empty_config_and_removes_old(self):
        mod = self.load_router()
        tmp = tempfile.mkdtemp(prefix="router-dot-merge-")
        self.addCleanup(shutil.rmtree, tmp, True)
        old = os.path.join(tmp, "retired-dot", "dispatcher")
        new = os.path.join(tmp, ".cowcat.ai", "dispatcher")
        self.write(os.path.join(old, "config.json"),
                   {"api_key": "legacy-key", "llamaswap_keys": {"a": "k"}})
        self.write(os.path.join(old, "state", "usage.json"), {"old": 1})
        self.write(os.path.join(old, "state", "extra.json"), {"kept": True})
        self.write(os.path.join(new, "config.json"), {"api_key": ""})
        self.write(os.path.join(new, "state", "usage.json"), {"new": 1})

        note = mod._merge_legacy_dot_home(old, new)
        self.assertTrue(note)
        self.assertFalse(os.path.exists(old), "retired dot-home must be removed")
        with open(os.path.join(new, "config.json")) as f:
            self.assertEqual(json.load(f)["api_key"], "legacy-key")
        with open(os.path.join(new, "state", "usage.json")) as f:
            self.assertEqual(json.load(f), {"new": 1}, "canonical state wins")
        with open(os.path.join(new, "state", "extra.json")) as f:
            self.assertEqual(json.load(f), {"kept": True})

    def test_dot_home_keeps_canonical_key(self):
        mod = self.load_router()
        tmp = tempfile.mkdtemp(prefix="router-dot-merge2-")
        self.addCleanup(shutil.rmtree, tmp, True)
        old = os.path.join(tmp, "retired-dot", "dispatcher")
        new = os.path.join(tmp, ".cowcat.ai", "dispatcher")
        self.write(os.path.join(old, "config.json"), {"api_key": "legacy-key"})
        self.write(os.path.join(new, "config.json"), {"api_key": "canonical-key"})
        mod._merge_legacy_dot_home(old, new)
        with open(os.path.join(new, "config.json")) as f:
            self.assertEqual(json.load(f)["api_key"], "canonical-key")

    def test_merge_unions_missing_files_and_keeps_canonical(self):
        mod = self.load_router()
        tmp = tempfile.mkdtemp(prefix="router-merge-")
        self.addCleanup(shutil.rmtree, tmp, True)
        old = os.path.join(tmp, "legacy", "dispatcher")
        new = os.path.join(tmp, "cowcat.ai", "dispatcher")
        self.write(os.path.join(old, "state", "usage.json"), {"old": 1})
        self.write(os.path.join(old, "state", "extra.json"), {"kept": True})
        self.write(os.path.join(old, "config.json"),
                   {"api_key": "legacy", "paid_enabled": True})
        self.write(os.path.join(old, "state", "queue", "jobs", "a.json"),
                   {"id": "a"})
        self.write(os.path.join(new, "state", "usage.json"), {"new": 1})
        self.write(os.path.join(new, "state", "queue", "jobs", "b.json"),
                   {"id": "b"})

        note = mod._merge_legacy_app_home(old, new)
        self.assertTrue(note)
        with open(os.path.join(new, "state", "usage.json")) as f:
            self.assertEqual(json.load(f), {"new": 1},
                             "canonical ledger must win")
        with open(os.path.join(new, "state", "extra.json")) as f:
            self.assertEqual(json.load(f), {"kept": True})
        for job in ("a.json", "b.json"):
            self.assertTrue(os.path.exists(
                os.path.join(new, "state", "queue", "jobs", job)), job)
        with open(os.path.join(new, "config.json")) as f:
            cfg = json.load(f)
        self.assertTrue(cfg["paid_enabled"])
        self.assertFalse(os.path.exists(old), "old folder must be archived away")
        archives = [n for n in os.listdir(os.path.dirname(old))
                    if n.startswith("dispatcher.merged-")]
        self.assertTrue(archives, "merged data must be archived, not deleted")

        # A second run has nothing left to merge and must not duplicate files.
        self.assertIsNone(mod._merge_legacy_app_home(old, new))

    def test_merge_moves_whole_folder_when_canonical_is_absent(self):
        mod = self.load_router()
        tmp = tempfile.mkdtemp(prefix="router-merge-")
        self.addCleanup(shutil.rmtree, tmp, True)
        old = os.path.join(tmp, "legacy", "dispatcher")
        new = os.path.join(tmp, "cowcat.ai", "dispatcher")
        self.write(os.path.join(old, "state", "usage.json"), {"old": 1})
        mod._merge_legacy_app_home(old, new)
        self.assertTrue(os.path.exists(os.path.join(new, "state", "usage.json")))
        self.assertFalse(os.path.exists(old))


class LegacyKeyMigrationTest(unittest.TestCase):
    """The key migration must be one-shot and must never touch the real app
    folders when MODEL_ROUTER_HOME points somewhere else."""

    def load_router(self, home):
        os.environ["MODEL_ROUTER_HOME"] = home
        try:
            spec = importlib.util.spec_from_file_location(
                "router_legacy_%d" % id(self), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            os.environ.pop("MODEL_ROUTER_HOME", None)
        return mod

    def test_legacy_key_is_not_resurrected_after_clear(self):
        tmp = tempfile.mkdtemp(prefix="router-legacy-")
        self.addCleanup(shutil.rmtree, tmp, True)
        home = os.path.join(tmp, "home")
        legacy = os.path.join(tmp, "legacy")
        os.makedirs(home)
        mod = self.load_router(home)
        mod.LEGACY_HOME = legacy
        mod._migrate_legacy_home()          # first run: creates an empty config
        os.makedirs(legacy)
        with open(os.path.join(legacy, "config.json"), "w") as f:
            json.dump({"api_key": "LEGACY-KEY"}, f)
        mod._migrate_legacy_home()          # a later run must not copy it back
        with open(os.path.join(home, "config.json")) as f:
            cfg = json.load(f)
        self.assertEqual(cfg.get("api_key", ""), "",
                         "a cleared key must not come back from the legacy copy")


    def test_adopted_legacy_config_is_moved_aside(self):
        tmp = tempfile.mkdtemp(prefix="router-legacy-")
        self.addCleanup(shutil.rmtree, tmp, True)
        home = os.path.join(tmp, "home")
        legacy = os.path.join(tmp, "legacy")
        os.makedirs(legacy)
        with open(os.path.join(legacy, "config.json"), "w") as f:
            json.dump({"api_key": "LEGACY-KEY"}, f)
        mod = self.load_router(home)
        os.remove(os.path.join(home, "config.json"))  # simulate a fresh first run
        mod.LEGACY_HOME = legacy
        mod._migrate_legacy_home()          # adopts the key
        with open(os.path.join(home, "config.json")) as f:
            self.assertEqual(json.load(f)["api_key"], "LEGACY-KEY")
        self.assertFalse(os.path.exists(os.path.join(legacy, "config.json")),
                         "the adopted copy must be moved aside")
        self.assertTrue(os.path.exists(os.path.join(legacy, "config.json.imported")))
        os.remove(os.path.join(home, "config.json"))
        mod._migrate_legacy_home()          # deleting the config must not restore it
        with open(os.path.join(home, "config.json")) as f:
            self.assertEqual(json.load(f).get("api_key", ""), "")

    def test_override_home_never_merges_the_real_app_folders(self):
        tmp = tempfile.mkdtemp(prefix="router-override-")
        self.addCleanup(shutil.rmtree, tmp, True)
        home = os.path.join(tmp, "override")
        os.makedirs(home)
        mod = self.load_router(home)
        app = os.path.join(tmp, "cowcat.ai", "dispatcher")
        old = os.path.join(tmp, "pre-rename", "dispatcher")
        os.makedirs(old)
        with open(os.path.join(old, "usage.json"), "w") as f:
            json.dump({"old": 1}, f)
        mod.APP_HOME = app
        mod.PRE_RENAME_HOME = old
        mod._migrate_legacy_home()
        self.assertTrue(os.path.exists(old),
                        "MODEL_ROUTER_HOME must not trigger the app-folder merge")
        self.assertFalse(os.path.exists(app))


def load_router_module(home, name):
    prev = os.environ.get("MODEL_ROUTER_HOME")
    os.environ["MODEL_ROUTER_HOME"] = home
    try:
        spec = importlib.util.spec_from_file_location(
            name, os.path.join(ROOT, "router.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
    finally:
        if prev is None:
            os.environ.pop("MODEL_ROUTER_HOME", None)
        else:
            os.environ["MODEL_ROUTER_HOME"] = prev
    return mod


class LocalInventoryTest(unittest.TestCase):
    """lms inventory (local + LM Link) feeds the dispatcher registry through a
    signature-safe overlay in the dispatcher state directory."""

    LS_JSON = [
        {"type": "llm", "modelKey": "qwen3-14b-mlx",
         "displayName": "Qwen3 14B", "publisher": "lmstudio-community",
         "path": "lmstudio-community/Qwen3-14B-MLX-4bit",
         "deviceIdentifier": None, "paramsString": "14B",
         "maxContextLength": 40960, "vision": False,
         "trainedForToolUse": True},
        {"type": "llm", "modelKey": "qwen3.5-4b-mlx",
         "displayName": "Qwen3.5 4B", "publisher": "lmstudio-community",
         "path": "lmstudio-community/Qwen3.5-4B-MLX-4bit",
         "deviceIdentifier": "devicec",
         "paramsString": "4B", "maxContextLength": 32768,
         "vision": False, "trainedForToolUse": True},
    ]
    LINK_JSON = {"deviceIdentifier": "self-id", "deviceName": "TestDeviceD.lan",
                 "peers": [{"deviceIdentifier": "devicec",
                             "deviceName": "TestDeviceC.lan",
                             "status": "connected"}]}

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-inventory-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        home = os.path.join(self.tmp, "home")
        os.makedirs(home)
        self.home = home
        self.mod = load_router_module(home, "router_inventory_%d" % id(self))
        self.fake = os.path.join(self.tmp, "lms")
        self.write_fake(self.LS_JSON)

    def write_fake(self, rows):
        with open(self.fake, "w") as f:
            f.write("#!/usr/bin/env python3\n"
                    "import json, sys\n"
                    "if sys.argv[1:3] == ['ls', '--json']:\n"
                    "    print(json.dumps(%r))\n"
                    "elif sys.argv[1:4] == ['link', 'status', '--json']:\n"
                    "    print(json.dumps(%r))\n"
                    % (rows, self.LINK_JSON))
        os.chmod(self.fake, 0o755)

    def sync(self, force=True):
        return self.mod.sync_local_inventory(
            force=force, environment={"LMS_BIN": self.fake, "HOME": self.home})

    def test_entries_shape(self):
        entries = self.mod.local_inventory_entries(
            self.LS_JSON, self.mod._device_names(self.LINK_JSON), rules=[])
        by_id = {e["id"]: e for e in entries}
        local = by_id["local:qwen3-14b-mlx"]
        self.assertEqual(local["privacy"], "local")
        self.assertEqual(local["api_model"], "qwen3-14b-mlx")
        self.assertEqual(local["context"], 40960)
        self.assertEqual(local["capability_class"], "standard")
        peer = by_id["local:devicec:qwen3.5-4b-mlx"]
        self.assertEqual(peer["privacy"], "cloud")
        self.assertEqual(peer["device"], "TestDeviceC.lan")
        self.assertEqual(peer["capability_class"], "lite")

    def test_excluded_device_is_skipped(self):
        rules = [{"identifier": "", "name_pattern": "testdevicec"}]
        entries = self.mod.local_inventory_entries(
            self.LS_JSON, self.mod._device_names(self.LINK_JSON), rules=rules)
        self.assertEqual([e["id"] for e in entries], ["local:qwen3-14b-mlx"])

    def test_link_device_models_follow_the_connection_state(self):
        """The shipped registry carries local:<device>:<model> entries. A
        disconnected peer cannot serve them (a bare 400 "invalid model
        identifier" looks like a broken model), so they leave the read; a
        connected peer's models are relay models, not LAN."""
        self.sync()
        self.mod._LINK_CLIENTS.update(at=self.mod.time.time(), snapshot={
            "peers": {"devicea": {"deviceName": "Linked", "connected": True}},
            "active": ["devicea"]})
        reg = self.mod.load_registry_strict()
        ids = [m.get("id") for m in reg["lmstudio-local"]["models"]]
        self.assertIn("local:devicea:nvidia/nemotron-3.5-super-vl", ids)
        linked = next(m for m in reg["lmstudio-local"]["models"]
                      if m.get("id") == "local:devicea:nvidia/nemotron-3.5-super-vl")
        self.assertEqual(linked.get("privacy"), "cloud")
        self.assertEqual(self.mod.model_class("lmstudio-local", linked), "lmstudio-cloud")
        # Peer gone: every link-device model leaves the view.
        self.mod._LINK_CLIENTS.update(at=self.mod.time.time(), snapshot={
            "peers": {"devicea": {"deviceName": "Linked", "connected": False}},
            "active": []})
        reg = self.mod.load_registry_strict()
        ids = [m.get("id") for m in reg["lmstudio-local"]["models"]]
        self.assertNotIn("local:devicea:nvidia/nemotron-3.5-super-vl", ids)
        self.assertNotIn("local:deviceb:google/gemma-4-e4b", ids)

    def test_sync_is_idempotent(self):
        first = self.sync()
        second = self.sync()
        self.assertEqual(first.get("changed"), True)
        self.assertEqual(second.get("changed"), False)
        self.assertEqual(second.get("count"), first.get("count"))

    def test_overlay_does_not_duplicate_same_api_model(self):
        self.sync()
        reg = {"lmstudio-local": {"models": [
            {"id": "local:lmstudio-community/Qwen3-14B-MLX-4bit",
             "api_model": "qwen3-14b-mlx"}]}}
        merged = self.mod.registry_with_local(reg)
        apis = [m.get("api_model") for m in merged["lmstudio-local"]["models"]]
        self.assertEqual(apis.count("qwen3-14b-mlx"), 1)

    def test_removed_model_is_retired(self):
        self.sync()
        self.write_fake(self.LS_JSON[:1])
        result = self.sync()
        self.assertEqual(result.get("changed"), True)
        reg = self.mod.load_registry_strict()
        ids = [m.get("id") for m in reg["lmstudio-local"]["models"]]
        self.assertNotIn("local:devicec:qwen3.5-4b-mlx", ids)
        self.assertIn("local:devicec:qwen3.5-4b-mlx",
                      result.get("retired", []))

    def _env(self):
        return {"LMS_BIN": self.fake, "HOME": self.home}

    def test_link_clients_track_only_connected_peers(self):
        self.LINK_JSON = {"deviceIdentifier": "self-id", "deviceName": "TestDeviceD.lan",
                          "peers": [
            {"deviceIdentifier": "devicec",
             "deviceName": "TestDeviceC.lan", "status": "connected"},
            {"deviceIdentifier": "deviceb",
             "deviceName": "TestDeviceB", "status": "disconnected"}]}
        self.write_fake(self.LS_JSON)
        snap = self.mod.link_clients(force=True, environment=self._env())
        self.assertEqual(snap["active"], ["devicec"])
        self.assertTrue(snap["peers"]["devicec"]["connected"])
        self.assertFalse(snap["peers"]["deviceb"]["connected"])

    def test_sync_skips_disconnected_peer(self):
        self.LINK_JSON = {"deviceIdentifier": "self-id", "deviceName": "TestDeviceD.lan",
                          "peers": [{"deviceIdentifier": "devicec",
                                     "deviceName": "TestDeviceC.lan",
                                     "status": "disconnected"}]}
        self.write_fake(self.LS_JSON)
        self.sync()
        ids = [e["id"] for e in self.mod.local_inventory_overlay()]
        self.assertIn("local:qwen3-14b-mlx", ids)
        self.assertNotIn("local:devicec:qwen3.5-4b-mlx", ids)

    def test_link_clients_caches_within_ttl_and_force_refreshes(self):
        self.write_fake(self.LS_JSON)
        first = self.mod.link_clients(force=True, environment=self._env())
        self.assertEqual(first["active"], ["devicec"])
        # Flip the peer to disconnected; a non-forced call inside the TTL must
        # return the elucidated snapshot instead of re-querying lms.
        self.LINK_JSON = {"deviceIdentifier": "self-id", "deviceName": "TestDeviceD.lan",
                          "peers": [{"deviceIdentifier": "devicec",
                                     "deviceName": "TestDeviceC.lan",
                                     "status": "disconnected"}]}
        self.write_fake(self.LS_JSON)
        cached = self.mod.link_clients(environment=self._env())
        self.assertEqual(cached["active"], first["active"])
        refreshed = self.mod.link_clients(force=True, environment=self._env())
        self.assertEqual(refreshed["active"], [])

    def test_clear_link_clients_resets_and_removes_snapshot(self):
        self.write_fake(self.LS_JSON)
        self.mod.link_clients(force=True, environment=self._env())
        self.assertTrue(os.path.exists(self.mod.LINK_CLIENTS_PATH))
        self.mod.clear_link_clients()
        self.assertFalse(os.path.exists(self.mod.LINK_CLIENTS_PATH))
        self.assertIsNone(self.mod.active_device_ids())


class _ModelsStub:
    """Answers GET /v1/models with one model id (JIT-style listing)."""

    def __init__(self):
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps({"data": [{"id": "stub-model"}]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.httpd.shutdown()
        self.httpd.server_close()


class WakeLocalTest(unittest.TestCase):
    """Before dispatch, the dispatcher wakes the LM Studio server so local and
    LM Link models are visible to a JIT-loading server. Never fatal."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-wake-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = os.path.join(self.tmp, "home")
        os.makedirs(self.home)
        self.mod = load_router_module(self.tmp, "router_wake_%d" % id(self))
        self.addCleanup(os.environ.pop, "LMSTUDIO_BASE_URL", None)

    def reset_caches(self):
        self.mod._LMS_REACH_CACHE.update(at=0.0, ok=None)
        self.mod._WAKE_CACHE.update(at=0.0, status=None)

    def test_enabled_by_default(self):
        self.assertTrue(self.mod.wake_local_enabled(environment={}))

    def test_disabled_values(self):
        for value in ("0", "false", "off", "no", "FALSE"):
            self.assertFalse(self.mod.wake_local_enabled(
                environment={"COWCAT_AI_WAKE_LOCAL_MODELS": value}), value)
        self.assertTrue(self.mod.wake_local_enabled(
            environment={"COWCAT_AI_WAKE_LOCAL_MODELS": "1"}))

    def test_ready_when_server_answers(self):
        with _ModelsStub() as stub:
            os.environ["LMSTUDIO_BASE_URL"] = "http://127.0.0.1:%d/v1" % stub.port
            self.reset_caches()
            result = self.mod.wake_local(environment={"COWCAT_AI_WAKE_LOCAL_MODELS": "1"})
            self.assertEqual(result["status"], "ready")

    def test_starts_server_when_down(self):
        marker = os.path.join(self.tmp, "started")
        fake = os.path.join(self.tmp, "lms")
        with open(fake, "w") as f:
            f.write("#!/bin/sh\ntouch %s\nexit 0\n" % marker)
        os.chmod(fake, 0o755)
        os.environ["LMSTUDIO_BASE_URL"] = "http://127.0.0.1:9/v1"  # closed port
        self.reset_caches()
        result = self.mod.wake_local(environment={"LMS_BIN": fake,
                                                  "COWCAT_AI_WAKE_LOCAL_MODELS": "1"})
        self.assertTrue(os.path.exists(marker), "lms server start must be attempted")
        self.assertEqual(result["status"], "unavailable")
        self.assertTrue(result.get("reason"))

    def test_missing_lms_is_unavailable(self):
        os.environ["LMSTUDIO_BASE_URL"] = "http://127.0.0.1:9/v1"
        self.reset_caches()
        result = self.mod.wake_local(environment={"HOME": self.home,
                                                  "PATH": "/usr/bin:/bin"})
        self.assertEqual(result["status"], "unavailable")
        self.assertIn("lms", result.get("reason", ""))

    def test_disabled_never_probes_or_starts(self):
        marker = os.path.join(self.tmp, "started")
        fake = os.path.join(self.tmp, "lms")
        with open(fake, "w") as f:
            f.write("#!/bin/sh\ntouch %s\nexit 0\n" % marker)
        os.chmod(fake, 0o755)
        self.reset_caches()
        result = self.mod.wake_local(environment={"LMS_BIN": fake,
                                                  "COWCAT_AI_WAKE_LOCAL_MODELS": "0"})
        self.assertEqual(result["status"], "disabled")
        self.assertFalse(os.path.exists(marker))


class QueueRunnerSignalTest(unittest.TestCase):
    """The runner stops cleanly on SIGTERM instead of ignoring the signal."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-sigterm-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def test_sigterm_stops_idle_runner(self):
        env = dict(os.environ, MODEL_ROUTER_HOME=self.tmp)
        proc = subprocess.Popen(
            [sys.executable, os.path.join(self.tmp, "router.py"),
             "queue", "run", "--idle-timeout", "60"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: proc.poll() is None and proc.kill())
        time.sleep(1.0)  # let the runner take its lock and enter the loop
        proc.send_signal(signal.SIGTERM)
        out, err = proc.communicate(timeout=20)
        self.assertEqual(proc.returncode, 0, err)
        self.assertIn("queue runner stopped", out)


class WorkerEnvironmentTest(unittest.TestCase):
    """Queue workers get a whitelisted environment: no unrelated secrets or
    proxy overrides, but everything the router itself needs."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-env-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.mod = load_router_module(self.tmp, "router_env_%d" % id(self))

    def test_whitelist_excludes_unrelated_secrets(self):
        env = self.mod.worker_env(
            environment={"PATH": "/bin", "HOME": "/Users/x",
                         "GEMINI_API_KEY": "k",
                         "AWS_SECRET_ACCESS_KEY": "nope",
                         "HTTP_PROXY": "http://evil"},
            workspace="ws-1")
        self.assertEqual(env.get("PATH"), "/bin")
        self.assertEqual(env.get("GEMINI_API_KEY"), "k")
        self.assertNotIn("AWS_SECRET_ACCESS_KEY", env)
        self.assertNotIn("HTTP_PROXY", env)
        self.assertEqual(env.get("MODEL_ROUTER_WORKSPACE"), "ws-1")

    def test_home_override_is_propagated(self):
        env = self.mod.worker_env(
            environment={"MODEL_ROUTER_HOME": "/tmp/home"}, workspace="w")
        self.assertEqual(env.get("MODEL_ROUTER_HOME"), "/tmp/home")


class WorkerReapingTest(unittest.TestCase):
    """A previous runner's orphaned worker is stopped when the runner
    restarts; unrelated processes are never touched."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-reap-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.mod = load_router_module(self.tmp, "router_reap_%d" % id(self))

    def spawn(self, extra_args):
        proc = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)"] + extra_args)
        self.addCleanup(lambda: proc.poll() is None and proc.kill())
        return proc

    def test_terminates_verified_router_worker(self):
        proc = self.spawn(["router.py"])
        self.assertTrue(self.mod._terminate_worker(proc.pid, grace=5))
        self.assertIsNotNone(proc.poll())

    def test_leaves_unrelated_process_alone(self):
        proc = self.spawn([])
        self.assertFalse(self.mod._terminate_worker(proc.pid, grace=1))
        self.assertIsNone(proc.poll())


class QueueWatcherTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-watch-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.mod = load_router_module(self.tmp, "router_watch_%d" % id(self))

    def test_wakes_promptly_on_new_file(self):
        watcher = self.mod.QueueWatcher(self.tmp)
        self.addCleanup(watcher.close)

        def touch():
            time.sleep(0.15)
            with open(os.path.join(self.tmp, "job.json"), "w") as f:
                f.write("{}")

        threading.Thread(target=touch, daemon=True).start()
        started = time.time()
        watcher.wait(3.0)
        self.assertLess(time.time() - started, 1.5)

    def test_fd_not_leaked_when_kqueue_is_unavailable(self):
        import select
        before = len(os.listdir("/dev/fd"))
        original = select.kqueue

        def boom():
            raise OSError("kqueue exploded")

        select.kqueue = boom
        try:
            watcher = self.mod.QueueWatcher(self.tmp)
        finally:
            select.kqueue = original
        after = len(os.listdir("/dev/fd"))
        watcher.close()
        self.assertLessEqual(after, before,
                             "a failed kqueue setup must not leak the directory fd")

    def test_missing_directory_falls_back_to_polling(self):
        watcher = self.mod.QueueWatcher(os.path.join(self.tmp, "missing"),
                                        poll_s=0.1)
        self.addCleanup(watcher.close)
        started = time.time()
        watcher.wait(0.5)
        self.assertGreaterEqual(time.time() - started, 0.1)


class SettlementIdempotencyTest(unittest.TestCase):
    """A reservation settles exactly once. Late or repeated settlements must
    not double-count usage, re-release a kept slot, or revive an item that
    reconcile_stale_reservations already marked unknown."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-settle-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        home = os.path.join(self.tmp, "home")
        os.makedirs(home)
        prev = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = home
        try:
            spec = importlib.util.spec_from_file_location(
                "router_settle_%d" % id(self), os.path.join(ROOT, "router.py"))
            self.mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.mod)
        finally:
            if prev is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = prev

    def reserve(self, rid="r1", requests=1):
        mod = self.mod
        day = mod.pacific_today()
        st = mod.load_state()
        fe = mod.day_family(st, day, "gemini-flash-lite")
        fe["requests"] = requests
        fe.setdefault("call_times", []).append(mod.now_iso())
        mod.save_json(mod.STATE_PATH, st)
        rf = mod.load_reservations()
        rf["items"][rid] = {
            "status": "pending", "day": day,
            "family": "gemini-flash-lite", "started": mod.now_iso(),
            "ws": "test", "model": "models/gemini-flash-lite-latest",
            "estimated_input_tokens": 10}
        mod.save_reservations(rf)
        return day

    def family_state(self, day):
        st = self.mod.load_state()
        return self.mod.day_family(st, day, "gemini-flash-lite")

    def test_repeated_success_counts_tokens_once(self):
        day = self.reserve()
        mod = self.mod
        mod.settle_success("r1", 10, 5, 0.0, 0.0, 0.1, "m")
        first = (self.family_state(day).get("input_tokens"),
                 self.family_state(day).get("output_tokens"))
        mod.settle_success("r1", 10, 5, 0.0, 0.0, 0.1, "m")
        second = (self.family_state(day).get("input_tokens"),
                  self.family_state(day).get("output_tokens"))
        self.assertEqual(first, (10, 5))
        self.assertEqual(second, first, "a second settlement must be a no-op")

    def test_late_success_after_unknown_records_nothing(self):
        day = self.reserve()
        mod = self.mod
        mod.settle_unknown("r1", "timeout")
        mod.settle_success("r1", 10, 5, 0.0, 0.0, 0.1, "m")
        fe = self.family_state(day)
        self.assertEqual((fe.get("input_tokens"), fe.get("output_tokens")), (0, 0))

    def test_failure_after_unknown_keeps_kept_slot(self):
        day = self.reserve(requests=1)
        mod = self.mod
        mod.settle_unknown("r1", "stream interrupted")
        mod.settle_failed("r1", "late failure")
        self.assertEqual(self.family_state(day).get("requests"), 1,
                         "unknown keeps the slot counted; a late failure must not release it")


class HandoffEnvelopeTest(unittest.TestCase):
    """Handoff envelope on submission + delivery availability (controller v1)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-handoff-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "registry.json")) as f:
            reg = json.load(f)
        cloud = reg.setdefault("lmstudio-cloud", {}).setdefault("models", [])
        if not any(m.get("id") == "cloud:test/fixture-model" for m in cloud):
            cloud.append({"id": "cloud:test/fixture-model",
                          "api_model": "test/fixture-model",
                          "tier": "paid", "family": "lmstudio-cloud",
                          "capabilities": {"text": True, "stream": True},
                          "privacy": "hosted", "max_concurrency": 2,
                          "capability_class": "strong"})
        with open(os.path.join(self.tmp, "registry.json"), "w") as f:
            json.dump(reg, f)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy", "paid_enabled": True}, f)

    def run_router(self, *args, env=None):
        run_env = clean_env()
        # Deterministic availability: no consumer flags unless a test sets them.
        for var in ("COWCAT_AI_DELIVERY_INJECT", "COWCAT_AI_PUSH_WATCH"):
            run_env.pop(var, None)
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=30,
            env=run_env)

    def submit(self, *extra):
        p = self.run_router("queue", "submit", "--model",
                            "cloud:test/fixture-model", "--prompt",
                            "handoff test", "--no-start", "--json", *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_submit_stores_handoff_envelope(self):
        job = self.submit("--controller", "ws/sess", "--delivery", "notify")
        handoff = job.get("handoff") or {}
        self.assertEqual(handoff.get("controller"), "ws/sess")
        self.assertEqual(handoff.get("requested_delivery"), "notify")
        self.assertEqual(handoff.get("delivery_state"), "waiting")

    def test_unavailable_delivery_falls_back_with_event(self):
        job = self.submit("--controller", "ws/sess", "--delivery", "push")
        handoff = job["handoff"]
        # The request is immutable; the fallback is recorded as an event.
        self.assertEqual(handoff["requested_delivery"], "push")
        kinds = [e.get("kind") for e in handoff.get("events", [])]
        self.assertIn("fallback", kinds)

    def test_available_deliveries_defaults_notify_only(self):
        mod = load_router_module(self.tmp, "router_handoff_%d" % id(self))
        d = mod.available_deliveries(environment={})
        self.assertEqual(d, {"notify": True, "inject": False, "push": False})
        d2 = mod.available_deliveries(
            environment={"COWCAT_AI_PUSH_WATCH": "1"})
        self.assertTrue(d2["push"])

    def test_legacy_submit_has_no_handoff_field(self):
        job = self.submit()
        self.assertNotIn("handoff", job)


class TerminalTransitionTest(unittest.TestCase):
    """Every terminal transition sets handoff delivery_state=ready in the same
    job save: success, definite failure, cancellation, and restart exhaustion."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-terminal-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=60, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def set_api_base(self, port):
        path = os.path.join(self.tmp, "router.py")
        with open(path) as f:
            text = f.read()
        text = text.replace(
            'API_BASE = "https://generativelanguage.googleapis.com/v1beta/models"',
            'API_BASE = "http://127.0.0.1:%d/v1beta/models"' % port)
        with open(path, "w") as f:
            f.write(text)

    def submit_handoff(self, *extra):
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "terminal test", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json",
                            *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)["id"]

    def job_file(self, job_id):
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path) as f:
            return json.load(f)

    def inbox_rows(self):
        path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        if not os.path.exists(path):
            return []
        with open(path) as f:
            return json.load(f)

    def test_cancel_sets_ready_in_same_save(self):
        job_id = self.submit_handoff()
        p = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(p.returncode, 0, p.stderr)
        job = self.job_file(job_id)
        # One file, one save: terminal status and ready travel together.
        self.assertEqual(job["status"], "cancelled")
        self.assertEqual(job["handoff"]["delivery_state"], "ready")

    def test_restart_exhaustion_produces_one_durable_ready_failure(self):
        job_id = self.submit_handoff("--max-attempts", "1")
        # Simulate an orphaned running job whose attempts are exhausted.
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path) as f:
            job = json.load(f)
        job.update(status="running", attempts=1, pid=None)
        with open(path, "w") as f:
            json.dump(job, f)
        run = self.run_router("queue", "run", "--workers", "1",
                              "--idle-timeout", "1")
        self.assertEqual(run.returncode, 0, run.stderr)
        job = self.job_file(job_id)
        self.assertEqual(job["status"], "failed")
        self.assertIn("runner restarted", job.get("error") or "")
        self.assertEqual(job["handoff"]["delivery_state"], "ready")
        rows = [r for r in self.inbox_rows() if r.get("job_id") == job_id]
        self.assertEqual(len(rows), 1, "exactly one durable inbox hint")

    def test_success_and_failure_paths_set_ready(self):
        with StubServer() as server:
            self.set_api_base(server.port)
            ok_id = self.submit_handoff()
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "2")
            self.assertEqual(run.returncode, 0, run.stderr)
            job = self.job_file(ok_id)
            self.assertEqual(job["status"], "succeeded", job.get("error"))
            self.assertEqual(job["handoff"]["delivery_state"], "ready")
        with StubServer(mode="fail_once") as server:
            self.set_api_base(server.port)
            bad_id = self.submit_handoff("--max-attempts", "1",
                                         "--retry-backoff", "0.2")
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "2")
            self.assertEqual(run.returncode, 0, run.stderr)
            job = self.job_file(bad_id)
            self.assertEqual(job["status"], "failed", job.get("error"))
            self.assertEqual(job["handoff"]["delivery_state"], "ready")


class ClaimAckTest(unittest.TestCase):
    """Core-owned claim/ack delivery protocol with leases and controller scope."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-claim-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=30, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def ready_handoff(self):
        """Submit a handoff and drive it terminal via cancel (a real transition)."""
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "claim test", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        job_id = json.loads(p.stdout)["id"]
        c = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(c.returncode, 0, c.stderr)
        return job_id

    def job_file(self, job_id):
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path) as f:
            return json.load(f)

    def save_job(self, job_id, job):
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path, "w") as f:
            json.dump(job, f)

    def test_claim_then_ack_roundtrip(self):
        job_id = self.ready_handoff()
        p = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "ws/sess", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["state"], "claimed")
        self.assertTrue(payload["token"])
        self.assertEqual(payload["lease_s"], 120)
        job = self.job_file(job_id)
        self.assertEqual(job["handoff"]["delivery_state"], "claimed")
        kinds = [e.get("kind") for e in job["handoff"].get("events", [])]
        self.assertIn("claim", kinds)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", payload["token"], "--via", "notify",
                            "--json")
        self.assertEqual(a.returncode, 0, a.stderr)
        job = self.job_file(job_id)
        self.assertEqual(job["handoff"]["delivery_state"], "delivered")
        self.assertEqual(job["handoff"]["delivered_via"], "notify")

    def test_second_claim_conflicts_while_lease_valid(self):
        job_id = self.ready_handoff()
        first = self.run_router("queue", "claim", "--id", job_id,
                                "--controller", "ws/sess", "--json")
        self.assertEqual(first.returncode, 0, first.stderr)
        # Same controller, live lease: exactly one winner (acceptance #3).
        second = self.run_router("queue", "claim", "--id", job_id,
                                 "--controller", "ws/sess", "--json")
        self.assertEqual(second.returncode, 3, second.stdout + second.stderr)
        self.assertEqual(json.loads(second.stderr)["error"], "claim_conflict")
        # A different controller is scoped out before any state result.
        other = self.run_router("queue", "claim", "--id", job_id,
                                "--controller", "other/ws", "--json")
        self.assertEqual(other.returncode, 3, other.stdout + other.stderr)
        self.assertEqual(json.loads(other.stderr)["error"], "controller_mismatch")

    def test_ack_wrong_token_fails_and_expired_claim_returns_to_ready(self):
        job_id = self.ready_handoff()
        first = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        bad = self.run_router("queue", "ack", "--id", job_id,
                              "--token", "deadbeef", "--json")
        self.assertEqual(bad.returncode, 3, bad.stdout + bad.stderr)
        self.assertEqual(json.loads(bad.stderr)["error"], "claim_expired")
        # Crash-after-claim: the lease expires and the handoff is claimable
        # again. Backdate past the full default lease (120 s) so expiry is real.
        job = self.job_file(job_id)
        expires = datetime.fromisoformat(job["handoff"]["claim_expires"])
        job["handoff"]["claim_expires"] = (
            expires - timedelta(seconds=300)).isoformat()
        self.save_job(job_id, job)
        again = self.run_router("queue", "claim", "--id", job_id,
                                "--controller", "ws/sess", "--json")
        self.assertEqual(again.returncode, 0, again.stderr)
        payload = json.loads(again.stdout)
        self.assertEqual(payload["state"], "claimed")
        self.assertNotEqual(payload["token"], first["token"])

    def test_reclaim_delivered_job_returns_skip_signal(self):
        job_id = self.ready_handoff()
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)
        again = self.run_router("queue", "claim", "--id", job_id,
                                "--controller", "ws/sess", "--json")
        self.assertEqual(again.returncode, 0, again.stderr)
        payload = json.loads(again.stdout)
        self.assertEqual(payload["state"], "delivered")
        self.assertNotIn("token", payload)

    def test_controller_mismatch_exit_3(self):
        job_id = self.ready_handoff()
        p = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "other/ws", "--json")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "controller_mismatch")

    def test_claim_non_terminal_not_claimable(self):
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "queued not claimable", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json")
        job_id = json.loads(p.stdout)["id"]
        c = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "ws/sess", "--json")
        self.assertEqual(c.returncode, 3, c.stdout + c.stderr)
        self.assertEqual(json.loads(c.stderr)["error"], "not_claimable")


class DeliveryRecoveryTest(unittest.TestCase):
    """Inbox hints are derived: the canonical job file is the durable floor and
    a scan restores missing hints. Corrupt job files fail closed (warn+skip)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-recovery-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=60, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def ready_handoff(self):
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "recovery test", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        job_id = json.loads(p.stdout)["id"]
        c = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(c.returncode, 0, c.stderr)
        return job_id

    def job_path(self, job_id):
        return os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")

    def inbox_rows(self, job_id=None):
        path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        if not os.path.exists(path):
            return []
        with open(path) as f:
            rows = json.load(f)
        if job_id is None:
            return rows
        return [r for r in rows if r.get("job_id") == job_id]

    def write_inbox(self, rows):
        path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        with open(path, "w") as f:
            json.dump(rows, f)

    def test_scan_restores_missing_inbox_hint(self):
        job_id = self.ready_handoff()
        # A crash between the job save and the inbox write loses the hint.
        self.write_inbox([])
        p = self.run_router("queue", "inbox", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        rows = self.inbox_rows(job_id)
        self.assertEqual(len(rows), 1, "hint restored exactly once")
        # Scanning again must not duplicate it.
        p2 = self.run_router("queue", "inbox", "--json")
        self.assertEqual(p2.returncode, 0, p2.stderr)
        self.assertEqual(len(self.inbox_rows(job_id)), 1)

    def test_corrupt_job_file_warns_and_skips(self):
        good = self.ready_handoff()
        bad = self.ready_handoff()
        with open(self.job_path(bad), "w") as f:
            f.write("{not json at all")
        self.write_inbox([])
        # Scan through `queue inbox`: it triggers recovery without the runner's
        # queue_all() pass (which quarantines corrupt files for its own loop).
        p = self.run_router("queue", "inbox", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("delivery recovery skipped", p.stderr)
        # The healthy handoff is still repaired; the corrupt one fails closed:
        # warned about, skipped, and left in place (never reset to undelivered).
        self.assertEqual(len(self.inbox_rows(good)), 1)
        self.assertTrue(os.path.exists(self.job_path(bad)))


class HandoffGateTest(unittest.TestCase):
    """Idempotency is controller-scoped; primary exclusion and the duplicate-work
    gate still cover every handoff submission path."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-gate-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=60, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def submit(self, key, controller=None, *extra):
        args = ["queue", "submit", "--model",
                "models/gemini-flash-lite-latest", "--prompt", "gate test",
                "--no-start", "--idempotency-key", key, "--json"]
        if controller:
            args += ["--controller", controller]
        p = self.run_router(*(args + list(extra)))
        return p

    def job_file(self, job_id):
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path) as f:
            return json.load(f)

    def test_same_key_different_controller_not_deduped(self):
        first = self.submit("K", controller="wsA/sess1")
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.submit("K", controller="wsB/sess2")
        self.assertEqual(second.returncode, 0, second.stderr)
        payload = json.loads(second.stdout)
        self.assertNotIn("deduplicated", payload)
        self.assertNotEqual(payload["id"], json.loads(first.stdout)["id"])

    def test_same_key_same_controller_replays_original(self):
        first = self.submit("K", controller="wsA/sess1")
        self.assertEqual(first.returncode, 0, first.stderr)
        job_id = json.loads(first.stdout)["id"]
        second = self.submit("K", controller="wsA/sess1")
        self.assertEqual(second.returncode, 0, second.stderr)
        payload = json.loads(second.stdout)
        self.assertTrue(payload.get("deduplicated"))
        self.assertEqual(payload["id"], job_id)
        # The original envelope is returned unchanged.
        job = self.job_file(job_id)
        self.assertEqual(job["handoff"]["controller"], "wsA/sess1")
        self.assertEqual(job["handoff"]["delivery_state"], "waiting")

    def test_handoff_submit_refuses_primary_model(self):
        p = self.run_router(
            "queue", "submit", "--model", "models/gemini-flash-lite-latest",
            "--prompt", "primary test", "--no-start", "--controller",
            "ws/s", "--json",
            env={"MODEL_ROUTER_PRIMARY_MODEL": "models/gemini-flash-lite-latest"})
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "primary_model")

    def test_handoff_fallback_refuses_primary_as_fallback(self):
        p = self.run_router(
            "queue", "submit", "--model", "models/gemini-flash-lite-latest",
            "--fallback-models", "models/gemini-3.5-flash",
            "--prompt", "primary fallback test", "--no-start",
            "--controller", "ws/s", "--json",
            env={"MODEL_ROUTER_PRIMARY_MODEL": "models/gemini-3.5-flash"})
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "primary_model")

    def test_duplicate_work_gate_still_blocks(self):
        a = self.run_router("announce", "--event", "start",
                            "--task", "dup handoff task", "--workspace", "A")
        self.assertEqual(a.returncode, 0, a.stderr)
        b = self.run_router("interact", "--task", "dup handoff task",
                            "--workspace", "B", "--no-start", "--json")
        self.assertEqual(b.returncode, 3, b.stdout + b.stderr)
        self.assertIn("duplicate", (b.stderr or "").lower())


class FinalReviewFixTest(unittest.TestCase):
    """Regression tests for the final whole-branch review's core findings
    (I7, I8, I3, I1-ordering, I4, C3a, I6b). Each test reproduces a confirmed
    defect before its fix lands."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-finalfix-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=60, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def job_path(self, job_id):
        return os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")

    def load_job(self, job_id):
        with open(self.job_path(job_id)) as f:
            return json.load(f)

    def save_job(self, job_id, job):
        with open(self.job_path(job_id), "w") as f:
            json.dump(job, f)

    def submit_handoff(self, *extra):
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "final fix test", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json",
                            *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)["id"]

    def ready_handoff(self):
        job_id = self.submit_handoff()
        c = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(c.returncode, 0, c.stderr)
        return job_id

    # --- I7: dedupe and envelope must resolve the controller identically ---

    def test_explicit_workspace_dedupe_matches_envelope_controller(self):
        args = ("queue", "submit", "--model",
                "models/gemini-flash-lite-latest", "--prompt", "ws key test",
                "--no-start", "--workspace", "ExplicitWS", "--delivery",
                "notify", "--idempotency-key", "WK", "--json")
        first = self.run_router(*args)
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.run_router(*args)
        self.assertEqual(second.returncode, 0, second.stderr)
        payload = json.loads(second.stdout)
        self.assertTrue(payload.get("deduplicated"),
                        "same key + same explicit workspace must dedupe")
        job = self.load_job(json.loads(first.stdout)["id"])
        self.assertEqual(job["handoff"]["controller"], "ExplicitWS",
                         "envelope controller must equal the dedupe identity")

    # --- I8: recovery serializes under the lock and guards terminal status ---

    def test_recovery_skips_expired_claim_on_nonterminal_job(self):
        job_id = self.submit_handoff()
        job = self.load_job(job_id)
        past = (datetime.now(timezone.utc) - timedelta(hours=1)).isoformat()
        job["handoff"].update(delivery_state="claimed", claim_token="t",
                              claim_expires=past)
        self.save_job(job_id, job)
        inbox_path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        if os.path.exists(inbox_path):
            os.remove(inbox_path)
        p = self.run_router("queue", "inbox", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        rows = []
        if os.path.exists(inbox_path):
            with open(inbox_path) as f:
                rows = json.load(f)
        self.assertEqual([r for r in rows if r.get("job_id") == job_id], [],
                         "a non-terminal job with an expired claim is not a completion")

    # --- I3 + I1: claim fails closed on unknown states; controller checked first ---

    def test_claim_unknown_delivery_state_fails_closed(self):
        job_id = self.ready_handoff()
        job = self.load_job(job_id)
        job["handoff"]["delivery_state"] = "delivered-corrupt"
        self.save_job(job_id, job)
        p = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "ws/sess", "--json")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "not_claimable")

    def test_delivered_claim_checks_controller_before_skip(self):
        job_id = self.ready_handoff()
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)
        p = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "other/ws", "--json")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "controller_mismatch")

    # --- I4: retrying delivered work creates a new handoff with retry_of ---

    def test_retry_of_delivered_handoff_creates_new_job(self):
        job_id = self.ready_handoff()
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)
        r = self.run_router("queue", "retry", "--id", job_id,
                            "--no-start")
        self.assertEqual(r.returncode, 0, r.stderr)
        new_id = json.loads(r.stdout)["id"]
        self.assertNotEqual(new_id, job_id,
                            "delivered work retries as a NEW handoff")
        new_job = self.load_job(new_id)
        self.assertEqual(new_job["status"], "queued")
        self.assertEqual(new_job["handoff"]["delivery_state"], "waiting")
        self.assertEqual(new_job.get("retry_of"), job_id)
        old_job = self.load_job(job_id)
        self.assertEqual(old_job["handoff"]["delivery_state"], "delivered",
                         "the delivered record stays immutable")

    def _deliver(self, job_id):
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)

    def test_retry_of_delivered_handoff_owns_its_payload_copy(self):
        job_id = self.ready_handoff()
        self._deliver(job_id)
        original = self.load_job(job_id).get("prompt_file")
        self.assertTrue(original and os.path.exists(original))
        r = self.run_router("queue", "retry", "--id", job_id,
                            "--no-start")
        self.assertEqual(r.returncode, 0, r.stderr)
        new_id = json.loads(r.stdout)["id"]
        clone = self.load_job(new_id)
        copied = clone.get("prompt_file")
        self.assertNotEqual(copied, original,
                            "retry clone must not share the original payload")
        self.assertFalse(clone.get("cancel_requested"))
        self.assertIsNone(clone.get("cancel_requested_by"),
                          "retry clone must not inherit the old cancel owner")
        with open(original, encoding="utf-8") as f:
            expected = f.read()
        with open(copied, encoding="utf-8") as f:
            self.assertEqual(f.read(), expected)
        os.remove(original)
        self.assertTrue(os.path.exists(copied),
                        "purging the original payload must not break the retry")

    def test_retry_payload_copy_failure_fails_cleanly(self):
        job_id = self.ready_handoff()
        self._deliver(job_id)
        job = self.load_job(job_id)
        job["body_file"] = os.path.join(self.tmp, "missing-body.json")
        self.save_job(job_id, job)
        bodies = os.path.join(self.tmp, "state", "queue", "bodies")
        before = set(os.listdir(bodies))
        jobs_dir = os.path.join(self.tmp, "state", "queue", "jobs")
        jobs_before = set(os.listdir(jobs_dir))
        r = self.run_router("queue", "retry", "--id", job_id,
                            "--no-start")
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertEqual(json.loads(r.stderr)["error"],
                         "queue_retry_payload")
        self.assertEqual(set(os.listdir(bodies)), before,
                         "a partial retry payload copy must be cleaned up")
        self.assertEqual(set(os.listdir(jobs_dir)), jobs_before,
                         "a failed retry must not create a clone")

    # --- C3a: ack clears the derived inbox hint for that job ---

    def test_ack_clears_inbox_hint(self):
        job_id = self.ready_handoff()
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)
        inbox_path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        rows = []
        if os.path.exists(inbox_path):
            with open(inbox_path) as f:
                rows = json.load(f)
        self.assertEqual([r for r in rows if r.get("job_id") == job_id], [],
                         "the delivered hint is removed so it cannot starve the window")

    # --- I2: interact preserves the child's structured failure kind ---

    def test_interact_preserves_primary_refusal_kind(self):
        p = self.run_router("interact", "--task",
                            "primary refusal passthrough", "--model",
                            "models/gemini-flash-lite-latest", "--no-start",
                            "--controller", "ws/sess", "--json",
                            env={"MODEL_ROUTER_PRIMARY_MODEL":
                                 "models/gemini-flash-lite-latest"})
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        err = json.loads(p.stderr)
        self.assertEqual(err["error"], "primary_model",
                         "clients must see the real refusal kind, not a wrapper")

    # --- I6b: interact surfaces the handoff envelope (fallback marker path) ---

    def test_interact_payload_carries_handoff_envelope(self):
        p = self.run_router("interact", "--task", "envelope passthrough",
                            "--model", "models/gemini-flash-lite-latest",
                            "--no-start", "--controller", "ws/sess",
                            "--delivery", "push", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        handoff = payload.get("handoff") or {}
        self.assertEqual(handoff.get("requested_delivery"), "push")
        kinds = [e.get("kind") for e in handoff.get("events", [])]
        self.assertIn("fallback", kinds,
                      "unavailable push must be recorded so Swift can mark it")


# --- C0 Task 1: atomic queue idempotency (check+insert under one lock) ---

class IdempotencyAtomicTest(unittest.TestCase):
    """Deterministically drives the check+insert interleaving to prove atomicity.

    Pre-fix the dedupe scan and the insert are two separate lock scopes, so two
    submitters can both pass the scan and create two jobs for one key. The fix
    keeps check+insert under one lock. We hold submitter-1 mid-gap (patched
    _write_private) and prove only one durable job survives.
    """
    def test_concurrent_same_key_yields_exactly_one_job(self):
        tmp = tempfile.mkdtemp(prefix="router-atomic-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)

        key = "k-" + os.urandom(8).hex()
        def ns(**kw):
            base = dict(model="models/gemini-flash-latest", prompt="same task",
                        body_file=None, prompt_file=None, fallback_models="",
                        max_output_tokens=None, approval_topic=None, priority="normal",
                        max_attempts=3, timeout=600, retry_backoff=10.0,
                        delivery=None, workspace=None, no_start=True, workers=1,
                        json=False)
            base.update(kw)
            return types.SimpleNamespace(**base)

        first = {"n": 0}
        entered = threading.Event()
        gate = threading.Event()
        orig = mod._write_private
        glock = threading.Lock()
        def gated(path, text):
            with glock:
                first["n"] += 1
                is_first = first["n"] == 1
            if is_first:
                entered.set()
                gate.wait(timeout=20)
            return orig(path, text)
        mod._write_private = gated

        t1 = threading.Thread(target=mod.cmd_queue_submit,
                              args=(ns(idempotency_key=key, controller="ws/test"),))
        t2 = threading.Thread(target=mod.cmd_queue_submit,
                              args=(ns(idempotency_key=key, controller="ws/test"),))
        t1.start()
        self.assertTrue(entered.wait(timeout=20), "submitter 1 should reach the gap")
        t2.start()
        # Hold submitter 1 in the gap so submitter 2 scans before it commits:
        # pre-fix submitter 2 passes its scan (no job yet) and inserts a 2nd job;
        # post-fix submitter 2 blocks on the single lock submitter 1 holds.
        time.sleep(0.5)
        gate.set()
        t1.join(timeout=30)
        t2.join(timeout=30)
        self.assertFalse(t1.is_alive(), "submitter 1 must finish")
        self.assertFalse(t2.is_alive(), "submitter 2 must finish")

        jobs = mod.queue_all()
        matches = [j for j in jobs if j.get("idempotency_key") == key]
        self.assertEqual(len(matches), 1,
                         "atomic check+insert yields exactly one durable job")

    def _load_router(self, tmp):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_atomic_" + os.urandom(4).hex(), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod


# --- C0 Task 2: refresh/probe must never mutate the signed registry ---

class RegistryMutabilityTest(unittest.TestCase):
    """The signed registry.json is static policy and must be byte-unchanged by any
    refresh/probe/merge. Dynamic discoveries go to a state overlay the strict
    loader merges at read time.
    """
    def _load_router_copy(self, tmp):
        # Copy router.py + registry.json into tmp so REGISTRY_PATH points at the
        # copy (the signed real file is never touched by this test).
        shutil.copy(os.path.join(ROOT, "router.py"), os.path.join(tmp, "router.py"))
        shutil.copy(os.path.join(ROOT, "registry.json"), os.path.join(tmp, "registry.json"))
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_regmut_" + os.urandom(4).hex(), os.path.join(tmp, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def test_merge_registry_does_not_mutate_signed_registry(self):
        tmp = tempfile.mkdtemp(prefix="router-regmut-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router_copy(tmp)
        with open(mod.REGISTRY_PATH, "rb") as f:
            before = f.read()
        # An empty live catalog removes every current model: forces a write.
        result = mod._merge_registry([], {}, dry_run=False)
        with open(mod.REGISTRY_PATH, "rb") as f:
            after = f.read()
        self.assertTrue(result["removed"], "fixture should produce a removal")
        self.assertEqual(before, after,
                         "merged discovery, not the signed registry")
        # The discovery must be visible through the strict loader's overlay.
        ov = mod.load_discovery_overlay()
        self.assertIn("gemini", ov.get("providers", {}), "overlay holds the catalog")
        self.assertEqual(mod.load_registry_strict()["gemini"]["models"], [],
                         "strict loader reflects the overlay")

    def test_overlay_does_not_override_signed_policy(self):
        tmp = tempfile.mkdtemp(prefix="router-regmut-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router_copy(tmp)
        # Signed registry policy: this model is paid.
        with open(mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        reg["gemini"] = {"models": [
            {"name": "models/policy-model", "tier": "paid"}]}
        with open(mod.REGISTRY_PATH, "w", encoding="utf-8") as f:
            json.dump(reg, f)
        # A stale discovery overlay claims it is free.
        mod.save_discovery_overlay({"version": 1,
                                    "updated": mod.pacific_today(),
                                    "providers": {"gemini": {"models": [
                                        {"name": "models/policy-model",
                                         "tier": "free",
                                         "family": "gemini-flash"}]}}})
        merged = mod.load_registry_strict()
        m = next(x for x in merged["gemini"]["models"]
                 if x["name"] == "models/policy-model")
        self.assertEqual(m["tier"], "paid",
                         "signed policy wins over the overlay")


# --- C0 Task 3: locked + fenced runner recovery ---

class RunnerRecoveryFencingTest(unittest.TestCase):
    def _load_router(self, tmp):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_rec_" + os.urandom(4).hex(), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def _seed_running(self, mod, **fields):
        jid = "q" + os.urandom(4).hex()
        job = {"id": jid, "status": "running", "attempts": 0,
               "max_attempts": 3, "pid": None, "heartbeat": None,
               "updated": mod.now_iso()}
        job.update(fields)
        mod.queue_save(job)
        return jid

    def test_recovery_does_not_requeue_when_worker_survives(self):
        tmp = tempfile.mkdtemp(prefix="router-rec-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        # pid=1 is not a router worker: _terminate_worker returns False (survives).
        jid = self._seed_running(mod, pid=1)
        mod._reconcile_running_on_start()
        job = mod.queue_load(jid) or {}
        self.assertEqual(job["status"], "failed",
                         "un-stoppable worker: terminal, never requeued")

    def test_recovery_does_not_overwrite_concurrent_cancel(self):
        tmp = tempfile.mkdtemp(prefix="router-rec-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        jid = self._seed_running(mod, pid=1, cancel_requested=True)
        mod._reconcile_running_on_start()
        job = mod.queue_load(jid) or {}
        self.assertEqual(job["status"], "cancelled",
                         "recovery honors an in-flight cancel, not a requeue")

    def test_stale_worker_commit_is_fenced(self):
        tmp = tempfile.mkdtemp(prefix="router-rec-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        # A running job owned by pid 111.
        jid = self._seed_running(mod, pid=111)
        # A now-stale worker (different pid) must not commit over the job.
        stale = mod._queue_update(jid, expected_pid=999, status="succeeded",
                                  result={"reply": "stale"},
                                  finished=mod.now_iso(), pid=None)
        self.assertIsNone(stale, "stale worker write is discarded")
        job = mod.queue_load(jid) or {}
        self.assertEqual(job.get("status"), "running", "job unchanged")
        self.assertNotIn("result", job)
        # The owning worker can commit normally.
        ok = mod._queue_update(jid, expected_pid=111, status="succeeded",
                               result={"reply": "ok"},
                               finished=mod.now_iso(), pid=None)
        self.assertIsNotNone(ok)
        job = mod.queue_load(jid) or {}
        self.assertEqual(job.get("status"), "succeeded")
        self.assertEqual(job.get("result", {}).get("reply"), "ok")

    def test_recovery_requeues_dead_worker(self):
        tmp = tempfile.mkdtemp(prefix="router-rec-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        # A subprocess that ran and was reaped is confirmed dead (ESRCH).
        p = subprocess.Popen([sys.executable, "-c", "pass"])
        p.wait()
        jid = self._seed_running(mod, pid=p.pid)
        mod._reconcile_running_on_start()
        job = mod.queue_load(jid) or {}
        self.assertEqual(job.get("status"), "queued",
                         "a confirmed-dead worker is requeued, not failed")


# --- C1 Task 1: schedule / hold verb (run_after first-class) ---

class _Harness(unittest.TestCase):
    """Router subprocess harness without RouterTest's own test methods, so a
    subclass does not re-run RouterTest's inherited tests (getTestCaseNames
    collects inherited test_* methods, which inflates the full suite and slows
    every run)."""
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-c1-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        self.registry = os.path.join(self.tmp, "registry.json")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        shutil.copy(os.path.join(ROOT, "registry.json"), self.registry)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy", "paid_enabled": True}, f)
        # Privacy/selection tests need a reachable local server; CI has no
        # LM Studio. Serve a stub /v1/models instead of depending on a live one.
        self.models_stub = _ModelsStub()
        self.models_stub.__enter__()
        self.addCleanup(self.models_stub.__exit__, None, None, None)
        seed_local_inventory(self.tmp)

    def set_registry(self, **changes):
        with open(self.registry) as f:
            data = json.load(f)
        data.update(changes)
        with open(self.registry, "w") as f:
            json.dump(data, f, indent=2)

    def set_api_base(self, port):
        with open(self.router) as f:
            text = f.read()
        text = text.replace(
            'API_BASE = "https://generativelanguage.googleapis.com/v1beta/models"',
            'API_BASE = "http://127.0.0.1:%d/v1beta/models"' % port)
        with open(self.router, "w") as f:
            f.write(text)

    def run_router(self, *args, timeout=30, env=None):
        run_env = clean_env()
        run_env.setdefault("COWCAT_AI_LOCAL_INVENTORY_FIXTURE", "1")
        run_env.setdefault(
            "LMSTUDIO_BASE_URL",
            "http://127.0.0.1:%d/v1" % self.models_stub.port)
        if env:
            run_env.update(env)
        return subprocess.run([sys.executable, self.router] + list(args),
                              cwd=self.tmp, capture_output=True, text=True,
                              timeout=timeout, env=run_env)


class QueueMobileFlagTest(_Harness):
    def test_mobile_queue_submit_records_marker_without_capping_job(self):
        p = self.run_router("queue", "submit",
                            "--model", "models/gemini-flash-latest",
                            "--prompt", "hi", "--mobile",
                            "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        g = self.run_router("queue", "get", "--id", jid, "--json")
        self.assertEqual(g.returncode, 0, g.stderr)
        job = json.loads(g.stdout)
        self.assertTrue(job["mobile"])
        self.assertIsNone(job["max_output_tokens"],
                          "the hosted cap must be resolved at job execution")

    def test_mobile_env_marks_queue_job(self):
        p = self.run_router("queue", "submit",
                            "--model", "models/gemini-flash-latest",
                            "--prompt", "hi", "--no-start", "--json",
                            env={"COWCAT_AI_MOBILE_MODE": "1"})
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        job = json.loads(self.run_router(
            "queue", "get", "--id", jid, "--json").stdout)
        self.assertTrue(job["mobile"])


class LanTimeoutDefaultTest(_Harness):
    """LAN/local models get a much longer default timeout than hosted ones.
    An explicit --timeout always wins."""
    LOCAL = "local:lmstudio-community/Qwen3-14B-MLX-4bit"
    HOSTED = "models/gemini-flash-latest"

    def _submit(self, model, *extra, env=None):
        p = self.run_router("queue", "submit", "--model", model,
                            "--prompt", "hi", "--no-start", "--json",
                            *extra, env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_lan_model_default_is_long(self):
        job = self._submit(self.LOCAL)
        self.assertEqual(job["timeout"], 3600)
        self.assertFalse(job["timeout_explicit"])

    def test_hosted_model_default_stays_600(self):
        job = self._submit(self.HOSTED)
        self.assertEqual(job["timeout"], 600)
        self.assertFalse(job["timeout_explicit"])

    def test_explicit_timeout_wins_for_lan(self):
        job = self._submit(self.LOCAL, "--timeout", "42")
        self.assertEqual(job["timeout"], 42)
        self.assertTrue(job["timeout_explicit"])

    def test_interact_lan_job_inherits_long_default(self):
        p = self.run_router("interact", "--task", "t", "--model", self.LOCAL,
                            "--prompt", "hi", "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["job_id"]
        g = self.run_router("queue", "get", "--id", jid, "--json")
        self.assertEqual(g.returncode, 0, g.stderr)
        self.assertEqual(json.loads(g.stdout)["timeout"], 3600)

    def test_claim_recomputes_default_timeout_from_current_env(self):
        job = self._submit(self.LOCAL)
        mod = load_router_module(self.tmp, "router_claim_lan_%d" % id(self))
        old = os.environ.get("COWCAT_AI_LAN_TIMEOUT")
        os.environ["COWCAT_AI_LAN_TIMEOUT"] = "86400"
        try:
            claimed = mod._queue_claim()
            self.assertIsNotNone(claimed)
            self.assertEqual(claimed["id"], job["id"])
            self.assertEqual(claimed["timeout"], 86400)
        finally:
            if old is None:
                os.environ.pop("COWCAT_AI_LAN_TIMEOUT", None)
            else:
                os.environ["COWCAT_AI_LAN_TIMEOUT"] = old
        explicit = self._submit(self.HOSTED, "--timeout", "42")
        os.environ["COWCAT_AI_LAN_TIMEOUT"] = "86400"
        try:
            second = mod._queue_claim()
            self.assertIsNotNone(second)
            self.assertEqual(second["id"], explicit["id"])
            self.assertEqual(second["timeout"], 42)
        finally:
            if old is None:
                os.environ.pop("COWCAT_AI_LAN_TIMEOUT", None)
            else:
                os.environ["COWCAT_AI_LAN_TIMEOUT"] = old

    def test_env_raises_lan_default_without_touching_hosted(self):
        env = {"COWCAT_AI_LAN_TIMEOUT": "86400"}
        self.assertEqual(self._submit(self.LOCAL, env=env)["timeout"], 86400)
        self.assertEqual(self._submit(self.HOSTED, env=env)["timeout"], 600)

    def test_env_value_is_clamped_to_supported_range(self):
        high = self._submit(self.LOCAL,
                            env={"COWCAT_AI_LAN_TIMEOUT": "99999999"})
        self.assertEqual(high["timeout"], 604800)
        low = self._submit(self.LOCAL, env={"COWCAT_AI_LAN_TIMEOUT": "5"})
        self.assertEqual(low["timeout"], 60)

    def test_explicit_timeout_is_clamped_to_max(self):
        job = self._submit(self.LOCAL, "--timeout", "9999999")
        self.assertEqual(job["timeout"], 604800)
        self.assertTrue(job["timeout_explicit"])

    def test_autoswitch_to_lan_recomputes_default_timeout(self):
        """A hosted job that autoswitches onto a LAN model must get the LAN
        default, not stay capped at the hosted 600 s. An explicit timeout is
        never overwritten."""
        with StubServer(mode="openai_fail_once") as server:
            self.set_api_base(server.port)
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port,
                   "COWCAT_AI_LAN_TIMEOUT": "86400"}
            p = self.run_router(
                "queue", "submit", "--model", self.HOSTED,
                "--prompt", "autoswitch timeout",
                "--dispatch-task", "autoswitch timeout",
                "--fallback-models", self.LOCAL,
                "--no-start", "--retry-backoff", "30",
                "--max-attempts", "2", "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            job_id = json.loads(p.stdout)["id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "2", timeout=240,
                                  env=env)
            self.assertEqual(run.returncode, 0, run.stderr)
            payload = json.loads(self.run_router(
                "queue", "get", "--id", job_id, "--json").stdout)
            self.assertEqual(payload["status"], "succeeded",
                             payload.get("error"))
            self.assertEqual(payload["model"], self.LOCAL)
            self.assertEqual(payload["timeout"], 86400)
            self.assertFalse(payload.get("timeout_explicit"))

    def test_autoswitch_preserves_explicit_timeout(self):
        with StubServer(mode="openai_fail_once") as server:
            self.set_api_base(server.port)
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port,
                   "COWCAT_AI_LAN_TIMEOUT": "86400"}
            p = self.run_router(
                "queue", "submit", "--model", self.HOSTED,
                "--prompt", "autoswitch explicit",
                "--dispatch-task", "autoswitch explicit",
                "--fallback-models", self.LOCAL,
                "--no-start", "--retry-backoff", "30",
                "--max-attempts", "2", "--timeout", "42",
                "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            job_id = json.loads(p.stdout)["id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "2", timeout=240,
                                  env=env)
            self.assertEqual(run.returncode, 0, run.stderr)
            payload = json.loads(self.run_router(
                "queue", "get", "--id", job_id, "--json").stdout)
            self.assertEqual(payload["status"], "succeeded",
                             payload.get("error"))
            self.assertEqual(payload["model"], self.LOCAL)
            self.assertEqual(payload["timeout"], 42)
            self.assertTrue(payload.get("timeout_explicit"))


class LocalLivePolicyTest(_Harness):
    """A verified-empty local inventory means LM Studio has no chat model.
    Dispatch and call must say so instead of routing a guaranteed 400."""
    LOCAL = "local:lmstudio-community/Qwen3-14B-MLX-4bit"

    def _inventory(self, entries, verified=True):
        state = os.path.join(self.tmp, "state")
        os.makedirs(state, exist_ok=True)
        inv = {"generated": datetime.now().astimezone().isoformat(),
               "entries": entries}
        if verified:
            inv["verified"] = True
        with open(os.path.join(state, "local_inventory.json"), "w") as f:
            json.dump(inv, f)

    def test_verified_empty_inventory_blocks_local_call(self):
        self._inventory([])
        p = self.run_router("openai-call", "--model", self.LOCAL,
                            "--prompt", "hi", "--json")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("no local chat model", p.stdout + p.stderr)

    def test_dispatch_rejects_local_models_as_not_loaded(self):
        self._inventory([])
        p = self.run_router("dispatch", "--task",
                            "write a small python function", "--privacy",
                            "this-device", "--json")
        payload = json.loads(p.stdout or p.stderr)
        rejected = payload.get("rejected") or {}
        self.assertEqual(rejected.get(self.LOCAL),
                         "no local chat model loaded")

    def test_verified_empty_inventory_is_empty_live_set(self):
        self._inventory([])
        mod = load_router_module(
            self.tmp, "router_live_verified_%d" % id(self))
        self.assertEqual(mod._live_local_models(), set())

    def test_unverified_empty_inventory_keeps_fail_open(self):
        """Hand-written fixtures without `verified` keep the old fail-open."""
        self._inventory([], verified=False)
        mod = load_router_module(
            self.tmp, "router_live_unverified_%d" % id(self))
        self.assertIsNone(mod._live_local_models())


class StaleErrorDisplayTest(_Harness):
    """A running/queued job has no current error: the previous attempt's
    failure is kept as last_error, and human output never prints it as if it
    were happening now."""
    MODEL = "models/gemini-flash-lite-latest"

    def _write_job(self, job):
        jobs_dir = os.path.join(self.tmp, "state", "queue", "jobs")
        os.makedirs(jobs_dir, exist_ok=True)
        with open(os.path.join(jobs_dir, job["id"] + ".json"), "w") as f:
            json.dump(job, f)

    def _job(self, status, error="http_400: stale first-hop failure"):
        return {"id": "qstale1", "status": status,
                "created": "2026-12-24T10:00:00-08:00",
                "updated": "2026-12-24T10:01:00-08:00",
                "model": self.MODEL, "provider": "gemini",
                "error": error, "result": None, "events": []}

    def test_queue_get_hides_error_while_running(self):
        self._write_job(self._job("running"))
        p = self.run_router("queue", "get", "--id", "qstale1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("stale first-hop failure", p.stdout)

    def test_queue_get_shows_error_when_failed(self):
        self._write_job(self._job("failed"))
        p = self.run_router("queue", "get", "--id", "qstale1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("stale first-hop failure", p.stdout)

    def test_queue_status_hides_error_while_running(self):
        self._write_job(self._job("running"))
        p = self.run_router("queue", "status")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("stale first-hop failure", p.stdout)

    def test_queue_status_shows_error_when_failed(self):
        self._write_job(self._job("failed"))
        p = self.run_router("queue", "status")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("stale first-hop failure", p.stdout)

    def test_claim_moves_stale_error_to_last_error(self):
        job = {"id": "qstale2", "status": "queued",
               "created": "2026-12-24T10:00:00-08:00",
               "updated": "2026-12-24T10:00:00-08:00",
               "model": self.MODEL, "provider": "gemini", "family": "gemini",
               "attempts": 1, "max_attempts": 3,
               "model_chain": [self.MODEL], "model_index": 0,
               "error": "http_400: stale first-hop failure", "events": []}
        self._write_job(job)
        spec = importlib.util.spec_from_file_location(
            "router_stale_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        claimed = mod._queue_claim()
        self.assertIsNotNone(claimed)
        self.assertIsNone(claimed["error"])
        self.assertEqual(claimed["last_error"],
                         "http_400: stale first-hop failure")
        with open(os.path.join(self.tmp, "state", "queue", "jobs",
                               "qstale2.json")) as f:
            stored = json.load(f)
        self.assertIsNone(stored["error"])
        self.assertEqual(stored["last_error"],
                         "http_400: stale first-hop failure")


class CodeThinkingDefaultTest(_Harness):
    """Master dispatcher rule: code dispatches default to no thinking.
    Explicit --thinking-budget / --no-thinking always wins."""
    CODE_PROMPT = "Review this swift function for bugs and return findings"
    CHAT_PROMPT = "Summarize this paragraph in two sentences"
    LOCAL = "local:lmstudio-community/Qwen3-14B-MLX-4bit"

    def _submit(self, *args):
        p = self.run_router("queue", "submit", "--no-start", "--json", *args)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_queue_code_task_defaults_to_no_thinking(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CODE_PROMPT)
        self.assertEqual(job["task_class"], "code")
        self.assertEqual(job["thinking_budget"], 0)
        self.assertFalse(job["thinking_explicit"])

    def test_queue_chat_task_keeps_model_default(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CHAT_PROMPT)
        self.assertIsNone(job["thinking_budget"])
        self.assertFalse(job["thinking_explicit"])

    def test_explicit_thinking_budget_overrides_code_default(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CODE_PROMPT,
                           "--thinking-budget", "512")
        self.assertEqual(job["thinking_budget"], 512)
        self.assertTrue(job["thinking_explicit"])

    def test_no_thinking_flag_forces_off_for_chat(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CHAT_PROMPT, "--no-thinking")
        self.assertEqual(job["thinking_budget"], 0)
        self.assertTrue(job["thinking_explicit"])

    def test_prompt_file_code_is_classified_even_with_generic_task(self):
        path = os.path.join(self.tmp, "packet.md")
        with open(path, "w") as f:
            f.write(self.CODE_PROMPT)
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt-file", path,
                           "--dispatch-task", "chunk 1/5")
        self.assertEqual(job["task_class"], "code")
        self.assertEqual(job["thinking_budget"], 0)

    def test_prompt_file_job_records_dispatch_task_fallback(self):
        path = os.path.join(self.tmp, "packet-nodispatch.md")
        with open(path, "w") as f:
            f.write(self.CODE_PROMPT)
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt-file", path)
        self.assertTrue(job["dispatch_task"].startswith("Review this swift"))
        self.assertEqual(job["thinking_budget"], 0)

    def test_batch_code_payloads_default_to_no_thinking(self):
        payload_dir = os.path.join(self.tmp, "packets")
        os.makedirs(payload_dir, exist_ok=True)
        with open(os.path.join(payload_dir, "1.md"), "w") as f:
            f.write(self.CODE_PROMPT)
        p = self.run_router("queue", "batch", "--payload-dir", payload_dir,
                            "--model", "models/gemini-3.5-flash",
                            "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["jobs"][0]["thinking_budget"], 0)
        self.assertTrue(out["jobs"][0]["thinking_default"])

    def test_batch_explicit_budget_overrides_code_default(self):
        payload_dir = os.path.join(self.tmp, "packets2")
        os.makedirs(payload_dir, exist_ok=True)
        with open(os.path.join(payload_dir, "1.md"), "w") as f:
            f.write(self.CODE_PROMPT)
        p = self.run_router("queue", "batch", "--payload-dir", payload_dir,
                            "--model", "models/gemini-3.5-flash",
                            "--thinking-budget", "256",
                            "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["jobs"][0]["thinking_budget"], 256)
        self.assertFalse(out["jobs"][0]["thinking_default"])

    def test_worker_command_passes_the_job_thinking_budget(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CODE_PROMPT)
        with open(os.path.join(self.tmp, "state", "queue", "jobs",
                               job["id"] + ".json")) as f:
            stored = json.load(f)
        mod = load_router_module(self.tmp,
                                 "router_think_cmd_%d" % id(self))
        cmd = mod._queue_job_command(stored)
        self.assertIn("--thinking-budget", cmd)
        self.assertEqual(cmd[cmd.index("--thinking-budget") + 1], "0")
        self.assertIn("--timeout", cmd)
        self.assertEqual(cmd[cmd.index("--timeout") + 1], "600")
        chat = self._submit("--model", "models/gemini-3.5-flash",
                            "--prompt", self.CHAT_PROMPT)
        with open(os.path.join(self.tmp, "state", "queue", "jobs",
                               chat["id"] + ".json")) as f:
            stored_chat = json.load(f)
        self.assertNotIn("--thinking-budget",
                         mod._queue_job_command(stored_chat))

    def test_claim_backfills_thinking_default_for_legacy_jobs(self):
        jobs_dir = os.path.join(self.tmp, "state", "queue", "jobs")
        os.makedirs(jobs_dir, exist_ok=True)
        legacy = {"id": "qlegacy1", "status": "queued",
                  "created": "2026-12-24T10:00:00-08:00",
                  "updated": "2026-12-24T10:00:00-08:00",
                  "model": "models/gemini-3.5-flash", "provider": "gemini",
                  "family": "gemini", "attempts": 0, "max_attempts": 3,
                  "model_chain": ["models/gemini-3.5-flash"], "model_index": 0,
                  "dispatch_task": "Review this swift function", "events": []}
        with open(os.path.join(jobs_dir, "qlegacy1.json"), "w") as f:
            json.dump(legacy, f)
        mod = load_router_module(self.tmp, "router_legacy_think_%d" % id(self))
        claimed = mod._queue_claim()
        self.assertIsNotNone(claimed)
        self.assertEqual(claimed["task_class"], "code")
        self.assertEqual(claimed["thinking_budget"], 0)
        self.assertFalse(claimed["thinking_explicit"])

    def test_interact_reports_code_thinking_default(self):
        p = self.run_router("interact", "--task", "review swift code",
                            "--model", "models/gemini-3.5-flash",
                            "--prompt", "hi", "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["task_class"], "code")
        self.assertEqual(payload["thinking_budget"], 0)
        self.assertFalse(payload["thinking_explicit"])

    def test_dispatch_reports_thinking_recommendation(self):
        p = self.run_router("dispatch", "--task", self.CODE_PROMPT, "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["thinking_budget"], 0)
        self.assertTrue(payload["thinking_default"])
        q = self.run_router("dispatch", "--task", self.CHAT_PROMPT, "--json")
        self.assertEqual(q.returncode, 0, q.stderr)
        payload2 = json.loads(q.stdout)
        self.assertIsNone(payload2["thinking_budget"])
        self.assertFalse(payload2["thinking_default"])

    def test_openai_call_code_prompt_disables_thinking(self):
        with StubServer(mode="openai") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port,
                   "COWCAT_AI_WAKE_LOCAL_MODELS": "0"}
            p = self.run_router("openai-call", "--model", self.LOCAL,
                                "--prompt", self.CODE_PROMPT,
                                "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            body = json.loads(server.last_body)
            self.assertEqual(body.get("chat_template_kwargs"),
                             {"enable_thinking": False})
            self.assertEqual(json.loads(p.stdout)["thinking_budget"], 0)
            q = self.run_router("openai-call", "--model", self.LOCAL,
                                "--prompt", self.CHAT_PROMPT,
                                "--json", env=env)
            self.assertEqual(q.returncode, 0, q.stderr)
            self.assertNotIn("chat_template_kwargs",
                             json.loads(server.last_body))
            self.assertIsNone(json.loads(q.stdout)["thinking_budget"])

    def test_gemini_code_default_and_flash_lite_guard(self):
        with StubServer() as server:
            self.set_api_base(server.port)
            p = self.run_router("call", "--model", "models/gemini-3.5-flash",
                                "--prompt", self.CODE_PROMPT, "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            gc = json.loads(server.last_body).get("generationConfig") or {}
            self.assertEqual(gc.get("thinkingConfig"), {"thinkingBudget": 0})
            q = self.run_router("call", "--model",
                                "models/gemini-flash-lite-latest",
                                "--prompt", self.CODE_PROMPT, "--json")
            self.assertEqual(q.returncode, 0, q.stderr)
            gc2 = json.loads(server.last_body).get("generationConfig") or {}
            self.assertNotIn("thinkingConfig", gc2,
                             "flash-lite rejects thinkingBudget 0")


class QueueIdValidationTest(_Harness):
    """Queue ids are filenames joined into state/queue/jobs; a traversal id must
    never read or write a JSON file outside that folder."""

    def test_traversal_id_does_not_read_state_usage(self):
        state = os.path.join(self.tmp, "state")
        os.makedirs(state, exist_ok=True)
        with open(os.path.join(state, "usage.json"), "w") as f:
            json.dump({"days": {"2026-12-24": {"requests": 7}}}, f)
        p = self.run_router("queue", "get", "--id", "../../usage", "--json")
        self.assertNotEqual(p.returncode, 0)
        combined = p.stdout + p.stderr
        self.assertIn("no queue job", combined)
        self.assertNotIn("days", p.stdout)

    def test_traversal_id_rejected_by_updates_and_cancel(self):
        for verb in ("updates", "cancel"):
            p = self.run_router("queue", verb, "--id", "../../usage")
            self.assertNotEqual(p.returncode, 0, verb)
            self.assertIn("no queue job", p.stdout + p.stderr, verb)

    def test_valid_submitted_id_still_loads(self):
        p = self.run_router("queue", "submit",
                            "--model", "models/gemini-flash-latest",
                            "--prompt", "hi", "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        g = self.run_router("queue", "get", "--id", jid, "--json")
        self.assertEqual(g.returncode, 0, g.stderr)
        self.assertEqual(json.loads(g.stdout)["id"], jid)


class ScheduleVerbTest(_Harness):
    def _submit(self, *extra):
        return self.run_router("queue", "submit",
                               "--model", "models/gemini-flash-latest",
                               "--prompt", "x", "--no-start", "--json", *extra)

    def _job(self, jid):
        p = self.run_router("queue", "get", "--id", jid, "--json")
        return json.loads(p.stdout)

    def _claim_mod(self):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = self.tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_sched_" + os.urandom(4).hex(), self.router)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def test_at_schedule_is_not_claimed_early(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
        p = self._submit("--schedule", "at:" + future)
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        self.assertEqual(self._job(jid)["run_after"], future)
        mod = self._claim_mod()
        self.assertIsNone(mod._queue_claim(),
                          "a future-scheduled job is not claimable")
        # Once run_after passes, the job becomes claimable.
        job = mod.queue_load(jid)
        job["run_after"] = (datetime.now(timezone.utc)
                             - timedelta(minutes=1)).isoformat()
        mod.queue_save(job)
        claimed = mod._queue_claim()
        self.assertIsNotNone(claimed, "a due-scheduled job becomes claimable")
        self.assertEqual(claimed["id"], jid)

    def test_run_after_alias_holds(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
        p = self._submit("--run-after", future)
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        self.assertEqual(self._job(jid)["run_after"], future)

    def test_naive_future_schedule_is_aware_and_not_claimed_early(self):
        # A naive (tz-less) future ISO must be normalized to aware so _queue_claim
        # does not fail-open and run it immediately.
        naive_future = "2030-01-01T00:00:00"
        p = self._submit("--schedule", "at:" + naive_future)
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        stored = self._job(jid)["run_after"]
        self.assertNotEqual(stored, naive_future,
                            "naive schedule must be normalized to aware")
        self.assertIsNotNone(datetime.fromisoformat(stored).tzinfo,
                             "normalized schedule carries a tz")
        self.assertTrue("2030-01-01T00:00:00" != stored)
        mod = self._claim_mod()
        self.assertIsNone(mod._queue_claim(),
                          "a future-aware hold is not claimed early")

    def test_invalid_schedule_rejected(self):
        p = self._submit("--schedule", "at:not-a-time")
        self.assertNotEqual(p.returncode, 0,
                            "malformed schedule must be rejected")


# --- C1 Task 2: explicit privacy domain (this-device | trusted-LAN | wan-allowed) ---

class PrivacyDomainTest(_Harness):
    def _dispatch(self, *extra):
        p = self.run_router("dispatch", "--task", "summarize a document",
                            "--json", *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_this_device_rejects_wan(self):
        r = self._dispatch("--privacy", "this-device")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local")
        self.assertTrue(any("privacy" in v.lower()
                            for v in r["rejected"].values()),
                        "WAN candidates are privacy-rejected")

    def test_trusted_lan_rejects_wan(self):
        r = self._dispatch("--privacy", "trusted-LAN")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local",
                         "trusted-LAN stays on-device until A1 adds LAN peers")

    def test_wan_allowed_is_baseline(self):
        r = self._dispatch("--privacy", "wan-allowed")
        self.assertFalse(any("privacy" in v.lower()
                             for v in r["rejected"].values()),
                         "wan-allowed does not privacy-reject WAN")

    def test_private_only_alias_maps_to_this_device(self):
        r = self._dispatch("--private-only")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local",
                         "private_only keeps the same on-device-only behavior")

    def test_remote_local_model_rejected_this_device(self):
        with open(self.registry) as f:
            reg = json.load(f)
        reg["lmstudio-local"] = {"models": [
            {"id": "local:clean", "name": "local:clean", "api_model": "clean",
             "privacy": "local",
             "tier": "free", "family": "lmstudio-local",
             "capability_class": "standard"},
            {"id": "local:remotetest", "name": "local:remotetest",
             "api_model": "remotetest",
             "privacy": "remote", "tier": "free", "family": "lmstudio-local",
             "capability_class": "standard"}]}
        with open(self.registry, "w") as f:
            json.dump(reg, f)
        with open(os.path.join(self.tmp, "state", "local_inventory.json"),
                  "w") as f:
            json.dump({"generated": datetime.now(timezone.utc)
                       .astimezone().isoformat(),
                       "entries": [{"id": "local:clean",
                                    "api_model": "clean"},
                                   {"id": "local:remotetest",
                                    "api_model": "remotetest"}]}, f)
        r = self._dispatch("--privacy", "this-device")
        self.assertIn("local:remotetest", r["rejected"],
                      "an off-device (remote) local model is not on-device")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local",
                         "selection stays on-device under this-device")

    def test_policy_private_cannot_bypass_with_model(self):
        p = self.run_router("interact", "--task", "x", "--policy", "private",
                            "--model", "models/gemini-flash-latest",
                            "--no-start", "--json")
        self.assertNotEqual(p.returncode, 0,
                            "--policy private must not route a forced WAN model")
        self.assertIn("privacy", (p.stderr + p.stdout).lower())

    def test_escape_hatch_cannot_bypass_privacy(self):
        p = self.run_router("interact", "--task", "x", "--privacy", "this-device",
                            "--model", "models/gemini-flash-latest",
                            "--no-start", "--json")
        self.assertNotEqual(p.returncode, 0,
                            "a forced WAN model must not bypass a private domain")
        self.assertIn("privacy", (p.stderr + p.stdout).lower())


# --- C1 Task 3: priority cost-ladder override with hard-gate guard ---

class PriorityOverrideTest(_Harness):
    def _dispatch(self, *extra, env=None):
        p = self.run_router("dispatch", "--task", "summarize a document",
                            "--priority", "high", "--json", *extra, env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def _load_router(self, tmp):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_prio_" + os.urandom(4).hex(), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def test_priority_respects_run_after(self):
        tmp = tempfile.mkdtemp(prefix="router-prio-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        future = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
        past = (datetime.now(timezone.utc) - timedelta(minutes=1)).isoformat()
        # high-priority but not yet scheduled; normal-priority ready.
        mod.queue_save({"id": "qb", "status": "queued", "priority": "high",
                        "run_after": future, "attempts": 0, "max_attempts": 3,
                        "created": mod.now_iso(), "updated": mod.now_iso()})
        mod.queue_save({"id": "qa", "status": "queued", "priority": "normal",
                        "run_after": past, "attempts": 0, "max_attempts": 3,
                        "created": mod.now_iso(), "updated": mod.now_iso()})
        claimed = mod._queue_claim()
        self.assertEqual(claimed["id"], "qa",
                         "a future high-priority job does not jump a ready normal one")

    def test_priority_does_not_bypass_billing_gate(self):
        # billing_active off (default): a paid/gated gemini is NOT admitted at
        # high priority. The specific hard gate that fires (billing or quota)
        # is incidental; the guarantee is it is refused, not lifted by priority.
        r = self._dispatch()
        self.assertIn("models/gemini-pro-latest", r["rejected"],
                      "priority must not admit a paid/gated model without billing")

    def test_priority_admits_paid_rung_with_billing(self):
        self.set_registry(**{"billing_active": True})
        r = self._dispatch()
        reason = r["rejected"].get("models/gemini-pro-latest") or ""
        self.assertNotIn("billing", reason.lower(),
                         "priority + billing may use a paid/gated rung")

    def test_priority_does_not_bypass_primary(self):
        r = self._dispatch(env={"MODEL_ROUTER_PRIMARY_MODEL":
                                "models/gemini-flash-latest"})
        reason = r["rejected"].get("models/gemini-flash-latest") or ""
        self.assertIn("primary", reason.lower(),
                      "priority must not bypass primary exclusion")


# --- C1 Task 4: stdin/file transport for large interact payloads (no argv) ---

class InteractLargePayloadTest(_Harness):
    def _load_router(self, tmp):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_ip_" + os.urandom(4).hex(), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def _ns(self, **kw):
        base = dict(model="models/gemini-flash-latest", prompt=None,
                    prompt_file=None, body_file=None, task="t", schedule=None,
                    privacy=None, private_only=False, policy="balanced",
                    complexity="medium", risk="normal", needs=None, workspace=None,
                    priority="normal", max_output_tokens=None, max_attempts=3,
                    timeout=600, retry_backoff=10.0, idempotency_key=None,
                    controller=None, delivery=None, no_start=True, workers=1,
                    json=True, mobile=False, prompt_stdin=False)
        base.update(kw)
        return types.SimpleNamespace(**base)

    def _capture(self, mod):
        captured = {}
        orig = mod.subprocess.run
        def fake(qargs, **kw):
            captured["qargs"] = qargs
            if "--prompt-file" in qargs:
                pf = qargs[qargs.index("--prompt-file") + 1]
                try:
                    with open(pf, "r", encoding="utf-8") as f:
                        captured["prompt"] = f.read()
                except OSError:
                    captured["prompt"] = None
            return types.SimpleNamespace(
                returncode=0, stderr="",
                stdout=json.dumps({"id": "qfak", "status": "queued",
                                   "handoff": None}))
        mod.subprocess.run = fake
        old = os.environ.get("COWCAT_AI_WAKE_LOCAL_MODELS")
        os.environ["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        self.addCleanup(setattr, mod.subprocess, "run", orig)
        if old is None:
            self.addCleanup(os.environ.pop, "COWCAT_AI_WAKE_LOCAL_MODELS", None)
        else:
            self.addCleanup(os.environ.__setitem__,
                            "COWCAT_AI_WAKE_LOCAL_MODELS", old)
        return captured

    def test_large_prompt_goes_via_prompt_file_not_argv(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        big = "word " * 60000  # ~300 KB, well past an argv-friendly size
        captured = self._capture(mod)
        mod.cmd_interact(self._ns(prompt=big))
        q = captured["qargs"]
        self.assertNotIn("--prompt", q,
                         "a large prompt must not ride in the submit argv")
        self.assertIn("--prompt-file", q)
        self.assertEqual(captured.get("prompt"), big,
                         "the prompt file held the full payload at submit time")

    def test_prompt_stdin_reads_and_files(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        text = "stdin payload " * 2000
        captured = self._capture(mod)
        old_stdin = sys.stdin
        sys.stdin = io.StringIO(text)
        try:
            mod.cmd_interact(self._ns(prompt_stdin=True))
        finally:
            sys.stdin = old_stdin
        q = captured["qargs"]
        self.assertIn("--prompt-file", q)
        self.assertNotIn("--prompt", q)
        self.assertEqual(captured.get("prompt"), text,
                         "stdin payload was written to the prompt file")

    def test_mobile_stdin_defers_instruction_to_worker(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        text = "stdin body"
        captured = self._capture(mod)
        old_stdin = sys.stdin
        sys.stdin = io.StringIO(text)
        try:
            mod.cmd_interact(self._ns(prompt_stdin=True, mobile=True))
        finally:
            sys.stdin = old_stdin
        self.assertIn(text, captured.get("prompt", ""))
        self.assertNotIn(mod.MOBILE_INSTRUCTION, captured.get("prompt", ""),
                         "the worker adds the instruction once via --mobile")
        self.assertIn("--mobile", captured["qargs"])
        self.assertNotIn("--prompt", captured["qargs"])

    def test_mobile_interact_does_not_cap_lan_primary(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        captured = self._capture(mod)
        mod.cmd_interact(self._ns(
            model="local:lmstudio-community/Qwen3-14B-MLX-4bit",
            task="summarize locally", mobile=True))
        self.assertNotIn("--max-output-tokens", captured["qargs"],
                         "mobile default must not cap a LAN model")

    def test_mobile_interact_defers_hosted_cap_to_execution(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        captured = self._capture(mod)
        mod.cmd_interact(self._ns(
            model="models/gemini-flash-latest", task="summarize", mobile=True))
        q = captured["qargs"]
        self.assertIn("--mobile", q,
                      "the mobile marker must travel with the queued job")
        self.assertNotIn("--max-output-tokens", q,
                         "the default cap is resolved per model at execution time")
        hosted = {"provider": "gemini", "model": "models/gemini-flash-latest",
                  "mobile": True, "max_output_tokens": None}
        self.assertEqual(mod._queue_output_cap(hosted),
                         mod.MOBILE_OUTPUT_TOKENS)
        cmd = mod._queue_job_command(hosted)
        self.assertIn("--mobile", cmd)
        i = cmd.index("--max-output-tokens")
        self.assertEqual(cmd[i + 1], str(mod.MOBILE_OUTPUT_TOKENS))

    def test_mobile_autoswitch_to_lan_drops_default_cap(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        for provider, model in (
                ("lmstudio-local",
                 "local:lmstudio-community/Qwen3-14B-MLX-4bit"),
                ("llamaswap", "llamaswap:lanbox:qwen-test")):
            job = {"provider": provider, "model": model,
                   "mobile": True, "max_output_tokens": None}
            self.assertIsNone(mod._queue_output_cap(job))
            cmd = mod._queue_job_command(job)
            self.assertIn("--mobile", cmd)
            self.assertNotIn("--max-output-tokens", cmd)
            explicit = dict(job, max_output_tokens=1234)
            self.assertEqual(mod._queue_output_cap(explicit), 1234)
            cmd = mod._queue_job_command(explicit)
            self.assertIn("--mobile", cmd)
            i = cmd.index("--max-output-tokens")
            self.assertEqual(cmd[i + 1], "1234")

    def test_mobile_mode_accepts_flag_and_env(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        self.assertEqual(mod.mobile_mode(
            types.SimpleNamespace(mobile=True), {}), True)
        self.assertEqual(mod.mobile_mode(
            types.SimpleNamespace(mobile=False),
            {"COWCAT_AI_MOBILE_MODE": "1"}), True)

    def test_mobile_prompt_file_defers_instruction_to_worker(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        prompt_path = os.path.join(tmp, "payload.prompt")
        body = "large file payload"
        with open(prompt_path, "w", encoding="utf-8") as f:
            f.write(body)
        captured = self._capture(mod)
        mod.cmd_interact(self._ns(prompt_file=prompt_path, mobile=True))
        self.assertIn(body, captured.get("prompt", ""))
        self.assertNotIn(mod.MOBILE_INSTRUCTION, captured.get("prompt", ""),
                         "the worker adds the instruction once via --mobile")
        self.assertIn("--mobile", captured["qargs"])
        self.assertNotIn("--prompt", captured["qargs"])
        with open(prompt_path, encoding="utf-8") as f:
            self.assertEqual(f.read(), body,
                             "the caller's prompt file must not be rewritten")

    def test_oversized_task_rejected_for_no_model_dispatch(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        big_task = "x" * (mod._INTERACT_ARGV_LIMIT + 1)
        old = os.environ.get("COWCAT_AI_WAKE_LOCAL_MODELS")
        os.environ["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        self.addCleanup(
            lambda: (os.environ.pop("COWCAT_AI_WAKE_LOCAL_MODELS", None)
                     if old is None
                     else os.environ.__setitem__("COWCAT_AI_WAKE_LOCAL_MODELS", old)))
        with self.assertRaises(SystemExit):
            mod.cmd_interact(self._ns(task=big_task, model=None))


class SensitiveModeTest(_Harness):
    """Sensitive mode (COWCAT_AI_SENSITIVE=1) is a hard boundary: on-device
    and fully LAN-only models are allowed (LAN carries a warning), and every
    WAN API, WAN model or LM Link peer refuses with a privacy error."""

    SENSITIVE_ENV = {"COWCAT_AI_SENSITIVE": "1",
                     "COWCAT_AI_WAKE_LOCAL_MODELS": "0",
                     # the fixtures declare their own inventory (incl. link devices)
                     "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": "1"}

    def _dispatch(self, *extra):
        p = self.run_router("dispatch", "--task", "summarize a document",
                            "--json", *extra, env=self.SENSITIVE_ENV)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def _registry_models(self):
        with open(self.registry) as f:
            return json.load(f)["lmstudio-local"]["models"]

    def test_sensitive_clamps_to_trusted_lan_even_with_wan_privacy(self):
        r = self._dispatch("--privacy", "wan-allowed")
        self.assertTrue(r.get("sensitive"))
        self.assertEqual(r["primary"]["provider"], "lmstudio-local")
        self.assertTrue(any("privacy" in v.lower()
                            for v in r["rejected"].values()))
        # Sensitive is not private-only: LAN-only models stay eligible.
        self.assertEqual(r["profile"].get("private_only"), False)
        # LM Link peers can relay over WAN, so they are refused as WAN.
        for m in self._registry_models():
            if m.get("privacy") != "local":
                self.assertIn(m["id"], r["rejected"])
                self.assertIn("sensitive", r["rejected"][m["id"]].lower())

    def test_sensitive_private_only_flag_stays_on_device(self):
        r = self._dispatch("--private-only")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local")
        self.assertEqual(r["profile"].get("private_only"), True)
        for m in self._registry_models():
            if m.get("privacy") != "local":
                self.assertIn(m["id"], r["rejected"])

    def test_sensitive_refuses_forced_lm_link_model(self):
        peer = next(m["id"] for m in self._registry_models()
                    if m.get("privacy") == "remote")
        p = self.run_router("interact", "--task", "x", "--model", peer,
                            "--no-start", "--json", env=self.SENSITIVE_ENV)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("privacy", (p.stderr + p.stdout).lower())

    def test_sensitive_refuses_forced_cloud_model(self):
        p = self.run_router("interact", "--task", "x",
                            "--model", "models/gemini-flash-latest",
                            "--no-start", "--json", env=self.SENSITIVE_ENV)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("privacy", (p.stderr + p.stdout).lower())

    def test_sensitive_blocks_cloud_and_open_net_execution(self):
        self.set_registry(**{"lmstudio-cloud": {"models": [
            {"id": "cloud:test/fixture-model",
             "name": "cloud:test/fixture-model",
             "privacy": "hosted", "tier": "free",
             "family": "lmstudio-cloud",
             "capability_class": "standard"}]}})
        commands = [
            ("call", "--model", "models/gemini-flash-latest", "--prompt", "hi", "--json"),
            ("stream", "--model", "models/gemini-flash-latest", "--prompt", "hi"),
            ("openai-call", "--model", "cloud:test/fixture-model", "--prompt", "hi", "--json"),
        ]
        for args in commands:
            p = self.run_router(*args, env={"COWCAT_AI_SENSITIVE": "1"})
            self.assertNotEqual(p.returncode, 0, args)
            self.assertIn("privacy", (p.stderr + p.stdout).lower(), args)

    def test_sensitive_refuses_network_side_commands(self):
        env = {"COWCAT_AI_SENSITIVE": "1"}
        for args in (("refresh", "--probe", "--json"),
                     ("embed", "--input", "hi", "--json")):
            p = self.run_router(*args, env=env)
            self.assertNotEqual(p.returncode, 0, args)
            self.assertIn("sensitive", (p.stderr + p.stdout).lower(), args)

    def test_sensitive_queue_submit_rejects_cloud(self):
        p = self.run_router("queue", "submit",
                            "--model", "models/gemini-flash-latest",
                            "--prompt", "x", "--no-start", "--json",
                            env={"COWCAT_AI_SENSITIVE": "1"})
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("privacy", (p.stderr + p.stdout).lower())

    def test_sensitive_queue_submit_marks_local_job(self):
        local_model = "local:lmstudio-community/Qwen3-14B-MLX-4bit"
        p = self.run_router("queue", "submit", "--model", local_model,
                            "--prompt", "x", "--no-start", "--json",
                            env={"COWCAT_AI_SENSITIVE": "1"})
        self.assertEqual(p.returncode, 0, p.stderr)
        job = json.loads(p.stdout)
        self.assertTrue(job.get("sensitive"))
        self.assertEqual(job["model"], local_model)

    def test_sensitive_interact_queues_only_local(self):
        p = self.run_router("interact", "--task", "summarize a document",
                            "--no-start", "--json", env=self.SENSITIVE_ENV)
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertTrue(payload["model"].startswith("local:"), payload)
        job_p = self.run_router("queue", "get", "--id", payload["job_id"],
                                "--json")
        self.assertEqual(job_p.returncode, 0, job_p.stderr)
        job = json.loads(job_p.stdout)
        self.assertTrue(job.get("sensitive"))
        self.assertTrue(job["model"].startswith("local:"))

    def test_sensitive_worker_env_carries_flag(self):
        mod = load_router_module(self.tmp, "rt_sensitive_" + os.urandom(4).hex())
        env = mod.worker_env(environment={}, workspace="ws", sensitive=True)
        self.assertEqual(env.get("COWCAT_AI_SENSITIVE"), "1")
        normal = mod.worker_env(environment={}, workspace="ws", sensitive=False)
        self.assertNotIn("COWCAT_AI_SENSITIVE", normal)


class AutoReviewTest(unittest.TestCase):
    """Silent post-job review: hardcoded in the dispatcher queue, recorded in
    evals.json, never surfaced as a queue job / inbox notification."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-autoreview-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = self.tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "rt_autoreview_" + os.urandom(4).hex(),
                os.path.join(self.tmp, "router.py"))
            self.mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        self.write_registry()

    def write_registry(self):
        reg = {
            "lmstudio-local": {"models": [
                {"name": "local:qwen-a", "id": "local:qwen-a",
                 "api_model": "qwen-a", "tier": "free", "privacy": "local",
                 "capability_class": "strong", "kind": "chat",
                 "family": "lmstudio-local"},
                {"name": "local:qwen-b", "id": "local:qwen-b",
                 "api_model": "qwen-b", "tier": "free", "privacy": "local",
                 "capability_class": "standard", "kind": "chat",
                 "family": "lmstudio-local"},
            ]},
            "gemini": {"models": [
                {"name": "models/gemini-3.5-flash", "tier": "free",
                 "privacy": "hosted", "capability_class": "strong",
                 "family": "gemini-flash"},
            ]},
            "lmstudio-cloud": {"models": []},
            "open-net": {"models": []},
        }
        with open(self.mod.REGISTRY_PATH, "w", encoding="utf-8") as f:
            json.dump(reg, f)

    def make_job(self, job_id="qreview1", model="local:qwen-a",
                 sensitive=False, reply="A correct answer."):
        os.makedirs(self.mod.QUEUE_BODIES_DIR, exist_ok=True)
        prompt_path = os.path.join(self.mod.QUEUE_BODIES_DIR, job_id + ".prompt")
        with open(prompt_path, "w", encoding="utf-8") as f:
            f.write("Explain why the sky is blue.")
        job = {"id": job_id, "status": "succeeded", "created": "t0",
               "updated": "t1", "workspace": "wsreview",
               "provider": "lmstudio-local", "family": "lmstudio-local",
               "model": model, "sensitive": sensitive,
               "prompt_file": prompt_path, "body_file": None,
               "events": [{"ts": "t1", "state": "succeeded",
                           "message": "queued -> succeeded", "error": None}],
               "result": {"reply": reply}}
        self.mod.queue_save(job)
        return job

    def test_parse_review_rating(self):
        parse = self.mod.parse_review_rating
        self.assertEqual(parse('{"quality": 4, "reason": "clear and correct"}'),
                         (4, "clear and correct"))
        self.assertEqual(
            parse('Sure.\n```json\n{"quality": 2, "reason": "partial"}\n```'),
            (2, "partial"))
        self.assertEqual(parse("quality: 5 - excellent"), (5, ""))
        self.assertIsNone(parse("I cannot rate this"))
        self.assertIsNone(parse('{"quality": 9}'))
        self.assertIsNone(parse(""))

    def test_pick_never_judged_model_and_prefers_own_hardware(self):
        with open(self.mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        provider, entry = self.mod.auto_review_pick(
            reg, {"model": "models/gemini-3.5-flash"})
        self.assertEqual(provider, "lmstudio-local")
        self.assertEqual(entry.get("name"), "local:qwen-a")
        provider, entry = self.mod.auto_review_pick(reg, {"model": "local:qwen-a"})
        self.assertEqual(provider, "lmstudio-local")
        self.assertEqual(entry.get("name"), "local:qwen-b")

    def test_pick_never_primary_conversation_model(self):
        with open(self.mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        provider, entry = self.mod.auto_review_pick(
            reg, {"model": "models/gemini-3.5-flash"},
            primary="lmstudio:qwen-a")
        self.assertEqual(entry.get("name"), "local:qwen-b")

    def test_pick_sensitive_will_not_use_a_hosted_reviewer(self):
        with open(self.mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        reg["lmstudio-local"]["models"] = [
            m for m in reg["lmstudio-local"]["models"]
            if m.get("name") == "local:qwen-a"]
        provider, entry = self.mod.auto_review_pick(
            reg, {"model": "local:qwen-a", "sensitive": True})
        self.assertIsNone(entry)

    def test_record_writes_eval_once_and_feeds_quality(self):
        job = self.make_job()
        self.assertTrue(self.mod.record_auto_review(job, "local:qwen-b", 4,
                                                    "solid answer"))
        self.assertFalse(self.mod.record_auto_review(job, "local:qwen-b", 2,
                                                     "duplicate"))
        with open(self.mod.EVALS_PATH, "r", encoding="utf-8") as f:
            evals = json.load(f)
        self.assertEqual(len(evals), 1)
        e = evals[0]
        self.assertEqual(e["task_id"], "qreview1")
        self.assertEqual(e["model"], "local:qwen-a")
        self.assertEqual(e["quality"], 4)
        self.assertTrue(e["success"])
        self.assertEqual(e["source"], "auto")
        self.assertEqual(e["reviewer"], "local:qwen-b")
        self.assertIn("solid answer", e["note"])
        stats = self.mod.quality_stats([e], e["task_class"])
        self.assertEqual(stats["ratings"], 1)

    def test_auto_review_job_uses_separate_model_and_is_silent(self):
        job = self.make_job()
        with open(self.mod._queue_path(job["id"]), "r", encoding="utf-8") as f:
            before_job = f.read()
        calls = []

        def fake(provider, reviewer, prompt, ws, sensitive):
            calls.append((provider, reviewer, prompt, ws, sensitive))
            return '{"quality": 4, "reason": "clear and correct"}'

        self.assertTrue(self.mod.auto_review_job(job["id"], invoke=fake))
        self.assertEqual(len(calls), 1)
        provider, reviewer, prompt, ws, sensitive = calls[0]
        self.assertEqual(reviewer, "local:qwen-b")
        self.assertNotEqual(reviewer, job["model"])
        self.assertIn("Explain why the sky is blue.", prompt)
        self.assertIn("A correct answer.", prompt)
        self.assertEqual(ws, "wsreview")
        self.assertFalse(sensitive)
        with open(self.mod.EVALS_PATH, "r", encoding="utf-8") as f:
            evals = json.load(f)
        self.assertEqual(len(evals), 1)
        self.assertEqual(evals[0]["quality"], 4)
        # silent: the job record is byte-identical, no inbox notification exists
        with open(self.mod._queue_path(job["id"]), "r", encoding="utf-8") as f:
            self.assertEqual(f.read(), before_job)
        self.assertFalse(os.path.exists(self.mod.QUEUE_INBOX_PATH))
        # idempotent: a second run records nothing
        self.assertFalse(self.mod.auto_review_job(job["id"], invoke=fake))
        self.assertEqual(len(calls), 1)

    def test_unreadable_review_records_nothing(self):
        job = self.make_job()
        self.assertFalse(self.mod.auto_review_job(
            job["id"], invoke=lambda *a: "I would rather not rate it"))
        self.assertFalse(os.path.exists(self.mod.EVALS_PATH))

    def test_launch_is_detached_and_gated_to_installed_home(self):
        spawned = []
        self.assertFalse(self.mod.auto_review_enabled())
        self.assertFalse(self.mod._auto_review_launch(
            "qid", spawn=lambda cmd, env: spawned.append(cmd)))
        self.assertEqual(spawned, [])
        self.mod._AUTO_REVIEW_HARDCODED = True
        try:
            self.assertTrue(self.mod._auto_review_launch(
                "qid", env={"X": "1"},
                spawn=lambda cmd, env: spawned.append((cmd, env))))
            self.assertEqual(spawned[0][0][-3:], ["auto-review", "--id", "qid"])
            # The caller's env is preserved and the reviewer is told which
            # launch slot it owns, so it can release it on exit.
            self.assertEqual(spawned[0][1].get("X"), "1")
            self.assertIn("COWCAT_AI_AUTO_REVIEW_SLOT", spawned[0][1])
            os.environ["COWCAT_AI_AUTO_REVIEW"] = "0"
            try:
                self.assertFalse(self.mod._auto_review_launch(
                    "qid", spawn=lambda cmd, env: spawned.append(cmd)))
            finally:
                os.environ.pop("COWCAT_AI_AUTO_REVIEW", None)
        finally:
            self.mod._AUTO_REVIEW_HARDCODED = False

    def test_successful_queue_job_triggers_silent_review(self):
        job = {"id": "qrunhook1", "status": "queued", "created": "t0",
               "updated": "t0", "workspace": "wsreview",
               "provider": "lmstudio-local", "family": "lmstudio-local",
               "model": "local:qwen-a", "sensitive": False,
               "prompt_file": None, "body_file": None, "attempts": 0,
               "max_attempts": 1, "timeout": 30, "retry_backoff": 1,
               "events": []}
        self.mod.queue_save(job)
        self.mod._queue_job_command = lambda j: [
            sys.executable, "-c",
            'print(\'{"reply": "ok", "duration_s": 0.1}\')']
        launched = []

        def fake_launch(job_id, env=None):
            launched.append((job_id, env))
            return True

        self.mod._auto_review_launch = fake_launch
        self.mod._queue_run_job(job)
        saved = self.mod.queue_load("qrunhook1")
        self.assertEqual(saved["status"], "succeeded")
        self.assertEqual([x[0] for x in launched], ["qrunhook1"])
        self.assertIsNotNone(launched[0][1])
        inbox = self.mod.load_json(self.mod.QUEUE_INBOX_PATH, [])
        self.assertEqual([e["job_id"] for e in inbox], ["qrunhook1"])

    def test_auto_review_command_is_silent(self):
        p = subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py"),
             "auto-review", "--id", "q-does-not-exist"],
            cwd=self.tmp, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout, "")


class ControllerInboxAndHandoffsTest(unittest.TestCase):
    """The idle watcher's claim view is scoped to its own controller, and
    non-delivered handoffs can be rediscovered after a restart."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-inbox-ctl-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=30, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def submit(self, controller=None, delivery=None, cancel=False):
        args = ["queue", "submit", "--model", "models/gemini-flash-lite-latest",
                "--prompt", "inbox scoping", "--no-start", "--json"]
        if controller:
            args += ["--controller", controller]
        if delivery:
            args += ["--delivery", delivery]
        p = self.run_router(*args)
        self.assertEqual(p.returncode, 0, p.stderr)
        job_id = json.loads(p.stdout)["id"]
        if cancel:
            c = self.run_router("queue", "cancel", "--id", job_id)
            self.assertEqual(c.returncode, 0, c.stderr)
        return job_id

    def inbox(self, *extra):
        p = self.run_router("queue", "inbox", "--json", *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)["notifications"]

    def test_inbox_controller_filter_annotates_and_scopes_mark_read(self):
        mine = self.submit(controller="ws/a", delivery="push", cancel=True)
        theirs = self.submit(controller="ws/b", delivery="push", cancel=True)
        legacy = self.submit(cancel=True)  # no handoff envelope
        rows = self.inbox("--controller", "ws/a")
        ids = [r["job_id"] for r in rows]
        self.assertIn(mine, ids)
        self.assertIn(legacy, ids)
        self.assertNotIn(theirs, ids, "another controller's handoff is filtered")
        by_id = {r["job_id"]: r for r in rows}
        self.assertIs(by_id[mine]["_handoff"], True)
        self.assertIs(by_id[legacy]["_handoff"], False)
        # Marking read with a controller filter clears only the rows that
        # controller was shown; the other controller's hint survives.
        self.inbox("--controller", "ws/a", "--mark-read")
        remaining = {r["job_id"]: r.get("read", False)
                     for r in self.inbox()}
        self.assertTrue(remaining.get(mine))
        self.assertTrue(remaining.get(legacy))
        self.assertFalse(remaining.get(theirs))

    def test_handoffs_lists_only_undelivered_for_controller(self):
        waiting = self.submit(controller="ws/a", delivery="push")
        ready = self.submit(controller="ws/a", delivery="push", cancel=True)
        delivered = self.submit(controller="ws/a", delivery="push", cancel=True)
        other = self.submit(controller="ws/b", delivery="push", cancel=True)
        claim = self.run_router("queue", "claim", "--id", delivered,
                                "--controller", "ws/a", "--json")
        self.assertEqual(claim.returncode, 0, claim.stderr)
        token = json.loads(claim.stdout)["token"]
        ack = self.run_router("queue", "ack", "--id", delivered,
                              "--token", token, "--via", "notify")
        self.assertEqual(ack.returncode, 0, ack.stderr)
        p = self.run_router("queue", "handoffs", "--controller", "ws/a",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        rows = json.loads(p.stdout)["handoffs"]
        ids = {row["id"] for row in rows}
        self.assertIn(waiting, ids)
        self.assertIn(ready, ids)
        self.assertNotIn(delivered, ids, "delivered handoffs are not rediscovered")
        self.assertNotIn(other, ids, "other controllers' handoffs are not listed")
        states = {row["id"]: row["delivery_state"] for row in rows}
        self.assertEqual(states[waiting], "waiting")
        self.assertEqual(states[ready], "ready")


class QueueRunnerResilienceTest(unittest.TestCase):
    """A transient registry failure (e.g. the app bundle being replaced during
    an update) must not kill the queue runner: SystemExit escaping the claim
    loop left ThreadPoolExecutor waiting on in-flight workers while the runner
    lock stayed held, stalling every queued job until those workers timed out."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-runner-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        self.mod = load_router_module(self.tmp,
                                      "rt_runner_" + os.urandom(4).hex())

    def test_claim_refusal_retries_instead_of_exiting(self):
        calls = {"n": 0}
        real_claim = self.mod._queue_claim

        def flaky_claim():
            calls["n"] += 1
            if calls["n"] == 1:
                self.mod.fail(self.mod.EXIT_POLICY, "registry",
                              "simulated registry gap")
            return real_claim()

        self.mod._queue_claim = flaky_claim
        rc = self.mod.cmd_queue_run(
            types.SimpleNamespace(workers=1, idle_timeout=1.2))
        self.assertEqual(rc, 0)
        self.assertGreaterEqual(
            calls["n"], 2, "runner must retry after a claim refusal")


if __name__ == "__main__":
    unittest.main(verbosity=2)


# --- Primary's llama-swap server is reserved for the primary conversation ---
#
# llama-swap serves one model at a time per server: a queue worker on the
# server hosting the user's conversation model swaps that model out and stalls
# the chat turn. Excluding only the exact primary model id let dispatcher_plan
# keep recommending sibling models on the same server (e.g. jaspurr's
# tiel-coder) as workers.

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
        reg = {"llamaswap": {"models": [
            {"id": "llamaswap:jaspurr:tiel-coder-35b",
             "name": "llamaswap:jaspurr:tiel-coder-35b",
             "api_model": "tiel-coder-35b", "server": "jaspurr",
             "family": "llamaswap", "tier": "free", "privacy": "lan",
             "capability_class": "strong"},
            {"id": "llamaswap:fatbob:muse",
             "name": "llamaswap:fatbob:muse",
             "api_model": "muse", "server": "fatbob",
             "family": "llamaswap", "tier": "free", "privacy": "lan",
             "capability_class": "strong"}]}}
        job = {"primary_model": "llamaswap:jaspurr:qwen4-35b",
               "privacy": "wan-allowed"}
        self.assertFalse(self.mod._autoswitch_eligible(
            job, "llamaswap:jaspurr:tiel-coder-35b", "llamaswap",
            {"server": "jaspurr", "privacy": "lan"}))
        self.assertTrue(self.mod._autoswitch_eligible(
            job, "llamaswap:fatbob:muse", "llamaswap",
            {"server": "fatbob", "privacy": "lan"}))
