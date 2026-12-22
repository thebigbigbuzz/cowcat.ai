"""The queue must bound its own state without losing a completion.

Evidence from the mini: one stress day left 1296 terminal job records and 22 MB
of prompt bodies that nothing ever pruned, and the blind `inbox[-1000:]` cap had
already dropped 1000 unread hints whose job records were then purged, leaving
dangling rows for jobs that no longer existed.

Run: python3 -m unittest discover -s tests -v
"""
import datetime
import importlib.util
import json
import os
import shutil
import tempfile
import unittest
from zoneinfo import ZoneInfo

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACIFIC = ZoneInfo("America/Los_Angeles")


def fresh_router(env=None):
    tmp = tempfile.mkdtemp(prefix="queue-retention-")
    for name in ("router.py", "registry.json"):
        shutil.copy(os.path.join(ROOT, name), os.path.join(tmp, name))
    with open(os.path.join(tmp, "config.json"), "w") as fh:
        json.dump({"api_key": "dummy"}, fh)
    saved = {}
    for key in ("MODEL_ROUTER_HOME", "COWCAT_AI_QUEUE_RETENTION_DAYS",
                "COWCAT_AI_QUEUE_RETENTION_MAX_JOBS"):
        saved[key] = os.environ.pop(key, None)
    os.environ["MODEL_ROUTER_HOME"] = tmp
    for k, v in (env or {}).items():
        os.environ[k] = v
    spec = importlib.util.spec_from_file_location(
        "router_ret_%d" % abs(hash(tmp)), os.path.join(tmp, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod._saved_env = saved
    return mod, tmp


def hint(job_id, *, read=False, age_seconds=0, state="succeeded"):
    stamp = datetime.datetime.now(PACIFIC) - datetime.timedelta(seconds=age_seconds)
    return {"ts": stamp.isoformat(), "job_id": job_id, "workspace": "bionic",
            "state": state, "model": "llama", "error": None, "read": read}


def write_job(mod, job_id, *, status="succeeded", age_days=0.0, body=None):
    mod._queue_dirs()
    stamp = (datetime.datetime.now(PACIFIC)
             - datetime.timedelta(days=age_days)).isoformat()
    job = {"id": job_id, "status": status, "created": stamp, "updated": stamp,
           "workspace": "bionic", "model": "llama"}
    if body is not None:
        path = os.path.join(mod.QUEUE_BODIES_DIR, job_id + ".prompt")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(body)
        job["body_file"] = path
    mod.queue_save(job)
    return job


class InboxTrimTest(unittest.TestCase):
    def test_keeps_hints_whose_job_records_exist(self):
        mod, _ = fresh_router()
        write_job(mod, "q1")
        trimmed = mod._queue_inbox_trim([hint("q1")])
        self.assertEqual([r["job_id"] for r in trimmed], ["q1"])

    def test_orphan_hint_is_dropped_once_past_the_grace_period(self):
        mod, _ = fresh_router()
        mod.QUEUE_INBOX_ORPHAN_GRACE = 60
        rows = [hint("gone-old", age_seconds=3600),
                hint("gone-new", age_seconds=5)]
        kept = [r["job_id"] for r in mod._queue_inbox_trim(rows)]
        self.assertEqual(kept, ["gone-new"], "an in-flight row must not be raced")

    def test_read_orphan_is_dropped_immediately(self):
        mod, _ = fresh_router()
        kept = mod._queue_inbox_trim([hint("gone", read=True, age_seconds=1)])
        self.assertEqual(kept, [])

    def test_read_rows_are_capped_but_unread_rows_are_not(self):
        mod, _ = fresh_router()
        mod.QUEUE_INBOX_READ_LIMIT = 3
        rows = []
        for i in range(10):
            write_job(mod, "r%d" % i)
            rows.append(hint("r%d" % i, read=True))
        for i in range(5):
            write_job(mod, "u%d" % i)
            rows.append(hint("u%d" % i))
        trimmed = mod._queue_inbox_trim(rows)
        self.assertEqual(sum(1 for r in trimmed if r["read"]), 3)
        self.assertEqual(sum(1 for r in trimmed if not r["read"]), 5)

    def test_unread_overflow_coalesces_instead_of_vanishing(self):
        mod, _ = fresh_router()
        mod.QUEUE_INBOX_LIMIT = 4
        rows = []
        for i in range(10):
            write_job(mod, "q%d" % i)
            rows.append(hint("q%d" % i, age_seconds=10 - i))
        trimmed = mod._queue_inbox_trim(rows)
        summary = [r for r in trimmed if r["state"] == "truncated"]
        self.assertEqual(len(summary), 1)
        self.assertEqual(summary[0]["truncated"], 6)
        unread = [r for r in trimmed if r["state"] != "truncated"]
        self.assertEqual([r["job_id"] for r in unread],
                         ["q6", "q7", "q8", "q9"], "newest unread survive")

    def test_trim_is_idempotent(self):
        mod, _ = fresh_router()
        mod.QUEUE_INBOX_LIMIT = 3
        rows = []
        for i in range(6):
            write_job(mod, "q%d" % i)
            rows.append(hint("q%d" % i, age_seconds=6 - i))
        once = mod._queue_inbox_trim(rows)
        twice = mod._queue_inbox_trim(once)
        self.assertEqual(once, twice)


class RetentionTest(unittest.TestCase):
    def test_prunes_terminal_jobs_past_retention_and_deletes_bodies(self):
        mod, _ = fresh_router({"COWCAT_AI_QUEUE_RETENTION_DAYS": "7"})
        write_job(mod, "old", age_days=30, body="x" * 64)
        write_job(mod, "fresh", age_days=1, body="y" * 64)
        removed, bodies = mod._queue_retention()
        self.assertEqual(removed, 1)
        self.assertEqual(bodies, 1)
        self.assertIsNone(mod.queue_load("old"))
        self.assertIsNotNone(mod.queue_load("fresh"))

    def test_non_terminal_jobs_are_never_pruned(self):
        mod, _ = fresh_router({"COWCAT_AI_QUEUE_RETENTION_DAYS": "1"})
        write_job(mod, "running", status="running", age_days=30)
        write_job(mod, "queued", status="queued", age_days=30)
        removed, _ = mod._queue_retention()
        self.assertEqual(removed, 0)
        self.assertIsNotNone(mod.queue_load("running"))
        self.assertIsNotNone(mod.queue_load("queued"))

    def test_hard_cap_keeps_the_newest(self):
        mod, _ = fresh_router({"COWCAT_AI_QUEUE_RETENTION_DAYS": "0",
                               "COWCAT_AI_QUEUE_RETENTION_MAX_JOBS": "3"})
        for i in range(6):
            write_job(mod, "q%d" % i, age_days=6 - i)
        removed, _ = mod._queue_retention()
        self.assertEqual(removed, 3)
        kept = sorted(j["id"] for j in mod.queue_all())
        self.assertEqual(kept, ["q3", "q4", "q5"])

    def test_retention_trims_the_inbox_it_orphaned(self):
        mod, _ = fresh_router({"COWCAT_AI_QUEUE_RETENTION_DAYS": "7"})
        write_job(mod, "old", age_days=30)
        write_job(mod, "fresh", age_days=1)
        mod.save_json(mod.QUEUE_INBOX_PATH,
                      [hint("old", age_seconds=3600), hint("fresh")])
        mod._queue_retention()
        with open(mod.QUEUE_INBOX_PATH, encoding="utf-8") as fh:
            rows = json.load(fh)
        self.assertEqual([r["job_id"] for r in rows], ["fresh"])

    def test_defaults_match_the_documented_policy(self):
        mod, _ = fresh_router()
        self.assertEqual(mod._queue_retention_limits(), (14, 2000))
        mod, _ = fresh_router({"COWCAT_AI_QUEUE_RETENTION_DAYS": "3"})
        self.assertEqual(mod._queue_retention_limits(), (3, 2000))

    def test_utc_z_timestamp_parses_on_python39(self):
        mod, _ = fresh_router({"COWCAT_AI_QUEUE_RETENTION_DAYS": "7"})
        mod._queue_dirs()
        stamp = (datetime.datetime.now(datetime.timezone.utc)
                 .strftime("%Y-%m-%dT%H:%M:%S.%fZ"))
        parsed = mod._parse_aware(stamp)
        self.assertIsNotNone(parsed, "RFC 3339 'Z' timestamps must parse")
        self.assertIsNotNone(parsed.tzinfo)
        job = {"id": "zjob", "status": "succeeded", "created": stamp,
               "updated": stamp, "workspace": "bionic", "model": "llama"}
        mod.queue_save(job)
        removed, _ = mod._queue_retention()
        self.assertEqual(removed, 0,
                         "a fresh UTC-Z job must not be treated as epoch 0")
        self.assertIsNotNone(mod.queue_load("zjob"))
        # purge follows the same parser: a fresh job survives purge.
        import io
        from contextlib import redirect_stdout
        job["workspace"] = mod.workspace_label()
        mod.queue_save(job)
        buf = io.StringIO()
        with redirect_stdout(buf):
            mod.cmd_queue_purge(type("Args", (), {"days": 7})())
        self.assertEqual(json.loads(buf.getvalue())["removed"], 0,
                         "purge must not treat a fresh UTC-Z job as epoch 0")
        self.assertIsNotNone(mod.queue_load("zjob"))


if __name__ == "__main__":
    unittest.main()
