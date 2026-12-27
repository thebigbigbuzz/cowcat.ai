"""Shared fixtures and helpers for the dispatcher test suites.

Imported by test_router_*.py and the related suites so the domain
files stay focused and no module redefines stub servers or harnesses.
"""

import http.server
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
try:
    from _support import clean_env
except ImportError:  # package-style import
    from ._support import clean_env
from datetime import datetime, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class StubServer:
    def __init__(self, mode="call", delay=0.0):
        self.mode = mode
        self.delay = delay
        self.count = 0
        self.last_body = b""
        self.max_tokens_seen = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                outer.count += 1
                raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                outer.last_body = raw
                if outer.delay:
                    time.sleep(outer.delay)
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


class _ModelsStub:
    """Answers GET /v1/models with one model id (JIT-style listing)."""

    def __init__(self):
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
