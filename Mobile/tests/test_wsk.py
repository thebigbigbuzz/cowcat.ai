#!/usr/bin/env python3
"""Unit tests for the mobile chat client (Mobile/wsk.py).

Stdlib only, no network: the renderer, path confinement, queue snapshot,
model resolution and session bookkeeping are exercised in isolation.
Run: python3 -m unittest discover -s Mobile/tests
"""

import contextlib
import io
import json
import os
import shutil
import sys
import tempfile
import unittest
import urllib.error
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

import wsk  # noqa: E402


class Sandbox(unittest.TestCase):
    """Every test gets a private home so nothing touches ~/.wsk."""

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="wsk-test-")
        self.root = os.path.join(self.home, "workspace")
        os.makedirs(self.root)
        self._saved_home = wsk.WSK_HOME
        self._saved_config = wsk.WSK_CONFIG
        wsk.WSK_HOME = os.path.join(self.home, ".wsk")
        wsk.WSK_CONFIG = os.path.join(wsk.WSK_HOME, "workspaces.json")
        wsk._JOB_CACHE.update(at=0.0, jobs=[])
        self._saved_job_cache_at = 0.0

    def tearDown(self):
        wsk.WSK_HOME = self._saved_home
        wsk.WSK_CONFIG = self._saved_config
        shutil.rmtree(self.home, ignore_errors=True)


class DisplayTests(Sandbox):

    def test_control_characters_cannot_reach_the_tty(self):
        self.assertEqual(wsk.ascii_plain("a\x1b[31mb\x00c\rd"), "a[31mbcd")
        self.assertEqual(wsk.ascii_plain("tab\there"), "tab    here")
        self.assertEqual(wsk.ascii_plain("\u2014\u2026\u2192"), "-...->")

    def test_wrap_respects_width_and_indent(self):
        for width in (20, 30, 50):
            for indent in ("", "  ", "  - "):
                out = wsk.wrap_plain("alpha beta gamma delta epsilon", width, indent)
                for line in out.splitlines():
                    self.assertLessEqual(len(line), width, (width, indent, line))

    def test_long_token_is_hard_broken(self):
        out = wsk.wrap_plain("x" * 70, 20)
        self.assertEqual([len(l) for l in out.splitlines()], [20, 20, 20, 10])

    def test_visible_length_ignores_escapes(self):
        styled = "\033[38;5;214mabc\033[0m \033]8;;http://x\033\\link\033]8;;\033\\"
        self.assertEqual(wsk._visible_len(styled), 8)

    def test_renderer_strips_markdown_and_fences(self):
        renderer = wsk.PlainRenderer(wsk.Style(False), width=40)
        out = renderer.feed("# Head **bold**\n- item `code`\n```\nx = 1\n```\n") \
            + renderer.flush()
        self.assertIn("Head bold", out)
        self.assertIn("- item code", out)
        self.assertIn("--- [code] ---", out)
        self.assertIn("x = 1", out)
        self.assertNotIn("**", out)
        self.assertNotIn("`", out)

    def test_renderer_drops_table_separator_rows(self):
        renderer = wsk.PlainRenderer(wsk.Style(False), width=40)
        out = renderer.feed("| a | b |\n|---|:-:|\n| 1 | 2 |\n") + renderer.flush()
        self.assertNotIn("---", out)
        self.assertIn("a b", out)

    def test_trailer_fields_fit_narrow_widths(self):
        # print_trailer is display-only; assert the abbreviation logic it uses.
        self.assertEqual(wsk.model_abbrev("cloud:qwen/qwen4-35b-a3b"), "qwen-qwen4")
        self.assertLessEqual(len(wsk.model_abbrev("a-very-long-model-name-here", 8)), 8)


