#!/usr/bin/env python3
"""Offline contract checks for the test runner itself. Never invoke Xcode or a provider."""
import argparse
import importlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

groups = importlib.import_module("test-groups")


class GroupingChecks(unittest.TestCase):
    def setUp(self):
        self.methods, self.backend = groups.catalog()

    def test_mixed_suites_keep_their_daily_assertions(self):
        for suite in ("ScreenshotVisionTableTests", "TranslationReliabilityTests",
                      "LocalFailureReplayTests", "DirectMarkdownEditingTests"):
            modes = {item["group"] for k, item in self.methods.items() if k.startswith(suite + "/")}
            self.assertIn("product", modes)
            self.assertTrue(modes.intersection({"diagnostic", "external"}))
        self.assertEqual(set(self.backend), {p.name for p in (groups.ROOT / "backend/test").glob("*.test.js")})

    def test_one_diagnostic_cannot_enable_a_different_probe(self):
        entry = next(v for v in self.methods.values() if v.get("key") == "ocr-dump")
        supplied = {groups.PREFIX + k: "value" for k in entry["inputs"] + ["PANEL_OBSERVATION"]}
        with patch.dict(os.environ, supplied, clear=True):
            self.assertEqual(groups.child_env(self.methods, {}), {})
            env = groups.child_env(self.methods, entry)
            self.assertEqual(set(env), {groups.PREFIX + k for k in entry["inputs"]})
        with patch.dict(os.environ, {}, clear=True), self.assertRaises(ValueError):
            groups.child_env(self.methods, entry)

    def test_empty_incomplete_duplicate_and_unexpected_runs_fail(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "run.log"
            first = "Test Case '-[TranslateHUDTests.A testOne]' passed (0.1 seconds).\n"
            second = first.replace("testOne", "testTwo")
            expected = {"A/testOne": {"local": False}, "A/testTwo": {"local": True}}
            for text in ("", first, first + first, first + second.replace("Two", "Other")):
                path.write_text(text + "Executed 2 tests, with 0 failures\n")
                with self.assertRaises(ValueError):
                    groups.apple_result(path, expected, require_local=True)
            path.write_text(first + "Executed 1 test, with 0 failures\n")
            self.assertEqual(groups.apple_result(path, expected), {"A/testOne": "passed"})
            path.write_text(first + second.replace("passed", "failed") + "Executed 2 tests, with 1 failure\n")
            self.assertEqual(groups.apple_result(path, expected)["A/testTwo"], "failed")

    def test_no_personal_archive_does_not_launch_a_replay_or_count_as_pass(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            args = argparse.Namespace(action="failure-history", output=root / "run", xctestrun=None)
            with patch.object(Path, "home", return_value=root), patch("subprocess.run") as execute:
                with self.assertRaisesRegex(ValueError, "未启动回放"):
                    groups.execute(args, self.methods, self.backend)
                execute.assert_not_called()
            result = json.loads((args.output / "summary.json").read_bytes())
            self.assertEqual(result["status"], "NO_SAMPLES")
            self.assertEqual(result["client"], {})

    def test_missing_or_unverified_recording_cannot_be_replayed(self):
        history = importlib.import_module("test-history")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "cases.json"
            for cases in ([], [dict(id="RP-15", input={}, recordedResponse={})]):
                path.write_text(json.dumps(dict(cases=cases)))
                with self.assertRaises(ValueError):
                    history.recordings(path, path.parent)

    def test_backend_skips_and_empty_suites_cannot_pass(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "run.tap"
            for log in ("", "# tests 0\n# pass 0", "# tests 2\n# pass 1\n# skipped 1"):
                path.write_text(log)
                with self.assertRaises(ValueError):
                    groups.node_result(path)


if __name__ == "__main__":
    unittest.main()
