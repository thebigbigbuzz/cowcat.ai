#!/usr/bin/env python3
"""Integration regressions for operating on a specific cowcat.ai window."""

import gc
import os
import shutil
import struct
import tempfile
import unittest
import warnings
from unittest import mock

import ui_automation_tests as ui


def png_dimensions(path):
    with open(path, "rb") as handle:
        header = handle.read(24)
    if header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise AssertionError("not a PNG: " + path)
    return struct.unpack(">II", header[16:24])


class TestRunAsApp(unittest.TestCase):
    def test_closes_json_output_without_resource_warning(self):
        """Leaving the helper's JSON output open must fail this test."""
        with tempfile.TemporaryDirectory() as directory:
            output = os.path.join(directory, "result.json")
            with open(output, "w") as handle:
                handle.write('{"ok": true}')
            with mock.patch.object(ui.subprocess, "run", return_value=None), \
                    mock.patch.object(ui.tempfile, "mktemp", return_value=output):
                with warnings.catch_warnings(record=True) as caught:
                    warnings.simplefilter("always", ResourceWarning)
                    code, result, _ = ui.run_as_app(["--pid", "123"])
                    gc.collect()
            resource_warnings = [
                warning for warning in caught
                if issubclass(warning.category, ResourceWarning)
            ]
            self.assertEqual(resource_warnings, [])
            self.assertEqual((code, result), (0, {"ok": True}))
            self.assertFalse(os.path.exists(output))


class TestAXHelperWindowCapture(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not ui.ensure_helper():
            raise unittest.SkipTest("AX helper did not compile")

    def setUp(self):
        self.defaults = ui.snapshot_defaults()
        ui.set_test_defaults()
        self.pid = None
        self.workspace = None
        self.pid, self.workspace = ui.launch_isolated_app()
        self.assertIsNotNone(self.pid, "checkout app did not launch")
        self.assertTrue(ui.close_non_main_windows(self.pid))
        resized = ui.resize(self.pid, 1280, 960)
        self.assertEqual(resized[0], 0, resized[1])
        pressed = ui.press(self.pid, "toolbar.models")
        self.assertEqual(pressed[0], 0, pressed[1])
        self.assertTrue(ui.wait_for_window(self.pid, "tool.modelServer", timeout=8))
        self.target = ui.window_by_id(ui.tree(self.pid), "tool.modelServer")
        self.assertIsNotNone(self.target)
        self.assertGreater(self.target.get("w", 0), 0)
        self.assertGreater(self.target.get("h", 0), 0)
        self.assertLess(self.target["w"] * self.target["h"], 1280 * 960)

    def tearDown(self):
        if self.pid:
            ui.stop_isolated_app(self.pid, self.workspace)
        elif self.workspace:
            shutil.rmtree(self.workspace, ignore_errors=True)
        ui.restore_defaults(self.defaults)

    def main_window(self):
        windows = ui.main_windows(ui.tree(self.pid))
        self.assertEqual(len(windows), 1)
        return windows[0]

    def test_screenshot_targets_requested_tool_window(self):
        """Selecting the largest window instead of --window must fail this test."""
        fd, capture = tempfile.mkstemp(suffix=".png")
        os.close(fd)
        os.remove(capture)
        try:
            code, result, error = ui.run_as_app([
                "--pid", str(self.pid), "--window", "tool.modelServer",
                "--screenshot", capture,
            ])
            self.assertEqual(code, 0, (result, error))
            self.assertTrue(result.get("ok"), result)
            self.assertEqual(result.get("window"), "tool.modelServer")
            self.assertAlmostEqual(result.get("w"), self.target["w"], delta=1)
            self.assertAlmostEqual(result.get("h"), self.target["h"], delta=1)

            pixel_w, pixel_h = png_dimensions(capture)
            scale = round(pixel_w / result["w"])
            self.assertIn(scale, (1, 2, 3))
            self.assertAlmostEqual(pixel_w, result["w"] * scale, delta=1)
            self.assertAlmostEqual(pixel_h, result["h"] * scale, delta=1)
        finally:
            if os.path.exists(capture):
                os.remove(capture)

    def test_resize_targets_requested_tool_window(self):
        """Applying --resize to the main window must fail this test."""
        main_before = self.main_window()
        code, result, _ = ui.run_as_app([
            "--pid", str(self.pid), "--window", "tool.modelServer",
            "--resize", "940", "700", "--keep-origin",
        ])
        self.assertEqual(code, 0, result)
        self.assertTrue(result.get("ok"), result)
        target = ui.window_by_id(ui.tree(self.pid), "tool.modelServer")
        self.assertAlmostEqual(target["w"], 940, delta=2)
        self.assertAlmostEqual(target["h"], 700, delta=2)
        main_after = self.main_window()
        self.assertEqual(main_after["w"], main_before["w"])
        self.assertEqual(main_after["h"], main_before["h"])

    def test_move_targets_requested_tool_window(self):
        """Applying --move to the main window must fail this test."""
        main_before = self.main_window()
        code, result, _ = ui.run_as_app([
            "--pid", str(self.pid), "--window", "tool.modelServer",
            "--move", "90", "100",
        ])
        self.assertEqual(code, 0, result)
        self.assertTrue(result.get("ok"), result)
        target = ui.window_by_id(ui.tree(self.pid), "tool.modelServer")
        self.assertAlmostEqual(target["x"], 90, delta=2)
        self.assertAlmostEqual(target["y"], 100, delta=2)
        main_after = self.main_window()
        self.assertEqual(main_after["x"], main_before["x"])
        self.assertEqual(main_after["y"], main_before["y"])


if __name__ == "__main__":
    unittest.main()
