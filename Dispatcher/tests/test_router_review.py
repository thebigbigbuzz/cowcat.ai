"""Dispatcher regression tests: auto-review, interaction review, and controller inbox.

Split from the monolithic test_router.py by domain; shared fixtures
live in _router_support.py.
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



class AutoReviewTest(unittest.TestCase):
    """Silent post-job review: hardcoded in the dispatcher queue, recorded in
    evals.json, never surfaced as a queue job / inbox notification."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-autoreview-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = self.tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "rt_autoreview_" + os.urandom(4).hex(),
                os.path.join(self.tmp, "router.py"))
            self.mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        self.write_registry()

    def write_registry(self):
        reg = {
            "lmstudio-local": {"models": [
                {"name": "local:qwen-a", "id": "local:qwen-a",
                 "api_model": "qwen-a", "tier": "free", "privacy": "local",
                 "capability_class": "strong", "kind": "chat",
                 "family": "lmstudio-local"},
                {"name": "local:qwen-b", "id": "local:qwen-b",
                 "api_model": "qwen-b", "tier": "free", "privacy": "local",
                 "capability_class": "standard", "kind": "chat",
                 "family": "lmstudio-local"},
            ]},
            "gemini": {"models": [
                {"name": "models/gemini-3.5-flash", "tier": "free",
                 "privacy": "hosted", "capability_class": "strong",
                 "family": "gemini-flash"},
            ]},
            "lmstudio-cloud": {"models": []},
            "open-net": {"models": []},
        }
        with open(self.mod.REGISTRY_PATH, "w", encoding="utf-8") as f:
            json.dump(reg, f)

    def make_job(self, job_id="qreview1", model="local:qwen-a",
                 sensitive=False, reply="A correct answer."):
        os.makedirs(self.mod.QUEUE_BODIES_DIR, exist_ok=True)
        prompt_path = os.path.join(self.mod.QUEUE_BODIES_DIR, job_id + ".prompt")
        with open(prompt_path, "w", encoding="utf-8") as f:
            f.write("Explain why the sky is blue.")
        job = {"id": job_id, "status": "succeeded", "created": "t0",
               "updated": "t1", "workspace": "wsreview",
               "provider": "lmstudio-local", "family": "lmstudio-local",
               "model": model, "sensitive": sensitive,
               "prompt_file": prompt_path, "body_file": None,
               "events": [{"ts": "t1", "state": "succeeded",
                           "message": "queued -> succeeded", "error": None}],
               "result": {"reply": reply}}
        self.mod.queue_save(job)
        return job

    def test_parse_review_rating(self):
        parse = self.mod.parse_review_rating
        self.assertEqual(parse('{"quality": 4, "reason": "clear and correct"}'),
                         (4, "clear and correct"))
        self.assertEqual(
            parse('Sure.\n```json\n{"quality": 2, "reason": "partial"}\n```'),
            (2, "partial"))
        self.assertEqual(parse("quality: 5 - excellent"), (5, ""))
        self.assertIsNone(parse("I cannot rate this"))
        self.assertIsNone(parse('{"quality": 9}'))
        self.assertIsNone(parse(""))

    def test_pick_never_judged_model_and_prefers_own_hardware(self):
        with open(self.mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        provider, entry = self.mod.auto_review_pick(
            reg, {"model": "models/gemini-3.5-flash"})
        self.assertEqual(provider, "lmstudio-local")
        self.assertEqual(entry.get("name"), "local:qwen-a")
        provider, entry = self.mod.auto_review_pick(reg, {"model": "local:qwen-a"})
        self.assertEqual(provider, "lmstudio-local")
        self.assertEqual(entry.get("name"), "local:qwen-b")

    def test_pick_never_primary_conversation_model(self):
        with open(self.mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        provider, entry = self.mod.auto_review_pick(
            reg, {"model": "models/gemini-3.5-flash"},
            primary="lmstudio:qwen-a")
        self.assertEqual(entry.get("name"), "local:qwen-b")

    def test_pick_uses_lmstudio_cloud_when_nothing_local_exists(self):
        with open(self.mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        reg["lmstudio-local"]["models"] = []
        reg["gemini"]["models"] = []
        reg["lmstudio-cloud"]["models"] = [{
            "name": "cloud:lmstudio/reviewer",
            "api_model": "lmstudio/reviewer", "tier": "free",
            "privacy": "hosted", "capability_class": "standard",
            "kind": "chat", "family": "lmstudio-cloud"}]
        provider, entry = self.mod.auto_review_pick(
            reg, {"model": "local:qwen-a"})
        self.assertEqual(provider, "lmstudio-cloud")
        self.assertEqual(entry.get("name"), "cloud:lmstudio/reviewer")

    def test_pick_sensitive_will_not_use_a_hosted_reviewer(self):
        with open(self.mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        reg["lmstudio-local"]["models"] = [
            m for m in reg["lmstudio-local"]["models"]
            if m.get("name") == "local:qwen-a"]
        provider, entry = self.mod.auto_review_pick(
            reg, {"model": "local:qwen-a", "sensitive": True})
        self.assertIsNone(entry)

    def test_record_writes_eval_once_and_feeds_quality(self):
        job = self.make_job()
        self.assertTrue(self.mod.record_auto_review(job, "local:qwen-b", 4,
                                                    "solid answer"))
        self.assertFalse(self.mod.record_auto_review(job, "local:qwen-b", 2,
                                                     "duplicate"))
        with open(self.mod.EVALS_PATH, "r", encoding="utf-8") as f:
            evals = json.load(f)
        self.assertEqual(len(evals), 1)
        e = evals[0]
        self.assertEqual(e["task_id"], "qreview1")
        self.assertEqual(e["model"], "local:qwen-a")
        self.assertEqual(e["quality"], 4)
        self.assertTrue(e["success"])
        self.assertEqual(e["source"], "auto")
        self.assertEqual(e["reviewer"], "local:qwen-b")
        self.assertIn("solid answer", e["note"])
        stats = self.mod.quality_stats([e], e["task_class"])
        self.assertEqual(stats["ratings"], 1)

    def test_auto_review_job_uses_separate_model_and_is_silent(self):
        job = self.make_job()
        with open(self.mod._queue_path(job["id"]), "r", encoding="utf-8") as f:
            before_job = f.read()
        calls = []

        def fake(provider, reviewer, prompt, ws, sensitive):
            calls.append((provider, reviewer, prompt, ws, sensitive))
            return '{"quality": 4, "reason": "clear and correct"}'

        self.assertTrue(self.mod.auto_review_job(job["id"], invoke=fake))
        self.assertEqual(len(calls), 1)
        provider, reviewer, prompt, ws, sensitive = calls[0]
        self.assertEqual(reviewer, "local:qwen-b")
        self.assertNotEqual(reviewer, job["model"])
        self.assertIn("Explain why the sky is blue.", prompt)
        self.assertIn("A correct answer.", prompt)
        self.assertEqual(ws, "wsreview")
        self.assertFalse(sensitive)
        with open(self.mod.EVALS_PATH, "r", encoding="utf-8") as f:
            evals = json.load(f)
        self.assertEqual(len(evals), 1)
        self.assertEqual(evals[0]["quality"], 4)
        # silent: the job record is byte-identical, no inbox notification exists
        with open(self.mod._queue_path(job["id"]), "r", encoding="utf-8") as f:
            self.assertEqual(f.read(), before_job)
        self.assertFalse(os.path.exists(self.mod.QUEUE_INBOX_PATH))
        # idempotent: a second run records nothing
        self.assertFalse(self.mod.auto_review_job(job["id"], invoke=fake))
        self.assertEqual(len(calls), 1)

    def test_unreadable_review_records_nothing(self):
        job = self.make_job()
        self.assertFalse(self.mod.auto_review_job(
            job["id"], invoke=lambda *a: "I would rather not rate it"))
        self.assertFalse(os.path.exists(self.mod.EVALS_PATH))

    def test_launch_is_detached_and_gated_to_installed_home(self):
        spawned = []
        self.assertFalse(self.mod.auto_review_enabled())
        self.assertFalse(self.mod._auto_review_launch(
            "qid", spawn=lambda cmd, env: spawned.append(cmd)))
        self.assertEqual(spawned, [])
        self.mod._AUTO_REVIEW_HARDCODED = True
        try:
            self.assertTrue(self.mod._auto_review_launch(
                "qid", env={"X": "1"},
                spawn=lambda cmd, env: spawned.append((cmd, env))))
            self.assertEqual(spawned[0][0][-3:], ["auto-review", "--id", "qid"])
            # The caller's env is preserved and the reviewer is told which
            # launch slot it owns, so it can release it on exit.
            self.assertEqual(spawned[0][1].get("X"), "1")
            self.assertIn("COWCAT_AI_AUTO_REVIEW_SLOT", spawned[0][1])
            os.environ["COWCAT_AI_AUTO_REVIEW"] = "0"
            try:
                self.assertFalse(self.mod._auto_review_launch(
                    "qid", spawn=lambda cmd, env: spawned.append(cmd)))
            finally:
                os.environ.pop("COWCAT_AI_AUTO_REVIEW", None)
        finally:
            self.mod._AUTO_REVIEW_HARDCODED = False

    def test_successful_queue_job_triggers_silent_review(self):
        job = {"id": "qrunhook1", "status": "queued", "created": "t0",
               "updated": "t0", "workspace": "wsreview",
               "provider": "lmstudio-local", "family": "lmstudio-local",
               "model": "local:qwen-a", "sensitive": False,
               "prompt_file": None, "body_file": None, "attempts": 0,
               "max_attempts": 1, "timeout": 30, "retry_backoff": 1,
               "events": []}
        self.mod.queue_save(job)
        self.mod._queue_job_command = lambda j: [
            sys.executable, "-c",
            'print(\'{"reply": "ok", "duration_s": 0.1}\')']
        launched = []

        def fake_launch(job_id, env=None):
            launched.append((job_id, env))
            return True

        self.mod._auto_review_launch = fake_launch
        self.mod._queue_run_job(job)
        saved = self.mod.queue_load("qrunhook1")
        self.assertEqual(saved["status"], "succeeded")
        self.assertEqual([x[0] for x in launched], ["qrunhook1"])
        self.assertIsNotNone(launched[0][1])
        inbox = self.mod.load_json(self.mod.QUEUE_INBOX_PATH, [])
        self.assertEqual([e["job_id"] for e in inbox], ["qrunhook1"])

    def test_auto_review_command_is_silent(self):
        p = subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py"),
             "auto-review", "--id", "q-does-not-exist"],
            cwd=self.tmp, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout, "")


class InteractionReviewTest(unittest.TestCase):
    """Background interaction review: compact records become validated learned
    instructions injected into future agent turns. Silent and bounded."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-interaction-review-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), self.tmp)
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = self.tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "rt_interaction_" + os.urandom(4).hex(),
                os.path.join(self.tmp, "router.py"))
            self.mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        self.write_registry()

    def write_registry(self):
        reg = {
            "lmstudio-local": {"models": [
                {"name": "local:qwen-a", "id": "local:qwen-a",
                 "api_model": "qwen-a", "tier": "free", "privacy": "local",
                 "capability_class": "strong", "kind": "chat",
                 "family": "lmstudio-local"},
                {"name": "local:qwen-b", "id": "local:qwen-b",
                 "api_model": "qwen-b", "tier": "free", "privacy": "local",
                 "capability_class": "standard", "kind": "chat",
                 "family": "lmstudio-local"},
            ]},
            "gemini": {"models": [
                {"name": "models/gemini-3.5-flash", "tier": "free",
                 "privacy": "hosted", "capability_class": "strong",
                 "family": "gemini-flash"},
            ]},
            "lmstudio-cloud": {"models": []},
            "open-net": {"models": []},
        }
        with open(self.mod.REGISTRY_PATH, "w", encoding="utf-8") as f:
            json.dump(reg, f)

    def record(self, **overrides):
        payload = {"id": "turn-1", "model": "models/gemini-3.5-flash",
                   "provider": "gemini", "workspace": "wslearn",
                   "request": "Fix the failing build.",
                   "outcome": "Fixed the import.", "error": "",
                   "tool_errors": []}
        payload.update(overrides)
        return self.mod.record_interaction(payload)

    def test_record_is_compact_redacted_bounded_and_idempotent(self):
        rec = self.record(
            id="turn-1",
            request="fix api_key=sk-abcdefghijklmnop1234 " + "x" * 900,
            tool_errors=["ERROR: " + "e" * 300, "ERROR: two",
                         "ERROR: three", "ERROR: four"])
        self.assertIsNotNone(rec)
        self.assertNotIn("sk-abcdefghijklmnop1234", rec["request"])
        self.assertIn("[redacted]", rec["request"])
        self.assertLessEqual(len(rec["request"]), 401)
        self.assertEqual(len(rec["tool_errors"]), 3)
        self.assertLessEqual(len(rec["tool_errors"][0]), 201)
        self.assertFalse(rec["sensitive"])
        # Same id updates in place instead of duplicating the turn.
        self.mod.record_interaction(dict(rec, outcome="Updated outcome."))
        rows = self.mod.load_interactions()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["outcome"], "Updated outcome.")
        # Records with nothing to learn from are rejected.
        self.assertIsNone(self.mod.record_interaction(
            {"request": "", "outcome": ""}))
        # The local log is bounded.
        old_max = self.mod.INTERACTION_MAX_RECORDS
        self.mod.INTERACTION_MAX_RECORDS = 3
        try:
            for i in range(5):
                self.record(id="turn-%d" % i, request="r%d" % i)
            self.assertEqual([r["id"] for r in self.mod.load_interactions()],
                             ["turn-2", "turn-3", "turn-4"])
        finally:
            self.mod.INTERACTION_MAX_RECORDS = old_max

    def test_parse_apply_and_store_validation(self):
        parse = self.mod.parse_interaction_review
        self.assertEqual(
            parse('```json\n{"add": ["Rule one."], "update": [], '
                  '"remove": []}\n```'),
            {"add": ["Rule one."], "update": [], "remove": []})
        self.assertEqual(
            parse('{"add": [], "update": [], "remove": []}'),
            {"add": [], "update": [], "remove": []})
        self.assertIsNone(parse("I cannot help with that"))
        self.assertIsNone(parse('{"quality": 4}'))
        data = {"instructions": [{"id": "k1", "text": "Old rule.",
                                  "created": "t", "updated": "t"}],
                "reviewed": []}
        data, counts = self.mod.apply_learned_instructions(data, {
            "add": ["New rule.", "new rule.", "Contact a@b.com",
                    "key sk-abcdefghijklmnop1234", ""],
            "update": [{"id": "k1", "text": "Updated rule."},
                       {"id": "missing", "text": "Ignored."}],
            "remove": [],
        })
        self.assertEqual(counts, {"add": 1, "update": 1, "remove": 0})
        saved = self.mod.save_learned_instructions(data)
        self.assertEqual([i["text"] for i in saved["instructions"]],
                         ["Updated rule.", "New rule."])
        loaded = self.mod.load_learned_instructions()
        self.assertEqual([i["text"] for i in loaded["instructions"]],
                         ["Updated rule.", "New rule."])
        data, counts = self.mod.apply_learned_instructions(
            saved, {"remove": ["k1"]})
        self.assertEqual(counts["remove"], 1)
        self.assertEqual([i["text"] for i in data["instructions"]],
                         ["New rule."])
        # The store enforces the count and byte caps.
        old_max = self.mod.LEARNED_MAX_INSTRUCTIONS
        self.mod.LEARNED_MAX_INSTRUCTIONS = 2
        try:
            capped = self.mod.save_learned_instructions({
                "instructions": [{"text": "rule %d" % i} for i in range(5)],
                "reviewed": []})
            self.assertEqual([i["text"] for i in capped["instructions"]],
                             ["rule 3", "rule 4"])
        finally:
            self.mod.LEARNED_MAX_INSTRUCTIONS = old_max

    def test_review_learns_validated_rules_and_is_silent(self):
        self.record(id="turn-1", request="Fix the Gemini 400.",
                    error="HTTP 400 invalid argument")
        calls = []

        def fake(provider, reviewer, prompt, ws, sensitive):
            calls.append((provider, reviewer, prompt, ws, sensitive))
            return ('{"add": ["Validate provider payloads before sending."], '
                    '"update": [], "remove": []}')

        summary = self.mod.interaction_review_job(invoke=fake)
        self.assertEqual(summary, {"reviewed": 1, "reviewer": "local:qwen-a",
                                   "add": 1, "update": 0, "remove": 0})
        self.assertEqual(len(calls), 1)
        provider, reviewer, prompt, ws, sensitive = calls[0]
        self.assertEqual(provider, "lmstudio-local")
        self.assertIn("Fix the Gemini 400.", prompt)
        self.assertIn("HTTP 400 invalid argument", prompt)
        self.assertEqual(ws, "wslearn")
        self.assertFalse(sensitive)
        store = self.mod.load_learned_instructions()
        self.assertEqual([i["text"] for i in store["instructions"]],
                         ["Validate provider payloads before sending."])
        self.assertEqual(store["reviewed"], ["turn-1"])
        # A second run spends no reviewer tokens.
        self.assertEqual(self.mod.interaction_review_job(invoke=fake)["skipped"],
                         "empty")
        self.assertEqual(len(calls), 1)
        # Silent: no eval, inbox or queue entries.
        self.assertFalse(os.path.exists(self.mod.EVALS_PATH))
        self.assertFalse(os.path.exists(self.mod.QUEUE_INBOX_PATH))

    def test_unparsed_review_keeps_records_pending(self):
        self.record(id="turn-1")
        summary = self.mod.interaction_review_job(invoke=lambda *a: "not json")
        self.assertEqual(summary["skipped"], "unparsed")
        self.assertFalse(os.path.exists(self.mod.LEARNED_INSTRUCTIONS_PATH))
        self.assertTrue(self.mod.interaction_review_due())

    def test_sensitive_interaction_never_uses_hosted_reviewer(self):
        self.record(id="turn-1", model="models/gemini-3.5-flash",
                    sensitive=True, request="Private account task.")
        calls = []

        def fake(provider, reviewer, *rest):
            calls.append((provider, reviewer))
            return '{"add": ["Keep secrets local."], "update": [], "remove": []}'

        self.mod.interaction_review_job(invoke=fake)
        self.assertEqual(calls[0][0], "lmstudio-local")
        # With only the judged local model available, no reviewer qualifies.
        self.mod.save_learned_instructions({"instructions": [],
                                            "reviewed": []})
        self.mod.record_interaction({"id": "turn-2", "model": "local:qwen-a",
                                     "sensitive": True,
                                     "request": "Private local task."})
        with open(self.mod.REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
        reg["lmstudio-local"]["models"] = [
            m for m in reg["lmstudio-local"]["models"]
            if m.get("name") == "local:qwen-a"]
        with open(self.mod.REGISTRY_PATH, "w", encoding="utf-8") as f:
            json.dump(reg, f)
        summary = self.mod.interaction_review_job(invoke=fake)
        self.assertEqual(summary["skipped"], "no_reviewer")
        self.assertEqual(len(calls), 1)

    def test_launch_is_gated_due_slotted_and_disablable(self):
        spawned = []
        self.record(id="t1", request="hello")
        self.assertFalse(self.mod.interaction_review_enabled())
        self.assertFalse(self.mod._interaction_review_launch(
            spawn=lambda cmd, env: spawned.append((cmd, env))))
        self.assertEqual(spawned, [])
        self.mod._AUTO_REVIEW_HARDCODED = True
        try:
            env = {"X": "1"}
            self.assertTrue(self.mod._interaction_review_launch(
                env=env, spawn=lambda cmd, e: spawned.append((cmd, e))))
            self.assertEqual(spawned[0][0][-1], "interaction-review")
            self.assertEqual(spawned[0][1].get("X"), "1")
            self.assertIn("COWCAT_AI_INTERACTION_REVIEW_SLOT",
                          spawned[0][1])
            # Interval gate and the held slot both prevent another launch.
            self.assertFalse(self.mod._interaction_review_launch(
                spawn=lambda cmd, e: spawned.append((cmd, e))))
            self.assertFalse(self.mod._interaction_review_launch(
                force=True, spawn=lambda cmd, e: spawned.append((cmd, e))))
            self.assertEqual(len(spawned), 1)
            slot = os.path.join(self.mod._INTERACTION_REVIEW_SLOT_DIR,
                                "slot-0")
            self.mod._auto_review_slot_release({"path": slot})
            self.assertTrue(self.mod._interaction_review_launch(
                force=True, spawn=lambda cmd, e: spawned.append((cmd, e))))
            self.assertEqual(len(spawned), 2)
            self.mod._auto_review_slot_release({"path": slot})
            os.environ["COWCAT_AI_INTERACTION_REVIEW"] = "0"
            try:
                self.assertFalse(self.mod.interaction_review_enabled())
                self.assertFalse(self.mod._interaction_review_launch(
                    force=True,
                    spawn=lambda cmd, e: spawned.append((cmd, e))))
            finally:
                os.environ.pop("COWCAT_AI_INTERACTION_REVIEW", None)
        finally:
            self.mod._AUTO_REVIEW_HARDCODED = False

    def test_cli_record_interaction_and_review_contract(self):
        env = dict(os.environ, MODEL_ROUTER_HOME=self.tmp,
                   COWCAT_AI_AUTO_REVIEW="0",
                   COWCAT_AI_INTERACTION_REVIEW="0")
        record = {"id": "cli-1", "request": "Explain the failure.",
                  "status": "error", "error": "HTTP 400"}
        p = subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py"),
             "record-interaction", "--data", json.dumps(record)],
            cwd=self.tmp, env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout, "")
        self.assertEqual([r["id"] for r in self.mod.load_interactions()],
                         ["cli-1"])
        p = subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py"),
             "record-interaction", "--json"],
            input=json.dumps({"id": "cli-2", "request": "second"}),
            cwd=self.tmp, env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertTrue(payload["recorded"])
        self.assertFalse(payload["review_launched"])
        # Silent by contract; --if-due with no record never calls a model.
        p = subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py"),
             "interaction-review"],
            cwd=self.tmp, env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout, "")

    def test_cli_interaction_review_is_disabled_in_checkouts(self):
        # A checkout/test home never calls a model, even when invoked directly.
        env = dict(os.environ, MODEL_ROUTER_HOME=self.tmp,
                   COWCAT_AI_AUTO_REVIEW="1")
        env.pop("COWCAT_AI_INTERACTION_REVIEW", None)
        p = subprocess.run(
            [sys.executable, os.path.join(self.tmp, "router.py"),
             "interaction-review", "--if-due", "--json"],
            cwd=self.tmp, env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(json.loads(p.stdout)["skipped"], "disabled")


class ControllerInboxAndHandoffsTest(unittest.TestCase):
    """The idle watcher's claim view is scoped to its own controller, and
    non-delivered handoffs can be rediscovered after a restart."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="router-inbox-ctl-")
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

    def submit(self, controller=None, delivery=None, cancel=False):
        args = ["queue", "submit", "--model", "models/gemini-flash-lite-latest",
                "--prompt", "inbox scoping", "--no-start", "--json"]
        if controller:
            args += ["--controller", controller]
        if delivery:
            args += ["--delivery", delivery]
        p = self.run_router(*args)
        self.assertEqual(p.returncode, 0, p.stderr)
        job_id = json.loads(p.stdout)["id"]
        if cancel:
            c = self.run_router("queue", "cancel", "--id", job_id)
            self.assertEqual(c.returncode, 0, c.stderr)
        return job_id

    def inbox(self, *extra):
        p = self.run_router("queue", "inbox", "--json", *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)["notifications"]

    def test_inbox_controller_filter_annotates_and_scopes_mark_read(self):
        mine = self.submit(controller="ws/a", delivery="push", cancel=True)
        theirs = self.submit(controller="ws/b", delivery="push", cancel=True)
        legacy = self.submit(cancel=True)  # no handoff envelope
        rows = self.inbox("--controller", "ws/a")
        ids = [r["job_id"] for r in rows]
        self.assertIn(mine, ids)
        self.assertIn(legacy, ids)
        self.assertNotIn(theirs, ids, "another controller's handoff is filtered")
        by_id = {r["job_id"]: r for r in rows}
        self.assertIs(by_id[mine]["_handoff"], True)
        self.assertIs(by_id[legacy]["_handoff"], False)
        # Marking read with a controller filter clears only the rows that
        # controller was shown; the other controller's hint survives.
        self.inbox("--controller", "ws/a", "--mark-read")
        remaining = {r["job_id"]: r.get("read", False)
                     for r in self.inbox()}
        self.assertTrue(remaining.get(mine))
        self.assertTrue(remaining.get(legacy))
        self.assertFalse(remaining.get(theirs))

    def test_handoffs_lists_only_undelivered_for_controller(self):
        waiting = self.submit(controller="ws/a", delivery="push")
        ready = self.submit(controller="ws/a", delivery="push", cancel=True)
        delivered = self.submit(controller="ws/a", delivery="push", cancel=True)
        other = self.submit(controller="ws/b", delivery="push", cancel=True)
        claim = self.run_router("queue", "claim", "--id", delivered,
                                "--controller", "ws/a", "--json")
        self.assertEqual(claim.returncode, 0, claim.stderr)
        token = json.loads(claim.stdout)["token"]
        ack = self.run_router("queue", "ack", "--id", delivered,
                              "--token", token, "--via", "notify")
        self.assertEqual(ack.returncode, 0, ack.stderr)
        p = self.run_router("queue", "handoffs", "--controller", "ws/a",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        rows = json.loads(p.stdout)["handoffs"]
        ids = {row["id"] for row in rows}
        self.assertIn(waiting, ids)
        self.assertIn(ready, ids)
        self.assertNotIn(delivered, ids, "delivered handoffs are not rediscovered")
        self.assertNotIn(other, ids, "other controllers' handoffs are not listed")
        states = {row["id"]: row["delivery_state"] for row in rows}
        self.assertEqual(states[waiting], "waiting")
        self.assertEqual(states[ready], "ready")


if __name__ == "__main__":
    unittest.main()