class ToolTests(Sandbox):

    def setUp(self):
        super().setUp()
        self.ws = wsk.Workspace(self.root)
        with open(os.path.join(self.root, "note.txt"), "w") as f:
            f.write("alpha\nbeta\n")

    def test_paths_cannot_escape_the_workspace(self):
        self.assertIsNone(self.ws.safe_path("../outside"))
        self.assertIsNone(self.ws.safe_path("/etc/passwd"))
        self.assertEqual(self.ws.safe_path("note.txt"),
                         os.path.join(os.path.realpath(self.root), "note.txt"))

    def test_sensitive_files_are_denied_by_file_tools(self):
        for rel in (".env", "credentials.json", "id_ed25519", "secrets.json", "nested/.ssh/id_rsa"):
            path = os.path.join(self.root, *rel.split("/"))
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write("secret")
            self.assertIn("access denied", self.ws.tool_read_file({"path": rel}))
            self.assertIn("access denied", self.ws.tool_write_file({"path": rel, "content": "bad"}))
            self.assertIn("access denied", self.ws.tool_edit_file({"old_text": "secret", "new_text": "bad", "path": rel}))
        search = self.ws.tool_search({"pattern": "secret", "path":"."})
        self.assertNotIn(".env", search)
        self.assertNotIn("credentials.json", search)
        self.assertNotIn("id_ed25519", search)
        listing = self.ws.tool_list_dir({"path": ".", "depth": 4})
        for name in (".env", "credentials.json", "id_ed25519", ".ssh", "id_rsa"):
            self.assertNotIn(name, listing)
        self.assertIn("D", listing)

    def test_env_example_is_allowed_but_env_variants_denied(self):
        for rel, denied in ((".env.example", False), (".env", True),
                            (".env.local", True), (".env.production", True)):
            path = os.path.join(self.root, *rel.split("/"))
            os.makedirs(os.path.dirname(path) or self.root, exist_ok=True)
            with open(path, "w") as f:
                f.write("secret")
            result = self.ws.tool_read_file({"path": rel})
            if denied:
                self.assertIn("access denied", result, rel)
            else:
                self.assertNotIn("access denied", result, rel)

    def test_gcloud_config_directory_is_denied(self):
        rel = ".config/gcloud/credentials.db"
        path = os.path.join(self.root, *rel.split("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write("secret")
        self.assertIn("access denied", self.ws.tool_read_file({"path": rel}))
        # A sibling under .config that is not gcloud stays readable.
        other = os.path.join(self.root, ".config", "other.txt")
        os.makedirs(os.path.dirname(other), exist_ok=True)
        with open(other, "w") as f:
            f.write("fine")
        self.assertNotIn("access denied", self.ws.tool_read_file(
            {"path": ".config/other.txt"}))

    def test_denied_dir_names_match_case_insensitively(self):
        rel = ".SSH/config"
        path = os.path.join(self.root, *rel.split("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write("secret")
        self.assertIn("access denied", self.ws.tool_read_file({"path": rel}))

    def test_denied_dirs_are_skipped_in_search_walk(self):
        for rel in (".ssh/config", ".gnupg/pubring.kbx", ".aws/credentials",
                    ".config/gcloud/app_default.crt"):
            path = os.path.join(self.root, *rel.split("/"))
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write("secret")
        search = self.ws.tool_search({"pattern": "secret", "path": "."})
        self.assertNotIn(".ssh", search)
        self.assertNotIn(".gnupg", search)
        self.assertNotIn(".aws", search)
        self.assertNotIn("gcloud", search)

    def test_sensitive_directory_variants_are_denied(self):
        for rel in (".config/gcloud/config", ".SSH/id_ed25519", ".GNUPG/secring.gpg", ".AWS/credentials"):
            path = os.path.join(self.root, *rel.split("/"))
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write("secret")
            self.assertIn("access denied", self.ws.tool_read_file({"path": rel}))

    def test_env_example_is_not_sensitive(self):
        path = os.path.join(self.root, ".env.example")
        with open(path, "w") as f:
            f.write("TEMPLATE=true")
        self.assertIn("TEMPLATE=true", self.ws.tool_read_file({"path": ".env.example"}))

    def test_symlinks_that_leave_the_workspace_are_refused(self):
        os.symlink("/etc/passwd", os.path.join(self.root, "leak"))
        result = self.ws.tool_read_file({"path": "leak"})
        self.assertIn("outside workspace", result)
        self.assertIn("outside workspace",
                      self.ws.tool_write_file({"path": "leak", "content": "x"}))

    def test_edit_requires_a_unique_match(self):
        path = os.path.join(self.root, "dup.txt")
        with open(path, "w") as f:
            f.write("same\nsame\n")
        self.assertIn("matches 2 times",
                      self.ws.tool_edit_file({"path": "dup.txt",
                                              "old_text": "same", "new_text": "x"}))
        self.assertIn("edited",
                      self.ws.tool_edit_file({"path": "note.txt",
                                              "old_text": "beta", "new_text": "gamma"}))
        with open(os.path.join(self.root, "note.txt")) as f:
            self.assertEqual(f.read(), "alpha\ngamma\n")

    def test_read_file_numbers_lines_and_clamps(self):
        out = self.ws.tool_read_file({"path": "note.txt", "start_line": 2})
        self.assertIn("2| beta", out)
        self.assertNotIn("alpha", out)


class QueueTests(Sandbox):

    def _write_job(self, jobs_dir, job_id, status, model="local/qwen4-35b"):
        os.makedirs(jobs_dir, exist_ok=True)
        with open(os.path.join(jobs_dir, job_id + ".json"), "w") as f:
            json.dump({"id": job_id, "status": status, "model": model}, f)

    def test_queue_reads_state_files_without_a_subprocess(self):
        home = os.path.join(self.home, "dispatcher")
        jobs = os.path.join(home, "state", "queue", "jobs")
        self._write_job(jobs, "q1", "succeeded")
        self._write_job(jobs, "q2", "running")
        self._write_job(jobs, "q3", "queued")
        os.environ["MODEL_ROUTER_HOME"] = home
        try:
            wsk._JOB_CACHE.update(at=0.0, jobs=[])
            rows = wsk.queue_snapshot(self.root, ttl=0)
            self.assertEqual([r[0] for r in rows], ["q2", "q3", "q1"])  # running first
            # job_summary reuses the snapshot cache, then the files after expiry.
            self.assertEqual(wsk.job_summary(self.root), {"running": 1, "queued": 1})
            wsk._JOB_CACHE["at"] = 0.0
            self.assertEqual(wsk.job_summary(self.root), {"running": 1, "queued": 1})
        finally:
            os.environ.pop("MODEL_ROUTER_HOME", None)
            wsk._JOB_CACHE.update(at=0.0, jobs=[])
        self.assertEqual(wsk.job_badge({"running": 1, "queued": 2}), "[1r 2q] ")

    def test_missing_state_falls_back_to_empty(self):
        os.environ["MODEL_ROUTER_HOME"] = os.path.join(self.home, "nowhere")
        try:
            wsk._JOB_CACHE.update(at=0.0, jobs=[])
            rows = wsk.queue_snapshot(self.root, ttl=0)
        finally:
            os.environ.pop("MODEL_ROUTER_HOME", None)
        self.assertEqual(rows, [])


class FakeClient:
    def __init__(self, ids):
        self.ids = ids

    def models(self):
        return [{"id": i} for i in self.ids]


class ModelTests(Sandbox):

    def test_explicit_model_must_exist(self):
        client = FakeClient(["qwen4-35b", "small-14b"])
        with self.assertRaises(SystemExit):
            wsk.pick_model(client, "gone", strict=True)

    def test_stale_saved_model_falls_back(self):
        client = FakeClient(["qwen4-35b-a3b-unsloth-abliterated", "small-14b"])
        self.assertEqual(wsk.pick_model(client, "gone", strict=False),
                         wsk.DEFAULT_MODEL)
        client = FakeClient(["small-14b"])
        self.assertEqual(wsk.pick_model(client, "gone", strict=False), "small-14b")

    def test_saved_model_survives_a_round_trip(self):
        wsk.save_workspace_model(self.root, "qwen4-35b")
        self.assertEqual(wsk.load_workspace_model(self.root), "qwen4-35b")
        mode = os.stat(wsk.WSK_CONFIG).st_mode & 0o777
        self.assertEqual(mode, 0o600)


class ContextBudgetTests(Sandbox):

    def _conversation(self, tool_chars, count=30):
        messages = [{"role": "system", "content": "prompt"}]
        for i in range(count):
            messages.append({"role": "user", "content": "ask %d" % i})
            messages.append({"role": "tool", "tool_call_id": "c%d" % i,
                             "content": "x" * tool_chars})
        return messages

    def test_budget_trims_old_tool_results_and_keeps_recent(self):
        messages = self._conversation(10_000)
        last_eight = [len(m.get("content") or "") for m in messages[-8:]]
        wsk._enforce_budget(messages, budget=50_000)
        total = sum(len(str(m.get("content") or "")) for m in messages)
        self.assertLessEqual(total, 50_000)
        self.assertEqual([len(m.get("content") or "") for m in messages[-8:]],
                         last_eight)  # recent turns survive untouched
        self.assertTrue(any("older tool result trimmed" in str(m.get("content"))
                            for m in messages))

    def test_budget_leaves_small_conversations_alone(self):
        messages = self._conversation(100, count=3)
        before = [str(m.get("content")) for m in messages]
        wsk._enforce_budget(messages, budget=50_000)
        self.assertEqual([str(m.get("content")) for m in messages], before)

    def test_budget_never_trims_user_or_assistant_text(self):
        messages = [{"role": "system", "content": "prompt"},
                    {"role": "user", "content": "u" * 40_000},
                    {"role": "assistant", "content": "a" * 40_000},
                    {"role": "tool", "tool_call_id": "c", "content": "t" * 40_000},
                    {"role": "user", "content": "recent"}]
        wsk._enforce_budget(messages, budget=60_000, keep_recent=1)
        self.assertEqual(messages[1]["content"], "u" * 40_000)
        self.assertEqual(messages[2]["content"], "a" * 40_000)
        self.assertIn("trimmed", messages[3]["content"])

    def test_caps_stay_within_the_budget(self):
        for cap in wsk.TOOL_RESULT_CAPS.values():
            self.assertLessEqual(cap, wsk.CONTEXT_CHAR_BUDGET // 4)
        self.assertLessEqual(wsk.DEFAULT_RESULT_CAP, 12_000)


class _ToolThenAnswer:
    """Minimal client: one tool call, then a final answer."""

    def __init__(self):
        self.calls = 0

    def chat_stream(self, model, messages, tools):
        self.calls += 1
        if self.calls == 1:
            yield ("content", "checking")
            yield ("done", {"role": "assistant", "content": "checking",
                             "tool_calls": [{"id": "c1", "type": "function",
                                              "function": {
                                                  "name": "read_file",
                                                  "arguments": "{\"path\": \"note.txt\"}"}}]})
            yield ("complete", True)
        else:
            yield ("content", "done")
            yield ("done", {"role": "assistant", "content": "done"})
            yield ("complete", True)


class ToolVisibilityTests(Sandbox):

    def _run(self, session):
        import contextlib
        import io
        with open(os.path.join(self.root, "note.txt"), "w") as f:
            f.write("alpha\n")
        ws = wsk.Workspace(self.root)
        messages = [{"role": "system", "content": "s"}]
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            wsk._run_turn_steps(_ToolThenAnswer(), "m", ws, messages,
                                wsk.Style(False), session, True)
        return buf.getvalue()

    def test_tool_calls_are_hidden_by_default(self):
        out = self._run({"auto_yes": True})
        self.assertIn("done", out)
        self.assertNotIn("tool: read_file", out)
        self.assertNotIn("-> ", out)

    def test_switch_shows_tool_calls_and_previews(self):
        out = self._run({"auto_yes": True, "show_tools": True})
        self.assertIn("tool: read_file note.txt", out)
        self.assertIn("-> ", out)

    def test_tools_is_a_listed_command(self):
        self.assertIn("/tools", wsk.COMMANDS)
        self.assertTrue(any(name == "/tools" for name, _ in wsk.HELP_ROWS))


class WidthTests(Sandbox):

    def test_malformed_override_keeps_real_width(self):
        os.environ["WSK_WIDTH"] = "wide"
        try:
            # A malformed cap is ignored; the autosized width stays usable.
            self.assertGreaterEqual(wsk.current_width(), 20)
        finally:
            os.environ.pop("WSK_WIDTH", None)

    def test_explicit_cap_is_respected(self):
        os.environ["WSK_WIDTH"] = "40"
        try:
            self.assertLessEqual(wsk.current_width(), 40)
        finally:
            os.environ.pop("WSK_WIDTH", None)


class SessionTests(Sandbox):

    def test_stopped_state_is_reported(self):
        state = wsk.session_state()
        self.assertFalse(state["running"])
        self.assertIsNone(state["pid"])
        self.assertEqual(state["version"], wsk.VERSION)
        self.assertTrue(state["ssh"].startswith("ssh "))

    def test_stop_is_idempotent(self):
        self.assertFalse(wsk.stop_session()["running"])
        self.assertFalse(wsk.stop_session()["running"])

    def test_lock_reports_a_live_session(self):
        wsk.acquire_single_instance_lock(self.root)
        try:
            self.assertTrue(wsk.chat_is_running())
            self.assertEqual(wsk._locked_pid(), os.getpid())
            # A start request must never create a second session.
            result = wsk.start_session(self.root)
            self.assertFalse(result["started"])
            self.assertEqual(result["reason"], "already running")
        finally:
            wsk._lock_fh.close()
            wsk._lock_fh = None
        self.assertFalse(wsk.chat_is_running())

    def test_version_matches_the_repo_file(self):
        with open(os.path.join(os.path.dirname(HERE), "VERSION")) as f:
            self.assertEqual(f.read().strip(), wsk.VERSION)


class StartFailureTests(Sandbox):
    """--start must surface the detached child's real startup error."""

    class _Ok:
        returncode = 0
        stdout = ""
        stderr = ""

    def test_child_error_becomes_the_start_reason(self):
        def fake_run(*args, **kwargs):
            wsk._write_start_error(
                "error: cannot reach LM Studio server at http://127.0.0.1:1234/v1.\n"
                "Start it with: lms server start")
            return self._Ok()

        with mock.patch.object(wsk.subprocess, "run", side_effect=fake_run), \
             mock.patch.object(wsk, "chat_is_running", return_value=False):
            result = wsk.start_session(self.root)
        self.assertFalse(result["started"])
        self.assertIn("cannot reach LM Studio server", result["reason"])
        self.assertIn("lms server start", result["reason"])
        self.assertNotIn("did not take the lock", result["reason"])
        self.assertFalse(result["reason"].startswith("error:"))
        self.assertNotIn("\n", result["reason"])

    def test_missing_child_error_keeps_the_generic_reason(self):
        clock = iter([0.0, 7.0])
        with mock.patch.object(wsk.subprocess, "run", return_value=self._Ok()), \
             mock.patch.object(wsk, "chat_is_running", return_value=False), \
             mock.patch.object(wsk.time, "time", side_effect=lambda: next(clock)):
            result = wsk.start_session(self.root)
        self.assertFalse(result["started"])
        self.assertEqual(result["reason"], "chat did not take the lock")

    def test_unreachable_server_is_recorded_before_exit(self):
        err = urllib.error.URLError("Connection refused")
        with mock.patch.object(sys, "argv", ["wsk.py", "--dir", self.root]), \
             mock.patch.object(wsk.LMStudioClient, "models", side_effect=err), \
             contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                wsk.main()
        detail = wsk._read_start_error()
        self.assertIn("cannot reach LM Studio server", detail)
        self.assertIn("lms server start", detail)
        self.assertEqual(os.stat(wsk._start_error_file()).st_mode & 0o777, 0o600)

    def test_no_chat_models_is_recorded_before_exit(self):
        with mock.patch.object(sys, "argv", ["wsk.py", "--dir", self.root]), \
             mock.patch.object(wsk.LMStudioClient, "models",
                               return_value=[{"id": "text-embed"}]), \
             contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                wsk.main()
        self.assertIn("no chat models", wsk._read_start_error())

    def test_stop_clears_the_recorded_error(self):
        wsk._write_start_error("error: stale failure")
        wsk.stop_session()
        self.assertEqual(wsk._read_start_error(), "")
        self.assertEqual(wsk._start_failure_reason(), "chat did not take the lock")


if __name__ == "__main__":
    unittest.main()
