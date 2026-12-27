"""Probe URLs: not every OpenAI-compatible provider exposes /v1/models.

GitHub Models serves its catalogue at /catalog/models (declared as `models_path`
on the registry endpoint) and answers a plain-text health body on other paths.
The old blanket `+ "/v1/models"` reported a valid key as a dead endpoint.

Run: python3 -m unittest discover -s tests -v
"""
import importlib.util
import json
import os
import shutil
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load_router(tmp=None):
    home = tmp or tempfile.mkdtemp(prefix="probe-url-")
    for name in ("router.py", "registry.json"):
        shutil.copy(os.path.join(ROOT, name), os.path.join(home, name))
    with open(os.path.join(home, "config.json"), "w") as fh:
        json.dump({"api_key": "dummy"}, fh)
    os.environ["MODEL_ROUTER_HOME"] = home
    spec = importlib.util.spec_from_file_location(
        "router_probe_%d" % abs(hash(home)), os.path.join(home, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class ProbeModelsURLTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.router = load_router()

    def test_v1_base(self):
        self.assertEqual(self.router._probe_models_url("https://openrouter.ai/api/v1"),
                         "https://openrouter.ai/api/v1/models")

    def test_already_models(self):
        self.assertEqual(self.router._probe_models_url("https://x.test/v1/models"),
                         "https://x.test/v1/models")

    def test_bare_host(self):
        self.assertEqual(self.router._probe_models_url("http://10.0.0.5:1234"),
                         "http://10.0.0.5:1234/v1/models")

    def test_trailing_slash_and_spaces(self):
        self.assertEqual(self.router._probe_models_url("  https://api.groq.com/openai/v1/ "),
                         "https://api.groq.com/openai/v1/models")

    def test_openai_style_suffix_base(self):
        self.assertEqual(
            self.router._probe_models_url("https://api.deepinfra.com/v1/openai"),
            "https://api.deepinfra.com/v1/openai/models")


class DeclaredModelsPathTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.router = load_router()

    def test_github_declares_catalog_path(self):
        self.assertEqual(
            self.router._models_path_for_base("https://models.github.ai/inference"),
            "/catalog/models")

    def test_declared_path_replaces_the_suffix(self):
        self.assertEqual(
            self.router._probe_models_url("https://models.github.ai/inference",
                                          "/catalog/models"),
            "https://models.github.ai/catalog/models")

    def test_endpoints_without_a_declared_path_keep_the_default(self):
        self.assertIsNone(
            self.router._models_path_for_base("https://openrouter.ai/api/v1"))

    def test_unknown_origin_has_no_declared_path(self):
        self.assertIsNone(self.router._models_path_for_base("http://10.9.9.9:1234"))


class NonJsonCatalogueTest(unittest.TestCase):
    """A 200 with a plain-text body is reachable, not dead."""

    @classmethod
    def setUpClass(cls):
        cls.router = load_router()

    def test_plain_text_body_is_reported_as_no_catalogue(self):
        class FakeResponse:
            status = 200

            def read(self, _n=None):
                return b"OK"

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        original = self.router._NO_REDIRECT_OPENER
        self.router._NO_REDIRECT_OPENER = type(
            "Opener", (), {"open": staticmethod(lambda req, timeout=0: FakeResponse())})()
        try:
            result = self.router.probe_endpoint_with_key("https://models.github.ai/inference")
        finally:
            self.router._NO_REDIRECT_OPENER = original
        self.assertEqual(result["status"], 200)
        self.assertEqual(result["kind"], "no_catalogue")
        self.assertEqual(result["models"], [])


if __name__ == "__main__":
    unittest.main()
