"""Auto-compaction: stale dispatcher state must bound itself.

Evidence: tasks.json held four open research tasks whose leases expired on
Dec 22-23, and `compact --dry-run` reported 61 stale reservations, 4 expired
tasks and 250 pruned call times -- because `compact` was manual-only. The queue
runner's idle loop and the peers watcher now call `auto_compact_if_due`, which
runs the same compaction pass at most once every AUTO_COMPACT_SECONDS and
records the pass in state/compact.stamp.

Run: python3 -m unittest discover -s Dispatcher/tests -v
"""
import contextlib
import datetime
import importlib.util
import io
import json
import os
import shutil
import tempfile
import unittest
from types import SimpleNamespace
from zoneinfo import ZoneInfo

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACIFIC = ZoneInfo("America/Los_Angeles")


def fresh_router():
    tmp = tempfile.mkdtemp(prefix="auto-compact-")
    for name in ("router.py", "registry.json"):
        shutil.copy(os.path.join(ROOT, name), os.path.join(tmp, name))
    with open(os.path.join(tmp, "config.json"), "w") as fh:
        json.dump({"api_key": "dummy"}, fh)
    saved = {key: os.environ.pop(key, None) for key in ("MODEL_ROUTER_HOME",)}
    os.environ["MODEL_ROUTER_HOME"] = tmp
    spec = importlib.util.spec_from_file_location(
        "router_compact_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod._saved_env = saved
    return mod, tmp


def iso(dt):
    return dt.isoformat()


class AutoCompactTest(unittest.TestCase):
    def seed(self, mod):
        now = datetime.datetime.now(PACIFIC)
        old = now - datetime.timedelta(days=10)
        recent = now - datetime.timedelta(hours=2)
        tasks = {"version": 1, "tasks": {
            # abandoned research task (started long ago, lease long expired)
            "abandoned": {
                "id": "abandoned", "ws": "local", "task": "", "model": "gemini:x",
                "note": "research", "status": "open",
                "started": iso(old), "finished": None, "heartbeat": iso(old),
                "lease_expires": iso(old + datetime.timedelta(hours=4)),
                "fingerprint": "f1"},
            # recent task whose lease expired: hidden from open_tasks, but the
            # record stays "open" until a compaction pass expires it
            "lease_expired": {
                "id": "lease_expired", "ws": "local", "task": "lost worker",
                "model": "gemini:y", "note": "",
                "status": "open", "started": iso(recent),
                "finished": None, "heartbeat": iso(recent),
                "lease_expires": iso(now - datetime.timedelta(hours=1)),
                "fingerprint": "f2"},
            # live task: open lease in the future, must stay open
            "fresh": {
                "id": "fresh", "ws": "local", "task": "live work",
                "model": "gemini:z", "note": "",
                "status": "open", "started": iso(now),
                "finished": None, "heartbeat": iso(now),
                "lease_expires": iso(now + datetime.timedelta(hours=4)),
                "fingerprint": "f3"}}}
        mod.save_tasks(tasks)
        reservations = {"version": 1, "next": 3, "items": {
            "r-old": {"status": "succeeded", "finished": iso(old),
                      "started": iso(old), "family": "gemini-flash"},
            "r-new": {"status": "succeeded", "finished": iso(now),
                      "started": iso(now), "family": "gemini-flash"},
            # pending reservation older than RES_STALE_SECONDS -> reconciled
            "r-stale": {"status": "pending", "started": iso(old),
                        "finished": None, "family": "gemini-flash"}}}
        mod.save_reservations(reservations)

    def test_due_pass_expires_leases_and_prunes_old_state(self):
        mod, tmp = fresh_router()
        self.addCleanup(shutil.rmtree, tmp, True)
        self.seed(mod)
        plan = mod.auto_compact_if_due(log=lambda msg: None)
        self.assertIsNotNone(plan)
        self.assertGreaterEqual(plan["tasks_expired"], 2)
        self.assertGreaterEqual(plan["reservations_removed"], 1)
        self.assertGreaterEqual(plan["reservations_unknown"], 1)
        tasks = mod.load_tasks()["tasks"]
        self.assertEqual(tasks["abandoned"]["status"], "expired")
        self.assertEqual(tasks["lease_expired"]["status"], "expired")
        self.assertEqual(tasks["fresh"]["status"], "open")
        items = mod.load_reservations()["items"]
        self.assertNotIn("r-old", items)
        self.assertIn("r-new", items)
        self.assertEqual(items["r-stale"]["status"], "unknown")

    def test_stamp_throttles_second_pass(self):
        mod, tmp = fresh_router()
        self.addCleanup(shutil.rmtree, tmp, True)
        self.seed(mod)
        self.assertIsNotNone(mod.auto_compact_if_due())
        self.assertTrue(os.path.exists(mod.COMPACT_STAMP_PATH))
        self.assertIsNone(mod.auto_compact_if_due(),
                          "a second pass inside AUTO_COMPACT_SECONDS must skip")
        # The idle-loop throttle skips even the stamp stat until its window.
        mod._AUTO_COMPACT_CHECK_AT["at"] = 0.0
        self.assertIsNone(mod.schedule_compact_if_due())
        self.assertGreater(mod._AUTO_COMPACT_CHECK_AT["at"], 0.0)

    def test_failed_pass_is_swallowed_and_writes_no_stamp(self):
        mod, tmp = fresh_router()
        self.addCleanup(shutil.rmtree, tmp, True)
        def boom(*_args, **_kwargs):
            raise RuntimeError("state unreadable")
        mod._compact_plan = boom
        logs = []
        self.assertIsNone(mod.auto_compact_if_due(log=logs.append))
        self.assertFalse(os.path.exists(mod.COMPACT_STAMP_PATH))
        self.assertTrue(any("auto-compact skipped" in line for line in logs),
                        logs)

    def test_fitness_pruned_for_retired_models(self):
        mod, tmp = fresh_router()
        self.addCleanup(shutil.rmtree, tmp, True)
        known = mod._fitness_known_ids()
        self.assertTrue(known)
        known_id = sorted(known)[0]
        now = datetime.datetime.now(PACIFIC)
        old = (now - datetime.timedelta(days=30)).isoformat()
        recent = now.isoformat()
        mod.save_json(mod.FITNESS_PATH, {"version": 1, "models": {
            known_id: {"classes": {}, "events": []},
            "gemini-2.5-retired": {"events": [
                {"ts": old, "task_class": "code", "ok": True,
                 "latency_s": 2.0}]},
            "llamaswap:fatbob:gone-model": {"events": [
                {"ts": recent, "task_class": "code", "ok": True,
                 "latency_s": 2.0}]},
            "open:old-endpoint:gone": {"classes": {"chat": {"n": 1}}},
        }})
        dry = mod._compact_plan(30, 7, dry_run=True)
        self.assertGreaterEqual(dry["fitness_removed"], 1)
        models = mod.fitness_load()["models"]
        self.assertIn("open:old-endpoint:gone", models,
                      "dry-run must not write fitness changes")
        plan = mod._compact_plan(30, 7)
        self.assertGreaterEqual(plan["fitness_removed"], 1)
        models = mod.fitness_load()["models"]
        self.assertIn(known_id, models, "a known model keeps its fitness")
        self.assertNotIn("gemini-2.5-retired", models)
        self.assertNotIn("open:old-endpoint:gone", models)
        self.assertIn("llamaswap:fatbob:gone-model", models,
                      "a recently seen model is kept even when absent")

    def test_manual_compact_cli_still_works(self):
        mod, tmp = fresh_router()
        self.addCleanup(shutil.rmtree, tmp, True)
        self.seed(mod)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = mod.cmd_compact(SimpleNamespace(task_days=30, keep_days=7,
                                                 dry_run=True))
        self.assertEqual(rc, 0)
        text = out.getvalue()
        self.assertIn("dry-run", text)
        self.assertIn("tasks expired", text)
        # dry-run leaves the abandoned task open
        self.assertEqual(mod.load_tasks()["tasks"]["abandoned"]["status"],
                         "open")


if __name__ == "__main__":
    unittest.main()
