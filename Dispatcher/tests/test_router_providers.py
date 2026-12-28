"""Dispatcher regression tests: provider catalogues, keys, home paths, and discovery.

Split from the monolithic test_router.py by domain; shared fixtures
live in _router_support.py.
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

from _router_support import (  # noqa: F401
    _GetServer,
    load_router_module,
    _ModelsStub,
)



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

    DEEPINFRA_SECRET = "di-test-key-0123456789"

    def read_config(self):
        with open(self.config) as f:
            return json.load(f)

    def test_provider_key_uses_own_slot_and_keeps_gemini(self):
        # Regression: entering a DeepInfra key in the app used to overwrite
        # the Gemini key because every provider wrote to `api_key`.
        p = self.run_router("key", "set", "--json", stdin=self.SECRET)
        self.assertEqual(p.returncode, 0, p.stderr)
        p = self.run_router("key", "set", "--provider", "deepinfra",
                            "--json", stdin=self.DEEPINFRA_SECRET)
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertTrue(payload["stored"])
        self.assertEqual(payload["provider"], "deepinfra")
        self.assertNotIn(self.DEEPINFRA_SECRET, p.stdout + p.stderr)
        cfg = self.read_config()
        self.assertEqual(cfg["api_key"], self.SECRET)
        self.assertEqual(cfg["open_net_keys"]["deepinfra"],
                         self.DEEPINFRA_SECRET)
        self.assertEqual(os.stat(self.config).st_mode & 0o777, 0o600)
        di = json.loads(self.run_router("key", "status", "--provider",
                                        "deepinfra", "--json").stdout)
        self.assertTrue(di["configured"])
        self.assertEqual(di["source"], "config")
        gem = self.status()
        self.assertTrue(gem["configured"])
        self.assertEqual(gem["source"], "config")
        cleared = self.run_router("key", "clear", "--provider", "deepinfra",
                                  "--json")
        self.assertEqual(cleared.returncode, 0, cleared.stderr)
        cfg = self.read_config()
        self.assertEqual(cfg["api_key"], self.SECRET)
        self.assertNotIn("deepinfra", cfg.get("open_net_keys") or {})
        self.assertTrue(self.status()["configured"])
        di = json.loads(self.run_router("key", "status", "--provider",
                                        "deepinfra", "--json").stdout)
        self.assertFalse(di["configured"])

    def test_provider_key_rejects_unknown_and_env_only(self):
        p = self.run_router("key", "set", "--provider", "nosuch", "--json",
                            stdin="secret")
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(json.loads(p.stderr)["error"], "unknown_provider")
        p = self.run_router("key", "set", "--provider", "lmstudio",
                            "--json", stdin="secret")
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(json.loads(p.stderr)["error"], "env_only_key")
        self.assertEqual(self.read_config()["api_key"], "")

    def test_provider_status_reports_env_override(self):
        p = self.run_router("key", "set", "--provider", "deepinfra",
                            "--json", stdin=self.DEEPINFRA_SECRET)
        self.assertEqual(p.returncode, 0, p.stderr)
        st = json.loads(self.run_router(
            "key", "status", "--provider", "deepinfra", "--json",
            env={"DEEPINFRA_API_KEY": "env-secret"}).stdout)
        self.assertTrue(st["configured"])
        self.assertEqual(st["source"], "env")
        self.assertTrue(st["env_override"])
        self.assertNotIn("env-secret", json.dumps(st))

    def test_llamaswap_provider_slot(self):
        cfg = self.read_config()
        cfg["llamaswap"] = {"servers": [{"id": "jaspurr",
                                         "base_url": "http://127.0.0.1:8080"}]}
        with open(self.config, "w") as f:
            json.dump(cfg, f)
        p = self.run_router("key", "set", "--provider", "jaspurr",
                            "--json", stdin="lsk-test")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = self.read_config()
        self.assertEqual(out["llamaswap_keys"]["jaspurr"], "lsk-test")
        self.assertEqual(out["api_key"], "")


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
        self.assertTrue(local["capabilities"]["tools"])
        self.assertFalse(local["capabilities"]["vision"])
        self.assertIsNone(local["capabilities"]["json"])
        self.assertEqual(local["capability_sources"]["tools"],
                         "provider_metadata")
        self.assertEqual(local["capability_sources"]["json"], "unknown")
        peer = by_id["local:devicec:qwen3.5-4b-mlx"]
        self.assertEqual(peer["privacy"], "cloud")
        self.assertEqual(peer["device"], "TestDeviceC.lan")
        self.assertEqual(peer["capability_class"], "lite")

    def test_absent_capability_fields_are_unknown_not_false(self):
        rows = [{"type": "llm", "modelKey": "mystery",
                 "maxContextLength": 32768},
                {"type": "llm", "modelKey": "explicit",
                 "vision": False, "trainedForToolUse": False}]
        entries = {e["id"]: e for e in self.mod.local_inventory_entries(
            rows, {}, rules=[])}
        unknown = entries["local:mystery"]
        self.assertIsNone(unknown["capabilities"]["vision"])
        self.assertIsNone(unknown["capabilities"]["tools"])
        self.assertIsNone(unknown["capabilities"]["json"])
        self.assertEqual(unknown["capability_sources"]["tools"], "unknown")
        explicit = entries["local:explicit"]
        self.assertFalse(explicit["capabilities"]["vision"])
        self.assertFalse(explicit["capabilities"]["tools"])
        self.assertEqual(explicit["capability_sources"]["tools"],
                         "provider_metadata")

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


if __name__ == "__main__":
    unittest.main()
