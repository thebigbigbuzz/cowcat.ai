"""Comprehensive API + tool-call contract matrix.

Covers every request path the dispatcher exposes (Gemini generateContent and
SSE, OpenAI-compatible local/cloud/open-net), the provider error matrix, empty
and truncated replies, tool-call parsing, caching, and the paid/key gates.
All servers are local stubs; no external network is used.
"""
import http.server
import json
import os
import re
import threading
import time
import unittest

from _router_support import _Harness, ROOT, load_router_module


class HTTPStub:
    def __init__(self, status=200, body="", content_type="application/json",
                 delay=0.0):
        self.status = status
        self.body = body
        self.content_type = content_type
        self.delay = delay
        self.requests = []
        self.last_body = b""
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def _reply(self):
                if outer.delay:
                    time.sleep(outer.delay)
                raw = outer.body.encode()
                try:
                    self.send_response(outer.status)
                    self.send_header("Content-Type", outer.content_type)
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                outer.last_body = raw
                outer.requests.append((self.path, raw))
                self._reply()

            def do_GET(self):
                outer.requests.append((self.path, b""))
                self._reply()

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


class SequenceStub:
    """Replies with a fixed (status, body, content_type) sequence.

    The last reply repeats if more requests arrive. Used for transient-retry
    contracts that need a failure before the success.
    """
    def __init__(self, replies):
        self.replies = list(replies)
        self.count = 0
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                idx = min(outer.count, len(outer.replies) - 1)
                outer.count += 1
                status, body, ctype = outer.replies[idx]
                payload = body.encode()
                try:
                    self.send_response(status)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                except (BrokenPipeError, ConnectionResetError):
                    pass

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


def gemini_body(text="gemini-ok"):
    return json.dumps({
        "candidates": [{"content": {"parts": [{"text": text}]},
                         "finishReason": "STOP"}],
        "usageMetadata": {"promptTokenCount": 7, "candidatesTokenCount": 3},
        "modelVersion": "gemini-3.5-flash-lite",
    })


def openai_body(content="openai-ok", tool_calls=None, finish="stop"):
    message = {"role": "assistant", "content": content}
    if tool_calls:
        message["tool_calls"] = tool_calls
    return json.dumps({
        "model": "stub-openai",
        "choices": [{"message": message, "finish_reason": finish}],
        "usage": {"prompt_tokens": 11, "completion_tokens": 3},
    })


