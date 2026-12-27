"""The queue is shared by every agent in the mesh: a job belongs to its workspace.

Run: python3 -m unittest discover -s tests -v
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MODEL = "models/gemini-flash-lite-latest"


def make_home():
    tmp = tempfile.mkdtemp(prefix="queue-owner-")
    for name in ("router.py", "registry.json"):
        shutil.copy(os.path.join(ROOT, name), os.path.join(tmp, name))
    with open(os.path.join(tmp, "config.json"), "w") as fh:
        json.dump({"api_key": "dummy"}, fh)
    return tmp


def cli(tmp, *args, workspace=None, env_extra=None):
    env = dict(os.environ, MODEL_ROUTER_HOME=tmp,
               COWCAT_AI_WAKE_LOCAL_MODELS="0")
    env.pop("COWCAT_AI_OPERATOR", None)
    if workspace:
        env["MODEL_ROUTER_WORKSPACE"] = workspace
    if env_extra:
        env.update(env_extra)
    return subprocess.run([sys.executable, os.path.join(tmp, "router.py")] + list(args),
                          cwd=tmp, capture_output=True, text=True, timeout=60, env=env)


def submit(tmp, workspace):
    proc = cli(tmp, "queue", "submit", "--model", MODEL, "--prompt", "hi",
               "--workspace", workspace, "--no-start", "--json")
    assert proc.returncode == 0, proc.stderr
    return json.loads(proc.stdout)["id"]


def job(tmp, jid):
    with open(os.path.join(tmp, "state", "queue", "jobs", jid + ".json")) as fh:
        return json.load(fh)


class QueueOwnershipTest(unittest.TestCase):
    def setUp(self):
        self.tmp = make_home()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_owner_can_cancel_its_own_job(self):
        jid = submit(self.tmp, "alpha")
        proc = cli(self.tmp, "queue", "cancel", "--id", jid, workspace="alpha")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(job(self.tmp, jid)["status"], "cancelled")
        self.assertEqual(job(self.tmp, jid).get("cancel_requested_by"), "alpha")

    def test_another_workspace_cannot_cancel(self):
        jid = submit(self.tmp, "alpha")
        proc = cli(self.tmp, "queue", "cancel", "--id", jid, workspace="beta")
        self.assertEqual(proc.returncode, 3, proc.stderr)
        payload = json.loads(proc.stderr.strip().splitlines()[-1])
        self.assertEqual(payload["error"], "queue_not_owner")
        self.assertEqual(payload["owner"], "alpha")
        self.assertEqual(payload["caller"], "beta")
        record = job(self.tmp, jid)
        self.assertEqual(record["status"], "queued")  # untouched
        self.assertFalse(record.get("cancel_requested"))
        self.assertIn("refused cancel by workspace 'beta'",
                      json.dumps(record.get("events") or []))

    def test_operator_force_can_cancel_across_workspaces(self):
        jid = submit(self.tmp, "alpha")
        proc = cli(self.tmp, "queue", "cancel", "--id", jid, "--force", workspace="beta")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(job(self.tmp, jid)["status"], "cancelled")
        self.assertEqual(job(self.tmp, jid).get("cancel_requested_by"), "beta")

    def test_operator_env_override(self):
        jid = submit(self.tmp, "alpha")
        proc = cli(self.tmp, "queue", "cancel", "--id", jid, workspace="beta",
                   env_extra={"COWCAT_AI_OPERATOR": "1"})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(job(self.tmp, jid)["status"], "cancelled")

    def test_another_workspace_cannot_retry(self):
        jid = submit(self.tmp, "alpha")
        cli(self.tmp, "queue", "cancel", "--id", jid, workspace="alpha")
        proc = cli(self.tmp, "queue", "retry", "--id", jid, "--no-start", workspace="beta")
        self.assertEqual(proc.returncode, 3, proc.stderr)
        self.assertEqual(json.loads(proc.stderr.strip().splitlines()[-1])["error"],
                         "queue_not_owner")

    def test_purge_leaves_other_workspaces_alone(self):
        jid = submit(self.tmp, "alpha")
        cli(self.tmp, "queue", "cancel", "--id", jid, workspace="alpha")
        # age the job so a 0-day purge would take it
        path = os.path.join(self.tmp, "state", "queue", "jobs", jid + ".json")
        record = json.load(open(path))
        record["updated"] = "2020-01-01T00:00:00-08:00"
        json.dump(record, open(path, "w"))
        proc = cli(self.tmp, "queue", "purge", "--days", "0", workspace="beta")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(os.path.exists(path), "beta purged alpha's job")
        proc = cli(self.tmp, "queue", "purge", "--days", "0", "--force", workspace="beta")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse(os.path.exists(path), "operator purge should remove it")


class QueueReadIsolationTest(unittest.TestCase):
    """Cross-workspace READS obey the same ownership boundary as mutations.

    A job belongs to the workspace that submitted it. Another workspace may
    list/get/wait/updates it only with an explicit operator override
    (`--force` or `COWCAT_AI_OPERATOR=1`); legacy jobs without an owner
    remain readable for compatibility."""

    def setUp(self):
        self.tmp = make_home()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_another_workspace_cannot_read_the_payload(self):
        jid = submit(self.tmp, "alpha")
        proc = cli(self.tmp, "queue", "get", "--id", jid, workspace="beta")
        self.assertEqual(proc.returncode, 3, proc.stderr)
        payload = json.loads(proc.stderr.strip().splitlines()[-1])
        self.assertEqual(payload["error"], "queue_not_owner")
        self.assertEqual(payload["owner"], "alpha")
        self.assertEqual(payload["caller"], "beta")

    def test_list_hides_other_workspaces_jobs(self):
        jid_alpha = submit(self.tmp, "alpha")
        jid_beta = submit(self.tmp, "beta")
        proc = cli(self.tmp, "queue", "list", "--json", workspace="alpha")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        ids = [row["id"] for row in json.loads(proc.stdout)["jobs"]]
        self.assertIn(jid_alpha, ids)
        self.assertNotIn(jid_beta, ids)
        # Every visible row belongs to alpha.
        for row_id in ids:
            record = job(self.tmp, row_id)
            self.assertEqual(record.get("workspace"), "alpha")

    def test_operator_force_opens_the_read_view(self):
        jid = submit(self.tmp, "alpha")
        proc = cli(self.tmp, "queue", "get", "--id", jid, "--force",
                   workspace="beta")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn(jid, proc.stdout)

    def test_operator_env_override_opens_the_read_view(self):
        jid = submit(self.tmp, "alpha")
        proc = cli(self.tmp, "queue", "get", "--id", jid, workspace="beta",
                   env_extra={"COWCAT_AI_OPERATOR": "1"})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn(jid, proc.stdout)

    def test_status_hides_other_workspaces_jobs(self):
        submit(self.tmp, "alpha")
        submit(self.tmp, "beta")
        proc = cli(self.tmp, "queue", "status", "--json", workspace="alpha")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        payload = json.loads(proc.stdout)
        self.assertTrue(payload["recent"])
        for row in payload["recent"]:
            self.assertEqual(row.get("workspace"), "alpha")

    def test_legacy_unowned_job_stays_readable(self):
        jid = submit(self.tmp, "alpha")
        path = os.path.join(self.tmp, "state", "queue", "jobs", jid + ".json")
        with open(path, encoding="utf-8") as fh:
            record = json.load(fh)
        record.pop("workspace", None)
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(record, fh)
        proc = cli(self.tmp, "queue", "get", "--id", jid, workspace="beta")
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_wait_and_updates_respect_the_boundary(self):
        jid = submit(self.tmp, "alpha")
        proc = cli(self.tmp, "queue", "wait", "--id", jid, "--timeout", "1",
                   workspace="beta")
        self.assertEqual(proc.returncode, 3, proc.stderr)
        proc = cli(self.tmp, "queue", "updates", "--id", jid, "--wait", "0",
                   workspace="beta")
        self.assertEqual(proc.returncode, 3, proc.stderr)

    def test_list_keeps_active_jobs_before_terminal_noise(self):
        active = submit(self.tmp, "alpha")
        done = submit(self.tmp, "alpha")
        for jid, status, created in (
                (active, "running", "2026-01-01T00:00:00-08:00"),
                (done, "succeeded", "2026-12-01T00:00:00-08:00")):
            path = os.path.join(self.tmp, "state", "queue", "jobs", jid + ".json")
            with open(path, encoding="utf-8") as fh:
                record = json.load(fh)
            record.update(status=status, created=created,
                          updated=record.get("updated"))
            if status == "succeeded":
                record["result"] = {"reply": "large result"}
            with open(path, "w", encoding="utf-8") as fh:
                json.dump(record, fh)
        p = cli(self.tmp, "queue", "list", "--limit", "1", "--json",
                workspace="alpha")
        self.assertEqual(p.returncode, 0, p.stderr)
        rows = json.loads(p.stdout)["jobs"]
        self.assertEqual([j["id"] for j in rows], [active])
        status = cli(self.tmp, "queue", "status", "--json", workspace="alpha")
        recent = json.loads(status.stdout)["recent"]
        self.assertTrue(recent)
        self.assertTrue(all("result" not in row and "dispatch_task" not in row
                            for row in recent))

    def test_counts_match_the_visible_workspace_rows(self):
        alpha = submit(self.tmp, "alpha")
        for _ in range(3):
            submit(self.tmp, "beta")
        p = cli(self.tmp, "queue", "list", "--json", workspace="alpha")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual([j["id"] for j in payload["jobs"]], [alpha])
        self.assertEqual(payload["counts"]["total"], 1)
        self.assertEqual(payload["counts"]["queued"], 1)
        self.assertEqual(payload["counts"]["succeeded"], 0)
        s = cli(self.tmp, "queue", "status", "--json", workspace="alpha")
        self.assertEqual(json.loads(s.stdout)["counts"]["total"], 1)
        # An operator still sees the whole queue.
        op = cli(self.tmp, "queue", "list", "--force", "--json", workspace="alpha")
        self.assertEqual(json.loads(op.stdout)["counts"]["total"], 4)


if __name__ == "__main__":
    unittest.main()
