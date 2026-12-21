"""Regression tests for the five findings of the full-app review.

Run: python3 -m unittest discover -s tests -v
"""
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
try:
    from _support import clean_env
except ImportError:  # package-style import
    from ._support import clean_env



ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def fresh_router(env=None):
    tmp = tempfile.mkdtemp(prefix="review-fix-")
    for name in ("router.py", "registry.json"):
        shutil.copy(os.path.join(ROOT, name), os.path.join(tmp, name))
    with open(os.path.join(tmp, "config.json"), "w") as fh:
        json.dump({"api_key": "dummy"}, fh)
    # Do not inherit a shell that ran the app: its workspace/primary would
    # change routing under the test.
    for key in list(os.environ):
        if key.startswith(("MODEL_ROUTER_", "COWCAT_AI_")):
            os.environ.pop(key, None)
    os.environ["MODEL_ROUTER_HOME"] = tmp
    for k, v in (env or {}).items():
        os.environ[k] = v
    spec = importlib.util.spec_from_file_location(
        "router_fix_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod, tmp


class AutoReviewCapTest(unittest.TestCase):
    """One reviewer per finished job is a fan-out; a burst must not spawn N."""

    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)
        os.environ.pop("COWCAT_AI_AUTO_REVIEW_MAX", None)

    def test_slots_bound_the_fan_out(self):
        mod, tmp = fresh_router({"COWCAT_AI_AUTO_REVIEW_MAX": "2"})
        try:
            mod.auto_review_enabled = lambda: True
            spawned = []
            # Two reviewers can be launched, the third is refused.
            self.assertTrue(mod._auto_review_launch("j1", spawn=lambda c, e: spawned.append(c)))
            self.assertTrue(mod._auto_review_launch("j2", spawn=lambda c, e: spawned.append(c)))
            self.assertFalse(mod._auto_review_launch("j3", spawn=lambda c, e: spawned.append(c)))
            self.assertEqual(len(spawned), 2)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_disabled_never_spawns(self):
        mod, tmp = fresh_router()
        try:
            mod.auto_review_enabled = lambda: False
            self.assertFalse(mod._auto_review_launch("j1", spawn=lambda c, e: None))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class AutoReviewSlotSecurityTest(unittest.TestCase):
    """The slot path arrives through the environment; it must not be a delete
    primitive for arbitrary files."""

    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)
        os.environ.pop("COWCAT_AI_AUTO_REVIEW_SLOT", None)

    def test_reviewer_only_unlinks_its_own_slot(self):
        mod, tmp = fresh_router()
        try:
            victim = os.path.join(tmp, "victim.txt")
            with open(victim, "w") as fh:
                fh.write("keep me")
            env = dict(os.environ, MODEL_ROUTER_HOME=tmp,
                       COWCAT_AI_AUTO_REVIEW_SLOT=victim)
            subprocess.run([sys.executable, os.path.join(tmp, "router.py"),
                            "auto-review", "--id", "qnone"], cwd=tmp,
                           capture_output=True, text=True, timeout=60, env=env)
            self.assertTrue(os.path.exists(victim), "foreign file was deleted")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_slot_directory_is_private(self):
        mod, tmp = fresh_router()
        try:
            slot = mod._auto_review_slot()
            self.assertIsNotNone(slot)
            mode = os.stat(mod._AUTO_REVIEW_SLOT_DIR).st_mode & 0o777
            self.assertEqual(mode, 0o700, oct(mode))
            mod._auto_review_slot_release(slot)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_hostile_pid_values_are_not_probed(self):
        mod, tmp = fresh_router()
        try:
            for bad in ("-1", "0", "abc", "", "99999999999999"):
                self.assertFalse(mod._pid_alive(bad), bad)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class CacheKeyTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_rejects_traversal_and_accepts_digests(self):
        mod, tmp = fresh_router()
        try:
            for bad in ("../../etc/passwd", "a/b", "", "x" * 200, "key with space"):
                with self.assertRaises(ValueError, msg=bad):
                    mod.cache_path(bad)
            ok = mod.cache_path("0a1b2c3d4e5f6071")
            self.assertTrue(ok.endswith("0a1b2c3d4e5f6071.json"))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class RetryResetTest(unittest.TestCase):
    """A retried job gets its full capacity budget back."""

    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_retry_clone_resets_capacity_retries(self):
        mod, tmp = fresh_router()
        try:
            jid = "qtestcapacity"
            job = {"id": jid, "status": "failed", "attempts": 3, "capacity_retries": 58,
                   "model": "models/gemini-flash-lite-latest",
                   "provider": "gemini", "workspace": "alpha", "max_attempts": 3,
                   "job_task_class": "chat", "created": mod.now_iso(), "updated": mod.now_iso(),
                   "events": []}
            mod.queue_save(job)
            import subprocess, sys
            env = dict(os.environ, MODEL_ROUTER_HOME=tmp, MODEL_ROUTER_WORKSPACE="alpha")
            proc = subprocess.run([sys.executable, os.path.join(tmp, "router.py"), "queue",
                                   "retry", "--id", jid, "--no-start"],
                                  cwd=tmp, capture_output=True, text=True, timeout=60, env=env)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            new_id = json.loads(proc.stdout)["id"]
            fresh = mod.queue_load(new_id)
            self.assertEqual(fresh.get("capacity_retries"), 0)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class WorkerEnvTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)
        os.environ.pop("PYTHONPATH", None)

    def test_no_inherited_module_path(self):
        mod, tmp = fresh_router()
        try:
            env = {"PYTHONPATH": "/tmp/evil", "PYTHONHOME": "/tmp/evilhome", "PATH": "/usr/bin"}
            out = mod.worker_env(environment=env, workspace="alpha")
            self.assertNotIn("PYTHONPATH", out)
            self.assertNotIn("PYTHONHOME", out)
            self.assertEqual(out.get("PATH"), "/usr/bin")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class PeerAliasTest(unittest.TestCase):
    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_alias_cannot_become_an_option(self):
        mod, tmp = fresh_router()
        try:
            target = {"ip": "192.168.1.5", "alias": "-oProxyCommand=touch /tmp/pwn",
                      "hostname": "x", "port": 22}
            res = mod._ssh_peer_exec(target, "true")
            self.assertFalse(res["ok"])
            self.assertEqual(res["error"], "bad_alias")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class QueueStatusChannelTest(unittest.TestCase):
    """A client locates a job record through queue status, not by re-deriving
    the router's home logic (checkout, bundle, MODEL_ROUTER_HOME override)."""

    def tearDown(self):
        os.environ.pop("MODEL_ROUTER_HOME", None)

    def test_state_dir_is_reported_and_absolute(self):
        tmp = tempfile.mkdtemp(prefix="status-home-")
        self.addCleanup(shutil.rmtree, tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), os.path.join(tmp, name))
        with open(os.path.join(tmp, "config.json"), "w") as fh:
            json.dump({"api_key": "dummy"}, fh)
        env = dict(os.environ, MODEL_ROUTER_HOME=tmp)
        proc = subprocess.run(
            [sys.executable, os.path.join(tmp, "router.py"),
             "queue", "status", "--json"],
            capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(proc.returncode, 0, proc.stderr[-400:])
        payload = json.loads(proc.stdout)
        self.assertTrue(os.path.isabs(payload["state_dir"]), payload)
        self.assertEqual(os.path.realpath(payload["state_dir"]),
                         os.path.realpath(os.path.join(tmp, "state")))
        self.assertEqual(os.path.realpath(payload["home"]),
                         os.path.realpath(tmp))


if __name__ == "__main__":
    unittest.main()
