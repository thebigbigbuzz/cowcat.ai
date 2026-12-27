"""Tests for open-net metadata capture + the embeddings path.

Run: python3 -m unittest discover -s tests
"""
import http.server, importlib.util, json, os, shutil, subprocess, sys, tempfile, threading
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class Stub:
    def __init__(self, bad_embed=False):
        self.bad_embed = bad_embed
        self.reqs = []
        outer = self

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _send(self, obj, code=200):
                b = json.dumps(obj).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)

            def do_GET(self):
                if self.path.endswith("/v1/models"):
                    self._send({"data": [
                        {"id": "chat-x", "context_length": 8000,
                         "architecture": {"input_modalities": ["text", "image"],
                                          "output_modalities": ["text"]},
                         "supported_parameters": ["tools", "temperature"],
                         "pricing": {"prompt": "0.000001", "completion": "0.000002"}},
                        {"id": "embed-x", "context_length": 512,
                         "architecture": {"input_modalities": ["text"],
                                          "output_modalities": ["embeddings"]},
                         "pricing": {"prompt": "0.0000001"}},
                        {"id": "rerank-x", "architecture": {"output_modalities": ["text"]}},
                        {"id": "guard-x", "architecture": {"output_modalities": ["text"]}},
                    ]})
                else:
                    self._send({}, 404)

            def do_POST(self):
                n = int(self.headers.get("Content-Length", 0))
                body = json.loads(self.rfile.read(n) or b"{}")
                outer.reqs.append((self.path, body))
                if self.path.endswith("/v1/embeddings"):
                    if outer.bad_embed:
                        self._send({"nope": True})
                    else:
                        n_in = 1 if isinstance(body.get("input"), str) else len(body.get("input") or [])
                        self._send({"data": [{"embedding": [0.1, 0.2, 0.3], "index": i}
                                             for i in range(n_in)],
                                    "usage": {"prompt_tokens": 4}})
                else:
                    self._send({}, 404)

        self._srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self._srv.server_address[1]
        threading.Thread(target=self._srv.serve_forever, daemon=True).start()

    def base(self):
        return "http://127.0.0.1:%d/v1" % self.port

    def close(self):
        self._srv.shutdown()

    def __enter__(self):
        return self

    def __exit__(self, *a):
        self.close()


def make_home(port):
    tmp = tempfile.mkdtemp(prefix="openembed-")
    shutil.copy(os.path.join(ROOT, "router.py"), os.path.join(tmp, "router.py"))
    reg = json.load(open(os.path.join(ROOT, "registry.json")))
    reg["open_networks"] = {"endpoints": [
        {"id": "stub", "name": "Stub", "base_url": "http://127.0.0.1:%d/v1" % port,
         "key_env": "STUB_KEY"}]}
    reg["open-net"] = {"models": []}
    json.dump(reg, open(os.path.join(tmp, "registry.json"), "w"))
    json.dump({"api_key": "", "open_net_keys": {"stub": "k"}},
              open(os.path.join(tmp, "config.json"), "w"))
    return tmp


def run_cli(tmp, *args):
    env = dict(os.environ, MODEL_ROUTER_HOME=tmp, COWCAT_AI_ENABLE_OPEN_NET="1",
               COWCAT_AI_WAKE_LOCAL_MODELS="0", PYTHONDONTWRITEBYTECODE="1")
    return subprocess.run([sys.executable, os.path.join(tmp, "router.py")] + list(args),
                          cwd=tmp, capture_output=True, text=True, timeout=60, env=env)


def load_router():
    spec = importlib.util.spec_from_file_location(
        "router_openembed_%d" % os.getpid(), os.path.join(ROOT, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class KindTest(unittest.TestCase):
    def test_kind_from_metadata_and_id(self):
        mod = load_router()
        self.assertEqual(mod._open_model_kind("x", {"output_modalities": ["embeddings"]}), "embedding")
        self.assertEqual(mod._open_model_kind("x", {"modality": "text->embeddings"}), "embedding")
        self.assertEqual(mod._open_model_kind("nvidia/embed-qa-4", {}), "embedding")
        self.assertEqual(mod._open_model_kind("x", {"output_modalities": ["text"]}), "chat")
        self.assertEqual(mod._open_model_kind("rerank-x", {}), "rerank")
        self.assertEqual(mod._open_model_kind("guard-x", {}), "moderation")


class MergeTest(unittest.TestCase):
    def test_merge_includes_chat_and_embedding_with_metadata(self):
        mod = load_router()
        os.environ["STUB_KEY"] = "k"
        try:
            with Stub() as s:
                ep = {"id": "stub", "base_url": s.base(), "key_env": "STUB_KEY"}
                reg = {"open_networks": {"endpoints": [ep]}, "open-net": {"models": []}}
                res = mod.probe_open_network(ep, timeout=5)
                self.assertEqual(res["kind"], "ok")
                self.assertIn("model_meta", res)
                added = mod.merge_open_networks(reg, {"stub": res})
        finally:
            os.environ.pop("STUB_KEY", None)
        ids = {m["id"]: m for m in reg["open-net"]["models"]}
        self.assertIn("open:stub:chat-x", ids)
        self.assertIn("open:stub:embed-x", ids)
        self.assertNotIn("open:stub:rerank-x", ids)     # unsupported kind excluded
        self.assertNotIn("open:stub:guard-x", ids)      # moderation excluded
        chat = ids["open:stub:chat-x"]
        self.assertEqual(chat["kind"], "chat")
        self.assertEqual(chat["context"], 8000)
        self.assertTrue(chat["capabilities"]["vision"])   # image input
        self.assertTrue(chat["capabilities"]["tools"])    # tools param
        self.assertEqual(chat["pricing"]["in_per_mtok"], 1.0)
        emb = ids["open:stub:embed-x"]
        self.assertEqual(emb["kind"], "embedding")
        self.assertTrue(emb["capabilities"]["embedding"])


class EmbedCliTest(unittest.TestCase):
    def tearDown(self):
        pass

    def _prepared(self, bad=False):
        s = Stub(bad_embed=bad)
        self.addCleanup(s.close)
        tmp = make_home(s.port)
        self.addCleanup(lambda: shutil.rmtree(tmp, ignore_errors=True))
        p = run_cli(tmp, "probe-open-net", "--update-registry", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        return s, tmp

    def test_embed_autoselects_and_returns_vectors(self):
        s, tmp = self._prepared()
        p = run_cli(tmp, "embed", "--input", "hello world", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["kind"], "embedding")
        self.assertEqual(out["count"], 1)
        self.assertEqual(out["dims"], 3)
        # it POSTed to /embeddings with the embedding model, not the chat model
        path, body = s.reqs[-1]
        self.assertTrue(path.endswith("/embeddings"))
        self.assertEqual(body["model"], "embed-x")

    def test_embed_rejects_chat_model(self):
        s, tmp = self._prepared()
        p = run_cli(tmp, "embed", "--model", "open:stub:chat-x", "--input", "x")
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(json.loads(p.stderr)["error"], "wrong_kind")

    def test_embed_bad_response_errors(self):
        s, tmp = self._prepared(bad=True)
        p = run_cli(tmp, "embed", "--input", "hi")
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(json.loads(p.stderr)["error"], "bad_response")


if __name__ == "__main__":
    unittest.main()
