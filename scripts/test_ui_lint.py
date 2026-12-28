import unittest
import tempfile
import json
import subprocess
import sys
from pathlib import Path

class TestUILint(unittest.TestCase):
    def setUp(self):
        self.test_dir = tempfile.TemporaryDirectory()
        self.root = Path(self.test_dir.name)
        self.sources = self.root / "Sources"
        self.sources.mkdir()

        # Locate ui_lint.py relative to this test file
        self.script_path = Path(__file__).parent / "ui_lint.py"

    def tearDown(self):
        self.test_dir.cleanup()

    def run_linter(self, baseline_path=None):
        cmd = [sys.executable, str(self.script_path), "--root", str(self.root)]
        if baseline_path:
            cmd.extend(["--baseline", str(baseline_path)])
        else:
            cmd.append("--json")
        result = subprocess.run(cmd, capture_output=True, text=True)
        return result.returncode, result.stdout, result.stderr

    def test_hex_color_in_chrome_rule(self):
        # Clean file & SheetChrome.swift exception
        (self.sources / "SheetChrome.swift").write_text('let c = Color(hex: "#111111")\n')
        # Bad file
        (self.sources / "BadView.swift").write_text('let c = Color(hex: "#222222")\n')

        code, out, _ = self.run_linter()
        data = json.loads(out)
        self.assertEqual(data["by_rule"]["hex-color-in-chrome"], 1)
        self.assertEqual(data["violations"], 1)
        self.assertIn("BadView.swift", data["new"][0])

    def test_preferred_color_scheme_dark_rule(self):
        # Allowlist files
        (self.sources / "ShortcutsView.swift").write_text('Text("Hi").preferredColorScheme(.dark)\n')
        (self.sources / "RouterDashboardView.swift").write_text('Text("Hi").preferredColorScheme(.dark)\n')
        # Bad file
        (self.sources / "RandomView.swift").write_text('Text("Hi").preferredColorScheme(.dark)\n')

        code, out, _ = self.run_linter()
        data = json.loads(out)
        self.assertEqual(data["by_rule"]["preferred-color-scheme-dark"], 1)
        self.assertIn("RandomView.swift", data["new"][0])

    def test_custom_app_bar_rule(self):
        # Good ContentView
        (self.sources / "ContentView.swift").write_text('struct NormalView {}\n')
        # Bad ContentView variations
        bad_content = 'struct MyCustomAppBar {}\nAppBarAction(label: "Test")\n'
        self.sources.joinpath("ContentView.swift").write_text(bad_content)

        code, out, _ = self.run_linter()
        data = json.loads(out)
        self.assertEqual(data["by_rule"]["custom-app-bar"], 2)

    def test_sheet_count_metric(self):
        (self.sources / "ViewA.swift").write_text('SomeView().sheet(isPresented: $a) { Text("A") }\n')
        (self.sources / "ViewB.swift").write_text('SomeView().sheet(isPresented: $b) { Text("B") }\n')

        code, out, _ = self.run_linter()
        data = json.loads(out)
        self.assertEqual(data["sheet_count"], 2)

    def test_line_suppression(self):
        content = 'let c = Color(hex: "#333333") // ui-lint: allow hex-color-in-chrome\n'
        (self.sources / "BadView.swift").write_text(content)

        code, out, _ = self.run_linter()
        data = json.loads(out)
        self.assertEqual(data["violations"], 0)
        self.assertEqual(data["by_rule"]["hex-color-in-chrome"], 0)

    def test_baseline_semantics(self):
        # Create 3 violations total
        (self.sources / "BadView.swift").write_text(
            'let c = Color(hex: "#111111")\n'
            'let d = Color(hex: "#222222")\n'
            'let e = Color(hex: "#333333")\n'
        )

        baseline_file = self.root / "baseline.json"

        # Case 1: Baseline allows 2 violations, actual is 3 -> exit 1
        baseline_data_2 = {"schema": 1, "violations": 2, "rules": {"hex-color-in-chrome": 2}}
        baseline_file.write_text(json.dumps(baseline_data_2))
        code, _, _ = self.run_linter(baseline_path=baseline_file)
        self.assertEqual(code, 1)

        # Case 2: Baseline allows 3 violations, actual is 3 -> exit 0
        baseline_data_3 = {"schema": 1, "violations": 3, "rules": {"hex-color-in-chrome": 3}}
        baseline_file.write_text(json.dumps(baseline_data_3))
        code, _, _ = self.run_linter(baseline_path=baseline_file)
        self.assertEqual(code, 0)

if __name__ == "__main__":
    unittest.main()