"""LM Link peers are a cloud relay, and a disconnected peer is not a model.

Run: python3 -m unittest discover -s tests -v
"""
import importlib.util
import json
import os
import shutil
import tempfile
import unittest

try:
    from _support import scrub_process_env
except ImportError:  # package-style import
    from ._support import scrub_process_env

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def fresh_router():
    scrub_process_env()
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

    def test_empty_peer_list_is_ambiguous_and_preserves_history(self):
        """H5: a successful-but-empty peer list (`lms link status` returning
        {} under a busy LM Studio) must not prune or relabel device rows.
        Only an explicit disconnected/offline peer entry prunes."""
        mod, tmp = fresh_router()
        try:
            self._write_overlay(mod)
            # Empty peers, empty active: ambiguous -> keep the historical view.
            mod._LINK_CLIENTS.update(at=mod.time.time(), snapshot={
                "peers": {}, "active": []})
            reg = mod.registry_with_local({"lmstudio-local": {"models": []}})
            self.assertEqual(len(reg["lmstudio-local"]["models"]), 1)
            self.assertEqual(reg["lmstudio-local"]["models"][0]["privacy"],
                             "cloud")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_mixed_peer_rows_with_explicit_disconnect_prune_all(self):
        """Shipped semantics: when `active` is empty and any peer row is
        explicitly disconnected, active_device_ids() returns the empty set —
        every device row leaves the read, including connected ones. The
        all-or-nothing behaviour is a known limitation (one stale disconnected
        peer hides every device model until the next snapshot); this test
        pins it so a future per-row fix must update it.

        Note: registry_with_local() does NOT drop device rows on its own — it
        attributes link-served rows and leaves pruning to
        prune_inactive_link_models(), which load_registry_strict() applies."""
        mod, tmp = fresh_router()
        try:
            self._write_overlay(mod)
            mod._LINK_CLIENTS.update(at=mod.time.time(), snapshot={
                "peers": {
                    "devicea": {"deviceName": "BoxA", "connected": True,
                                "status": "connected"},
                    "deviceb": {"deviceName": "BoxB", "connected": False,
                                "status": "disconnected"}},
                "active": []})
            ids = mod.active_device_ids()
            self.assertEqual(ids, set(),
                             "explicit disconnect with empty active must "
                             "prune all device rows")
            # The pruning path is load_registry_strict -> prune_inactive_link_models.
            reg = {"lmstudio-local": {"models": [
                dict(LINK_ENTRY, id="local:devicea:org/model"),
                dict(LINK_ENTRY, id="local:deviceb:org/model")]}}
            pruned = mod.prune_inactive_link_models(reg)
            self.assertEqual([m.get("id")
                              for m in pruned["lmstudio-local"]["models"]], [])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_explicit_disconnected_peer_prunes_the_device_row(self):
        """The same fixture with an explicit disconnected peer: the row is
        pruned (it cannot serve the model)."""
        mod, tmp = fresh_router()
        try:
            self._write_overlay(mod)
            mod._LINK_CLIENTS.update(at=mod.time.time(), snapshot={
                "peers": {"devicea": {"deviceName": "Box", "connected": False,
                                       "status": "disconnected"}},
                "active": []})
            reg = mod.registry_with_local({"lmstudio-local": {"models": []}})
            self.assertEqual(reg["lmstudio-local"]["models"], [])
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

    def test_link_served_registry_row_stops_claiming_this_mac(self):
        """A registry phantom served by a link reports the device, not This Mac."""
        mod, tmp = fresh_router()
        try:
            state = os.path.join(tmp, "state")
            os.makedirs(state, exist_ok=True)
            with open(os.path.join(state, "local_inventory.json"), "w") as fh:
                json.dump({"entries": [LINK_ENTRY]}, fh)
            reg = {"lmstudio-local": {"models": [
                {"id": "local:org/model", "api_model": "org/model",
                 "family": "lmstudio-local", "tokenizer": "x"}]}}
            mod.registry_with_local(reg)
            row = reg["lmstudio-local"]["models"][0]
            self.assertEqual(row["provider"], "lmstudio-cloud")
            self.assertEqual(row["privacy"], "cloud")
            self.assertEqual(row["device_id"], "devicea")
            self.assertEqual(row["device"], "devicea")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_private_reason_names_the_linked_device(self):
        mod, tmp = fresh_router()
        try:
            reg = {"lmstudio-local": {"models": [
                {"id": "local:org/model", "device_id": "devicea",
                 "device": "BuzzAir.lan"}]}}
            note = mod.link_served_note(reg)
            self.assertIn("no model is hosted on this Mac", note)
            self.assertIn("BuzzAir.lan", note)
            self.assertEqual(mod.link_served_note({"lmstudio-local": {"models": [
                {"id": "local:qwen3-14b"}]}}), "")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()


class LinkAttributionTest(unittest.TestCase):
    """A model served by a link device must not be reported as this machine's."""

    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_local_entry_is_tagged_when_a_link_device_serves_it(self):
        mod, tmp = fresh_router()
        try:
            local_row = {"id": "local:lmstudio-community/Qwen3-14B-MLX-4bit",
                         "api_model": "qwen3-14b-mlx", "privacy": "local",
                         "family": "lmstudio-local"}
            mod.save_json(mod.LOCAL_INVENTORY_PATH, {
                "schema": 1, "generated": mod.now_iso(), "hash": "x", "retired": [],
                "entries": [dict(LINK_ENTRY, id="local:devicea:qwen3-14b-mlx",
                                 api_model="qwen3-14b-mlx")]})
            mod._LINK_CLIENTS.update(at=mod.time.time(), snapshot={
                "peers": {"devicea": {"deviceName": "Box", "connected": True}},
                "active": ["devicea"]})
            reg = mod.registry_with_local({"lmstudio-local": {"models": [local_row]}})
            row = reg["lmstudio-local"]["models"][0]
            self.assertEqual(row.get("device_id"), "devicea")
            self.assertEqual(row.get("privacy"), "cloud")
            self.assertEqual(mod.model_class("lmstudio-local", row), "lmstudio-cloud")
            # and it disappears when that device goes away
            mod._LINK_CLIENTS.update(at=mod.time.time(), snapshot={
                "peers": {"devicea": {"deviceName": "Box", "connected": False}},
                "active": []})
            reg = mod.load_registry_strict()
            ids = [m.get("id") for m in reg["lmstudio-local"]["models"]]
            self.assertNotIn("local:lmstudio-community/Qwen3-14B-MLX-4bit", ids)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
