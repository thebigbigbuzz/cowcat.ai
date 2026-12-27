"""Dispatcher regression tests: queue execution, handoffs, and recovery.

Split from the monolithic test_router.py by domain; shared fixtures
live in _router_support.py.
"""

import importlib.util
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
try:
    from _support import clean_env
except ImportError:  # package-style import
    from ._support import clean_env
from datetime import datetime, timedelta, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

from _router_support import (  # noqa: F401
    StubServer,
    load_router_module,
)



class QueueRunnerSignalTest(unittest.TestCase):
    """The runner stops cleanly on SIGTERM instead of ignoring the signal."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-sigterm-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def test_sigterm_stops_idle_runner(self):
        env = dict(os.environ, MODEL_ROUTER_HOME=self.tmp,
                   COWCAT_AI_WAKE_LOCAL_MODELS="0")
        proc = subprocess.Popen(
            [sys.executable, os.path.join(self.tmp, "router.py"),
             "queue", "run", "--idle-timeout", "60"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: proc.poll() is None and proc.kill())
        time.sleep(1.0)  # let the runner take its lock and enter the loop
        proc.send_signal(signal.SIGTERM)
        out, err = proc.communicate(timeout=20)
        self.assertEqual(proc.returncode, 0, err)
        self.assertIn("queue runner stopped", out)


class WorkerEnvironmentTest(unittest.TestCase):
    """Queue workers get a whitelisted environment: no unrelated secrets or
    proxy overrides, but everything the router itself needs."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-env-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.mod = load_router_module(self.tmp, "router_env_%d" % id(self))

    def test_whitelist_excludes_unrelated_secrets(self):
        env = self.mod.worker_env(
            environment={"PATH": "/bin", "HOME": "/Users/x",
                         "GEMINI_API_KEY": "k", "GH_TOKEN": "t1",
                         "GITHUB_TOKEN": "t2",
                         "AWS_SECRET_ACCESS_KEY": "nope",
                         "PYTHONPATH": "/tmp/evil", "PYTHONHOME": "/tmp/evilhome",
                         "HTTP_PROXY": "http://evil"},
            workspace="ws-1")
        self.assertEqual(env.get("PATH"), "/bin")
        self.assertEqual(env.get("GEMINI_API_KEY"), "k")
        self.assertEqual(env.get("GH_TOKEN"), "t1")
        self.assertEqual(env.get("GITHUB_TOKEN"), "t2")
        self.assertNotIn("AWS_SECRET_ACCESS_KEY", env)
        self.assertNotIn("PYTHONPATH", env)
        self.assertNotIn("PYTHONHOME", env)
        self.assertNotIn("HTTP_PROXY", env)
        self.assertEqual(env.get("MODEL_ROUTER_WORKSPACE"), "ws-1")

    def test_home_override_is_propagated(self):
        env = self.mod.worker_env(
            environment={"MODEL_ROUTER_HOME": "/tmp/home"}, workspace="w")
        self.assertEqual(env.get("MODEL_ROUTER_HOME"), "/tmp/home")


