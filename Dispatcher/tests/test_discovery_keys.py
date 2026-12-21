"""Tests for API-key-aware endpoint probing and scan key snapshots.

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
SECRET = "very-secret-llamaswap-key"


class AuthStub:
    """OpenAI-compatible stub that requires Bearer SECRET on /v1/models."""

    def __init__(self, key=SECRET):
        self.port = None
        self.auth_seen = []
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
                auth = self.headers.get("Authorization")
                outer.auth_seen.append(auth)
                if self.path not in ("/v1/models", "/models"):
                    self._send(b"{}", 404)
                    return
                if auth != "Bearer " + key:
                    self._send(b'{"error":"unauthorized"}', 401)
                    return
                body = json.dumps({"data": [
                    {"id": "flint-1.1"}, {"id": "qwen4-35b"},
                ]}).encode()
                self._send(body)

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


class RedirectStub:
    """Answers every GET with a 302 to another server."""

    def __init__(self, target_base):
        self.port = None
        target = target_base

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                self.send_response(302)
                self.send_header("Location", target + self.path)
                self.send_header("Content-Length", "0")
                self.end_headers()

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


def make_home(servers=None, llamaswap_keys=None, open_net_keys=None,
              api_key="dummy-gemini"):
    tmp = tempfile.mkdtemp(prefix="discovery-key-test-")
    shutil.copy(os.path.join(ROOT, "router.py"), os.path.join(tmp, "router.py"))
    shutil.copy(os.path.join(ROOT, "registry.json"), os.path.join(tmp, "registry.json"))
    cfg = {"api_key": api_key}
    if servers is not None:
        cfg["llamaswap"] = {"servers": servers}
    if llamaswap_keys:
        cfg["llamaswap_keys"] = llamaswap_keys
    if open_net_keys:
        cfg["open_net_keys"] = open_net_keys
    with open(os.path.join(tmp, "config.json"), "w") as f:
        json.dump(cfg, f)
    return tmp


def load_router(tmp):
    os.environ["MODEL_ROUTER_HOME"] = tmp
    spec = importlib.util.spec_from_file_location(
        "router_scan_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def run_cli(tmp, *args, env=None):
    e = clean_env()
    e["MODEL_ROUTER_HOME"] = tmp
    if env:
        e.update(env)
    return subprocess.run(
        [sys.executable, os.path.join(tmp, "router.py")] + list(args),
        cwd=tmp, capture_output=True, text=True, timeout=45, env=e)


class DiscoveryKeyTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_origin_matching_and_open_net(self):
        tmp = make_home(
            servers=[{"id": "jaspurr", "base_url": "http://192.168.1.190:8080"}],
            llamaswap_keys={"jaspurr": SECRET},
            open_net_keys={"openrouter": "sk-or-test"})
        mod = load_router(tmp)
        key, source = mod._discovery_key_for_base("http://192.168.1.190:8080/v1")
        self.assertEqual((key, source), (SECRET, "llamaswap_keys.jaspurr"))
        # Path differences and trailing slashes still match the same origin.
        key, source = mod._discovery_key_for_base("HTTP://192.168.1.190:8080/")
        self.assertEqual((key, source), (SECRET, "llamaswap_keys.jaspurr"))
        # A different port is a different origin.
        self.assertEqual(mod._discovery_key_for_base("http://192.168.1.190:8081/v1"),
                         (None, "none"))
        # Open-network endpoints resolve through the registry base_url.
        key, source = mod._discovery_key_for_base("https://openrouter.ai/api/v1")
        self.assertEqual((key, source), ("sk-or-test", "open_net_keys.openrouter"))
        # Default-port normalization: explicit :443 matches an implicit https URL.
        self.assertEqual(mod._endpoint_origin("https://openrouter.ai:443/api/v1"),
                         mod._endpoint_origin("https://openrouter.ai/api/v1"))
        shutil.rmtree(tmp, ignore_errors=True)

    def test_probe_uses_key_and_never_returns_it(self):
        with AuthStub() as stub:
            tmp = make_home(
                servers=[{"id": "jaspurr", "base_url": stub.base()}],
                llamaswap_keys={"jaspurr": SECRET})
            mod = load_router(tmp)
            res = mod.probe_endpoint_with_key(stub.base() + "/v1")
            self.assertEqual(res["kind"], "ok")
            self.assertEqual(res["status"], 200)
            self.assertEqual(res["models"], ["flint-1.1", "qwen4-35b"])
            self.assertEqual(res["auth"], "bearer")
            self.assertEqual(res["key_source"], "llamaswap_keys.jaspurr")
            self.assertNotIn(SECRET, json.dumps(res))
            self.assertIn("Bearer " + SECRET, stub.auth_seen)
            # endpoint-key deliberately exposes the key only for its caller.
            got = mod.endpoint_key_for(stub.base() + "/v1")
            self.assertTrue(got["found"])
            self.assertEqual(got["key"], SECRET)
            self.assertIsNone(mod.endpoint_key_for("http://127.0.0.1:1/v1")["key"])
            shutil.rmtree(tmp, ignore_errors=True)

    def test_probe_without_key_reports_auth(self):
        with AuthStub() as stub:
            tmp = make_home(servers=[{"id": "jaspurr", "base_url": stub.base()}])
            mod = load_router(tmp)
            res = mod.probe_endpoint_with_key(stub.base())
            self.assertEqual(res["kind"], "auth")
            self.assertEqual(res["status"], 401)
            self.assertEqual(res["auth"], "none")
            self.assertEqual(res["key_source"], "llamaswap_keys.jaspurr")
            shutil.rmtree(tmp, ignore_errors=True)

    def test_probe_refuses_redirects_and_never_forwards_key(self):
        with AuthStub() as target, RedirectStub(target.base()) as redir:
            tmp = make_home(
                servers=[{"id": "jaspurr", "base_url": redir.base()}],
                llamaswap_keys={"jaspurr": SECRET})
            mod = load_router(tmp)
            res = mod.probe_endpoint_with_key(redir.base() + "/v1")
            self.assertEqual(res["kind"], "redirect")
            self.assertEqual(res["status"], 302)
            self.assertEqual(target.auth_seen, [], "redirect must not forward the key")
            self.assertNotIn(SECRET, json.dumps(res))
            shutil.rmtree(tmp, ignore_errors=True)

    def test_probe_rejects_public_http_and_invalid_urls(self):
        tmp = make_home()
        mod = load_router(tmp)
        res = mod.probe_endpoint_with_key("http://example.com:8080/v1")
        self.assertEqual(res["kind"], "insecure_url")
        self.assertEqual(res["status"], -1)
        self.assertEqual(mod.probe_endpoint_with_key("not a url")["kind"], "invalid_url")
        shutil.rmtree(tmp, ignore_errors=True)

    def test_models_url_shapes(self):
        tmp = make_home()
        mod = load_router(tmp)
        self.assertEqual(mod._probe_models_url("http://h:8080"), "http://h:8080/v1/models")
        self.assertEqual(mod._probe_models_url("http://h:8080/v1/"), "http://h:8080/v1/models")
        self.assertEqual(mod._probe_models_url("https://h/api/v1"), "https://h/api/v1/models")
        self.assertEqual(mod._probe_models_url("http://h:1/v1/models"), "http://h:1/v1/models")
        shutil.rmtree(tmp, ignore_errors=True)

    def test_scan_keys_snapshot_has_no_secrets(self):
        with AuthStub() as stub:
            tmp = make_home(
                servers=[{"id": "jaspurr", "base_url": stub.base()},
                         {"id": "bare", "base_url": "http://192.168.1.50:8080"}],
                llamaswap_keys={"jaspurr": SECRET},
                open_net_keys={"openrouter": "sk-or-test"},
                api_key="gemini-secret")
            mod = load_router(tmp)
            snap = mod.scan_keys_snapshot()
            self.assertEqual(snap["schema"], 1)
            self.assertTrue(snap["gemini"]["configured"])
            self.assertEqual(snap["gemini"]["source"], "config")
            by_id = {s["id"]: s for s in snap["llamaswap"]["servers"]}
            self.assertTrue(by_id["jaspurr"]["has_key"])
            self.assertFalse(by_id["bare"]["has_key"])
            eps = {e["id"]: e for e in snap["open_net"]["endpoints"]}
            self.assertTrue(eps["openrouter"]["has_key"])
            self.assertIn("has_key", eps["groq"])
            blob = json.dumps(snap)
            for secret in (SECRET, "sk-or-test", "gemini-secret"):
                self.assertNotIn(secret, blob)
            shutil.rmtree(tmp, ignore_errors=True)

    def test_list_keys_omits_secrets_unless_revealed(self):
        tmp = make_home(
            servers=[{"id": "jaspurr", "base_url": "http://192.168.1.190:8080"}],
            llamaswap_keys={"jaspurr": SECRET},
            open_net_keys={"openrouter": "sk-or-test"},
            api_key="gemini-secret")
        mod = load_router(tmp)
        hidden = mod.list_keys_snapshot()
        self.assertEqual(hidden["schema"], 1)
        by_id = {p["id"]: p for p in hidden["providers"]}
        self.assertTrue(by_id["gemini"]["configured"])
        self.assertEqual(by_id["gemini"]["source"], "config")
        self.assertTrue(by_id["openrouter"]["configured"])
        self.assertEqual(by_id["openrouter"]["source"], "config")
        self.assertTrue(by_id["jaspurr"]["configured"])
        self.assertFalse(by_id["groq"]["configured"])
        blob = json.dumps(hidden)
        for secret in (SECRET, "sk-or-test", "gemini-secret"):
            self.assertNotIn(secret, blob)
        self.assertFalse(any("value" in p for p in hidden["providers"]))

        shown = mod.list_keys_snapshot(reveal=True)
        shown_by_id = {p["id"]: p for p in shown["providers"]}
        self.assertEqual(shown_by_id["gemini"]["value"], "gemini-secret")
        self.assertEqual(shown_by_id["jaspurr"]["value"], SECRET)
        self.assertEqual(shown_by_id["openrouter"]["value"], "sk-or-test")
        self.assertNotIn("value", shown_by_id["groq"])
        shutil.rmtree(tmp, ignore_errors=True)

    def test_key_list_env_source_and_cli(self):
        tmp = make_home(
            servers=[{"id": "jaspurr", "base_url": "http://192.168.1.190:8080"}],
            llamaswap_keys={"jaspurr": SECRET},
            open_net_keys={"openrouter": "sk-or-test"})
        hidden = run_cli(tmp, "key", "list", "--json",
                         env={"GROQ_API_KEY": "groq-env-secret"})
        self.assertEqual(hidden.returncode, 0, hidden.stderr)
        for secret in (SECRET, "sk-or-test", "groq-env-secret"):
            self.assertNotIn(secret, hidden.stdout)
        payload = json.loads(hidden.stdout)
        by_id = {p["id"]: p for p in payload["providers"]}
        self.assertEqual(by_id["groq"]["source"], "env")
        self.assertEqual(by_id["groq"]["env_var"], "GROQ_API_KEY")

        shown = run_cli(tmp, "key", "list", "--json", "--reveal",
                        env={"GROQ_API_KEY": "groq-env-secret"})
        self.assertEqual(shown.returncode, 0, shown.stderr)
        shown_by_id = {p["id"]: p for p in json.loads(shown.stdout)["providers"]}
        self.assertEqual(shown_by_id["groq"]["value"], "groq-env-secret")
        self.assertEqual(shown_by_id["jaspurr"]["value"], SECRET)
        shutil.rmtree(tmp, ignore_errors=True)

    def test_cli_scan_keys_and_probe_endpoint(self):
        with AuthStub() as stub:
            tmp = make_home(
                servers=[{"id": "jaspurr", "base_url": stub.base()}],
                llamaswap_keys={"jaspurr": SECRET})
            scan = run_cli(tmp, "scan-keys", "--json")
            self.assertEqual(scan.returncode, 0, scan.stderr)
            self.assertNotIn(SECRET, scan.stdout)
            snap = json.loads(scan.stdout)
            self.assertTrue(snap["llamaswap"]["servers"][0]["has_key"])

            probe = run_cli(tmp, "probe-endpoint", "--url", stub.base() + "/v1",
                            "--json")
            self.assertEqual(probe.returncode, 0, probe.stderr)
            self.assertNotIn(SECRET, probe.stdout)
            payload = json.loads(probe.stdout)
            self.assertEqual(payload["kind"], "ok")
            self.assertEqual(payload["models"], ["flint-1.1", "qwen4-35b"])

            key = run_cli(tmp, "endpoint-key", "--url", stub.base() + "/v1", "--json")
            self.assertEqual(key.returncode, 0, key.stderr)
            self.assertEqual(json.loads(key.stdout)["key"], SECRET)
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
