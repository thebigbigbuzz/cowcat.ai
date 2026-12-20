"""An empty provider answer is never a success. Run: python3 -m unittest discover -s tests -v"""
import importlib.util
import json
import os
import shutil
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def fresh_router():
    tmp = tempfile.mkdtemp(prefix="empty-reply-")
    shutil.copy(os.path.join(ROOT, "router.py"), os.path.join(tmp, "router.py"))
    shutil.copy(os.path.join(ROOT, "registry.json"), os.path.join(tmp, "registry.json"))
    with open(os.path.join(tmp, "config.json"), "w") as fh:
        json.dump({"api_key": "dummy"}, fh)
    os.environ["MODEL_ROUTER_HOME"] = tmp
    spec = importlib.util.spec_from_file_location(
        "router_empty_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod, tmp


class EmptyReplyTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_text_is_not_an_error(self):
        mod, tmp = fresh_router()
        try:
            self.assertIsNone(mod._empty_reply_kind("OK", "STOP"))
            self.assertIsNone(mod._empty_reply_kind("  OK  ", "MAX_TOKENS"))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_max_tokens_without_text_is_truncated(self):
        mod, tmp = fresh_router()
        try:
            self.assertEqual(mod._empty_reply_kind("", "MAX_TOKENS"), "truncated")
            self.assertEqual(mod._empty_reply_kind(None, "MAX_OUTPUT_TOKENS"), "truncated")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_any_other_empty_stop_is_empty_reply(self):
        mod, tmp = fresh_router()
        try:
            for finish in ("STOP", "SAFETY", None):
                self.assertEqual(mod._empty_reply_kind("", finish), "empty_reply", finish)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
