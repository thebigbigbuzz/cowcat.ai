"""Dispatcher regression tests: harness-driven CLI, privacy, and sensitive policy.

Split from the monolithic test_router.py by domain; shared fixtures
live in _router_support.py.
"""

import importlib.util
import io
import json
import os
import shutil
import sys
import tempfile
import types
import unittest
from datetime import datetime, timedelta, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

from _router_support import (  # noqa: F401
    StubServer,
    load_router_module,
    _Harness,
)



class QueueMobileFlagTest(_Harness):
    def test_mobile_queue_submit_records_marker_without_capping_job(self):
        p = self.run_router("queue", "submit",
                            "--model", "models/gemini-flash-latest",
                            "--prompt", "hi", "--mobile",
                            "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        g = self.run_router("queue", "get", "--id", jid, "--json")
        self.assertEqual(g.returncode, 0, g.stderr)
        job = json.loads(g.stdout)
        self.assertTrue(job["mobile"])
        self.assertIsNone(job["max_output_tokens"],
                          "the hosted cap must be resolved at job execution")

    def test_mobile_env_marks_queue_job(self):
        p = self.run_router("queue", "submit",
                            "--model", "models/gemini-flash-latest",
                            "--prompt", "hi", "--no-start", "--json",
                            env={"COWCAT_AI_MOBILE_MODE": "1"})
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        job = json.loads(self.run_router(
            "queue", "get", "--id", jid, "--json").stdout)
        self.assertTrue(job["mobile"])


class LanTimeoutDefaultTest(_Harness):
    """LAN/local models get a much longer default timeout than hosted ones.
    An explicit --timeout always wins."""
    LOCAL = "local:lmstudio-community/Qwen3-14B-MLX-4bit"
    HOSTED = "models/gemini-flash-latest"

    def _submit(self, model, *extra, env=None):
        p = self.run_router("queue", "submit", "--model", model,
                            "--prompt", "hi", "--no-start", "--json",
                            *extra, env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_lan_model_default_is_long(self):
        job = self._submit(self.LOCAL)
        self.assertEqual(job["timeout"], 3600)
        self.assertFalse(job["timeout_explicit"])

    def test_hosted_model_default_stays_600(self):
        job = self._submit(self.HOSTED)
        self.assertEqual(job["timeout"], 600)
        self.assertFalse(job["timeout_explicit"])

    def test_explicit_timeout_wins_for_lan(self):
        job = self._submit(self.LOCAL, "--timeout", "42")
        self.assertEqual(job["timeout"], 42)
        self.assertTrue(job["timeout_explicit"])

    def test_interact_lan_job_inherits_long_default(self):
        p = self.run_router("interact", "--task", "t", "--model", self.LOCAL,
                            "--prompt", "hi", "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["job_id"]
        g = self.run_router("queue", "get", "--id", jid, "--json")
        self.assertEqual(g.returncode, 0, g.stderr)
        self.assertEqual(json.loads(g.stdout)["timeout"], 3600)

    def test_claim_recomputes_default_timeout_from_current_env(self):
        job = self._submit(self.LOCAL)
        mod = load_router_module(self.tmp, "router_claim_lan_%d" % id(self))
        old = os.environ.get("COWCAT_AI_LAN_TIMEOUT")
        os.environ["COWCAT_AI_LAN_TIMEOUT"] = "86400"
        try:
            claimed = mod._queue_claim()
            self.assertIsNotNone(claimed)
            self.assertEqual(claimed["id"], job["id"])
            self.assertEqual(claimed["timeout"], 86400)
        finally:
            if old is None:
                os.environ.pop("COWCAT_AI_LAN_TIMEOUT", None)
            else:
                os.environ["COWCAT_AI_LAN_TIMEOUT"] = old
        explicit = self._submit(self.HOSTED, "--timeout", "42")
        os.environ["COWCAT_AI_LAN_TIMEOUT"] = "86400"
        try:
            second = mod._queue_claim()
            self.assertIsNotNone(second)
            self.assertEqual(second["id"], explicit["id"])
            self.assertEqual(second["timeout"], 42)
        finally:
            if old is None:
                os.environ.pop("COWCAT_AI_LAN_TIMEOUT", None)
            else:
                os.environ["COWCAT_AI_LAN_TIMEOUT"] = old

    def test_env_raises_lan_default_without_touching_hosted(self):
        env = {"COWCAT_AI_LAN_TIMEOUT": "86400"}
        self.assertEqual(self._submit(self.LOCAL, env=env)["timeout"], 86400)
        self.assertEqual(self._submit(self.HOSTED, env=env)["timeout"], 600)

    def test_env_value_is_clamped_to_supported_range(self):
        high = self._submit(self.LOCAL,
                            env={"COWCAT_AI_LAN_TIMEOUT": "99999999"})
        self.assertEqual(high["timeout"], 604800)
        low = self._submit(self.LOCAL, env={"COWCAT_AI_LAN_TIMEOUT": "5"})
        self.assertEqual(low["timeout"], 60)

    def test_explicit_timeout_is_clamped_to_max(self):
        job = self._submit(self.LOCAL, "--timeout", "9999999")
        self.assertEqual(job["timeout"], 604800)
        self.assertTrue(job["timeout_explicit"])

    def test_autoswitch_to_lan_recomputes_default_timeout(self):
        """A hosted job that autoswitches onto a LAN model must get the LAN
        default, not stay capped at the hosted 600 s. An explicit timeout is
        never overwritten."""
        with StubServer(mode="openai_fail_once") as server:
            self.set_api_base(server.port)
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port,
                   "COWCAT_AI_LAN_TIMEOUT": "86400"}
            p = self.run_router(
                "queue", "submit", "--model", self.HOSTED,
                "--prompt", "autoswitch timeout",
                "--dispatch-task", "autoswitch timeout",
                "--fallback-models", self.LOCAL,
                "--no-start", "--retry-backoff", "30",
                "--max-attempts", "2", "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            job_id = json.loads(p.stdout)["id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2", timeout=240,
                                  env=env)
            self.assertEqual(run.returncode, 0, run.stderr)
            payload = json.loads(self.run_router(
                "queue", "get", "--id", job_id, "--json").stdout)
            self.assertEqual(payload["status"], "succeeded",
                             payload.get("error"))
            self.assertEqual(payload["model"], self.LOCAL)
            self.assertEqual(payload["timeout"], 86400)
            self.assertFalse(payload.get("timeout_explicit"))

    def test_autoswitch_preserves_explicit_timeout(self):
        with StubServer(mode="openai_fail_once") as server:
            self.set_api_base(server.port)
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port,
                   "COWCAT_AI_LAN_TIMEOUT": "86400"}
            p = self.run_router(
                "queue", "submit", "--model", self.HOSTED,
                "--prompt", "autoswitch explicit",
                "--dispatch-task", "autoswitch explicit",
                "--fallback-models", self.LOCAL,
                "--no-start", "--retry-backoff", "30",
                "--max-attempts", "2", "--timeout", "42",
                "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            job_id = json.loads(p.stdout)["id"]
            run = self.run_router("queue", "run", "--workers", "1",
                                  "--idle-timeout", "0.2", timeout=240,
                                  env=env)
            self.assertEqual(run.returncode, 0, run.stderr)
            payload = json.loads(self.run_router(
                "queue", "get", "--id", job_id, "--json").stdout)
            self.assertEqual(payload["status"], "succeeded",
                             payload.get("error"))
            self.assertEqual(payload["model"], self.LOCAL)
            self.assertEqual(payload["timeout"], 42)
            self.assertTrue(payload.get("timeout_explicit"))


class LocalLivePolicyTest(_Harness):
    """A verified-empty local inventory means LM Studio has no chat model.
    Dispatch and call must say so instead of routing a guaranteed 400."""
    LOCAL = "local:lmstudio-community/Qwen3-14B-MLX-4bit"

    def _inventory(self, entries, verified=True):
        state = os.path.join(self.tmp, "state")
        os.makedirs(state, exist_ok=True)
        inv = {"generated": datetime.now().astimezone().isoformat(),
               "entries": entries}
        if verified:
            inv["verified"] = True
        with open(os.path.join(state, "local_inventory.json"), "w") as f:
            json.dump(inv, f)

    def test_verified_empty_inventory_blocks_local_call(self):
        self._inventory([])
        p = self.run_router("openai-call", "--model", self.LOCAL,
                            "--prompt", "hi", "--json")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("no local chat model", p.stdout + p.stderr)

    def test_dispatch_rejects_local_models_as_not_loaded(self):
        self._inventory([])
        p = self.run_router("dispatch", "--task",
                            "write a small python function", "--privacy",
                            "this-device", "--json")
        payload = json.loads(p.stdout or p.stderr)
        rejected = payload.get("rejected") or {}
        self.assertEqual(rejected.get(self.LOCAL),
                         "no local chat model loaded")

    def test_verified_empty_inventory_is_empty_live_set(self):
        self._inventory([])
        mod = load_router_module(
            self.tmp, "router_live_verified_%d" % id(self))
        self.assertEqual(mod._live_local_models(), set())

    def test_unverified_empty_inventory_keeps_fail_open(self):
        """Hand-written fixtures without `verified` keep the old fail-open."""
        self._inventory([], verified=False)
        mod = load_router_module(
            self.tmp, "router_live_unverified_%d" % id(self))
        self.assertIsNone(mod._live_local_models())


class StaleErrorDisplayTest(_Harness):
    """A running/queued job has no current error: the previous attempt's
    failure is kept as last_error, and human output never prints it as if it
    were happening now."""
    MODEL = "models/gemini-flash-lite-latest"

    def _write_job(self, job):
        jobs_dir = os.path.join(self.tmp, "state", "queue", "jobs")
        os.makedirs(jobs_dir, exist_ok=True)
        with open(os.path.join(jobs_dir, job["id"] + ".json"), "w") as f:
            json.dump(job, f)

    def _job(self, status, error="http_400: stale first-hop failure"):
        return {"id": "qstale1", "status": status,
                "created": "2026-12-24T10:00:00-08:00",
                "updated": "2026-12-24T10:01:00-08:00",
                "model": self.MODEL, "provider": "gemini",
                "error": error, "result": None, "events": []}

    def test_queue_get_hides_error_while_running(self):
        self._write_job(self._job("running"))
        p = self.run_router("queue", "get", "--id", "qstale1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("stale first-hop failure", p.stdout)

    def test_queue_get_shows_error_when_failed(self):
        self._write_job(self._job("failed"))
        p = self.run_router("queue", "get", "--id", "qstale1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("stale first-hop failure", p.stdout)

    def test_queue_status_hides_error_while_running(self):
        self._write_job(self._job("running"))
        p = self.run_router("queue", "status")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn("stale first-hop failure", p.stdout)

    def test_queue_status_shows_error_when_failed(self):
        self._write_job(self._job("failed"))
        p = self.run_router("queue", "status")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("stale first-hop failure", p.stdout)

    def test_claim_moves_stale_error_to_last_error(self):
        job = {"id": "qstale2", "status": "queued",
               "created": "2026-12-24T10:00:00-08:00",
               "updated": "2026-12-24T10:00:00-08:00",
               "model": self.MODEL, "provider": "gemini", "family": "gemini",
               "attempts": 1, "max_attempts": 3,
               "model_chain": [self.MODEL], "model_index": 0,
               "error": "http_400: stale first-hop failure", "events": []}
        self._write_job(job)
        spec = importlib.util.spec_from_file_location(
            "router_stale_mod", self.router)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        claimed = mod._queue_claim()
        self.assertIsNotNone(claimed)
        self.assertIsNone(claimed["error"])
        self.assertEqual(claimed["last_error"],
                         "http_400: stale first-hop failure")
        with open(os.path.join(self.tmp, "state", "queue", "jobs",
                               "qstale2.json")) as f:
            stored = json.load(f)
        self.assertIsNone(stored["error"])
        self.assertEqual(stored["last_error"],
                         "http_400: stale first-hop failure")


class CodeThinkingDefaultTest(_Harness):
    """Master dispatcher rule: code dispatches default to no thinking.
    Explicit --thinking-budget / --no-thinking always wins."""
    CODE_PROMPT = "Review this swift function for bugs and return findings"
    CHAT_PROMPT = "Summarize this paragraph in two sentences"
    LOCAL = "local:lmstudio-community/Qwen3-14B-MLX-4bit"

    def _submit(self, *args):
        p = self.run_router("queue", "submit", "--no-start", "--json", *args)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_queue_code_task_defaults_to_no_thinking(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CODE_PROMPT)
        self.assertEqual(job["task_class"], "code")
        self.assertEqual(job["thinking_budget"], 0)
        self.assertFalse(job["thinking_explicit"])

    def test_queue_chat_task_keeps_model_default(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CHAT_PROMPT)
        self.assertIsNone(job["thinking_budget"])
        self.assertFalse(job["thinking_explicit"])

    def test_explicit_thinking_budget_overrides_code_default(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CODE_PROMPT,
                           "--thinking-budget", "512")
        self.assertEqual(job["thinking_budget"], 512)
        self.assertTrue(job["thinking_explicit"])

    def test_no_thinking_flag_forces_off_for_chat(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CHAT_PROMPT, "--no-thinking")
        self.assertEqual(job["thinking_budget"], 0)
        self.assertTrue(job["thinking_explicit"])

    def test_prompt_file_code_is_classified_even_with_generic_task(self):
        path = os.path.join(self.tmp, "packet.md")
        with open(path, "w") as f:
            f.write(self.CODE_PROMPT)
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt-file", path,
                           "--dispatch-task", "chunk 1/5")
        self.assertEqual(job["task_class"], "code")
        self.assertEqual(job["thinking_budget"], 0)

    def test_prompt_file_job_records_dispatch_task_fallback(self):
        path = os.path.join(self.tmp, "packet-nodispatch.md")
        with open(path, "w") as f:
            f.write(self.CODE_PROMPT)
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt-file", path)
        self.assertTrue(job["dispatch_task"].startswith("Review this swift"))
        self.assertEqual(job["thinking_budget"], 0)

    def test_batch_code_payloads_default_to_no_thinking(self):
        payload_dir = os.path.join(self.tmp, "packets")
        os.makedirs(payload_dir, exist_ok=True)
        with open(os.path.join(payload_dir, "1.md"), "w") as f:
            f.write(self.CODE_PROMPT)
        p = self.run_router("queue", "batch", "--payload-dir", payload_dir,
                            "--model", "models/gemini-3.5-flash",
                            "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["jobs"][0]["thinking_budget"], 0)
        self.assertTrue(out["jobs"][0]["thinking_default"])

    def test_batch_explicit_budget_overrides_code_default(self):
        payload_dir = os.path.join(self.tmp, "packets2")
        os.makedirs(payload_dir, exist_ok=True)
        with open(os.path.join(payload_dir, "1.md"), "w") as f:
            f.write(self.CODE_PROMPT)
        p = self.run_router("queue", "batch", "--payload-dir", payload_dir,
                            "--model", "models/gemini-3.5-flash",
                            "--thinking-budget", "256",
                            "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["jobs"][0]["thinking_budget"], 256)
        self.assertFalse(out["jobs"][0]["thinking_default"])

    def test_worker_command_passes_the_job_thinking_budget(self):
        job = self._submit("--model", "models/gemini-3.5-flash",
                           "--prompt", self.CODE_PROMPT)
        with open(os.path.join(self.tmp, "state", "queue", "jobs",
                               job["id"] + ".json")) as f:
            stored = json.load(f)
        mod = load_router_module(self.tmp,
                                 "router_think_cmd_%d" % id(self))
        cmd = mod._queue_job_command(stored)
        self.assertIn("--thinking-budget", cmd)
        self.assertEqual(cmd[cmd.index("--thinking-budget") + 1], "0")
        self.assertIn("--timeout", cmd)
        self.assertEqual(cmd[cmd.index("--timeout") + 1], "600")
        chat = self._submit("--model", "models/gemini-3.5-flash",
                            "--prompt", self.CHAT_PROMPT)
        with open(os.path.join(self.tmp, "state", "queue", "jobs",
                               chat["id"] + ".json")) as f:
            stored_chat = json.load(f)
        self.assertNotIn("--thinking-budget",
                         mod._queue_job_command(stored_chat))

    def test_claim_backfills_thinking_default_for_legacy_jobs(self):
        jobs_dir = os.path.join(self.tmp, "state", "queue", "jobs")
        os.makedirs(jobs_dir, exist_ok=True)
        legacy = {"id": "qlegacy1", "status": "queued",
                  "created": "2026-12-24T10:00:00-08:00",
                  "updated": "2026-12-24T10:00:00-08:00",
                  "model": "models/gemini-3.5-flash", "provider": "gemini",
                  "family": "gemini", "attempts": 0, "max_attempts": 3,
                  "model_chain": ["models/gemini-3.5-flash"], "model_index": 0,
                  "dispatch_task": "Review this swift function", "events": []}
        with open(os.path.join(jobs_dir, "qlegacy1.json"), "w") as f:
            json.dump(legacy, f)
        mod = load_router_module(self.tmp, "router_legacy_think_%d" % id(self))
        claimed = mod._queue_claim()
        self.assertIsNotNone(claimed)
        self.assertEqual(claimed["task_class"], "code")
        self.assertEqual(claimed["thinking_budget"], 0)
        self.assertFalse(claimed["thinking_explicit"])

    def test_interact_reports_code_thinking_default(self):
        p = self.run_router("interact", "--task", "review swift code",
                            "--model", "models/gemini-3.5-flash",
                            "--prompt", "hi", "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["task_class"], "code")
        self.assertEqual(payload["thinking_budget"], 0)
        self.assertFalse(payload["thinking_explicit"])

    def test_dispatch_reports_thinking_recommendation(self):
        p = self.run_router("dispatch", "--task", self.CODE_PROMPT, "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["thinking_budget"], 0)
        self.assertTrue(payload["thinking_default"])
        q = self.run_router("dispatch", "--task", self.CHAT_PROMPT, "--json")
        self.assertEqual(q.returncode, 0, q.stderr)
        payload2 = json.loads(q.stdout)
        self.assertIsNone(payload2["thinking_budget"])
        self.assertFalse(payload2["thinking_default"])

    def test_openai_call_code_prompt_disables_thinking(self):
        with StubServer(mode="openai") as server:
            env = {"LMSTUDIO_BASE_URL": "http://127.0.0.1:%d/v1" % server.port,
                   "COWCAT_AI_WAKE_LOCAL_MODELS": "0"}
            p = self.run_router("openai-call", "--model", self.LOCAL,
                                "--prompt", self.CODE_PROMPT,
                                "--json", env=env)
            self.assertEqual(p.returncode, 0, p.stderr)
            body = json.loads(server.last_body)
            self.assertEqual(body.get("chat_template_kwargs"),
                             {"enable_thinking": False})
            self.assertEqual(json.loads(p.stdout)["thinking_budget"], 0)
            q = self.run_router("openai-call", "--model", self.LOCAL,
                                "--prompt", self.CHAT_PROMPT,
                                "--json", env=env)
            self.assertEqual(q.returncode, 0, q.stderr)
            self.assertNotIn("chat_template_kwargs",
                             json.loads(server.last_body))
            self.assertIsNone(json.loads(q.stdout)["thinking_budget"])

    def test_gemini_code_default_and_flash_lite_guard(self):
        with StubServer() as server:
            self.set_api_base(server.port)
            p = self.run_router("call", "--model", "models/gemini-3.5-flash",
                                "--prompt", self.CODE_PROMPT, "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            gc = json.loads(server.last_body).get("generationConfig") or {}
            self.assertEqual(gc.get("thinkingConfig"), {"thinkingBudget": 0})
            q = self.run_router("call", "--model",
                                "models/gemini-flash-lite-latest",
                                "--prompt", self.CODE_PROMPT, "--json")
            self.assertEqual(q.returncode, 0, q.stderr)
            gc2 = json.loads(server.last_body).get("generationConfig") or {}
            self.assertNotIn("thinkingConfig", gc2,
                             "flash-lite rejects thinkingBudget 0")


class QueueIdValidationTest(_Harness):
    """Queue ids are filenames joined into state/queue/jobs; a traversal id must
    never read or write a JSON file outside that folder."""

    def test_traversal_id_does_not_read_state_usage(self):
        state = os.path.join(self.tmp, "state")
        os.makedirs(state, exist_ok=True)
        with open(os.path.join(state, "usage.json"), "w") as f:
            json.dump({"days": {"2026-12-24": {"requests": 7}}}, f)
        p = self.run_router("queue", "get", "--id", "../../usage", "--json")
        self.assertNotEqual(p.returncode, 0)
        combined = p.stdout + p.stderr
        self.assertIn("no queue job", combined)
        self.assertNotIn("days", p.stdout)

    def test_traversal_id_rejected_by_updates_and_cancel(self):
        for verb in ("updates", "cancel"):
            p = self.run_router("queue", verb, "--id", "../../usage")
            self.assertNotEqual(p.returncode, 0, verb)
            self.assertIn("no queue job", p.stdout + p.stderr, verb)

    def test_valid_submitted_id_still_loads(self):
        p = self.run_router("queue", "submit",
                            "--model", "models/gemini-flash-latest",
                            "--prompt", "hi", "--no-start", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        g = self.run_router("queue", "get", "--id", jid, "--json")
        self.assertEqual(g.returncode, 0, g.stderr)
        self.assertEqual(json.loads(g.stdout)["id"], jid)


class ScheduleVerbTest(_Harness):
    def _submit(self, *extra):
        return self.run_router("queue", "submit",
                               "--model", "models/gemini-flash-latest",
                               "--prompt", "x", "--no-start", "--json", *extra)

    def _job(self, jid):
        p = self.run_router("queue", "get", "--id", jid, "--json")
        return json.loads(p.stdout)

    def _claim_mod(self):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = self.tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_sched_" + os.urandom(4).hex(), self.router)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def test_at_schedule_is_not_claimed_early(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
        p = self._submit("--schedule", "at:" + future)
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        self.assertEqual(self._job(jid)["run_after"], future)
        mod = self._claim_mod()
        self.assertIsNone(mod._queue_claim(),
                          "a future-scheduled job is not claimable")
        # Once run_after passes, the job becomes claimable.
        job = mod.queue_load(jid)
        job["run_after"] = (datetime.now(timezone.utc)
                             - timedelta(minutes=1)).isoformat()
        mod.queue_save(job)
        claimed = mod._queue_claim()
        self.assertIsNotNone(claimed, "a due-scheduled job becomes claimable")
        self.assertEqual(claimed["id"], jid)

    def test_run_after_alias_holds(self):
        future = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
        p = self._submit("--run-after", future)
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        self.assertEqual(self._job(jid)["run_after"], future)

    def test_naive_future_schedule_is_aware_and_not_claimed_early(self):
        # A naive (tz-less) future ISO must be normalized to aware so _queue_claim
        # does not fail-open and run it immediately.
        naive_future = "2030-01-01T00:00:00"
        p = self._submit("--schedule", "at:" + naive_future)
        self.assertEqual(p.returncode, 0, p.stderr)
        jid = json.loads(p.stdout)["id"]
        stored = self._job(jid)["run_after"]
        self.assertNotEqual(stored, naive_future,
                            "naive schedule must be normalized to aware")
        self.assertIsNotNone(datetime.fromisoformat(stored).tzinfo,
                             "normalized schedule carries a tz")
        self.assertTrue("2030-01-01T00:00:00" != stored)
        mod = self._claim_mod()
        self.assertIsNone(mod._queue_claim(),
                          "a future-aware hold is not claimed early")

    def test_invalid_schedule_rejected(self):
        p = self._submit("--schedule", "at:not-a-time")
        self.assertNotEqual(p.returncode, 0,
                            "malformed schedule must be rejected")


class PrivacyDomainTest(_Harness):
    def _dispatch(self, *extra):
        p = self.run_router("dispatch", "--task", "summarize a document",
                            "--json", *extra)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_this_device_rejects_wan(self):
        r = self._dispatch("--privacy", "this-device")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local")
        self.assertTrue(any("privacy" in v.lower()
                            for v in r["rejected"].values()),
                        "WAN candidates are privacy-rejected")

    def test_trusted_lan_rejects_wan(self):
        r = self._dispatch("--privacy", "trusted-LAN")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local",
                         "trusted-LAN stays on-device until A1 adds LAN peers")

    def test_wan_allowed_is_baseline(self):
        r = self._dispatch("--privacy", "wan-allowed")
        self.assertFalse(any("privacy" in v.lower()
                             for v in r["rejected"].values()),
                         "wan-allowed does not privacy-reject WAN")

    def test_private_only_alias_maps_to_this_device(self):
        r = self._dispatch("--private-only")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local",
                         "private_only keeps the same on-device-only behavior")

    def test_remote_local_model_rejected_this_device(self):
        with open(self.registry) as f:
            reg = json.load(f)
        reg["lmstudio-local"] = {"models": [
            {"id": "local:clean", "name": "local:clean", "api_model": "clean",
             "privacy": "local",
             "tier": "free", "family": "lmstudio-local",
             "capability_class": "standard"},
            {"id": "local:remotetest", "name": "local:remotetest",
             "api_model": "remotetest",
             "privacy": "remote", "tier": "free", "family": "lmstudio-local",
             "capability_class": "standard"}]}
        with open(self.registry, "w") as f:
            json.dump(reg, f)
        with open(os.path.join(self.tmp, "state", "local_inventory.json"),
                  "w") as f:
            json.dump({"generated": datetime.now(timezone.utc)
                       .astimezone().isoformat(),
                       "entries": [{"id": "local:clean",
                                    "api_model": "clean"},
                                   {"id": "local:remotetest",
                                    "api_model": "remotetest"}]}, f)
        r = self._dispatch("--privacy", "this-device")
        self.assertIn("local:remotetest", r["rejected"],
                      "an off-device (remote) local model is not on-device")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local",
                         "selection stays on-device under this-device")

    def test_policy_private_cannot_bypass_with_model(self):
        p = self.run_router("interact", "--task", "x", "--policy", "private",
                            "--model", "models/gemini-flash-latest",
                            "--no-start", "--json")
        self.assertNotEqual(p.returncode, 0,
                            "--policy private must not route a forced WAN model")
        self.assertIn("privacy", (p.stderr + p.stdout).lower())

    def test_escape_hatch_cannot_bypass_privacy(self):
        p = self.run_router("interact", "--task", "x", "--privacy", "this-device",
                            "--model", "models/gemini-flash-latest",
                            "--no-start", "--json")
        self.assertNotEqual(p.returncode, 0,
                            "a forced WAN model must not bypass a private domain")
        self.assertIn("privacy", (p.stderr + p.stdout).lower())


class PriorityOverrideTest(_Harness):
    def _dispatch(self, *extra, env=None):
        p = self.run_router("dispatch", "--task", "summarize a document",
                            "--priority", "high", "--json", *extra, env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def _load_router(self, tmp):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_prio_" + os.urandom(4).hex(), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def test_priority_respects_run_after(self):
        tmp = tempfile.mkdtemp(prefix="router-prio-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        mod = self._load_router(tmp)
        future = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
        past = (datetime.now(timezone.utc) - timedelta(minutes=1)).isoformat()
        # high-priority but not yet scheduled; normal-priority ready.
        mod.queue_save({"id": "qb", "status": "queued", "priority": "high",
                        "run_after": future, "attempts": 0, "max_attempts": 3,
                        "created": mod.now_iso(), "updated": mod.now_iso()})
        mod.queue_save({"id": "qa", "status": "queued", "priority": "normal",
                        "run_after": past, "attempts": 0, "max_attempts": 3,
                        "created": mod.now_iso(), "updated": mod.now_iso()})
        claimed = mod._queue_claim()
        self.assertEqual(claimed["id"], "qa",
                         "a future high-priority job does not jump a ready normal one")

    def test_priority_does_not_bypass_billing_gate(self):
        # billing_active off (default): a paid/gated gemini is NOT admitted at
        # high priority. The specific hard gate that fires (billing or quota)
        # is incidental; the guarantee is it is refused, not lifted by priority.
        r = self._dispatch()
        self.assertIn("models/gemini-pro-latest", r["rejected"],
                      "priority must not admit a paid/gated model without billing")

    def test_priority_admits_paid_rung_with_billing(self):
        self.set_registry(**{"billing_active": True})
        r = self._dispatch()
        reason = r["rejected"].get("models/gemini-pro-latest") or ""
        self.assertNotIn("billing", reason.lower(),
                         "priority + billing may use a paid/gated rung")

    def test_priority_does_not_bypass_primary(self):
        r = self._dispatch(env={"MODEL_ROUTER_PRIMARY_MODEL":
                                "models/gemini-flash-latest"})
        reason = r["rejected"].get("models/gemini-flash-latest") or ""
        self.assertIn("primary", reason.lower(),
                      "priority must not bypass primary exclusion")


class InteractLargePayloadTest(_Harness):
    def _load_router(self, tmp):
        old = os.environ.get("MODEL_ROUTER_HOME")
        os.environ["MODEL_ROUTER_HOME"] = tmp
        try:
            spec = importlib.util.spec_from_file_location(
                "_rt_ip_" + os.urandom(4).hex(), os.path.join(ROOT, "router.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        finally:
            if old is None:
                os.environ.pop("MODEL_ROUTER_HOME", None)
            else:
                os.environ["MODEL_ROUTER_HOME"] = old
        return mod

    def _ns(self, **kw):
        base = dict(model="models/gemini-flash-latest", prompt=None,
                    prompt_file=None, body_file=None, task="t", schedule=None,
                    privacy=None, private_only=False, policy="balanced",
                    complexity="medium", risk="normal", needs=None, workspace=None,
                    priority="normal", max_output_tokens=None, max_attempts=3,
                    timeout=600, retry_backoff=10.0, idempotency_key=None,
                    controller=None, delivery=None, no_start=True, workers=1,
                    json=True, mobile=False, prompt_stdin=False)
        base.update(kw)
        return types.SimpleNamespace(**base)

    def _capture(self, mod):
        captured = {}
        orig = mod.subprocess.run
        def fake(qargs, **kw):
            captured["qargs"] = qargs
            if "--prompt-file" in qargs:
                pf = qargs[qargs.index("--prompt-file") + 1]
                try:
                    with open(pf, "r", encoding="utf-8") as f:
                        captured["prompt"] = f.read()
                except OSError:
                    captured["prompt"] = None
            return types.SimpleNamespace(
                returncode=0, stderr="",
                stdout=json.dumps({"id": "qfak", "status": "queued",
                                   "handoff": None}))
        mod.subprocess.run = fake
        old = os.environ.get("COWCAT_AI_WAKE_LOCAL_MODELS")
        os.environ["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        self.addCleanup(setattr, mod.subprocess, "run", orig)
        if old is None:
            self.addCleanup(os.environ.pop, "COWCAT_AI_WAKE_LOCAL_MODELS", None)
        else:
            self.addCleanup(os.environ.__setitem__,
                            "COWCAT_AI_WAKE_LOCAL_MODELS", old)
        return captured

    def test_large_prompt_goes_via_prompt_file_not_argv(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        big = "word " * 60000  # ~300 KB, well past an argv-friendly size
        captured = self._capture(mod)
        mod.cmd_interact(self._ns(prompt=big))
        q = captured["qargs"]
        self.assertNotIn("--prompt", q,
                         "a large prompt must not ride in the submit argv")
        self.assertIn("--prompt-file", q)
        self.assertEqual(captured.get("prompt"), big,
                         "the prompt file held the full payload at submit time")

    def test_prompt_stdin_reads_and_files(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        text = "stdin payload " * 2000
        captured = self._capture(mod)
        old_stdin = sys.stdin
        sys.stdin = io.StringIO(text)
        try:
            mod.cmd_interact(self._ns(prompt_stdin=True))
        finally:
            sys.stdin = old_stdin
        q = captured["qargs"]
        self.assertIn("--prompt-file", q)
        self.assertNotIn("--prompt", q)
        self.assertEqual(captured.get("prompt"), text,
                         "stdin payload was written to the prompt file")

    def test_mobile_stdin_defers_instruction_to_worker(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        text = "stdin body"
        captured = self._capture(mod)
        old_stdin = sys.stdin
        sys.stdin = io.StringIO(text)
        try:
            mod.cmd_interact(self._ns(prompt_stdin=True, mobile=True))
        finally:
            sys.stdin = old_stdin
        self.assertIn(text, captured.get("prompt", ""))
        self.assertNotIn(mod.MOBILE_INSTRUCTION, captured.get("prompt", ""),
                         "the worker adds the instruction once via --mobile")
        self.assertIn("--mobile", captured["qargs"])
        self.assertNotIn("--prompt", captured["qargs"])

    def test_mobile_interact_does_not_cap_lan_primary(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        captured = self._capture(mod)
        mod.cmd_interact(self._ns(
            model="local:lmstudio-community/Qwen3-14B-MLX-4bit",
            task="summarize locally", mobile=True))
        self.assertNotIn("--max-output-tokens", captured["qargs"],
                         "mobile default must not cap a LAN model")

    def test_mobile_interact_defers_hosted_cap_to_execution(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        captured = self._capture(mod)
        mod.cmd_interact(self._ns(
            model="models/gemini-flash-latest", task="summarize", mobile=True))
        q = captured["qargs"]
        self.assertIn("--mobile", q,
                      "the mobile marker must travel with the queued job")
        self.assertNotIn("--max-output-tokens", q,
                         "the default cap is resolved per model at execution time")
        hosted = {"provider": "gemini", "model": "models/gemini-flash-latest",
                  "mobile": True, "max_output_tokens": None}
        self.assertEqual(mod._queue_output_cap(hosted),
                         mod.MOBILE_OUTPUT_TOKENS)
        cmd = mod._queue_job_command(hosted)
        self.assertIn("--mobile", cmd)
        i = cmd.index("--max-output-tokens")
        self.assertEqual(cmd[i + 1], str(mod.MOBILE_OUTPUT_TOKENS))

    def test_mobile_autoswitch_to_lan_drops_default_cap(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        for provider, model in (
                ("lmstudio-local",
                 "local:lmstudio-community/Qwen3-14B-MLX-4bit"),
                ("llamaswap", "llamaswap:lanbox:qwen-test")):
            job = {"provider": provider, "model": model,
                   "mobile": True, "max_output_tokens": None}
            self.assertIsNone(mod._queue_output_cap(job))
            cmd = mod._queue_job_command(job)
            self.assertIn("--mobile", cmd)
            self.assertNotIn("--max-output-tokens", cmd)
            explicit = dict(job, max_output_tokens=1234)
            self.assertEqual(mod._queue_output_cap(explicit), 1234)
            cmd = mod._queue_job_command(explicit)
            self.assertIn("--mobile", cmd)
            i = cmd.index("--max-output-tokens")
            self.assertEqual(cmd[i + 1], "1234")

    def test_mobile_mode_accepts_flag_and_env(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        self.assertEqual(mod.mobile_mode(
            types.SimpleNamespace(mobile=True), {}), True)
        self.assertEqual(mod.mobile_mode(
            types.SimpleNamespace(mobile=False),
            {"COWCAT_AI_MOBILE_MODE": "1"}), True)

    def test_mobile_prompt_file_defers_instruction_to_worker(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        prompt_path = os.path.join(tmp, "payload.prompt")
        body = "large file payload"
        with open(prompt_path, "w", encoding="utf-8") as f:
            f.write(body)
        captured = self._capture(mod)
        mod.cmd_interact(self._ns(prompt_file=prompt_path, mobile=True))
        self.assertIn(body, captured.get("prompt", ""))
        self.assertNotIn(mod.MOBILE_INSTRUCTION, captured.get("prompt", ""),
                         "the worker adds the instruction once via --mobile")
        self.assertIn("--mobile", captured["qargs"])
        self.assertNotIn("--prompt", captured["qargs"])
        with open(prompt_path, encoding="utf-8") as f:
            self.assertEqual(f.read(), body,
                             "the caller's prompt file must not be rewritten")

    def test_oversized_task_rejected_for_no_model_dispatch(self):
        tmp = tempfile.mkdtemp(prefix="router-ip-")
        self.addCleanup(shutil.rmtree, tmp, True)
        mod = self._load_router(tmp)
        big_task = "x" * (mod._INTERACT_ARGV_LIMIT + 1)
        old = os.environ.get("COWCAT_AI_WAKE_LOCAL_MODELS")
        os.environ["COWCAT_AI_WAKE_LOCAL_MODELS"] = "0"
        self.addCleanup(
            lambda: (os.environ.pop("COWCAT_AI_WAKE_LOCAL_MODELS", None)
                     if old is None
                     else os.environ.__setitem__("COWCAT_AI_WAKE_LOCAL_MODELS", old)))
        with self.assertRaises(SystemExit):
            mod.cmd_interact(self._ns(task=big_task, model=None))


class SensitiveModeTest(_Harness):
    """Sensitive mode (COWCAT_AI_SENSITIVE=1) is a hard boundary: on-device
    and fully LAN-only models are allowed (LAN carries a warning), and every
    WAN API, WAN model or LM Link peer refuses with a privacy error."""

    SENSITIVE_ENV = {"COWCAT_AI_SENSITIVE": "1",
                     "COWCAT_AI_WAKE_LOCAL_MODELS": "0",
                     # the fixtures declare their own inventory (incl. link devices)
                     "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": "1"}

    def _dispatch(self, *extra):
        p = self.run_router("dispatch", "--task", "summarize a document",
                            "--json", *extra, env=self.SENSITIVE_ENV)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def _registry_models(self):
        with open(self.registry) as f:
            return json.load(f)["lmstudio-local"]["models"]

    def test_sensitive_clamps_to_trusted_lan_even_with_wan_privacy(self):
        r = self._dispatch("--privacy", "wan-allowed")
        self.assertTrue(r.get("sensitive"))
        self.assertEqual(r["primary"]["provider"], "lmstudio-local")
        self.assertTrue(any("privacy" in v.lower()
                            for v in r["rejected"].values()))
        # Sensitive is not private-only: LAN-only models stay eligible.
        self.assertEqual(r["profile"].get("private_only"), False)
        # LM Link peers can relay over WAN, so they are refused as WAN.
        for m in self._registry_models():
            if m.get("privacy") != "local":
                self.assertIn(m["id"], r["rejected"])
                self.assertIn("sensitive", r["rejected"][m["id"]].lower())

    def test_sensitive_private_only_flag_stays_on_device(self):
        r = self._dispatch("--private-only")
        self.assertEqual(r["primary"]["provider"], "lmstudio-local")
        self.assertEqual(r["profile"].get("private_only"), True)
        for m in self._registry_models():
            if m.get("privacy") != "local":
                self.assertIn(m["id"], r["rejected"])

    def test_sensitive_refuses_forced_lm_link_model(self):
        peer = next(m["id"] for m in self._registry_models()
                    if m.get("privacy") == "remote")
        p = self.run_router("interact", "--task", "x", "--model", peer,
                            "--no-start", "--json", env=self.SENSITIVE_ENV)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("privacy", (p.stderr + p.stdout).lower())

    def test_sensitive_refuses_forced_cloud_model(self):
        p = self.run_router("interact", "--task", "x",
                            "--model", "models/gemini-flash-latest",
                            "--no-start", "--json", env=self.SENSITIVE_ENV)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("privacy", (p.stderr + p.stdout).lower())

    def test_sensitive_blocks_cloud_and_open_net_execution(self):
        self.set_registry(**{"lmstudio-cloud": {"models": [
            {"id": "cloud:test/fixture-model",
             "name": "cloud:test/fixture-model",
             "privacy": "hosted", "tier": "free",
             "family": "lmstudio-cloud",
             "capability_class": "standard"}]}})
        commands = [
            ("call", "--model", "models/gemini-flash-latest", "--prompt", "hi", "--json"),
            ("stream", "--model", "models/gemini-flash-latest", "--prompt", "hi"),
            ("openai-call", "--model", "cloud:test/fixture-model", "--prompt", "hi", "--json"),
        ]
        for args in commands:
            p = self.run_router(*args, env={"COWCAT_AI_SENSITIVE": "1"})
            self.assertNotEqual(p.returncode, 0, args)
            self.assertIn("privacy", (p.stderr + p.stdout).lower(), args)

    def test_sensitive_refuses_network_side_commands(self):
        env = {"COWCAT_AI_SENSITIVE": "1"}
        for args in (("refresh", "--probe", "--json"),
                     ("embed", "--input", "hi", "--json")):
            p = self.run_router(*args, env=env)
            self.assertNotEqual(p.returncode, 0, args)
            self.assertIn("sensitive", (p.stderr + p.stdout).lower(), args)

    def test_sensitive_queue_submit_rejects_cloud(self):
        p = self.run_router("queue", "submit",
                            "--model", "models/gemini-flash-latest",
                            "--prompt", "x", "--no-start", "--json",
                            env={"COWCAT_AI_SENSITIVE": "1"})
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("privacy", (p.stderr + p.stdout).lower())

    def test_sensitive_queue_submit_marks_local_job(self):
        local_model = "local:lmstudio-community/Qwen3-14B-MLX-4bit"
        p = self.run_router("queue", "submit", "--model", local_model,
                            "--prompt", "x", "--no-start", "--json",
                            env={"COWCAT_AI_SENSITIVE": "1"})
        self.assertEqual(p.returncode, 0, p.stderr)
        job = json.loads(p.stdout)
        self.assertTrue(job.get("sensitive"))
        self.assertEqual(job["model"], local_model)

    def test_sensitive_interact_queues_only_local(self):
        p = self.run_router("interact", "--task", "summarize a document",
                            "--no-start", "--json", env=self.SENSITIVE_ENV)
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertTrue(payload["model"].startswith("local:"), payload)
        job_p = self.run_router("queue", "get", "--id", payload["job_id"],
                                "--json")
        self.assertEqual(job_p.returncode, 0, job_p.stderr)
        job = json.loads(job_p.stdout)
        self.assertTrue(job.get("sensitive"))
        self.assertTrue(job["model"].startswith("local:"))

    def test_sensitive_worker_env_carries_flag(self):
        mod = load_router_module(self.tmp, "rt_sensitive_" + os.urandom(4).hex())
        env = mod.worker_env(environment={}, workspace="ws", sensitive=True)
        self.assertEqual(env.get("COWCAT_AI_SENSITIVE"), "1")
        normal = mod.worker_env(environment={}, workspace="ws", sensitive=False)
        self.assertNotIn("COWCAT_AI_SENSITIVE", normal)


if __name__ == "__main__":
    unittest.main()
