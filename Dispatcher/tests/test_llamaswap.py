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
try:
    from _support import clean_env
except ImportError:  # package-style import
    from ._support import clean_env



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
        self._srv.server_close()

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
    e = clean_env()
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
                         {"changed": False, "count": 0, "stale": []})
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


class InventoryRetentionTest(unittest.TestCase):
    """A server that blips must not erase the models it contributed yesterday.

    Regression: one failed catalogue fetch rewrote the overlay without that
    server, `dispatch` then saw no LAN candidates, and queued jobs died with
    unknown_model while both servers were answering again seconds later.
    """

    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def _cfg(self, mod_tmp, servers):
        path = os.path.join(mod_tmp, "config.json")
        with open(path) as fh:
            cfg = json.load(fh)
        cfg["llamaswap"] = {"servers": servers}
        cfg["llamaswap_keys"] = {s["id"]: "sekret" for s in servers if s.get("id")}
        with open(path, "w") as fh:
            json.dump(cfg, fh)

    def test_unreachable_server_keeps_last_known_entries(self):
        with Stub() as a:
            mod, tmp = fresh_router({
                "servers": [{"id": "a", "base_url": a.base()}],
                "llamaswap_keys": {"a": "sekret"}})
            first = mod.sync_llamaswap_inventory(force=True)
            self.assertEqual(first["count"], 4)
            self.assertEqual(first["stale"], [])
            base_url = a.base()
        # server is down now
        res = mod.sync_llamaswap_inventory(force=True)
        self.assertEqual(res["count"], 4)
        self.assertEqual(res["stale"], ["a"])
        overlay = mod.llamaswap_inventory_overlay()
        self.assertEqual({e["server"] for e in overlay}, {"a"})
        self.assertEqual(mod.llamaswap_inventory_stale(), ["a"])
        self.assertTrue(base_url)
        shutil.rmtree(tmp, ignore_errors=True)

    def test_total_outage_never_wipes_the_overlay(self):
        with Stub() as a, Stub() as b:
            mod, tmp = fresh_router({
                "servers": [{"id": "a", "base_url": a.base()},
                             {"id": "b", "base_url": b.base()}],
                "llamaswap_keys": {"a": "sekret", "b": "sekret"}})
            self.assertEqual(mod.sync_llamaswap_inventory(force=True)["count"], 8)
        res = mod.sync_llamaswap_inventory(force=True)
        self.assertEqual(res["count"], 8)
        self.assertEqual(res["stale"], ["a", "b"])
        self.assertEqual(len(mod.llamaswap_inventory_overlay()), 8)
        shutil.rmtree(tmp, ignore_errors=True)

    def test_recovered_server_replaces_cached_entries(self):
        with Stub() as a:
            mod, tmp = fresh_router({
                "servers": [{"id": "a", "base_url": a.base()}],
                "llamaswap_keys": {"a": "sekret"}})
            mod.sync_llamaswap_inventory(force=True)
            url = a.base()
            self.assertEqual(mod.sync_llamaswap_inventory(force=True)["stale"], [])
            # simulate a stale cache from the same server, then a healthy fetch
            overlay_path = mod.LLAMASWAP_INVENTORY_PATH
            data = json.load(open(overlay_path))
            data["entries"].append(dict(data["entries"][0], id="llamaswap:a:ghost"))
            data["stale_servers"] = ["a"]
            json.dump(data, open(overlay_path, "w"))
            mod._LLAMASWAP_SYNC_AT["at"] = None
            res = mod.sync_llamaswap_inventory(force=True)
            ids = {e["id"] for e in mod.llamaswap_inventory_overlay()}
            self.assertNotIn("llamaswap:a:ghost", ids)
            self.assertEqual(res["count"], 4)
            self.assertTrue(url)
        shutil.rmtree(tmp, ignore_errors=True)

    def test_unreadable_config_never_wipes_the_overlay(self):
        """A truncated config is a write accident, not a removal."""
        with Stub() as a:
            mod, tmp = fresh_router({
                "servers": [{"id": "a", "base_url": a.base()}],
                "llamaswap_keys": {"a": "sekret"}})
            self.assertEqual(mod.sync_llamaswap_inventory(force=True)["count"], 4)
            with open(os.path.join(tmp, "config.json"), "w") as fh:
                fh.write('{"api_key": "du')  # mid-write
            mod._LLAMASWAP_SYNC_AT["at"] = None
            res = mod.sync_llamaswap_inventory(force=True)
            self.assertEqual(res["count"], 4)
            self.assertEqual(len(mod.llamaswap_inventory_overlay()), 4)
        shutil.rmtree(tmp, ignore_errors=True)

    def test_removed_server_entries_are_dropped(self):
        with Stub() as a:
            mod, tmp = fresh_router({
                "servers": [{"id": "a", "base_url": a.base()}],
                "llamaswap_keys": {"a": "sekret"}})
            self.assertEqual(mod.sync_llamaswap_inventory(force=True)["count"], 4)
            self._cfg(tmp, [])
            mod._LLAMASWAP_SYNC_AT["at"] = None
            res = mod.sync_llamaswap_inventory(force=True)
            self.assertEqual(res["count"], 0)
            self.assertEqual(mod.llamaswap_inventory_overlay(), [])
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

    def test_blacklisted_model_stays_listed_manual_only(self):
        with Stub() as s:
            tmp = make_home({"servers": [{"id": "jaspurr",
                                           "base_url": s.base()}],
                             "llamaswap_keys": {"jaspurr": "sekret"}})
            run_cli(tmp, "llamaswap", "sync", "--json")
            add = run_cli(tmp, "blacklist", "--add", "--model",
                          "llamaswap:jaspurr:qwen4-35b")
            self.assertEqual(add.returncode, 0, add.stderr)
            p = run_cli(tmp, "list", "--provider", "llamaswap", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            by_id = {r["model"]["name"]: r for r in json.loads(p.stdout)}
            self.assertIn("llamaswap:jaspurr:qwen4-35b", by_id)
            self.assertTrue(by_id["llamaswap:jaspurr:qwen4-35b"]["manual_only"])
            self.assertFalse(by_id["llamaswap:jaspurr:flint-1.1"]["manual_only"])
            # The blacklist still stops delegated routing to it.
            sub = run_cli(tmp, "queue", "submit", "--model",
                          "llamaswap:jaspurr:qwen4-35b", "--prompt", "hi",
                          "--no-start", "--json")
            self.assertEqual(sub.returncode, 6, sub.stderr)
            self.assertEqual(json.loads(sub.stderr)["error"],
                             "model_blacklisted")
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

    def test_openai_call_sends_cache_prompt_to_llamaswap(self):
        """llama.cpp reuses the prompt KV cache only when cache_prompt is
        true; agent rounds re-send the same 50-70k-token prefix each time."""
        with Stub() as s:
            tmp = make_home({"servers": [{"id": "jaspurr", "base_url": s.base()}],
                             "llamaswap_keys": {"jaspurr": "sekret"}})
            run_cli(tmp, "llamaswap", "sync", "--json")
            p = run_cli(tmp, "openai-call", "--model",
                        "llamaswap:jaspurr:qwen4-35b", "--prompt", "hi", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            sent = json.loads(s.last_body)
            self.assertIs(sent.get("cache_prompt"), True, sent)
            shutil.rmtree(tmp, ignore_errors=True)


class SensitiveLlamaswapTest(unittest.TestCase):
    """Sensitive mode: fully LAN-only llama-swap servers are allowed with a
    warning; a server with any public/tunnel URL is never contacted."""

    def tearDown(self):
        # fresh_router() sets MODEL_ROUTER_HOME in-process; leaking it would
        # redirect every later test's subprocess to this temp home.
        os.environ.pop("MODEL_ROUTER_HOME", None)

    SENSITIVE = {"COWCAT_AI_SENSITIVE": "1",
                 "COWCAT_AI_WAKE_LOCAL_MODELS": "0",
                 "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": "1",
                 "LMSTUDIO_BASE_URL": "http://127.0.0.1:9/v1"}

    def _home(self, stub=None, extra_server=None):
        server = {"id": "jaspurr", "base_url": stub.base() if stub else
                  "http://127.0.0.1:9"}
        server.update(extra_server or {})
        tmp = make_home({"servers": [server],
                         "llamaswap_keys": {"jaspurr": "sekret"}})
        reg_path = os.path.join(tmp, "registry.json")
        with open(reg_path) as f:
            reg = json.load(f)
        reg["lmstudio-local"] = {"models": []}
        with open(reg_path, "w") as f:
            json.dump(reg, f)
        # Populate the overlay once (non-sensitive) so explicit-model refusal
        # paths are exercised with a known model, not just an unknown id.
        if stub is not None:
            p = run_cli(tmp, "llamaswap", "sync")
            if p.returncode != 0:
                raise AssertionError(p.stderr)
        return tmp

    def test_host_is_lan_rules(self):
        mod, tmp = fresh_router()
        for good in ("127.0.0.1", "192.168.1.20", "10.0.0.5", "172.20.1.2",
                     "mac-mini.local", "box.lan", "::1", "fd12:3456::1",
                     "fe80::1"):
            self.assertTrue(mod._host_is_lan(good), good)
        for bad in ("8.8.8.8", "example.com", "100.64.1.2", "172.32.0.1",
                    "jaspurr.ts.net", "300.1.1.1", ""):
            self.assertFalse(mod._host_is_lan(bad), bad)
        self.assertTrue(mod._llamaswap_server_is_lan(
            {"id": "box", "base_url": "http://mac-mini.local:8080"}))
        self.assertFalse(mod._llamaswap_server_is_lan(
            {"id": "box", "base_url": "http://192.168.1.20:8080",
             "tunnel_base_url": "https://box.example.com"}))
        shutil.rmtree(tmp, ignore_errors=True)

    def test_lan_server_is_routable_with_warning(self):
        with Stub() as s:
            tmp = self._home(s)
            p = run_cli(tmp, "dispatch", "--task", "summarize a document",
                        "--privacy", "wan-allowed", "--json",
                        env=self.SENSITIVE)
            self.assertEqual(p.returncode, 0, p.stderr)
            r = json.loads(p.stdout)
            self.assertTrue(r["sensitive"])
            self.assertEqual(r["primary"]["provider"], "llamaswap")
            self.assertEqual(r["profile"]["private_only"], False)
            self.assertTrue(any("sensitive" in w.lower()
                                and "lan" in w.lower()
                                for w in r["warnings"]), r["warnings"])
            # queue submit accepts the LAN model under sensitive
            q = run_cli(tmp, "queue", "submit", "--model",
                        "llamaswap:jaspurr:qwen4-35b", "--prompt", "hi",
                        "--no-start", "--json", env=self.SENSITIVE)
            self.assertEqual(q.returncode, 0, q.stderr)
            self.assertTrue(json.loads(q.stdout)["sensitive"])
            # and the execution path runs it
            c = run_cli(tmp, "openai-call", "--model",
                        "llamaswap:jaspurr:qwen4-35b", "--prompt", "hi",
                        "--json", env=self.SENSITIVE)
            self.assertEqual(c.returncode, 0, c.stderr)
            self.assertEqual(json.loads(c.stdout)["reply"], "ok")
            shutil.rmtree(tmp, ignore_errors=True)

    def test_private_only_still_excludes_lan_server(self):
        with Stub() as s:
            tmp = self._home(s)
            p = run_cli(tmp, "interact", "--task", "x", "--model",
                        "llamaswap:jaspurr:qwen4-35b", "--private-only",
                        "--no-start", "--json", env=self.SENSITIVE)
            self.assertNotEqual(p.returncode, 0)
            self.assertIn("privacy", (p.stderr + p.stdout).lower())
            shutil.rmtree(tmp, ignore_errors=True)

    def test_wan_server_is_never_contacted(self):
        with Stub() as s:
            # The tunnel URL is public, so the whole server is WAN: the LAN
            # URL must not rescue it and not one request may reach it.
            tmp = self._home(s, {"tunnel_base_url": "https://box.example.com"})
            # The overlay already holds this WAN server's models; sensitive
            # mode must still refuse it everywhere and never contact it.
            s.get_paths.clear()
            s.post_paths.clear()
            for args in (("interact", "--task", "x", "--model",
                          "llamaswap:jaspurr:qwen4-35b", "--no-start", "--json"),
                         ("queue", "submit", "--model",
                          "llamaswap:jaspurr:qwen4-35b", "--prompt", "hi",
                          "--no-start", "--json"),
                         ("openai-call", "--model",
                          "llamaswap:jaspurr:qwen4-35b", "--prompt", "hi",
                          "--json"),
                         ("llamaswap", "load", "qwen4-35b")):
                p = run_cli(tmp, *args, env=self.SENSITIVE)
                self.assertNotEqual(p.returncode, 0, args)
                self.assertIn("privacy", (p.stderr + p.stdout).lower(), args)
            for args in (("llamaswap", "status", "--json"),
                         ("llamaswap", "list", "--json"),
                         ("list", "--provider", "llamaswap", "--json")):
                p = run_cli(tmp, *args, env=self.SENSITIVE)
                self.assertEqual(p.returncode, 0, (args, p.stderr))
                self.assertEqual(json.loads(p.stdout), [], (args, p.stdout))
            p = run_cli(tmp, "llamaswap", "sync", "--json", env=self.SENSITIVE)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(json.loads(p.stdout).get("count"), 0, p.stdout)
            self.assertEqual(s.get_paths, [], "WAN server was contacted")
            self.assertEqual(s.post_paths, [], "WAN server was contacted")
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()


class ModelConcurrencyTest(unittest.TestCase):
    """Slots a server really has must reach the queue's capacity model."""

    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_model_concurrency_override_is_applied(self):
        with Stub() as a:
            mod, tmp = fresh_router({
                "servers": [{"id": "a", "base_url": a.base()}],
                "llamaswap_keys": {"a": "sekret"},
                "model_concurrency": {"qwen4-35b": 2, "flint-1.1": 3}})
            mod.sync_llamaswap_inventory(force=True)
            by_api = {e["api_model"]: e for e in mod.llamaswap_inventory_overlay()}
            self.assertEqual(by_api["qwen4-35b"]["max_concurrency"], 2)
            self.assertEqual(by_api["flint-1.1"]["max_concurrency"], 3)
            self.assertEqual(by_api["gemma-4-12b"]["max_concurrency"], 1)
        shutil.rmtree(tmp, ignore_errors=True)

    def test_override_is_clamped(self):
        with Stub() as a:
            mod, tmp = fresh_router({
                "servers": [{"id": "a", "base_url": a.base()}],
                "llamaswap_keys": {"a": "sekret"},
                "model_concurrency": {"qwen4-35b": 999, "flint-1.1": 0}})
            mod.sync_llamaswap_inventory(force=True)
            by_api = {e["api_model"]: e for e in mod.llamaswap_inventory_overlay()}
            self.assertLessEqual(by_api["qwen4-35b"]["max_concurrency"], 16)
            self.assertEqual(by_api["flint-1.1"]["max_concurrency"], 1)
        shutil.rmtree(tmp, ignore_errors=True)
