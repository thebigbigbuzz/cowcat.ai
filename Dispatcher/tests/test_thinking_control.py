"""`--no-thinking` must reach the request body, on the verb that carries it.

Run: python3 -m unittest discover -s tests -v
"""
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROUTER = os.path.join(ROOT, "router.py")


def load_router():
    tmp = tempfile.mkdtemp(prefix="thinking-")
    for name in ("router.py", "registry.json"):
        shutil.copy(os.path.join(ROOT, name), os.path.join(tmp, name))
    os.environ["MODEL_ROUTER_HOME"] = tmp
    spec = importlib.util.spec_from_file_location(
        "router_thinking_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod, tmp


def help_for(verb):
    return subprocess.run([sys.executable, ROUTER, verb, "--help"],
                          capture_output=True, text=True).stdout


class ThinkingControlTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_budget_zero_disables_template_thinking(self):
        mod, tmp = load_router()
        try:
            body = mod.apply_thinking_control({"model": "m"}, 0)
            self.assertEqual(body["chat_template_kwargs"], {"enable_thinking": False})
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_absent_budget_leaves_the_body_alone(self):
        mod, tmp = load_router()
        try:
            body = mod.apply_thinking_control({"model": "m"}, None)
            self.assertNotIn("chat_template_kwargs", body)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_positive_budget_does_not_guess(self):
        """A positive budget has no portable OpenAI-compatible field."""
        mod, tmp = load_router()
        try:
            body = mod.apply_thinking_control({"model": "m"}, 256)
            self.assertNotIn("chat_template_kwargs", body)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_openai_call_accepts_the_flag(self):
        text = help_for("openai-call")
        self.assertIn("--no-thinking", text)
        self.assertIn("--thinking-budget", text)

    def test_gemini_call_accepts_the_flag(self):
        self.assertIn("--no-thinking", help_for("call"))

    def test_stream_does_not_advertise_a_flag_it_ignores(self):
        self.assertNotIn("--no-thinking", help_for("stream"))

    def test_dispatch_verbs_accept_thinking_controls(self):
        for verb in ("interact", "queue submit", "queue batch"):
            if " " in verb:
                text = subprocess.run(
                    [sys.executable, ROUTER] + verb.split() + ["--help"],
                    capture_output=True, text=True).stdout
            else:
                text = help_for(verb)
            self.assertIn("--thinking-budget", text, verb)
            self.assertIn("--no-thinking", text, verb)

    def test_code_default_and_provider_guards(self):
        mod, tmp = load_router()
        try:
            self.assertEqual(mod.resolve_thinking_budget(None, "code"), (0, False))
            self.assertEqual(mod.resolve_thinking_budget(None, "chat"), (None, False))
            self.assertEqual(mod.resolve_thinking_budget(256, "code"), (256, True))
            self.assertEqual(mod.resolve_thinking_budget(0, "chat"), (0, True))
            self.assertTrue(mod.gemini_allows_zero_thinking(
                "models/gemini-3.5-flash"))
            self.assertFalse(mod.gemini_allows_zero_thinking(
                "models/gemini-flash-lite-latest"))
            self.assertFalse(mod.gemini_allows_zero_thinking(
                "models/gemma-4-31b-it"))
            self.assertTrue(mod.thinking_kwargs_supported("llamaswap"))
            self.assertTrue(mod.thinking_kwargs_supported("lmstudio-local"))
            self.assertFalse(mod.thinking_kwargs_supported("open-net"))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
