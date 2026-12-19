"""Tests for the llama-swap dispatcher provider family.

Run: python3 -m unittest discover -s tests -v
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
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class Stub:
    """Tiny llama-swap stub: /health, /v1/models, POST /chat/completions."""

    def __init__(self):
        self.port = None
        self.post_paths = []
        self.get_paths = []
        self.last_body = b""
        outer = self

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _send(self, body, code=200):
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                outer.get_paths.append(self.path)
                if self.path == "/health":
                    self._send(b"OK")
                elif self.path == "/v1/models":
                    body = json.dumps({"data": [
                        {"id": "qwen4-35b", "context_length": 32768,
                         "status": {"value": "loaded"},
                         "input_modalities": ["text"],
                         "capabilities": {"function_calling": True}},
                        {"id": "flint-1.1", "context_length": 65536,
                         "status": {"value": "unloaded"},
                         "input_modalities": ["text"],
                         "capabilities": {"function_calling": True}},
                        {"id": "gemma-4-12b", "context_length": 65536,
                         "status": {"value": "unloaded"},
                         "input_modalities": ["text"],
                         "architecture": {"input_modalities": ["text", "image"]},
                         "capabilities": {"function_calling": True}},
                        {"id": "qwen3.5-9b", "context_length": 131072,
                         "status": {"value": "unloaded"},
                         "input_modalities": ["text"],
                         "capabilities": {"function_calling": True}},
                    ]}).encode()
                    self._send(body)
                else:
                    self._send(b"{}", 404)

            def do_POST(self):
                outer.post_paths.append(self.path)
                n = int(self.headers.get("Content-Length", 0))
                outer.last_body = self.rfile.read(n)
                if self.path == "/v1/chat/completions":
                    body = json.dumps({
                        "model": json.loads(outer.last_body or b"{}").get("model"),
                        "choices": [{"message": {"role": "assistant",
                                                 "content": "ok"},
                                     "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 5, "completion_tokens": 1}}).encode()
                    self._send(body)
                else:
                    self._send(b"{}", 404)

        self._srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self._srv.server_address[1]
        threading.Thread(target=self._srv.serve_forever, daemon=True).start()

    def base(self):
        return "http://127.0.0.1:%d" % self.port

    def close(self):
        self._srv.shutdown()

    def __enter__(self):
        return self

    def __exit__(self, *a):
        self.close()


def make_home(server_cfg=None):
    """Build an isolated home. `server_cfg` is the `llamaswap` block; any
    `llamaswap_keys` inside it are hoisted to the documented top level so the
    tests exercise the shipped config layout."""
    tmp = tempfile.mkdtemp(prefix="llama-test-")
    shutil.copy(os.path.join(ROOT, "router.py"), os.path.join(tmp, "router.py"))
    shutil.copy(os.path.join(ROOT, "registry.json"), os.path.join(tmp, "registry.json"))
    cfg = {"api_key": "dummy"}
    if server_cfg is not None:
        block = dict(server_cfg)
        keys = block.pop("llamaswap_keys", None)
        cfg["llamaswap"] = block
        if keys:
            cfg["llamaswap_keys"] = keys
    with open(os.path.join(tmp, "config.json"), "w") as f:
        json.dump(cfg, f)
    return tmp


def load_router(tmp):
    os.environ["MODEL_ROUTER_HOME"] = tmp
    spec = importlib.util.spec_from_file_location(
        "router_ls_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def fresh_router(server_cfg=None):
    tmp = make_home(server_cfg)
    return load_router(tmp), tmp


def run_cli(tmp, *args, env=None):
    e = os.environ.copy()
    e["MODEL_ROUTER_HOME"] = tmp
    if env:
        e.update(env)
    return subprocess.run(
        [sys.executable, os.path.join(tmp, "router.py")] + list(args),
        cwd=tmp, capture_output=True, text=True, timeout=45, env=e)


class GatingTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_family_hidden_and_sync_noop_without_server(self):
        mod, tmp = fresh_router()  # no llamaswap config
        self.assertFalse(mod.llamaswap_enabled())
        self.assertEqual(mod.sync_llamaswap_inventory(force=True),
                         {"changed": False, "count": 0})
        reg = {"x": 1}
        self.assertEqual(mod.registry_with_llamaswap(reg), reg)
        shutil.rmtree(tmp, ignore_errors=True)

    def test_key_resolution_env_then_stored(self):
        mod, tmp = fresh_router({"servers": [{"id": "jaspurr", "key_env": "JASPURR_API_KEY"}]})
        srv = mod._llamaswap_server_by_id("jaspurr")
        self.assertIsNone(mod._llamaswap_key(srv))
        os.environ["JASPURR_API_KEY"] = "fromenv"
        try:
            self.assertEqual(mod._llamaswap_key(srv), "fromenv")
        finally:
            os.environ.pop("JASPURR_API_KEY", None)
        # stored key fallback
        mod2, tmp2 = fresh_router({"servers": [{"id": "jaspurr"}],
                                   "llamaswap_keys": {"jaspurr": "stored"}})
        self.assertEqual(mod2._llamaswap_key(mod2._llamaswap_server_by_id("jaspurr")),
                         "stored")
        shutil.rmtree(tmp, ignore_errors=True)
        shutil.rmtree(tmp2, ignore_errors=True)


class InventoryTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_sync_populates_registry_with_mapped_metadata(self):
        with Stub() as s:
            mod, tmp = fresh_router({
                "servers": [{"id": "jaspurr", "base_url": s.base()}],
                "llamaswap_keys": {"jaspurr": "sekret"}})
            self.assertTrue(mod.llamaswap_enabled())
            res = mod.sync_llamaswap_inventory(force=True)
            self.assertEqual(res["count"], 4)
            reg = json.loads(open(os.path.join(tmp, "registry.json")).read())
            mod.registry_with_llamaswap(reg)
            models = reg["llamaswap"]["models"]
            ids = {m["id"] for m in models}
            self.assertIn("llamaswap:jaspurr:qwen4-35b", ids)
            q = [x for x in models if x["id"] == "llamaswap:jaspurr:qwen4-35b"][0]
            self.assertEqual(q["capability_class"], "strong")
            self.assertEqual(q["context"], 32768)
            self.assertTrue(q["capabilities"]["tools"])
            v = [x for x in models if x["id"] == "llamaswap:jaspurr:gemma-4-12b"][0]
            self.assertTrue(v["capabilities"]["vision"])
            self.assertEqual(v["strengths"], ["vision", "chat"])
            shutil.rmtree(tmp, ignore_errors=True)

    def test_multi_server_merge_keeps_every_server_model(self):
        with Stub() as a, Stub() as b:
            mod, tmp = fresh_router({
                "servers": [{"id": "a", "base_url": a.base()},
                             {"id": "b", "base_url": b.base()}],
                "llamaswap_keys": {"a": "sekret", "b": "sekret"}})
            res = mod.sync_llamaswap_inventory(force=True)
            self.assertEqual(res["count"], 8)  # 4 per server, not deduped across
            reg = json.loads(open(os.path.join(tmp, "registry.json")).read())
            mod.registry_with_llamaswap(reg)
            ids = {m["id"] for m in reg["llamaswap"]["models"]}
            servers = {m["server"] for m in reg["llamaswap"]["models"]}
            self.assertEqual(len(ids), 8)
            self.assertEqual(servers, {"a", "b"})
            shutil.rmtree(tmp, ignore_errors=True)


class ReachTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_health_accepts_keyed_server(self):
        """401/403 means the server is alive and wants a key, not that it is down."""
        import http.server, threading
        mod, tmp = fresh_router({"servers": []})
        class Keyed(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(401); self.end_headers()
            def log_message(self, *a):
                pass
        srv = http.server.HTTPServer(("127.0.0.1", 0), Keyed)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            url = "http://127.0.0.1:%d" % srv.server_port
            self.assertTrue(mod._llamaswap_health(url))
        finally:
            srv.shutdown()
            shutil.rmtree(tmp, ignore_errors=True)

    def test_last_good_url_is_promoted(self):
        """A flapping box should not pay a probe on every call."""
        with Stub() as tunnel, Stub() as lan:
            mod, tmp = fresh_router({"servers": [{
                "id": "jaspurr", "base_url": lan.base(),
                "tunnel_base_url": tunnel.base()}]})
            server = mod._llamaswap_server_by_id("jaspurr")
            order = mod._llamaswap_ordered_urls(server)
            self.assertEqual(order[0], tunnel.base().rstrip("/"))
            mod._llamaswap_mark_good(server, lan.base().rstrip("/"))
            order = mod._llamaswap_ordered_urls(server)
            self.assertEqual(order[0], lan.base().rstrip("/"))
            self.assertEqual(order[1], tunnel.base().rstrip("/"))
            shutil.rmtree(tmp, ignore_errors=True)

    def test_pick_url_prefers_tunnel_when_reachable(self):
        with Stub() as tunnel, Stub() as lan:
            mod, tmp = fresh_router({
                "servers": [{"id": "jaspurr", "base_url": lan.base(),
                             "tunnel_base_url": tunnel.base()}],
                "llamaswap_keys": {"jaspurr": "sekret"}})
            picked = mod._llamaswap_pick_url(mod._llamaswap_server_by_id("jaspurr"))
            self.assertEqual(picked, tunnel.base().rstrip("/"))
            shutil.rmtree(tmp, ignore_errors=True)

    def test_pick_url_falls_back_to_base_when_tunnel_down(self):
        with Stub() as lan:
            dead = "http://127.0.0.1:1"
            mod, tmp = fresh_router({
                "servers": [{"id": "jaspurr", "base_url": lan.base(),
                             "tunnel_base_url": dead}],
                "llamaswap_keys": {"jaspurr": "sekret"}})
            picked = mod._llamaswap_pick_url(mod._llamaswap_server_by_id("jaspurr"))
            self.assertEqual(picked, lan.base().rstrip("/"))
            shutil.rmtree(tmp, ignore_errors=True)


class CliTest(unittest.TestCase):
    def test_family_hidden_in_list_when_absent(self):
        tmp = make_home()
        p = run_cli(tmp, "list", "--provider", "llamaswap", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.strip(), "[]")
        shutil.rmtree(tmp, ignore_errors=True)

    def test_sync_status_and_list(self):
        with Stub() as s:
            tmp = make_home({"servers": [{"id": "jaspurr", "base_url": s.base()}],
                             "llamaswap_keys": {"jaspurr": "sekret"}})
            p = run_cli(tmp, "llamaswap", "sync", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            p = run_cli(tmp, "llamaswap", "status", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            rows = json.loads(p.stdout)
            self.assertEqual(len(rows), 4)
            self.assertTrue(all(r["status"] in ("loaded", "unloaded")
                                for r in rows), rows)
            p = run_cli(tmp, "list", "--provider", "llamaswap", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(len(json.loads(p.stdout)), 4)
            shutil.rmtree(tmp, ignore_errors=True)

    def test_load_command_manual_override(self):
        with Stub() as s:
            tmp = make_home({"servers": [{"id": "jaspurr", "base_url": s.base()}],
                             "llamaswap_keys": {"jaspurr": "sekret"}})
            p = run_cli(tmp, "llamaswap", "load", "qwen4-35b")
            self.assertEqual(p.returncode, 0, p.stderr)
            out = json.loads(p.stdout)
            self.assertEqual(out["server"], "jaspurr")
            self.assertIn(out["status"], ("loaded", "unloaded"), p.stdout)
            shutil.rmtree(tmp, ignore_errors=True)

    def test_openai_call_reaches_llamaswap(self):
        with Stub() as s:
            tmp = make_home({"servers": [{"id": "jaspurr", "base_url": s.base()}],
                             "llamaswap_keys": {"jaspurr": "sekret"}})
            run_cli(tmp, "llamaswap", "sync")
            p = run_cli(tmp, "openai-call", "--model",
                        "llamaswap:jaspurr:qwen4-35b", "--prompt", "hi", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            out = json.loads(p.stdout)
            self.assertEqual(out["reply"], "ok")
            self.assertEqual(s.post_paths[-1], "/v1/chat/completions")
            shutil.rmtree(tmp, ignore_errors=True)

    def test_auto_swap_prewarms_before_real_call(self):
        with Stub() as s:
            tmp = make_home({"servers": [{"id": "jaspurr", "base_url": s.base()}],
                             "auto_swap": True,
                             "llamaswap_keys": {"jaspurr": "sekret"}})
            run_cli(tmp, "llamaswap", "sync")
            before = len(s.post_paths)
            p = run_cli(tmp, "openai-call", "--model",
                        "llamaswap:jaspurr:qwen3.5-9b", "--prompt", "hi", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            # qwen3.5-9b starts unloaded: the prewarm POST precedes the real call.
            self.assertGreaterEqual(len(s.post_paths), before + 2,
                                    "expected a prewarm POST before the real call")
            shutil.rmtree(tmp, ignore_errors=True)

    def test_auto_swap_skips_prewarm_when_already_loaded(self):
        with Stub() as s:
            tmp = make_home({"servers": [{"id": "jaspurr", "base_url": s.base()}],
                             "auto_swap": True,
                             "llamaswap_keys": {"jaspurr": "sekret"}})
            run_cli(tmp, "llamaswap", "sync")
            before = len(s.post_paths)
            p = run_cli(tmp, "openai-call", "--model",
                        "llamaswap:jaspurr:qwen4-35b", "--prompt", "hi", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            # qwen4-35b is already loaded in the stub: only the real call runs.
            self.assertEqual(len(s.post_paths), before + 1,
                            "loaded model should not be prewarmed")
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
