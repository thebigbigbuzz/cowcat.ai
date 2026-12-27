"""Comprehensive API + tool-call contract matrix.

Covers every request path the dispatcher exposes (Gemini generateContent and
SSE, OpenAI-compatible local/cloud/open-net), the provider error matrix, empty
and truncated replies, tool-call parsing, caching, and the paid/key gates.
All servers are local stubs; no external network is used.
"""
import http.server
import json
import re
import threading
import time
import unittest

from _router_support import _Harness, ROOT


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
