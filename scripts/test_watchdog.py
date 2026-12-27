#!/usr/bin/env python3
"""Regression tests for the supervisor watchdog script.

Evidence this pins down: the previous ad-hoc watchdog was killed without
leaving any exit record, and its status file still said app pid 70064 long
after both the app and the watchdog were gone. Status now carries its own
state, heartbeats are checked for staleness, every exit path is logged, and
the queue runner / pending depth are observable.
"""

import contextlib
import fcntl
import importlib.util
import io
import json
import os
import signal
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).with_name("watchdog.py")
SPEC = importlib.util.spec_from_file_location("cowcat_watchdog", SCRIPT)
watchdog = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(watchdog)


class WatchdogStatusTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.status = root / "watchdog-status.json"
        for target, value in (("STATUS", self.status),
                              ("LOG", root / "watchdog.log")):
            patcher = mock.patch.object(watchdog, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def write_status(self, **fields):
        self.status.write_text(json.dumps(fields))

    def run_status(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = watchdog.cmd_status()
        return rc, out.getvalue()

    def test_running_fresh_heartbeat_is_healthy(self):
        self.write_status(state="running", pid=os.getpid(),
                          updated=datetime.now().isoformat(timespec="seconds"))
        rc, out = self.run_status()
        self.assertEqual(rc, 0, out)
        self.assertIn("watchdog: running", out)

    def test_stale_running_state_is_flagged(self):
        old = (datetime.now()
               - timedelta(seconds=watchdog.STALE_SECONDS + 30)
               ).isoformat(timespec="seconds")
        self.write_status(state="running", pid=os.getpid(), updated=old)
        rc, out = self.run_status()
        self.assertEqual(rc, 2, out)
        self.assertIn("STALE", out)

    def test_clean_exit_states_are_not_running(self):
        now = datetime.now().isoformat(timespec="seconds")
        for state in ("stopped", "exited"):
            self.write_status(state=state, pid=os.getpid(), updated=now)
            self.assertEqual(self.run_status()[0], 1, state)

    def test_legacy_status_without_state_is_not_running(self):
        # the old script never wrote "state"; a leftover file must not read as
        # a healthy running watchdog
        self.write_status(updated=datetime.now().isoformat(timespec="seconds"))
        rc, out = self.run_status()
        self.assertEqual(rc, 1, out)

    def test_missing_status_file(self):
        rc, out = self.run_status()
        self.assertEqual(rc, 1)
        self.assertIn("never ran", out)


class QueueObservationTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        queue_dir = root / "queue"
        jobs = queue_dir / "jobs"
        for target, value in (("QUEUE_DIR", queue_dir),
                              ("QUEUE_LOCK", queue_dir / "runner.lock"),
                              ("QUEUE_JOBS", jobs)):
            patcher = mock.patch.object(watchdog, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.queue_dir = queue_dir
        self.jobs = jobs
        self.lock = queue_dir / "runner.lock"

    def test_runner_lock_detection(self):
        self.assertFalse(watchdog.queue_runner_alive())
        self.queue_dir.mkdir(parents=True, exist_ok=True)
        fd = os.open(str(self.lock), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertTrue(watchdog.queue_runner_alive())
        finally:
            os.close(fd)
        self.assertFalse(watchdog.queue_runner_alive())

    def test_pending_counts_live_jobs_only(self):
        self.jobs.mkdir(parents=True)
        for name, status in (("a", "queued"), ("b", "queued"),
                             ("c", "running"), ("d", "succeeded"),
                             ("e", "failed"), ("f", "cancelled")):
            (self.jobs / f"{name}.json").write_text(
                json.dumps({"status": status}))
        (self.jobs / "broken.json").write_text("{not json")
        self.assertEqual(watchdog.queue_pending(),
                         {"queued": 2, "running": 1})


class RunLoopTest(unittest.TestCase):
    """Drive main() end to end with fakes: every exit path leaves evidence."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.status = root / "watchdog-status.json"
        self.log = root / "watchdog.log"
        self.stop = root / "watchdog.stop"
        self.queue_dir = root / "queue"
        values = (("STATUS", self.status), ("LOG", self.log),
                  ("STOP", self.stop), ("QUEUE_DIR", self.queue_dir),
                  ("QUEUE_LOCK", self.queue_dir / "runner.lock"),
                  ("QUEUE_JOBS", self.queue_dir / "jobs"))
        patchers = [mock.patch.object(watchdog, target, value)
                    for target, value in values]
        patchers += [
            mock.patch.object(watchdog, "load_servers", lambda: []),
            mock.patch.object(watchdog, "app_pids", lambda: [1234]),
            mock.patch.object(watchdog, "watch_pids", lambda: [4321]),
            mock.patch.object(watchdog, "openai_pids", lambda: []),
            mock.patch.object(watchdog, "responsive", lambda: True),
            mock.patch.object(watchdog, "_state", {"stop_reason": None}),
        ]
        for patcher in patchers:
            patcher.start()
            self.addCleanup(patcher.stop)
        self.saved_handlers = {}
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            self.saved_handlers[sig] = signal.getsignal(sig)
        self.addCleanup(self.restore_handlers)

    def restore_handlers(self):
        for sig, handler in self.saved_handlers.items():
            signal.signal(sig, handler)

    def test_duration_end_marks_exited(self):
        with mock.patch.object(watchdog, "DURATION", 0.15), \
                mock.patch.object(watchdog, "INTERVAL", 0.02):
            self.assertEqual(watchdog.main(), 0)
        data = json.loads(self.status.read_text())
        self.assertEqual(data["state"], "exited")
        self.assertIsNone(data["stop_reason"])
        self.assertEqual(data["app_pids"], [1234])
        self.assertFalse(data["queue_runner_alive"])
        self.assertIn("finished its configured duration", self.log.read_text())
        self.assertIn("watchdog exiting", self.log.read_text())

    def test_stop_file_marks_stopped(self):
        calls = {"n": 0}

        def pending():
            calls["n"] += 1
            if calls["n"] >= 2:
                self.stop.write_text("")
            return {"queued": 0, "running": 0}

        with mock.patch.object(watchdog, "DURATION", 30), \
                mock.patch.object(watchdog, "INTERVAL", 0.01), \
                mock.patch.object(watchdog, "queue_runner_alive", lambda: False), \
                mock.patch.object(watchdog, "queue_pending", pending):
            self.assertEqual(watchdog.main(), 0)
        data = json.loads(self.status.read_text())
        self.assertEqual(data["state"], "stopped")
        self.assertEqual(data["stop_reason"], "stop file")
        text = self.log.read_text()
        self.assertIn("stopped by stop file", text)
        self.assertIn("watchdog exiting (stop file)", text)

    def test_missing_runner_with_queued_jobs_alerts(self):
        with mock.patch.object(watchdog, "DURATION", 0.2), \
                mock.patch.object(watchdog, "INTERVAL", 0.02), \
                mock.patch.object(watchdog, "queue_runner_alive", lambda: False), \
                mock.patch.object(watchdog, "queue_pending",
                                  lambda: {"queued": 2, "running": 0}):
            self.assertEqual(watchdog.main(), 0)
        data = json.loads(self.status.read_text())
        self.assertEqual(data["queue_pending"]["queued"], 2)
        text = self.log.read_text()
        self.assertIn("queue runner not running with 2 queued job(s)", text)

    def test_signal_stop_is_recorded(self):
        watchdog._install_stop_handlers()
        with self.assertRaises(SystemExit):
            os.kill(os.getpid(), signal.SIGTERM)
        self.assertEqual(watchdog._state["stop_reason"], "SIGTERM")


if __name__ == "__main__":
    unittest.main()