class WorkerReapingTest(unittest.TestCase):
    """A previous runner's orphaned worker is stopped when the runner
    restarts; unrelated processes are never touched."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-reap-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.mod = load_router_module(self.tmp, "router_reap_%d" % id(self))

    def spawn(self, extra_args):
        proc = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)"] + extra_args)
        self.addCleanup(lambda: proc.poll() is None and proc.kill())
        return proc

    def test_terminates_verified_router_worker(self):
        proc = self.spawn(["router.py"])
        self.assertTrue(self.mod._terminate_worker(proc.pid, grace=5))
        self.assertIsNotNone(proc.poll())

    def test_leaves_unrelated_process_alone(self):
        proc = self.spawn([])
        self.assertFalse(self.mod._terminate_worker(proc.pid, grace=1))
        self.assertIsNone(proc.poll())


class QueueWatcherTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-watch-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.mod = load_router_module(self.tmp, "router_watch_%d" % id(self))

    def test_wakes_promptly_on_new_file(self):
        watcher = self.mod.QueueWatcher(self.tmp)
        self.addCleanup(watcher.close)

        def touch():
            time.sleep(0.15)
            with open(os.path.join(self.tmp, "job.json"), "w") as f:
                f.write("{}")

        threading.Thread(target=touch, daemon=True).start()
        started = time.time()
        watcher.wait(3.0)
        self.assertLess(time.time() - started, 1.5)

    def test_fd_not_leaked_when_kqueue_is_unavailable(self):
        import select
        before = len(os.listdir("/dev/fd"))
        original = select.kqueue

        def boom():
            raise OSError("kqueue exploded")

        select.kqueue = boom
        try:
            watcher = self.mod.QueueWatcher(self.tmp)
        finally:
            select.kqueue = original
        after = len(os.listdir("/dev/fd"))
        watcher.close()
        self.assertLessEqual(after, before,
                             "a failed kqueue setup must not leak the directory fd")

    def test_missing_directory_falls_back_to_polling(self):
        watcher = self.mod.QueueWatcher(os.path.join(self.tmp, "missing"),
                                        poll_s=0.1)
        self.addCleanup(watcher.close)
        started = time.time()
        watcher.wait(0.5)
        self.assertGreaterEqual(time.time() - started, 0.1)


class SettlementIdempotencyTest(unittest.TestCase):
    """A reservation settles exactly once. Late or repeated settlements must
    not double-count usage, re-release a kept slot, or revive an item that
    reconcile_stale_reservations already marked unknown."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-settle-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        home = os.path.join(self.tmp, "home")
        os.makedirs(home)
        prev = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = home
        try:
            spec = importlib.util.spec_from_file_location(
                "router_settle_%d" % id(self), os.path.join(ROOT, "router.py"))
            self.mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.mod)
        finally:
            if prev is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = prev

    def reserve(self, rid="r1", requests=1):
        mod = self.mod
        day = mod.pacific_today()
        st = mod.load_state()
        fe = mod.day_family(st, day, "gemini-flash-lite")
        fe["requests"] = requests
        fe.setdefault("call_times", []).append(mod.now_iso())
        mod.save_json(mod.STATE_PATH, st)
        rf = mod.load_reservations()
        rf["items"][rid] = {
            "status": "pending", "day": day,
            "family": "gemini-flash-lite", "started": mod.now_iso(),
            "ws": "test", "model": "models/gemini-flash-lite-latest",
            "estimated_input_tokens": 10}
        mod.save_reservations(rf)
        return day

    def family_state(self, day):
        st = self.mod.load_state()
        return self.mod.day_family(st, day, "gemini-flash-lite")

    def test_repeated_success_counts_tokens_once(self):
        day = self.reserve()
        mod = self.mod
        mod.settle_success("r1", 10, 5, 0.0, 0.0, 0.1, "m")
        first = (self.family_state(day).get("input_tokens"),
                 self.family_state(day).get("output_tokens"))
        mod.settle_success("r1", 10, 5, 0.0, 0.0, 0.1, "m")
        second = (self.family_state(day).get("input_tokens"),
                  self.family_state(day).get("output_tokens"))
        self.assertEqual(first, (10, 5))
        self.assertEqual(second, first, "a second settlement must be a no-op")

    def test_late_success_after_unknown_records_nothing(self):
        day = self.reserve()
        mod = self.mod
        mod.settle_unknown("r1", "timeout")
        mod.settle_success("r1", 10, 5, 0.0, 0.0, 0.1, "m")
        fe = self.family_state(day)
        self.assertEqual((fe.get("input_tokens"), fe.get("output_tokens")), (0, 0))

    def test_failure_after_unknown_keeps_kept_slot(self):
        day = self.reserve(requests=1)
        mod = self.mod
        mod.settle_unknown("r1", "stream interrupted")
        mod.settle_failed("r1", "late failure")
        self.assertEqual(self.family_state(day).get("requests"), 1,
                         "unknown keeps the slot counted; a late failure must not release it")


