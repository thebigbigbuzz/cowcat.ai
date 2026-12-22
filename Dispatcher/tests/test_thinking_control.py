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


if __name__ == "__main__":
    unittest.main()
