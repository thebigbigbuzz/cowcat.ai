"""Queue retry classification: an offline host must not look like a busy one.

Run: python3 -m unittest discover -s tests -v
"""
import importlib.util
import json
import os
import shutil
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def fresh_router():
    tmp = tempfile.mkdtemp(prefix="queue-cap-")
    shutil.copy(os.path.join(ROOT, "router.py"), os.path.join(tmp, "router.py"))
    shutil.copy(os.path.join(ROOT, "registry.json"), os.path.join(tmp, "registry.json"))
    with open(os.path.join(tmp, "config.json"), "w") as fh:
        json.dump({"api_key": "dummy"}, fh)
    os.environ["MODEL_ROUTER_HOME"] = tmp
    spec = importlib.util.spec_from_file_location(
        "router_qcap_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod, tmp


class ContextErrorTest(unittest.TestCase):
    """A provider that rejects an oversized prompt must say so by kind."""

    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_context_overflow_is_its_own_error_kind(self):
        import http.server
        import json as _json
        import threading

        class Overflow(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _send(self, body, code=200):
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                self._send(_json.dumps({"data": [{
                    "id": "tiny", "context_length": 16384,
                    "capabilities": {"function_calling": False}}]}).encode())

            def do_POST(self):
                n = int(self.headers.get("Content-Length", 0))
                self.rfile.read(n)
                body = _json.dumps({"error": {"code": 400, "message":
                    "request (31048 tokens) exceeds the available context size "
                    "(16384 tokens)", "type": "exceed_context_size_error"}}).encode()
                self._send(body, 400)

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Overflow)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            mod, tmp = fresh_router()
            url = "http://127.0.0.1:%d" % srv.server_port
            cfg_path = os.path.join(tmp, "config.json")
            cfg = _json.load(open(cfg_path))
            cfg["llamaswap"] = {"servers": [{"id": "s", "base_url": url}]}
            cfg["llamaswap_keys"] = {"s": "sekret"}
            _json.dump(cfg, open(cfg_path, "w"))
            mod._LLAMASWAP_SYNC_AT["at"] = None
            mod.sync_llamaswap_inventory(force=True)
            import subprocess, sys
            env = dict(os.environ, MODEL_ROUTER_HOME=tmp)
            proc = subprocess.run(
                [sys.executable, os.path.join(tmp, "router.py"), "openai-call",
                 "--model", "llamaswap:s:tiny", "--prompt", "hello " * 2000,
                 "--json"],
                cwd=tmp, capture_output=True, text=True, timeout=60, env=env)
            self.assertEqual(proc.returncode, 1, proc.stderr[:300])
            payload = _json.loads(proc.stderr.strip().splitlines()[-1])
            self.assertEqual(payload["error"], "context_exceeded", payload)
        finally:
            srv.shutdown()
            shutil.rmtree(tmp, ignore_errors=True)


class CapacityClassificationTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_offline_host_is_not_classified_as_capacity(self):
        mod, tmp = fresh_router()
        try:
            detail = ("llama-swap server 'jaspurr' unreachable on every path: "
                      "http://192.168.1.190:8080 (<urlopen error [Errno 65] "
                      "No route to host>)")
            self.assertFalse(mod._is_capacity_error(detail))
            self.assertTrue(mod._is_unreachable_error(detail))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_real_capacity_signals_still_wait(self):
        mod, tmp = fresh_router()
        try:
            for detail in ("model is loading", "no slot available",
                           "server busy", "http_503 temporarily unavailable"):
                self.assertTrue(mod._is_capacity_error(detail), detail)
                self.assertFalse(mod._is_unreachable_error(detail), detail)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_unreachable_markers_cover_the_real_errors(self):
        mod, tmp = fresh_router()
        try:
            for detail in ("connection refused",
                           "<urlopen error [Errno 61] Connection refused>",
                           "No route to host",
                           "nodename nor servname provided",
                           "Network is unreachable"):
                self.assertTrue(mod._is_unreachable_error(detail), detail)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_unreachable_waits_are_bounded_and_short(self):
        mod, tmp = fresh_router()
        try:
            self.assertLessEqual(mod._UNREACHABLE_WAITS, 3)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