class APIToolMatrix(_Harness):
    def set_gemini_base(self, port):
        with open(self.router, encoding="utf-8") as f:
            text = f.read()
        text = re.sub(r'API_BASE = "[^"]*"',
                      'API_BASE = "http://127.0.0.1:%d/v1beta/models"' % port,
                      text, count=1)
        with open(self.router, "w", encoding="utf-8") as f:
            f.write(text)

    def openai_env(self, stub):
        return {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % stub.port}

    # -- Gemini ---------------------------------------------------------
    def test_gemini_success_contract(self):
        with HTTPStub(body=gemini_body()) as stub:
            self.set_gemini_base(stub.port)
            proc = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                                   "--prompt", "hi", "--max-output-tokens", "16", "--json")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("gemini-ok", proc.stdout)
            body = json.loads(stub.last_body)
            self.assertIn("contents", body)
            self.assertIn("generationConfig", body)

    def test_gemini_error_matrix(self):
        for status in (400, 401, 403, 404, 429, 500, 503):
            with HTTPStub(status=status,
                          body='{"error":{"message":"provider error","code":%d}}' % status) as stub:
                self.set_gemini_base(stub.port)
                proc = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                                       "--prompt", "hi", "--json")
                self.assertIn(proc.returncode, (1, 2), (status, proc.stderr[:200]))
                self.assertNotIn("Traceback", proc.stderr)
                self.assertTrue(proc.stderr.strip(), status)

    def test_gemini_timeout(self):
        with HTTPStub(body=gemini_body(), delay=2) as stub:
            self.set_gemini_base(stub.port)
            proc = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                                   "--prompt", "hi", "--timeout", "1", "--json")
            self.assertEqual(proc.returncode, 1, proc.stderr)
            self.assertRegex(proc.stderr.lower(), r"\btimed out\b|\btimeout\b")

    def test_gemini_stream_contract(self):
        frames = (
            'data: {"candidates":[{"content":{"parts":[{"text":"Hello "}]}}]}\n\n'
            'data: {"candidates":[{"content":{"parts":[{"text":"world"}]},'
            '"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":12,'
            '"candidatesTokenCount":2}}\n\n'
        )
        with HTTPStub(body=frames, content_type="text/event-stream") as stub:
            self.set_gemini_base(stub.port)
            proc = self.run_router("stream", "--model", "models/gemini-flash-lite-latest",
                                   "--prompt", "hi")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("Hello", proc.stdout)
            self.assertIn("world", proc.stdout)

    def test_gemini_stream_wait_waits_for_quota_window(self):
        """Interactive streams pass --wait: a full RPM window sleeps for the
        next slot (emitting a cowcatStatus notice) instead of failing with
        exit 2. Without --wait the same state is refused at admission."""
        from datetime import datetime, timedelta
        from zoneinfo import ZoneInfo
        pacific = ZoneInfo("America/Los_Angeles")
        with open(self.registry) as f:
            reg = json.load(f)
        reg["quota_limits"]["gemini-flash-lite"]["rpm"] = 1
        with open(self.registry, "w") as f:
            json.dump(reg, f)
        now = datetime.now(pacific)
        ts = (now - timedelta(seconds=58.5)).isoformat()
        state = {"version": 1, "days": {now.date().isoformat(): {
            "families": {"gemini-flash-lite": {
                "requests": 1, "input_tokens": 0, "output_tokens": 0,
                "call_times": [ts], "token_times": [{"ts": ts, "n": 1}]}},
            "decisions": []}}}
        os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
        state_path = os.path.join(self.tmp, "state", "usage.json")
        frames = ('data: {"candidates":[{"content":{"parts":'
                  '[{"text":"waited"}]},"finishReason":"STOP"}],'
                  '"usageMetadata":{"promptTokenCount":5,'
                  '"candidatesTokenCount":1}}\n\n')
        with HTTPStub(body=frames, content_type="text/event-stream") as stub:
            self.set_gemini_base(stub.port)
            with open(state_path, "w") as f:
                json.dump(state, f)
            refused = self.run_router("stream", "--model",
                                      "models/gemini-flash-lite-latest",
                                      "--prompt", "hi")
            self.assertEqual(refused.returncode, 2, refused.stderr)
            self.assertEqual(len(stub.requests), 0)
            with open(state_path, "w") as f:
                json.dump(state, f)
            t0 = time.time()
            proc = self.run_router("stream", "--model",
                                   "models/gemini-flash-lite-latest",
                                   "--prompt", "hi", "--wait")
            elapsed = time.time() - t0
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("waited", proc.stdout)
            statuses = [json.loads(line[5:])["cowcatStatus"]
                        for line in proc.stdout.splitlines()
                        if line.startswith("data: ") and "cowcatStatus" in line]
            self.assertTrue(statuses, proc.stdout[:300])
            self.assertIn("waiting", statuses[0])
            self.assertGreaterEqual(elapsed, 1.5)
            self.assertEqual(len(stub.requests), 1)
            with open(state_path) as f:
                fam = list(json.load(f)["days"].values())[0]["families"]
            self.assertEqual(fam["gemini-flash-lite"]["requests"], 2)

    def test_gemini_stream_retries_transient_429(self):
        """A provider per-minute 429 before any SSE bytes are relayed is
        retried on the same reservation; the stream still succeeds once."""
        first = json.dumps({"error": {
            "code": 429,
            "message": "Resource exhausted: input_token_count per minute; "
                       "please retry in 1s"}})
        frames = ('data: {"candidates":[{"content":{"parts":'
                  '[{"text":"after-429"}]},"finishReason":"STOP"}],'
                  '"usageMetadata":{"promptTokenCount":5,'
                  '"candidatesTokenCount":1}}\n\n')
        with SequenceStub([(429, first, "application/json"),
                           (200, frames, "text/event-stream")]) as stub:
            self.set_gemini_base(stub.port)
            proc = self.run_router("stream", "--model",
                                   "models/gemini-flash-lite-latest",
                                   "--prompt", "hi", "--max-backoff", "3")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("after-429", proc.stdout)
            self.assertEqual(stub.count, 2)
        with open(os.path.join(self.tmp, "state", "usage.json")) as f:
            fam = list(json.load(f)["days"].values())[0]["families"]
        self.assertEqual(fam["gemini-flash-lite"]["requests"], 1)
        with open(os.path.join(self.tmp, "state", "reservations.json")) as f:
            items = list(json.load(f)["items"].values())
        self.assertEqual(max(i.get("attempts", 0) for i in items), 1)
        self.assertEqual(items[-1]["status"], "succeeded")

    def test_gemini_stream_daily_429_not_retried(self):
        """A daily quota 429 is definite: retrying cannot help, and the
        reservation is reclaimed so it does not burn an RPD slot."""
        daily = json.dumps({"error": {
            "code": 429,
            "message": "Quota exceeded for requests_per_model_per_day"}})
        with SequenceStub([(429, daily, "application/json")]) as stub:
            self.set_gemini_base(stub.port)
            proc = self.run_router("stream", "--model",
                                   "models/gemini-flash-lite-latest",
                                   "--prompt", "hi", "--max-backoff", "1")
            self.assertEqual(proc.returncode, 1, proc.stderr)
            self.assertEqual(stub.count, 1)
            self.assertEqual(json.loads(proc.stderr)["error"], "http_429")
        with open(os.path.join(self.tmp, "state", "usage.json")) as f:
            fam = list(json.load(f)["days"].values())[0]["families"]
        self.assertEqual(fam["gemini-flash-lite"]["requests"], 0)

    def test_gemini_body_file_honors_generation_limits(self):
        payload = {"contents": [{"role": "user", "parts": [{"text": "hi"}]}]}
        path = self.tmp + "/gemini-body.json"
        with open(path, "w") as f:
            json.dump(payload, f)
        with HTTPStub(body=gemini_body()) as stub:
            self.set_gemini_base(stub.port)
            proc = self.run_router("call", "--model", "models/gemini-flash-lite-latest",
                                   "--body-file", path,
                                   "--max-output-tokens", "96", "--json")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            sent = json.loads(stub.last_body)
            self.assertEqual(sent["generationConfig"]["maxOutputTokens"], 96)
        frames = ('data: {"candidates":[{"content":{"parts":[{"text":"ok"}]},'
                  '"finishReason":"STOP"}]}\n\n')
        with HTTPStub(body=frames, content_type="text/event-stream") as stub:
            self.set_gemini_base(stub.port)
            proc = self.run_router("stream", "--model", "models/gemini-flash-lite-latest",
                                   "--body-file", path,
                                   "--max-output-tokens", "96")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            sent = json.loads(stub.last_body)
            self.assertEqual(sent["generationConfig"]["maxOutputTokens"], 96)

    def test_gemini_cache_hit(self):
        with HTTPStub(body=gemini_body()) as stub:
            self.set_gemini_base(stub.port)
            args = ["call", "--model", "models/gemini-flash-lite-latest", "--prompt",
                    "cache me", "--cache-ttl", "60", "--json"]
            first = self.run_router(*args)
            second = self.run_router(*args)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(len(stub.requests), 1, "second call was not a cache hit")

    # -- OpenAI-compatible ---------------------------------------------
    def test_openai_success_contract(self):
        with HTTPStub(body=openai_body()) as stub:
            proc = self.run_router("openai-call", "--model",
                                   "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                                   "--prompt", "hi", "--max-output-tokens", "16", "--json",
                                   env=self.openai_env(stub))
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("openai-ok", proc.stdout)
            body = json.loads(stub.last_body)
            self.assertIn("messages", body)
            self.assertEqual(body.get("max_tokens"), 16)

    def test_openai_tool_calls_contract(self):
        calls = [{"id": "call_1", "type": "function",
                  "function": {"name": "read_file",
                               "arguments": "{\"path\":\"a.txt\"}"}}]
        with HTTPStub(body=openai_body(content="", tool_calls=calls,
                                       finish="tool_calls")) as stub:
            proc = self.run_router("openai-call", "--model",
                                   "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                                   "--prompt", "read a.txt", "--json",
                                   env=self.openai_env(stub))
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)
            self.assertIn("tool_calls", payload)
            self.assertEqual(payload["tool_calls"][0]["function"]["name"], "read_file")

    def test_openai_error_matrix(self):
        for status in (400, 401, 403, 404, 429, 500, 503):
            with HTTPStub(status=status,
                          body='{"error":{"message":"provider error"}}') as stub:
                proc = self.run_router("openai-call", "--model",
                                       "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                                       "--prompt", "hi", "--json",
                                       env=self.openai_env(stub))
                self.assertNotEqual(proc.returncode, 0, status)
                self.assertNotIn("Traceback", proc.stderr)
                self.assertTrue(proc.stderr.strip(), status)

    def test_openai_empty_and_truncated(self):
        with HTTPStub(body=openai_body(content="", finish="stop")) as stub:
            proc = self.run_router("openai-call", "--model",
                                   "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                                   "--prompt", "hi", "--json", env=self.openai_env(stub))
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("empty", (proc.stderr + proc.stdout).lower())
        with HTTPStub(body=openai_body(content="", finish="length")) as stub:
            proc = self.run_router("openai-call", "--model",
                                   "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                                   "--prompt", "hi", "--json", env=self.openai_env(stub))
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("truncat", (proc.stderr + proc.stdout).lower())

    def test_connector_status_contract(self):
        proc = self.run_router("connector-status", "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        for key in ("gemini", "lmstudio-cloud", "open-net"):
            self.assertIn(key, data)
        self.assertIn("key", data["gemini"])
        self.assertIn("models", data["lmstudio-cloud"])
        self.assertIn("ok", data["open-net"])
        # Uniform per-provider rows: every provider reports the same fields,
        # so the bottom strip renders one chip per provider without special
        # cases for HF or a catch-all Provider chip.
        self.assertEqual(data["schema"], 2)
        providers = data["providers"]
        self.assertIsInstance(providers, list)
        ids = {p["id"] for p in providers}
        for expected in ("local", "lan", "gemini", "lmstudio-cloud"):
            self.assertIn(expected, ids)
        for p in providers:
            for field in ("id", "name", "class", "configured",
                          "has_key", "models", "available"):
                self.assertIn(field, p)

    # -- Gates ----------------------------------------------------------
    def test_cloud_paid_gate(self):
        self.set_registry(**{"lmstudio-cloud": {"models": [{
            "id": "cloud:test/model", "api_model": "test/model", "tier": "paid",
            "family": "lmstudio-cloud", "capabilities": {"text": True, "stream": True},
            "privacy": "hosted", "max_concurrency": 1}]}})
        with open(self.tmp + "/config.json", "w") as f:
            json.dump({"api_key": "dummy", "paid_enabled": False}, f)
        with HTTPStub(body=openai_body()) as stub:
            proc = self.run_router("openai-call", "--model", "cloud:test/model",
                                   "--prompt", "hi", "--json", env=self.openai_env(stub))
            self.assertEqual(proc.returncode, 6, proc.stderr)
            self.assertIn("paid", proc.stderr.lower())

    def test_open_net_key_and_success(self):
        endpoint = {"id": "stubnet", "name": "Stub", "base_url": "http://127.0.0.1:%d/v1",
                    "key_env": "COWCAT_AI_TEST_OPENNET_KEY"}
        with HTTPStub(body=openai_body()) as stub:
            endpoint["base_url"] = endpoint["base_url"] % stub.port
            self.set_registry(**{
                "open_networks": {"endpoints": [endpoint]},
                "open-net": {"models": [{
                    "id": "open:stubnet:stub-model", "api_model": "stub-model",
                    "endpoint": "stubnet", "tier": "free", "family": "open-net",
                    "capabilities": {"text": True, "stream": True},
                    "privacy": "hosted", "max_concurrency": 1}]}})
            missing = self.run_router("openai-call", "--model", "open:stubnet:stub-model",
                                      "--prompt", "hi", "--json",
                                      env={"COWCAT_AI_TEST_OPENNET_KEY": ""})
            # 0.62.11 gate: an open-net model whose endpoint key is missing is
            # not selectable/routable at all (the model "stays hidden until the
            # key exists"), so it surfaces as unknown rather than a key error.
            self.assertEqual(missing.returncode, 6, missing.stderr)
            self.assertIn("unknown_model", missing.stderr)
            ok = self.run_router("openai-call", "--model", "open:stubnet:stub-model",
                                 "--prompt", "hi", "--json",
                                 env={"COWCAT_AI_TEST_OPENNET_KEY": "test"})
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertIn("openai-ok", ok.stdout)

    def test_openrouter_tool_requests_require_parameters(self):
        endpoint = {"id": "openrouter", "name": "OpenRouter",
                    "base_url": "http://127.0.0.1:%d/v1",
                    "key_env": "COWCAT_AI_TEST_OPENNET_KEY"}
        body = {
            "messages": [{"role": "user", "content": "hi"}],
            "tools": [{"type": "function", "function": {
                "name": "run_shell",
                "parameters": {"type": "object"},
            }}],
            "provider": {"allow_fallbacks": False},
        }
        path = self.tmp + "/openrouter-tools-body.json"
        with open(path, "w") as f:
            json.dump(body, f)
        with HTTPStub(body=openai_body()) as stub:
            endpoint["base_url"] = endpoint["base_url"] % stub.port
            self.set_registry(**{
                "open_networks": {"endpoints": [endpoint]},
                "open-net": {"models": [{
                    "id": "open:openrouter:stub-model", "api_model": "stub-model",
                    "endpoint": "openrouter", "tier": "free", "family": "open-net",
                    "capabilities": {"text": True, "stream": True},
                    "privacy": "hosted", "max_concurrency": 1}]}})
            proc = self.run_router("openai-call", "--model",
                                   "open:openrouter:stub-model",
                                   "--body-file", path, "--json",
                                   env={"COWCAT_AI_TEST_OPENNET_KEY": "test"})
            self.assertEqual(proc.returncode, 0, proc.stderr)
            sent = json.loads(stub.last_body)
            self.assertIs(sent["provider"]["require_parameters"], True)
            self.assertIs(sent["provider"]["allow_fallbacks"], False)
            # Strict WAN providers reject unknown body fields: the
            # llama.cpp-only cache_prompt hint must never leak to them.
            self.assertNotIn("cache_prompt", sent)

    def test_openrouter_402_reports_credits_with_free_fallback(self):
        """Out-of-credits (HTTP 402 / weight_exceeds_budget) is its own error:
        exit 4 (billing), kind credits, and a free/local model id to retry on."""
        endpoint = {"id": "openrouter", "name": "OpenRouter",
                    "base_url": "", "key_env": "COWCAT_AI_TEST_OPENNET_KEY"}
        body = json.dumps({"error": {
            "message": "This request's maximum cost exceeds your available credits.",
            "code": 402,
            "metadata": {"reason": "weight_exceeds_budget"}}})
        with HTTPStub(status=402, body=body) as stub:
            endpoint["base_url"] = "http://127.0.0.1:%d/v1" % stub.port
            self.set_registry(**{
                "open_networks": {"endpoints": [endpoint]},
                "open-net": {"models": [{
                    "id": "open:openrouter:stub-paid",
                    "api_model": "stub-paid", "endpoint": "openrouter",
                    "tier": "paid", "family": "open-net",
                    "capabilities": {"text": True},
                    "privacy": "hosted", "max_concurrency": 1,
                    "capability_class": "strong"}]}})
            proc = self.run_router(
                "openai-call", "--model", "open:openrouter:stub-paid",
                "--prompt", "write a Swift function and tests", "--json",
                env={"COWCAT_AI_TEST_OPENNET_KEY": "test"})
        self.assertEqual(proc.returncode, 4, proc.stderr)
        err = json.loads(proc.stderr)
        self.assertEqual(err["error"], "credits")
        self.assertEqual(err["code"], 4)
        self.assertIn("credits exhausted", err["detail"])
        self.assertEqual(err["model"], "open:openrouter:stub-paid")
        fallback = err.get("fallback")
        self.assertTrue(fallback, err)
        self.assertNotEqual(fallback, "open:openrouter:stub-paid")
        self.assertTrue(fallback.startswith(("local:", "llamaswap:")), fallback)

    def _clear_local_inventory(self):
        """No local models are served: the seeded fixture overlay would
        otherwise re-add registry models to lmstudio-local on every read."""
        from datetime import datetime, timezone
        with open(self.tmp + "/state/local_inventory.json", "w") as f:
            json.dump({"schema": 1,
                       "generated": datetime.now(timezone.utc)
                       .astimezone().isoformat(),
                       "hash": "fixture", "entries": []}, f)

    def test_credits_fallback_respects_sensitive_mode(self):
        """The credits fallback is a routing decision too: in sensitive mode
        it must never suggest a hosted free open-net model (WAN egress)."""
        endpoint = {"id": "openrouter", "name": "OpenRouter",
                    "base_url": "", "key_env": "COWCAT_AI_TEST_OPENNET_KEY"}
        body = json.dumps({"error": {
            "message": "This request's maximum cost exceeds your available credits.",
            "code": 402}})
        self._clear_local_inventory()
        with HTTPStub(status=402, body=body) as stub:
            endpoint["base_url"] = "http://127.0.0.1:%d/v1" % stub.port
            self.set_registry(**{
                "lmstudio-local": {"models": []},
                "llamaswap": {"models": []},
                "open_networks": {"endpoints": [endpoint]},
                "open-net": {"models": [
                    {"id": "open:openrouter:stub-paid",
                     "api_model": "stub-paid", "endpoint": "openrouter",
                     "tier": "paid", "family": "open-net",
                     "capabilities": {"text": True},
                     "privacy": "hosted", "max_concurrency": 1},
                    {"id": "open:openrouter:stub-free",
                     "api_model": "stub-free", "endpoint": "openrouter",
                     "tier": "free", "family": "open-net",
                     "capabilities": {"text": True},
                     "privacy": "hosted", "max_concurrency": 1}]}})
            normal = self.run_router(
                "openai-call", "--model", "open:openrouter:stub-paid",
                "--prompt", "hi", "--json",
                env={"COWCAT_AI_TEST_OPENNET_KEY": "test"})
            self.assertEqual(normal.returncode, 4, normal.stderr)
            self.assertEqual(json.loads(normal.stderr).get("fallback"),
                             "open:openrouter:stub-free")
        # Sensitive mode refuses a WAN request outright, so exercise the
        # fallback chooser directly: an open-net free model is still WAN
        # egress and must never be suggested.
        import os
        prev_sensitive = os.environ.get("COWCAT_AI_SENSITIVE")
        prev_key = os.environ.get("COWCAT_AI_TEST_OPENNET_KEY")
        os.environ["COWCAT_AI_SENSITIVE"] = "1"
        os.environ["COWCAT_AI_TEST_OPENNET_KEY"] = "test"
        try:
            mod = load_router_module(self.tmp, "router_credits_sensitive")
            reg = {
                "lmstudio-local": {"models": []},
                "llamaswap": {"models": []},
                "open_networks": {"endpoints": [endpoint]},
                "open-net": {"models": [{
                    "id": "open:openrouter:stub-free",
                    "api_model": "stub-free", "endpoint": "openrouter",
                    "tier": "free", "family": "open-net",
                    "capabilities": {"text": True},
                    "privacy": "hosted", "max_concurrency": 1}]},
            }
            self.assertIsNone(mod._credits_fallback(
                reg, "open:openrouter:stub-paid", "hi"))
            # Without sensitive mode the same free model is a valid fallback.
            os.environ.pop("COWCAT_AI_SENSITIVE", None)
            self.assertEqual(mod._credits_fallback(
                reg, "open:openrouter:stub-paid", "hi"),
                "open:openrouter:stub-free")
        finally:
            if prev_sensitive is None:
                os.environ.pop("COWCAT_AI_SENSITIVE", None)
            else:
                os.environ["COWCAT_AI_SENSITIVE"] = prev_sensitive
            if prev_key is None:
                os.environ.pop("COWCAT_AI_TEST_OPENNET_KEY", None)
            else:
                os.environ["COWCAT_AI_TEST_OPENNET_KEY"] = prev_key

    def test_credits_fallback_skips_disconnected_local_model(self):
        """A registry local model missing from the live inventory cannot
        serve the retry; the fallback must skip it."""
        endpoint = {"id": "openrouter", "name": "OpenRouter",
                    "base_url": "", "key_env": "COWCAT_AI_TEST_OPENNET_KEY"}
        body = json.dumps({"error": {"message": "payment required",
                                     "code": 402}})
        with HTTPStub(status=402, body=body) as stub:
            endpoint["base_url"] = "http://127.0.0.1:%d/v1" % stub.port
            # One live model (in the seeded inventory) plus one stale registry
            # entry that no connected machine actually serves.
            self.set_registry(**{
                "lmstudio-local": {"models": [
                    {"id": "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                     "api_model": "qwen3-14b-mlx", "family": "lmstudio-local",
                     "tier": "free", "privacy": "local",
                     "capabilities": {"text": True},
                     "capability_class": "standard"},
                    {"id": "local:lmstudio-community/not-installed",
                     "api_model": "not-installed", "family": "lmstudio-local",
                     "tier": "free", "privacy": "local",
                     "capabilities": {"text": True},
                     "capability_class": "strong", "strengths": ["code"]}]},
                "llamaswap": {"models": []},
                "open_networks": {"endpoints": [endpoint]},
                "open-net": {"models": [
                    {"id": "open:openrouter:stub-paid",
                     "api_model": "stub-paid", "endpoint": "openrouter",
                     "tier": "paid", "family": "open-net",
                     "capabilities": {"text": True},
                     "privacy": "hosted", "max_concurrency": 1},
                    {"id": "open:openrouter:stub-free",
                     "api_model": "stub-free", "endpoint": "openrouter",
                     "tier": "free", "family": "open-net",
                     "capabilities": {"text": True},
                     "privacy": "hosted", "max_concurrency": 1}]}})
            proc = self.run_router(
                "openai-call", "--model", "open:openrouter:stub-paid",
                "--prompt", "hi", "--json",
                env={"COWCAT_AI_TEST_OPENNET_KEY": "test"})
            # The live inventory serves only Qwen; the stale registry entry is
            # not listed and must never be suggested for the retry.
            from datetime import datetime, timezone
            with open(self.tmp + "/state/local_inventory.json", "w") as f:
                json.dump({"schema": 1,
                           "generated": datetime.now(timezone.utc)
                           .astimezone().isoformat(),
                           "hash": "fixture", "entries": [{
                               "id": "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                               "api_model": "qwen3-14b-mlx",
                               "family": "lmstudio-local",
                               "tier": "free"}]}, f)
            proc = self.run_router(
                "openai-call", "--model", "open:openrouter:stub-paid",
                "--prompt", "hi", "--json",
                env={"COWCAT_AI_TEST_OPENNET_KEY": "test"})
        self.assertEqual(proc.returncode, 4, proc.stderr)
        fallback = json.loads(proc.stderr).get("fallback")
        self.assertEqual(fallback, "local:lmstudio-community/Qwen3-14B-MLX-4bit")

    def test_generic_http_errors_never_claim_credits(self):
        endpoint = {"id": "openrouter", "name": "OpenRouter",
                    "base_url": "", "key_env": "COWCAT_AI_TEST_OPENNET_KEY"}
        with HTTPStub(status=500, body='{"error":{"message":"boom"}}') as stub:
            endpoint["base_url"] = "http://127.0.0.1:%d/v1" % stub.port
            self.set_registry(**{
                "open_networks": {"endpoints": [endpoint]},
                "open-net": {"models": [{
                    "id": "open:openrouter:stub-model",
                    "api_model": "stub-model", "endpoint": "openrouter",
                    "tier": "free", "family": "open-net",
                    "capabilities": {"text": True},
                    "privacy": "hosted", "max_concurrency": 1}]}})
            proc = self.run_router(
                "openai-call", "--model", "open:openrouter:stub-model",
                "--prompt", "hi", "--json",
                env={"COWCAT_AI_TEST_OPENNET_KEY": "test"})
        self.assertEqual(proc.returncode, 1, proc.stderr)
        err = json.loads(proc.stderr)
        self.assertEqual(err["error"], "http_500")
        self.assertNotIn("fallback", err)

    def test_openai_call_forwards_agent_context_and_tools(self):
        """The agent's workspace block, compact memory index and tool
        descriptions must reach the provider verbatim — including in mobile
        mode, which appends its terse instruction instead of replacing them."""
        endpoint = {"id": "stubnet", "name": "Stub", "base_url": "http://127.0.0.1:%d/v1",
                    "key_env": "COWCAT_AI_TEST_OPENNET_KEY"}
        marker = "Workspace folder: /tmp/ws on this Mac"
        compact = "verification-before-trust — run the check first"
        shell = ("Run a shell command on the machine that owns the workspace. "
                 "The shell is a normal user shell and is not confined to the workspace.")
        body = {
            "messages": [
                {"role": "system", "content": marker + "\n" + compact},
                {"role": "user", "content": "scan the system"},
            ],
            "tools": [{"type": "function", "function": {
                "name": "run_shell",
                "description": shell,
                "parameters": {"type": "object",
                               "properties": {"command": {"type": "string"}}},
            }}],
            "tool_choice": "auto",
        }
        path = self.tmp + "/agent-context-body.json"
        with open(path, "w") as f:
            json.dump(body, f)
        for mobile in (False, True):
            with HTTPStub(body=openai_body()) as stub:
                endpoint["base_url"] = "http://127.0.0.1:%d/v1" % stub.port
                self.set_registry(**{
                    "open_networks": {"endpoints": [endpoint]},
                    "open-net": {"models": [{
                        "id": "open:stubnet:stub-model", "api_model": "stub-model",
                        "endpoint": "stubnet", "tier": "free", "family": "open-net",
                        "capabilities": {"text": True, "stream": True},
                        "privacy": "hosted", "max_concurrency": 1}]}})
                args = ["openai-call", "--model", "open:stubnet:stub-model",
                        "--body-file", path, "--json"]
                if mobile:
                    args.append("--mobile")
                proc = self.run_router(*args,
                                       env={"COWCAT_AI_TEST_OPENNET_KEY": "test"})
                self.assertEqual(proc.returncode, 0, proc.stderr)
                sent = json.loads(stub.last_body)
                system = sent["messages"][0]
                self.assertEqual(system["role"], "system")
                self.assertIn(marker, system["content"])
                self.assertIn(compact, system["content"])
                self.assertEqual(sent["messages"][1], {"role": "user",
                                                       "content": "scan the system"})
                self.assertEqual(sent["tools"][0]["function"]["name"], "run_shell")
                self.assertEqual(sent["tools"][0]["function"]["description"], shell)
                self.assertEqual(sent.get("tool_choice"), "auto")
                self.assertNotIn("provider", sent)
                if mobile:
                    self.assertGreater(len(system["content"]), len(body["messages"][0]["content"]),
                                       "mobile instruction should be appended, not replace")


if __name__ == "__main__":
    unittest.main()
