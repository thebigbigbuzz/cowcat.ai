"""LM Link peers are a cloud relay, and a disconnected peer is not a model.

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
    tmp = tempfile.mkdtemp(prefix="link-cloud-")
    for name in ("router.py", "registry.json"):
        shutil.copy(os.path.join(ROOT, name), os.path.join(tmp, name))
    with open(os.path.join(tmp, "config.json"), "w") as fh:
        json.dump({"api_key": "dummy"}, fh)
    os.environ["MODEL_ROUTER_HOME"] = tmp
    spec = importlib.util.spec_from_file_location(
        "router_link_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod, tmp


LINK_ENTRY = {"id": "local:devicea:org/model", "api_model": "org/model",
              "family": "lmstudio-local", "device": "devicea",
              "privacy": "cloud", "context": 131072, "max_concurrency": 1}


class LinkClassTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_linked_device_is_cloud_not_lan(self):
        mod, tmp = fresh_router()
        try:
            self.assertEqual(mod.model_class("lmstudio-local", LINK_ENTRY), "lmstudio-cloud")
            # A real local model has no device segment in its id.
            self.assertEqual(mod.model_class("lmstudio-local", {"id": "local:qwen3-14b"}), "local")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_linked_entries_are_built_with_cloud_privacy(self):
        mod, tmp = fresh_router()
        try:
            rows = [{"modelKey": "org/model", "deviceIdentifier": "devicea",
                     "type": "llm", "maxContextLength": 131072}]
            entries = mod.local_inventory_entries(rows, {"devicea": "Box"}, {})
            self.assertEqual(entries[0]["privacy"], "cloud")
            local = mod.local_inventory_entries(
                [{"modelKey": "org/model", "type": "llm"}], {}, {})
            self.assertEqual(local[0]["privacy"], "local")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class DisconnectedPeerTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def _write_overlay(self, mod):
        mod.save_json(mod.LOCAL_INVENTORY_PATH,
                      {"schema": 1, "generated": mod.now_iso(), "hash": "x",
                       "entries": [LINK_ENTRY], "retired": []})

    def test_disconnected_peer_is_hidden(self):
        mod, tmp = fresh_router()
        try:
            self._write_overlay(mod)
            mod._LINK_CLIENTS.update(at=mod.time.time(), snapshot={
                "peers": {"devicea": {"deviceName": "Box", "connected": False}},
                "active": []})
            reg = mod.registry_with_local({"lmstudio-local": {"models": []}})
            self.assertEqual(reg["lmstudio-local"]["models"], [])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_connected_peer_is_listed_as_cloud(self):
        mod, tmp = fresh_router()
        try:
            self._write_overlay(mod)
            mod._LINK_CLIENTS.update(at=mod.time.time(), snapshot={
                "peers": {"devicea": {"deviceName": "Box", "connected": True}},
                "active": ["devicea"]})
            reg = mod.registry_with_local({"lmstudio-local": {"models": []}})
            rows = reg["lmstudio-local"]["models"]
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["privacy"], "cloud")
            self.assertEqual(mod.model_class("lmstudio-local", rows[0]), "lmstudio-cloud")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_unknown_link_state_keeps_historical_view(self):
        mod, tmp = fresh_router()
        try:
            self._write_overlay(mod)
            mod._LINK_CLIENTS.update(at=0.0, snapshot=None)
            reg = mod.registry_with_local({"lmstudio-local": {"models": []}})
            self.assertEqual(len(reg["lmstudio-local"]["models"]), 1)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
