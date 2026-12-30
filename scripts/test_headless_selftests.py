#!/usr/bin/env python3
"""Behavioral tests for the isolated headless self-test runner."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
RUNNER = ROOT / "scripts" / "headless_selftests.py"


class TestHeadlessSelfTestRunner(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.fake_root = self.root / "observations"
        self.fake_root.mkdir()
        self.binary = self.root / "fake-cowcat"
        self.binary.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, pathlib, sys\n"
            "flag = sys.argv[1]\n"
            "root = pathlib.Path(os.environ['FAKE_ROOT'])\n"
            "keys = [\n"
            "    'COWCAT_AI_WORKSPACE', 'COWCAT_AI_MEMORY_ROOT',\n"
            "    'COWCAT_AI_STORAGE_ROOT', 'COWCAT_AI_DEVICE_POLICY',\n"
            "    'MODEL_ROUTER_HOME', 'MODEL_ROUTER_WORKSPACE',\n"
            "]\n"
            "observation = {key: os.environ.get(key) for key in keys}\n"
            "observation['disable_copilot'] = os.environ.get('COWCAT_AI_DISABLE_COPILOT')\n"
            "observation['disable_lan'] = os.environ.get('COWCAT_AI_DISABLE_LAN_SCAN')\n"
            "observation['gemini_key'] = os.environ.get('GEMINI_API_KEY')\n"
            "observation['directories_exist'] = all(\n"
            "    pathlib.Path(observation[key]).parent.exists()\n"
            "    for key in keys\n"
            ")\n"
            "(root / (flag[2:] + '.json')).write_text(json.dumps(observation))\n"
            "print(json.dumps({'status': 'ok', 'flag': flag}))\n"
            "if flag == '--fail-test':\n"
            "    raise SystemExit(7)\n",
            encoding="utf-8")
        self.binary.chmod(0o755)

    def tearDown(self):
        self.temp.cleanup()

    def run_runner(self, ci_text):
        ci = self.root / "ci.yml"
        ci.write_text(ci_text, encoding="utf-8")
        report = self.root / "report.json"
        logs = self.root / "logs"
        env = os.environ.copy()
        env["FAKE_ROOT"] = str(self.fake_root)
        env["GEMINI_API_KEY"] = "must-not-leak-into-selftests"
        result = subprocess.run([
            sys.executable, str(RUNNER),
            "--binary", str(self.binary), "--ci", str(ci),
            "--report", str(report), "--log-dir", str(logs),
        ], cwd=ROOT, env=env, text=True, capture_output=True, timeout=30)
        data = json.loads(report.read_text(encoding="utf-8")) if report.exists() else {}
        return result, data, logs

    def observation(self, flag):
        return json.loads((self.fake_root / (flag + ".json")).read_text())

    def test_discovers_ci_flags_and_isolates_every_process(self):
        """Missing flags or shared writable state must fail this test."""
        result, report, logs = self.run_runner(
            "- run: .build/debug/CowcatAI --selftest\n"
            "- run: .build/debug/CowcatAI --ui-compliance-test || true\n"
            "- run: .build/debug/CowcatAI --skills-test\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(list(report), [
            "--selftest", "--ui-compliance-test", "--skills-test",
        ])
        roots = []
        for flag in report:
            self.assertTrue(report[flag]["ok"], flag)
            self.assertEqual(report[flag]["code"], 0, flag)
            self.assertTrue(Path(report[flag]["log"]).is_file(), flag)
            observed = self.observation(flag[2:])
            self.assertEqual(observed["disable_copilot"], "1")
            self.assertEqual(observed["disable_lan"], "1")
            self.assertIsNone(observed["gemini_key"])
            self.assertTrue(observed["directories_exist"])
            values = [observed[key] for key in (
                "COWCAT_AI_WORKSPACE", "COWCAT_AI_MEMORY_ROOT",
                "COWCAT_AI_STORAGE_ROOT", "MODEL_ROUTER_HOME",
            )]
            self.assertTrue(all(values), observed)
            self.assertEqual(len(set(values)), len(values), observed)
            roots.append(observed["COWCAT_AI_WORKSPACE"])
        self.assertEqual(len(set(roots)), 3, roots)
        for path in roots:
            self.assertFalse(Path(path).exists(), "temporary state was not cleaned")

    def test_failure_is_not_hidden_and_does_not_skip_later_flags(self):
        """An early nonzero test or CI's || true suffix must not weaken the gate."""
        result, report, _ = self.run_runner(
            "- run: .build/debug/CowcatAI --selftest\n"
            "- run: .build/debug/CowcatAI --fail-test || true\n"
            "- run: .build/debug/CowcatAI --cancel-test\n")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(list(report), ["--selftest", "--fail-test", "--cancel-test"])
        self.assertTrue(report["--selftest"]["ok"])
        self.assertFalse(report["--fail-test"]["ok"])
        self.assertEqual(report["--fail-test"]["code"], 7)
        self.assertTrue(report["--cancel-test"]["ok"])


if __name__ == "__main__":
    unittest.main()
