#!/usr/bin/env python3
"""Regression coverage for the native sidebar's tool rows."""

import shutil
import time
import unittest

import ui_automation_tests as ui


class TestSidebarTools(unittest.TestCase):
    def test_every_sidebar_tool_row_opens_its_window(self):
        """A no-op sidebar selection branch must fail for the affected tools."""
        self.assertTrue(ui.ensure_helper(), "AX helper did not compile")
        defaults = ui.snapshot_defaults()
        ui.set_test_defaults()
        pid = None
        workspace = None
        try:
            pid, workspace = ui.launch_isolated_app()
            self.assertIsNotNone(pid, "checkout app did not launch")
            self.assertTrue(ui.close_non_main_windows(pid))
            specs = [
                ("Model Server", "tool.modelServer"),
                ("Data Mining", "tool.research"),
                ("Dispatcher", "tool.router"),
                ("Skills", "tool.skills"),
                ("Markdown", "tool.markdown"),
                ("Mobile", "tool.mobile"),
                ("Remote Files", "tool.remoteFiles"),
            ]
            failures = []
            for title, identifier in specs:
                self.assertTrue(ui.close_non_main_windows(pid), title)
                tree = ui.tree(pid)
                main = ui.main_windows(tree)[0]
                rows = [e for e in tree.get("elements", [])
                        if e.get("role") == "AXStaticText"
                        and (e.get("value") or "") == title
                        and e.get("x", 10000) < main.get("x", 0) + 300
                        and e.get("w", 0) > 0 and e.get("h", 0) > 0]
                if not rows:
                    failures.append(title + ": sidebar label not found")
                    continue
                row = rows[0]
                ui.click_xy(pid, row["x"] + row["w"] / 2,
                            row["y"] + row["h"] / 2)
                if not ui.wait_for_window(pid, identifier, timeout=3):
                    failures.append(title + ": did not open " + identifier)
                self.assertTrue(ui.close_non_main_windows(pid), title)
                time.sleep(0.2)
                # Tool rows are actions, not persistent navigation. Closing a
                # tool must not leave its row selected and make the next click
                # a no-op.
                ui.click_xy(pid, row["x"] + row["w"] / 2,
                            row["y"] + row["h"] / 2)
                if not ui.wait_for_window(pid, identifier, timeout=3):
                    failures.append(title + ": did not reopen " + identifier)
                self.assertTrue(ui.close_non_main_windows(pid), title)
                time.sleep(0.2)
            self.assertEqual(failures, [])
        finally:
            if pid:
                ui.stop_isolated_app(pid, workspace)
            elif workspace:
                shutil.rmtree(workspace, ignore_errors=True)
            ui.restore_defaults(defaults)


if __name__ == "__main__":
    unittest.main()