class HandoffEnvelopeTest(unittest.TestCase):
    """Handoff envelope on submission + delivery availability (controller v1)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-handoff-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "registry.json")) as f:
            reg = json.load(f)
        cloud = reg.setdefault("lmstudio-cloud", {}).setdefault("models", [])
        if not any(m.get("id") == "cloud:test/fixture-model" for m in cloud):
            cloud.append({"id": "cloud:test/fixture-model",
                          "api_model": "test/fixture-model",
                          "tier": "paid", "family": "lmstudio-cloud",
                          "capabilities": {"text": True, "stream": True},
                          "privacy": "hosted", "max_concurrency": 2,
                          "capability_class": "strong"})
        with open(os.path.join(self.tmp, "registry.json"), "w") as f:
            json.dump(reg, f)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy", "paid_enabled": True}, f)

    def run_router(self, *args, env=None):
        run_env = clean_env()
        # Deterministic availability: no consumer flags unless a test sets them.
        for var in ("COWCAT_AI_DELIVERY_INJECT", "COWCAT_AI_PUSH_WATCH"):
            run_env.pop(var, None)
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=30,
            env=run_env)

    def submit(self, *extra):
        p = self.run_router("queue", "submit", "--model",
                            "cloud:test/fixture-model", "--prompt",
                            "handoff test", "--no-start", "--json", *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_submit_stores_handoff_envelope(self):
        job = self.submit("--controller", "ws/sess", "--delivery", "notify")
        handoff = job.get("handoff") or {}
        self.assertEqual(handoff.get("controller"), "ws/sess")
        self.assertEqual(handoff.get("requested_delivery"), "notify")
        self.assertEqual(handoff.get("delivery_state"), "waiting")

    def test_unavailable_delivery_falls_back_with_event(self):
        job = self.submit("--controller", "ws/sess", "--delivery", "push")
        handoff = job["handoff"]
        # The request is immutable; the fallback is recorded as an event.
        self.assertEqual(handoff["requested_delivery"], "push")
        kinds = [e.get("kind") for e in handoff.get("events", [])]
        self.assertIn("fallback", kinds)

    def test_available_deliveries_defaults_notify_only(self):
        mod = load_router_module(self.tmp, "router_handoff_%d" % id(self))
        d = mod.available_deliveries(environment={})
        self.assertEqual(d, {"notify": True, "inject": False, "push": False})
        d2 = mod.available_deliveries(
            environment={"COWCAT_AI_PUSH_WATCH": "1"})
        self.assertTrue(d2["push"])

    def test_legacy_submit_has_no_handoff_field(self):
        job = self.submit()
        self.assertNotIn("handoff", job)


class TerminalTransitionTest(unittest.TestCase):
    """Every terminal transition sets handoff delivery_state=ready in the same
    job save: success, definite failure, cancellation, and restart exhaustion."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-terminal-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=60, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def set_api_base(self, port):
        path = os.path.join(self.tmp, "router.py")
        with open(path) as f:
            text = f.read()
        text = text.replace(
            'API_BASE = "https://generativelanguage.googleapis.com/v1beta/models"',
            'API_BASE = "http://127.0.0.1:%d/v1beta/models"' % port)
        with open(path, "w") as f:
            f.write(text)

    def submit_handoff(self, *extra):
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "terminal test", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json",
                            *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)["id"]

    def job_file(self, job_id):
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path) as f:
            return json.load(f)

    def inbox_rows(self):
        path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        if not os.path.exists(path):
            return []
        with open(path) as f:
            return json.load(f)

    def test_cancel_sets_ready_in_same_save(self):
        job_id = self.submit_handoff()
        p = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(p.returncode, 0, p.stderr)
        job = self.job_file(job_id)
        # One file, one save: terminal status and ready travel together.
        self.assertEqual(job["status"], "cancelled")
        self.assertEqual(job["handoff"]["delivery_state"], "ready")

    def test_restart_exhaustion_produces_one_durable_ready_failure(self):
        job_id = self.submit_handoff("--max-attempts", "1")
        # Simulate an orphaned running job whose attempts are exhausted.
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path) as f:
            job = json.load(f)
        job.update(status="running", attempts=1, pid=None)
        with open(path, "w") as f:
            json.dump(job, f)
        run = self.run_router("queue", "run", "--workers", "1",
                              "--idle-timeout", "1")
        self.assertEqual(run.returncode, 0, run.stderr)
        job = self.job_file(job_id)
        self.assertEqual(job["status"], "failed")
        self.assertIn("runner restarted", job.get("error") or "")
        self.assertEqual(job["handoff"]["delivery_state"], "ready")
        rows = [r for r in self.inbox_rows() if r.get("job_id") == job_id]
        self.assertEqual(len(rows), 1, "exactly one durable inbox hint")

    def test_success_and_failure_paths_set_ready(self):
        with StubServer() as server:
            self.set_api_base(server.port)
            ok_id = self.submit_handoff()
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2")
            self.assertEqual(run.returncode, 0, run.stderr)
            job = self.job_file(ok_id)
            self.assertEqual(job["status"], "succeeded", job.get("error"))
            self.assertEqual(job["handoff"]["delivery_state"], "ready")
        with StubServer(mode="fail_once") as server:
            self.set_api_base(server.port)
            bad_id = self.submit_handoff("--max-attempts", "1",
                                         "--retry-backoff", "0.2")
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2")
            self.assertEqual(run.returncode, 0, run.stderr)
            job = self.job_file(bad_id)
            self.assertEqual(job["status"], "failed", job.get("error"))
            self.assertEqual(job["handoff"]["delivery_state"], "ready")


