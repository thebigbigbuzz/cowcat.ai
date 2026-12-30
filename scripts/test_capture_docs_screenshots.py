#!/usr/bin/env python3
"""Tests for documentation screenshot dimension validation."""

import binascii
import errno
import importlib.util
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zlib


ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "capture_docs_screenshots.py"
SPEC = importlib.util.spec_from_file_location("capture_docs_screenshots", SCRIPT)
capture = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(capture)


def write_png(path, width, height):
    def chunk(kind, payload):
        return (struct.pack(">I", len(payload)) + kind + payload
                + struct.pack(">I", binascii.crc32(kind + payload) & 0xFFFFFFFF))

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    row = b"\x00" + b"\x00\x00\x00" * width
    image = zlib.compress(row * height)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
                     + chunk(b"IDAT", image) + chunk(b"IEND", b""))


class TestCaptureDimensions(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.png = Path(self.temp.name) / "capture.png"

    def tearDown(self):
        self.temp.cleanup()

    def verify(self, width, height, window_w=100, window_h=50):
        write_png(self.png, width, height)
        return subprocess.run([
            sys.executable, str(SCRIPT), "--verify", str(self.png),
            "--width", str(window_w), "--height", str(window_h),
        ], capture_output=True, text=True)

    def test_accepts_consistent_retina_scale(self):
        result = self.verify(200, 100)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_accepts_standard_resolution(self):
        result = self.verify(100, 50)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_rejects_mixed_axis_scaling(self):
        result = self.verify(200, 75)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("scale", (result.stdout + result.stderr).lower())

    def test_rejects_capture_of_differently_sized_window(self):
        result = self.verify(240, 120)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("scale", (result.stdout + result.stderr).lower())


class TestCaptureFixtures(unittest.TestCase):
    def test_demo_workspace_is_friendly_and_self_contained(self):
        with tempfile.TemporaryDirectory() as temp:
            workspace = Path(temp) / "Project Atlas"
            capture.seed_demo_workspace(workspace)
            session_path = (workspace / ".cowcat.ai" / "workspaces" / "local"
                            / "sessions" / "atlas-launch.json")
            session = json.loads(session_path.read_text(encoding="utf-8"))
            self.assertEqual(session["title"], "Project Atlas launch plan")
            self.assertEqual(session["model"], "lmstudio:atlas-chat")
            text = "\n".join(message["text"] for message in session["messages"])
            self.assertIn("Project Atlas", text)
            self.assertNotIn("lorem ipsum", text.lower())
            self.assertNotIn("**", text)
            self.assertNotIn(str(Path.home()), text)
            task_path = (workspace / ".cowcat.ai" / "research"
                         / "atlas-research" / "task.json")
            task = json.loads(task_path.read_text(encoding="utf-8"))
            self.assertEqual(task["phase"], "completed")
            self.assertEqual(len(task["sources"]), 2)
            self.assertEqual(len(task["workers"]), 2)
            self.assertIn("[S1]", task["report"])
            self.assertNotIn("**", task["report"])
            self.assertTrue(task_path.with_name("report.md").exists())

    def test_demo_skills_never_need_a_legacy_import(self):
        with tempfile.TemporaryDirectory() as temp:
            storage = Path(temp) / "storage"
            capture.seed_demo_skills(storage)
            skills = storage / "skills"
            self.assertTrue((skills / ".skill-import.json").exists())
            names = {path.name for path in skills.iterdir() if path.is_dir()}
            self.assertEqual(names, {
                "friendly-writing", "meeting-notes", "release-checklist",
            })
            for name in names:
                text = (skills / name / "SKILL.md").read_text(encoding="utf-8")
                self.assertIn("description:", text)
                self.assertNotIn(str(Path.home()), text)

    def test_capture_environment_drops_provider_credentials(self):
        source = os.environ.copy()
        source.update({
            "GEMINI_API_KEY": "secret",
            "OPENAI_API_KEY": "secret",
            "GH_TOKEN": "secret",
            "COWCAT_AI_ENABLE_OPEN_NET": "1",
        })
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            env = capture.capture_environment(
                root / "Project Atlas", root / "memory", root / "storage",
                root / "router-home", root / "router.py", root / "lms",
                "http://127.0.0.1:45678/v1", source=source)
        self.assertNotIn("GEMINI_API_KEY", env)
        self.assertNotIn("OPENAI_API_KEY", env)
        self.assertNotIn("GH_TOKEN", env)
        self.assertEqual(env["COWCAT_AI_ENABLE_OPEN_NET"], "0")
        self.assertEqual(env["COWCAT_AI_DISABLE_LAN_SCAN"], "1")
        self.assertEqual(env["COWCAT_AI_LAN_PEERS"], "0")
        self.assertEqual(env["COWCAT_AI_BASE_URL"], "http://127.0.0.1:45678/v1")

    def test_fixed_size_window_capture_skips_unsupported_resize(self):
        commands = []

        def fake_run(args, timeout=60):
            commands.append(args)
            if "--screenshot" in args:
                return 0, {"ok": True, "window": "settings", "w": 720, "h": 640}, ""
            return 0, {"ok": True}, ""

        with mock.patch.object(capture.ui, "run_as_app", side_effect=fake_run), \
                mock.patch.object(capture, "validate_capture",
                                  return_value=(720, 640, 1)) as validate, \
                mock.patch.object(capture.time, "sleep"):
            capture.capture_window(123, "settings", "/tmp/settings.png", None, None)
        self.assertFalse(any("--resize" in command for command in commands))
        validate.assert_called_once_with("/tmp/settings.png", 720, 640)

    def test_complete_capture_set_publishes_across_filesystems(self):
        names = tuple(capture.CAPTURE_SPECS)
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            staging = root / "staging"
            destination = root / "images"
            staging.mkdir()
            destination.mkdir()
            for name in names:
                (staging / name).write_text("new " + name, encoding="utf-8")
                (destination / name).write_text("old " + name, encoding="utf-8")
            with mock.patch.object(capture.os, "replace",
                                   side_effect=OSError(errno.EXDEV, "cross-device")):
                capture.publish_captures(staging, destination)
            for name in names:
                self.assertEqual((destination / name).read_text(), "new " + name)

    def test_incomplete_capture_set_leaves_documentation_untouched(self):
        names = ("main.png", "settings.png", "modelserver.png",
                 "router.png", "research.png", "skills.png")
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            staging = root / "staging"
            destination = root / "images"
            staging.mkdir()
            destination.mkdir()
            for name in names:
                (destination / name).write_text("old " + name, encoding="utf-8")
            for name in names[:-1]:
                (staging / name).write_text("new " + name, encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "incomplete"):
                capture.publish_captures(staging, destination)
            self.assertEqual((destination / "main.png").read_text(), "old main.png")
            self.assertEqual((destination / "skills.png").read_text(), "old skills.png")


if __name__ == "__main__":
    unittest.main()
