"""Check the real catalog, selection boundaries and adversarial result logs, without launching the app."""
import copy
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT/"scripts/ci"), str(ROOT/"scripts")]
import baseline
import impact
import impact_run


class Selection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = impact.catalog(ROOT)
        cls.rules = impact.load(ROOT/"Config/test-impact.json")

    def select(self, *names):
        return impact.plan(names, ROOT, rules=self.rules, rows=self.rows)

    def test_rules_resolve_existing_tests_and_cover_runtime_files(self):
        paths = [str(p.relative_to(ROOT)) for d in ("TranslateHUD", "backend/src", "backend/functions")
                 for p in (ROOT/d).rglob("*") if p.is_file() and p.suffix in (".swift",".js")
                 and not set(p.relative_to(ROOT).parts).intersection(("node_modules","build",".build"))]
        self.assertTrue(paths)
        self.select(*paths)
        for spec in self.rules.values():
            self.assertFalse(set(spec.get("checks",[])) - impact.ACTIONS)
            for platform in ("client","backend"):
                for selector in spec.get(platform, []):
                    self.assertTrue(any(r["platform"] == platform and r["group"] in ("bundled","product")
                        and selector in (r["suite"], "@"+r["journey"], "@"+r["journey"]+"/"+r["suite"])
                        for r in self.rows), selector)

    def test_ui_and_language_only_one_copy_of_each_test(self):
        plan = self.select("TranslateHUD/Updates/UpdateMenu.swift", "TranslateHUD/Updates/UpdateVersion.swift",
                           "TranslateHUD/Resources/Localizable.xcstrings", "TranslateHUDTests/UpdateVersionTests.swift")
        expected = {r["suite"]+"/"+r["name"] for r in self.rows
                    if r["journey"]=="update" or r["suite"]=="InterfaceLanguageTests"}
        self.assertEqual(set(plan["client"]), expected)
        self.assertFalse(plan["backend"] or plan["checks"])

    def test_documentation_speech_and_feedback_are_independent(self):
        docs = self.select("AGENTS.md")
        self.assertEqual(docs["checks"],["docs"])
        self.assertFalse(docs["client"] or docs["backend"])
        speech = self.select("TranslateHUD/Speech/SpeechController.swift")
        self.assertEqual({k.split("/")[0] for k in speech["client"]},{"SpeechControllerTests"})
        self.assertFalse(speech["checks"] or speech["backend"])
        feedback = self.select("TranslateHUD/Trial/QuickFeedback.swift")
        self.assertNotIn("local", feedback["modules"])
        self.assertFalse(any(feedback["client"].values()))
        self.assertEqual(set(feedback["backend"]), {"quickFeedback.test.js"})
        local = self.select("TranslateHUD/Shared/LocalFailureRegression.swift")
        self.assertTrue(local["client"] and all(local["client"].values()))
        self.assertFalse(local["backend"])

    def test_scoped_samples_and_shared_classifier_do_not_duplicate_work(self):
        prefix = "TranslateHUD/Features/Screenshot/"
        edit = self.select(prefix+"ScreenshotTableEditModel.swift")
        self.assertFalse(edit["checks"])
        self.assertFalse(any(k.startswith("DirectMarkdownEditingTests/") for k in edit["client"]))
        text = prefix+"ScreenshotProseColumns.swift"
        grid = prefix+"ScreenshotGridRules.swift"
        self.assertEqual(self.select(text)["checks"], ["text"])
        self.assertEqual(self.select(grid)["checks"], ["grid","tables"])
        self.assertEqual(self.select(grid,text)["checks"], ["grid","tables","text"])
        joint = self.select(grid,text,prefix+"OCRService.swift")
        self.assertEqual(joint["checks"], ["screenshots","tables"])
        self.assertFalse(joint["backend"])

    def test_backend_alone_does_not_launch_client_or_model(self):
        plan = self.select("backend/src/usageBilling.js")
        self.assertIn("usageBilling.test.js",plan["backend"])
        self.assertFalse(plan["client"] or plan["checks"])
        plan = self.select("backend/test/emailLogin.test.js")
        self.assertEqual(set(plan["backend"]), {"emailLogin.test.js"})

    def test_unknown_empty_stale_and_unmapped_deletions_block(self):
        for paths in ([],["TranslateHUD/NewFeature/Rule.swift"],["backend/test/removed.test.js"]):
            with self.assertRaises(ValueError):
                self.select(*paths)
        for key, entry in (("client",["RemovedTests"]),("checks",["unregistered"])):
            with self.assertRaises(ValueError):
                impact.plan(["new"],ROOT,rules={"new":{"paths":["new"],key:entry}},rows=self.rows)

    def test_node_and_xctest_must_match_names_not_only_totals(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp)/"log"
            log.write_text("ok 1 - real\n# tests 1\n# pass 1\n# fail 0\n# skipped 0\n# todo 0\n# cancelled 0\n")
            self.assertEqual(impact_run.node_result(log, {"suite":["real"]}),1)
            with self.assertRaises(ValueError):
                impact_run.node_result(log, {"suite":["other"]})
            for status in ("passed","skipped","failed"):
                log.write_text(f"Test Case '-[TranslateHUDTests.Sample testA]' {status}\nExecuted 1 test, 0 failures")
                if status=="passed":
                    self.assertEqual(impact_run.client_result(log, {"Sample/testA":False}),1)
                else:
                    with self.assertRaises(ValueError):
                        impact_run.client_result(log, {"Sample/testA":False})
                with self.assertRaises(ValueError):
                    impact_run.client_result(log, {"Other/testB":False})

    def test_document_links_resolve_temp_alias_without_allowing_escape(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(impact_run.subprocess,"run") as before:
            before.return_value.returncode = 1
            parent = Path(tmp)
            tree = parent/"source"
            tree.mkdir()
            alias = parent/"alias"
            alias.symlink_to(tree,target_is_directory=True)
            (tree/"文档.md").write_text("safe")
            (tree/"index.md").write_text("[链接](文档.md)")
            impact_run.added_links(alias,"index.md","old")
            (parent/"outside.md").write_text("outside")
            for link in ("../outside.md","missing.md"):
                (tree/"index.md").write_text("[链接]("+link+")")
                with self.assertRaises(ValueError):
                    impact_run.added_links(alias,"index.md","old")

    def test_never_reuse_failed_foreign_or_different_quick_evidence(self):
        record = dict(kind="merge",revision="candidate",tree="tree")
        plan = self.select("TranslateHUD/Speech/SpeechButton.swift")
        proof = dict(tree="tree",plan=plan,scopeID=impact_run.fingerprint(plan))
        with patch.object(impact_run,"latest",return_value=("folder",proof)) as read:
            self.assertEqual(impact_run.reusable(record),("folder",proof))
            read.assert_called_once_with("quick","candidate")
            self.assertEqual(impact_run.reusable(dict(record,tree="other")), (None,{}))
            proof["plan"]["client"].clear()
            self.assertEqual(impact_run.reusable(record),(None,{}))
            read.side_effect=ValueError("failed")
            self.assertEqual(impact_run.reusable(record),(None,{}))

    def test_scoped_baselines_retain_missing_cases_and_ignore_unrelated_failures(self):
        frozen = dict(platform=["OS","cpu"], references=dict(tiers="a",table="b",evidence="c",other="d"),
            cases={k:dict(id=k+"-01",tier="P0",signature=k,ms=1,calls=0,checks={"class":True})
                   for k in ("text","table","evidence","other")})
        before = copy.deepcopy(frozen)
        text = baseline.fixed_subset(frozen,["text"])
        table = baseline.fixed_subset(frozen,["table"])
        self.assertEqual(set(table["cases"]),{"table","evidence"})
        self.assertEqual(set(text["cases"]),{"text"})
        self.assertEqual(frozen,before)
        changed = copy.deepcopy(table)
        changed["cases"]["evidence"]["checks"]["class"]=False
        self.assertTrue(baseline.compare(table,changed)["regressions"])
        del changed["cases"]["evidence"]
        with self.assertRaises(ValueError):
            baseline.compare(table,changed)
        with self.assertRaises(ValueError):
            baseline.fixed_subset(frozen,[])