class ClaimAckTest(unittest.TestCase):
    """Core-owned claim/ack delivery protocol with leases and controller scope."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-claim-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=30, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def ready_handoff(self):
        """Submit a handoff and drive it terminal via cancel (a real transition)."""
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "claim test", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        job_id = json.loads(p.stdout)["id"]
        c = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(c.returncode, 0, c.stderr)
        return job_id

    def job_file(self, job_id):
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path) as f:
            return json.load(f)

    def save_job(self, job_id, job):
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path, "w") as f:
            json.dump(job, f)

    def test_claim_then_ack_roundtrip(self):
        job_id = self.ready_handoff()
        p = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "ws/sess", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["state"], "claimed")
        self.assertTrue(payload["token"])
        self.assertEqual(payload["lease_s"], 120)
        job = self.job_file(job_id)
        self.assertEqual(job["handoff"]["delivery_state"], "claimed")
        kinds = [e.get("kind") for e in job["handoff"].get("events", [])]
        self.assertIn("claim", kinds)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", payload["token"], "--via", "notify",
                            "--json")
        self.assertEqual(a.returncode, 0, a.stderr)
        job = self.job_file(job_id)
        self.assertEqual(job["handoff"]["delivery_state"], "delivered")
        self.assertEqual(job["handoff"]["delivered_via"], "notify")

    def test_second_claim_conflicts_while_lease_valid(self):
        job_id = self.ready_handoff()
        first = self.run_router("queue", "claim", "--id", job_id,
                                "--controller", "ws/sess", "--json")
        self.assertEqual(first.returncode, 0, first.stderr)
        # Same controller, live lease: exactly one winner (acceptance #3).
        second = self.run_router("queue", "claim", "--id", job_id,
                                 "--controller", "ws/sess", "--json")
        self.assertEqual(second.returncode, 3, second.stdout + second.stderr)
        self.assertEqual(json.loads(second.stderr)["error"], "claim_conflict")
        # A different controller is scoped out before any state result.
        other = self.run_router("queue", "claim", "--id", job_id,
                                "--controller", "other/ws", "--json")
        self.assertEqual(other.returncode, 3, other.stdout + other.stderr)
        self.assertEqual(json.loads(other.stderr)["error"], "controller_mismatch")

    def test_ack_wrong_token_fails_and_expired_claim_returns_to_ready(self):
        job_id = self.ready_handoff()
        first = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        bad = self.run_router("queue", "ack", "--id", job_id,
                              "--token", "deadbeef", "--json")
        self.assertEqual(bad.returncode, 3, bad.stdout + bad.stderr)
        self.assertEqual(json.loads(bad.stderr)["error"], "claim_expired")
        # Crash-after-claim: the lease expires and the handoff is claimable
        # again. Backdate past the full default lease (120 s) so expiry is real.
        job = self.job_file(job_id)
        expires = datetime.fromisoformat(job["handoff"]["claim_expires"])
        job["handoff"]["claim_expires"] = (
            expires - timedelta(seconds=300)).isoformat()
        self.save_job(job_id, job)
        again = self.run_router("queue", "claim", "--id", job_id,
                                "--controller", "ws/sess", "--json")
        self.assertEqual(again.returncode, 0, again.stderr)
        payload = json.loads(again.stdout)
        self.assertEqual(payload["state"], "claimed")
        self.assertNotEqual(payload["token"], first["token"])

    def test_reclaim_delivered_job_returns_skip_signal(self):
        job_id = self.ready_handoff()
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)
        again = self.run_router("queue", "claim", "--id", job_id,
                                "--controller", "ws/sess", "--json")
        self.assertEqual(again.returncode, 0, again.stderr)
        payload = json.loads(again.stdout)
        self.assertEqual(payload["state"], "delivered")
        self.assertNotIn("token", payload)

    def test_controller_mismatch_exit_3(self):
        job_id = self.ready_handoff()
        p = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "other/ws", "--json")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "controller_mismatch")

    def test_claim_non_terminal_not_claimable(self):
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "queued not claimable", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json")
        job_id = json.loads(p.stdout)["id"]
        c = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "ws/sess", "--json")
        self.assertEqual(c.returncode, 3, c.stdout + c.stderr)
        self.assertEqual(json.loads(c.stderr)["error"], "not_claimable")


class DeliveryRecoveryTest(unittest.TestCase):
    """Inbox hints are derived: the canonical job file is the durable floor and
    a scan restores missing hints. Corrupt job files fail closed (warn+skip)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-recovery-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=60, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def ready_handoff(self):
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "recovery test", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        job_id = json.loads(p.stdout)["id"]
        c = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(c.returncode, 0, c.stderr)
        return job_id

    def job_path(self, job_id):
        return os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")

    def inbox_rows(self, job_id=None):
        path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        if not os.path.exists(path):
            return []
        with open(path) as f:
            rows = json.load(f)
        if job_id is None:
            return rows
        return [r for r in rows if r.get("job_id") == job_id]

    def write_inbox(self, rows):
        path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        with open(path, "w") as f:
            json.dump(rows, f)

    def test_scan_restores_missing_inbox_hint(self):
        job_id = self.ready_handoff()
        # A crash between the job save and the inbox write loses the hint.
        self.write_inbox([])
        p = self.run_router("queue", "inbox", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        rows = self.inbox_rows(job_id)
        self.assertEqual(len(rows), 1, "hint restored exactly once")
        # Scanning again must not duplicate it.
        p2 = self.run_router("queue", "inbox", "--json")
        self.assertEqual(p2.returncode, 0, p2.stderr)
        self.assertEqual(len(self.inbox_rows(job_id)), 1)

    def test_corrupt_job_file_warns_and_skips(self):
        good = self.ready_handoff()
        bad = self.ready_handoff()
        with open(self.job_path(bad), "w") as f:
            f.write("{not json at all")
        self.write_inbox([])
        # Scan through `queue inbox`: it triggers recovery without the runner's
        # queue_all() pass (which quarantines corrupt files for its own loop).
        p = self.run_router("queue", "inbox", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("delivery recovery skipped", p.stderr)
        # The healthy handoff is still repaired; the corrupt one fails closed:
        # warned about, skipped, and left in place (never reset to undelivered).
        self.assertEqual(len(self.inbox_rows(good)), 1)
        self.assertTrue(os.path.exists(self.job_path(bad)))


class HandoffGateTest(unittest.TestCase):
    """Idempotency is controller-scoped; primary exclusion and the duplicate-work
    gate still cover every handoff submission path."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-gate-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=60, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def submit(self, key, controller=None, *extra):
        args = ["queue", "submit", "--model",
                "models/gemini-flash-lite-latest", "--prompt", "gate test",
                "--no-start", "--idempotency-key", key, "--json"]
        if controller:
            args += ["--controller", controller]
        p = self.run_router(*(args + list(extra)))
        return p

    def job_file(self, job_id):
        path = os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")
        with open(path) as f:
            return json.load(f)

    def test_same_key_different_controller_not_deduped(self):
        first = self.submit("K", controller="wsA/sess1")
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.submit("K", controller="wsB/sess2")
        self.assertEqual(second.returncode, 0, second.stderr)
        payload = json.loads(second.stdout)
        self.assertNotIn("deduplicated", payload)
        self.assertNotEqual(payload["id"], json.loads(first.stdout)["id"])

    def test_same_key_same_controller_replays_original(self):
        first = self.submit("K", controller="wsA/sess1")
        self.assertEqual(first.returncode, 0, first.stderr)
        job_id = json.loads(first.stdout)["id"]
        second = self.submit("K", controller="wsA/sess1")
        self.assertEqual(second.returncode, 0, second.stderr)
        payload = json.loads(second.stdout)
        self.assertTrue(payload.get("deduplicated"))
        self.assertEqual(payload["id"], job_id)
        # The original envelope is returned unchanged.
        job = self.job_file(job_id)
        self.assertEqual(job["handoff"]["controller"], "wsA/sess1")
        self.assertEqual(job["handoff"]["delivery_state"], "waiting")

    def test_handoff_submit_refuses_primary_model(self):
        p = self.run_router(
            "queue", "submit", "--model", "models/gemini-flash-lite-latest",
            "--prompt", "primary test", "--no-start", "--controller",
            "ws/s", "--json",
            env={"MODEL_ROUTER_PRIMARY_MODEL": "models/gemini-flash-lite-latest"})
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "primary_model")

    def test_handoff_fallback_refuses_primary_as_fallback(self):
        p = self.run_router(
            "queue", "submit", "--model", "models/gemini-flash-lite-latest",
            "--fallback-models", "models/gemini-3.5-flash",
            "--prompt", "primary fallback test", "--no-start",
            "--controller", "ws/s", "--json",
            env={"MODEL_ROUTER_PRIMARY_MODEL": "models/gemini-3.5-flash"})
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "primary_model")

    def test_duplicate_work_gate_still_blocks(self):
        a = self.run_router("announce", "--event", "start",
                            "--task", "dup handoff task", "--workspace", "A")
        self.assertEqual(a.returncode, 0, a.stderr)
        b = self.run_router("interact", "--task", "dup handoff task",
                            "--workspace", "B", "--no-start", "--json")
        self.assertEqual(b.returncode, 3, b.stdout + b.stderr)
        self.assertIn("duplicate", (b.stderr or "").lower())


class FinalReviewFixTest(unittest.TestCase):
    """Regression tests for the final whole-branch review's core findings
    (I7, I8, I3, I1-ordering, I4, C3a, I6b). Each test reproduces a confirmed
    defect before its fix lands."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-finalfix-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "dummy"}, f)

    def run_router(self, *args, timeout=60, env=None):
        run_env = clean_env()
        run_env["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        if env:
            run_env.update(env)
        return subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py")] + list(args),
            cwd=self.tmp, capture_output=True, text=True, timeout=timeout,
            env=run_env)

    def job_path(self, job_id):
        return os.path.join(self.tmp, "state", "queue", "jobs", job_id + ".json")

    def load_job(self, job_id):
        with open(self.job_path(job_id)) as f:
            return json.load(f)

    def save_job(self, job_id, job):
        with open(self.job_path(job_id), "w") as f:
            json.dump(job, f)

    def submit_handoff(self, *extra):
        p = self.run_router("queue", "submit", "--model",
                            "models/gemini-flash-lite-latest", "--prompt",
                            "final fix test", "--no-start", "--controller",
                            "ws/sess", "--delivery", "notify", "--json",
                            *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)["id"]

    def ready_handoff(self):
        job_id = self.submit_handoff()
        c = self.run_router("queue", "cancel", "--id", job_id)
        self.assertEqual(c.returncode, 0, c.stderr)
        return job_id

    # --- I7: dedupe and envelope must resolve the controller identically ---

    def test_explicit_workspace_dedupe_matches_envelope_controller(self):
        args = ("queue", "submit", "--model",
                "models/gemini-flash-lite-latest", "--prompt", "ws key test",
                "--no-start", "--workspace", "ExplicitWS", "--delivery",
                "notify", "--idempotency-key", "WK", "--json")
        first = self.run_router(*args)
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.run_router(*args)
        self.assertEqual(second.returncode, 0, second.stderr)
        payload = json.loads(second.stdout)
        self.assertTrue(payload.get("deduplicated"),
                        "same key + same explicit workspace must dedupe")
        job = self.load_job(json.loads(first.stdout)["id"])
        self.assertEqual(job["handoff"]["controller"], "ExplicitWS",
                         "envelope controller must equal the dedupe identity")

    # --- I8: recovery serializes under the lock and guards terminal status ---

    def test_recovery_skips_expired_claim_on_nonterminal_job(self):
        job_id = self.submit_handoff()
        job = self.load_job(job_id)
        past = (datetime.now(timezone.utc) - timedelta(hours=1)).isoformat()
        job["handoff"].update(delivery_state="claimed", claim_token="t",
                              claim_expires=past)
        self.save_job(job_id, job)
        inbox_path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        if os.path.exists(inbox_path):
            os.remove(inbox_path)
        p = self.run_router("queue", "inbox", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        rows = []
        if os.path.exists(inbox_path):
            with open(inbox_path) as f:
                rows = json.load(f)
        self.assertEqual([r for r in rows if r.get("job_id") == job_id], [],
                         "a non-terminal job with an expired claim is not a completion")

    # --- I3 + I1: claim fails closed on unknown states; controller checked first ---

    def test_claim_unknown_delivery_state_fails_closed(self):
        job_id = self.ready_handoff()
        job = self.load_job(job_id)
        job["handoff"]["delivery_state"] = "delivered-corrupt"
        self.save_job(job_id, job)
        p = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "ws/sess", "--json")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "not_claimable")

    def test_delivered_claim_checks_controller_before_skip(self):
        job_id = self.ready_handoff()
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)
        p = self.run_router("queue", "claim", "--id", job_id,
                            "--controller", "other/ws", "--json")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertEqual(json.loads(p.stderr)["error"], "controller_mismatch")

    # --- I4: retrying delivered work creates a new handoff with retry_of ---

    def test_retry_of_delivered_handoff_creates_new_job(self):
        job_id = self.ready_handoff()
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)
        r = self.run_router("queue", "retry", "--id", job_id,
                            "--no-start")
        self.assertEqual(r.returncode, 0, r.stderr)
        new_id = json.loads(r.stdout)["id"]
        self.assertNotEqual(new_id, job_id,
                            "delivered work retries as a NEW handoff")
        new_job = self.load_job(new_id)
        self.assertEqual(new_job["status"], "queued")
        self.assertEqual(new_job["handoff"]["delivery_state"], "waiting")
        self.assertEqual(new_job.get("retry_of"), job_id)
        old_job = self.load_job(job_id)
        self.assertEqual(old_job["handoff"]["delivery_state"], "delivered",
                         "the delivered record stays immutable")

    def _deliver(self, job_id):
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)

    def test_retry_of_delivered_handoff_owns_its_payload_copy(self):
        job_id = self.ready_handoff()
        self._deliver(job_id)
        original = self.load_job(job_id).get("prompt_file")
        self.assertTrue(original and os.path.exists(original))
        r = self.run_router("queue", "retry", "--id", job_id,
                            "--no-start")
        self.assertEqual(r.returncode, 0, r.stderr)
        new_id = json.loads(r.stdout)["id"]
        clone = self.load_job(new_id)
        copied = clone.get("prompt_file")
        self.assertNotEqual(copied, original,
                            "retry clone must not share the original payload")
        self.assertFalse(clone.get("cancel_requested"))
        self.assertIsNone(clone.get("cancel_requested_by"),
                          "retry clone must not inherit the old cancel owner")
        with open(original, encoding="utf-8") as f:
            expected = f.read()
        with open(copied, encoding="utf-8") as f:
            self.assertEqual(f.read(), expected)
        os.remove(original)
        self.assertTrue(os.path.exists(copied),
                        "purging the original payload must not break the retry")

    def test_retry_payload_copy_failure_fails_cleanly(self):
        job_id = self.ready_handoff()
        self._deliver(job_id)
        job = self.load_job(job_id)
        job["body_file"] = os.path.join(self.tmp, "missing-body.json")
        self.save_job(job_id, job)
        bodies = os.path.join(self.tmp, "state", "queue", "bodies")
        before = set(os.listdir(bodies))
        jobs_dir = os.path.join(self.tmp, "state", "queue", "jobs")
        jobs_before = set(os.listdir(jobs_dir))
        r = self.run_router("queue", "retry", "--id", job_id,
                            "--no-start")
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertEqual(json.loads(r.stderr)["error"],
                         "queue_retry_payload")
        self.assertEqual(set(os.listdir(bodies)), before,
                         "a partial retry payload copy must be cleaned up")
        self.assertEqual(set(os.listdir(jobs_dir)), jobs_before,
                         "a failed retry must not create a clone")

    # --- C3a: ack clears the derived inbox hint for that job ---

    def test_ack_clears_inbox_hint(self):
        job_id = self.ready_handoff()
        claim = json.loads(self.run_router(
            "queue", "claim", "--id", job_id,
            "--controller", "ws/sess", "--json").stdout)
        a = self.run_router("queue", "ack", "--id", job_id,
                            "--token", claim["token"], "--via", "notify")
        self.assertEqual(a.returncode, 0, a.stderr)
        inbox_path = os.path.join(self.tmp, "state", "queue", "inbox.json")
        rows = []
        if os.path.exists(inbox_path):
            with open(inbox_path) as f:
                rows = json.load(f)
        self.assertEqual([r for r in rows if r.get("job_id") == job_id], [],
                         "the delivered hint is removed so it cannot starve the window")

    # --- I2: interact preserves the child's structured failure kind ---

    def test_interact_preserves_primary_refusal_kind(self):
        p = self.run_router("interact", "--task",
                            "primary refusal passthrough", "--model",
                            "models/gemini-flash-lite-latest", "--no-start",
                            "--controller", "ws/sess", "--json",
                            env={"MODEL_ROUTER_PRIMARY_MODEL":
                                 "models/gemini-flash-lite-latest"})
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        err = json.loads(p.stderr)
        self.assertEqual(err["error"], "primary_model",
                         "clients must see the real refusal kind, not a wrapper")

    # --- I6b: interact surfaces the handoff envelope (fallback marker path) ---

    def test_interact_payload_carries_handoff_envelope(self):
        p = self.run_router("interact", "--task", "envelope passthrough",
                            "--model", "models/gemini-flash-lite-latest",
                            "--no-start", "--controller", "ws/sess",
                            "--delivery", "push", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        handoff = payload.get("handoff") or {}
        self.assertEqual(handoff.get("requested_delivery"), "push")
        kinds = [e.get("kind") for e in handoff.get("events", [])]
        self.assertIn("fallback", kinds,
                      "unavailable push must be recorded so Swift can mark it")


class IdempotencyAtomicTest(unittest.TestCase):
    """Deterministically drives the check+insert interleaving to prove atomicity.

    Pre-fix the dedupe scan and the insert are two separate lock scopes, so two
    submitters can both pass the scan and create two jobs for one key. The fix
    keeps check+insert under one lock. We hold submitter-1 mid-gap (patched
    _write_private) and prove only one durable job survives.
    """
    def test_concurrent_same_key_yields_exactly_one_job(self):
        tmp = tempfile.mkdtemp(prefix="router-atomic-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)

        key = "k-" + os.urandom(8).hex()
        def ns(**kw):
            base = dict(model="models/gemini-flash-latest", prompt="same task",
                        body_file=None, prompt_file=None, fallback_models="",
                        max_output_tokens=None, approval_topic=None, priority="normal",
                        max_attempts=3, timeout=600, retry_backoff=10.0,
                        delivery=None, workspace=None, no_start=True, workers=1,
                        json=False)
            base.update(kw)
            return types.SimpleNamespace(**base)

        first = {"n": 0}
        entered = threading.Event()
        gate = threading.Event()
        orig = mod._write_private
        glock = threading.Lock()
        def gated(path, text):
            with glock:
                first["n"] += 1
                is_first = first["n"] == 1
            if is_first:
                entered.set()
                gate.wait(timeout=20)
            return orig(path, text)
        mod._write_private = gated

        t1 = threading.Thread(target=mod.cmd_queue_submit,
                              args=(ns(idempotency_key=key, controller="ws/test"),))
        t2 = threading.Thread(target=mod.cmd_queue_submit,
                              args=(ns(idempotency_key=key, controller="ws/test"),))
        t1.start()
        self.assertTrue(entered.wait(timeout=20), "submitter 1 should reach the gap")
        t2.start()
        # Hold submitter 1 in the gap so submitter 2 scans before it commits:
        # pre-fix submitter 2 passes its scan (no job yet) and inserts a 2nd job;
        # post-fix submitter 2 blocks on the single lock submitter 1 holds.
        time.sleep(0.5)
        gate.set()
        t1.join(timeout=30)
        t2.join(timeout=30)
        self.assertFalse(t1.is_alive(), "submitter 1 must finish")
        self.assertFalse(t2.is_alive(), "submitter 2 must finish")

        jobs = mod.queue_all()
        matches = [j for j in jobs if j.get("idempotency_key") == key]
        self.assertEqual(len(matches), 1,
                         "atomic check+insert yields exactly one durable job")

    def _load_router(self, tmp):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_atomic_" + os.urandom(4).hex(), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod


class RegistryMutabilityTest(unittest.TestCase):
    """The signed registry.json is static policy and must be byte-unchanged by any
    refresh/probe/merge. Dynamic discoveries go to a state overlay the strict
    loader merges at read time.
    """
    def _load_router_copy(self, tmp):
        # Copy router.py + registry.json into tmp so REGISTRY_PATH points at the
        # copy (the signed real file is never touched by this test).
        shutil.copy(os.path.join(ROOT, "router.py"), os.path.join(tmp, "router.py"))
        shutil.copy(os.path.join(ROOT, "registry.json"), os.path.join(tmp, "registry.json"))
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_regmut_" + os.urandom(4).hex(), os.path.join(tmp, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def test_merge_registry_does_not_mutate_signed_registry(self):
        tmp = tempfile.mkdtemp(prefix="router-regmut-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router_copy(tmp)
        with open(mod.REGISTRY_PATH, "rb") as f:
            before = f.read()
        # An empty live catalog removes every current model: forces a write.
        result = mod._merge_registry([], {}, dry_run=False)
        with open(mod.REGISTRY_PATH, "rb") as f:
            after = f.read()
        self.assertTrue(result["removed"], "fixture should produce a removal")
        self.assertEqual(before, after,
                         "merged discovery, not the signed registry")
        # The discovery must be visible through the strict loader's overlay.
        ov = mod.load_discovery_overlay()
        self.assertIn("gemini", ov.get("providers", {}), "overlay holds the catalog")
        self.assertEqual(mod.load_registry_strict()["gemini"]["models"], [],
                         "strict loader reflects the overlay")

    def test_overlay_does_not_override_signed_policy(self):
        tmp = tempfile.mkdtemp(prefix="router-regmut-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router_copy(tmp)
        # Signed registry policy: this model is paid.
        with open(mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        reg["gemini"] = {"models": [
            {"name": "models/policy-model", "tier": "paid"}]}
        with open(mod.REGISTRY_PATH, "w", encoding="utf-8") as f:
            json.dump(reg, f)
        # A stale discovery overlay claims it is free.
        mod.save_discovery_overlay({"version": 1,
                                    "updated": mod.pacific_today(),
                                    "providers": {"gemini": {"models": [
                                        {"name": "models/policy-model",
                                         "tier": "free",
                                         "family": "gemini-flash"}]}}})
        merged = mod.load_registry_strict()
        m = next(x for x in merged["gemini"]["models"]
                 if x["name"] == "models/policy-model")
        self.assertEqual(m["tier"], "paid",
                         "signed policy wins over the overlay")


class RunnerRecoveryFencingTest(unittest.TestCase):
    def _load_router(self, tmp):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_rec_" + os.urandom(4).hex(), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def _seed_running(self, mod, **fields):
        jid = "q" + os.urandom(4).hex()
        job = {"id": jid, "status": "running", "attempts": 0,
               "max_attempts": 3, "pid": None, "heartbeat": None,
               "updated": mod.now_iso()}
        job.update(fields)
        mod.queue_save(job)
        return jid

    def test_recovery_does_not_requeue_when_worker_survives(self):
        tmp = tempfile.mkdtemp(prefix="router-rec-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        # pid=1 is not a router worker: _terminate_worker returns False (survives).
        jid = self._seed_running(mod, pid=1)
        mod._reconcile_running_on_start()
        job = mod.queue_load(jid) or {}
        self.assertEqual(job["status"], "failed",
                         "un-stoppable worker: terminal, never requeued")

    def test_recovery_does_not_overwrite_concurrent_cancel(self):
        tmp = tempfile.mkdtemp(prefix="router-rec-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        jid = self._seed_running(mod, pid=1, cancel_requested=True)
        mod._reconcile_running_on_start()
        job = mod.queue_load(jid) or {}
        self.assertEqual(job["status"], "cancelled",
                         "recovery honors an in-flight cancel, not a requeue")

    def test_stale_worker_commit_is_fenced(self):
        tmp = tempfile.mkdtemp(prefix="router-rec-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        # A running job owned by pid 111.
        jid = self._seed_running(mod, pid=111)
        # A now-stale worker (different pid) must not commit over the job.
        stale = mod._queue_update(jid, expected_pid=999, status="succeeded",
                                  result={"reply": "stale"},
                                  finished=mod.now_iso(), pid=None)
        self.assertIsNone(stale, "stale worker write is discarded")
        job = mod.queue_load(jid) or {}
        self.assertEqual(job.get("status"), "running", "job unchanged")
        self.assertNotIn("result", job)
        # The owning worker can commit normally.
        ok = mod._queue_update(jid, expected_pid=111, status="succeeded",
                               result={"reply": "ok"},
                               finished=mod.now_iso(), pid=None)
        self.assertIsNotNone(ok)
        job = mod.queue_load(jid) or {}
        self.assertEqual(job.get("status"), "succeeded")
        self.assertEqual(job.get("result", {}).get("reply"), "ok")

    def test_recovery_requeues_dead_worker(self):
        tmp = tempfile.mkdtemp(prefix="router-rec-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        # A subprocess that ran and was reaped is confirmed dead (ESRCH).
        p = subprocess.Popen([sys.executable, "-c", "pass"])
        p.wait()
        jid = self._seed_running(mod, pid=p.pid)
        mod._reconcile_running_on_start()
        job = mod.queue_load(jid) or {}
        self.assertEqual(job.get("status"), "queued",
                         "a confirmed-dead worker is requeued, not failed")


class QueueRunnerResilienceTest(unittest.TestCase):
    """A transient registry failure (e.g. the app bundle being replaced during
    an update) must not kill the queue runner: SystemExit escaping the claim
    loop left ThreadPoolExecutor waiting on in-flight workers while the runner
    lock stayed held, stalling every queued job until those workers timed out."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-runner-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        self.mod = load_router_module(self.tmp,
                                      "rt_runner_" + os.urandom(4).hex())

    def test_claim_refusal_retries_instead_of_exiting(self):
        calls = {"n": 0}
        real_claim = self.mod._queue_claim

        def flaky_claim():
            calls["n"] += 1
            if calls["n"] == 1:
                self.mod.fail(self.mod.EXIT_POLICY, "registry",
                              "simulated registry gap")
            return real_claim()

        self.mod._queue_claim = flaky_claim
        rc = self.mod.cmd_queue_run(
            types.SimpleNamespace(workers=1, idle_timeout=1.2))
        self.assertEqual(rc, 0)
        self.assertGreaterEqual(
            calls["n"], 2, "runner must retry after a claim refusal")


if __name__ == "__main__":
    unittest.main()
