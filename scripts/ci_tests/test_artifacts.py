"""Retention must never cross the boundary between scratch data and required evidence."""
from contextlib import redirect_stderr
from io import StringIO
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"ci"))
import artifacts as a


class Retention(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.state = self.base/"ci"
        idle = patch.object(a, "_open_bundle", return_value=False)
        self.busy = idle.start()
        self.addCleanup(idle.stop)
        warnings = redirect_stderr(StringIO())
        warnings.__enter__()
        self.addCleanup(warnings.__exit__, None, None, None)

    @staticmethod
    def file(path, value="evidence"):
        path.parent.mkdir(parents=True,exist_ok=True)
        path.write_text(value)
        return path

    def report(self, number, *, module="A", kind="quick", status="PASS", pending=False):
        rev = f"{number:040x}"
        run = self.state/"runs"/rev/(kind+"-job")
        bundle = run/"client.xcresult"
        self.file(bundle/"Info.plist")
        self.file(bundle/"Data/data.entry",str(number))
        log = self.file(run/"client.log")
        r = dict(revision=rev, kind=kind, status=status, pendingPackage=pending,
                 ended=f"2026-01-01T00:00:{number:02d}+00:00",
                 plan=dict(client={module+"/testA":False}), evidence={"client.log":a._hash(log)},
                 steps=[dict(name="client",code=0,passed=1)])
        with patch.object(a,"_receipt", return_value=(1,0,True)):
            a.mark_quick(run,r)
        self.file(run/"report.json", json.dumps(r))
        return run

    def test_fresh_build_only_removes_the_six_cache_types(self):
        with a.build_directory(self.base) as dd:
            cache = [self.file(dd/name/"tmp") for name in a.CACHES]
            keep = [self.file(dd/name) for name in ("Build/Products/host", "Build/ProfileData/x",
                    "Logs/Test/a.xcresult/Info.plist","SourcePackages/checkout","info.plist")]
        self.assertFalse(any(f.exists() for f in cache))
        self.assertTrue(all(f.is_file() for f in keep))

    def test_existing_build_and_failure_remain(self):
        with self.assertRaisesRegex(ValueError,"build failed"):
            with a.build_directory(self.base) as dd:
                f = self.file(dd/a.CACHES[0]/"tmp")
                raise ValueError("build failed")
        self.assertTrue(f.exists())
        with a.build_directory(self.base):
            pass
        self.assertTrue(f.exists())

    def test_pin_nested_report_and_outside_links(self):
        outside = self.file(self.base/"outside/file")
        with a.build_directory(self.base) as dd:
            (dd/"Index.noindex").symlink_to(outside.parent,target_is_directory=True)
            nested = self.file(dd/"Build/Intermediates.noindex/keep.xcresult/Info.plist")
        self.assertTrue(nested.is_file())
        self.assertTrue(outside.is_file())
        with self.assertRaises(ValueError):
            path=self.base/"alias"
            path.mkdir()
            (path/"DerivedData").symlink_to(outside.parent, target_is_directory=True)
            with a.build_directory(path):
                pass

    def test_coverage_survives_outside_disposable_workspace(self):
        bundle=self.base/"results.xcresult"
        with patch.object(a,"_receipt",return_value=(3,0,True)):
            with a.execution(bundle) as args:
                scratch=Path(args[1])
                self.assertEqual(args[0],"-derivedDataPath")
                self.assertEqual(args[2:],["-resultBundlePath",str(bundle)])
                self.file(scratch/"Build/ProfileData/Coverage.profdata")
                result=self.file(bundle/"Info.plist")
        self.assertFalse(scratch.exists())
        self.assertTrue(result.exists())
        with self.assertRaises(ValueError):
            with a.execution(bundle):
                pass

    def test_missing_coverage_skips_and_unreadable_reports_keep_scratch(self):
        for proof in ((1,0,False), (2,1,True), ValueError("missing"), OSError("reader unavailable")):
            with patch.object(a,"_receipt",side_effect=[proof]):
                with a.execution(self.base/"test.xcresult") as args:
                    f=self.file(Path(args[1])/"Build/ProfileData/x.profraw")
            self.assertTrue(f.exists())
        with self.assertRaisesRegex(RuntimeError,"test failed"):
            with a.execution(self.base/"failed.xcresult") as args:
                f=self.file(Path(args[1])/"failed.log")
                raise RuntimeError("test failed")
        self.assertTrue(f.exists())

    def test_dry_run_and_rotation_preserve_all_logs_and_last_two_by_suite(self):
        jobs=[self.report(i) for i in range(1,5)]
        other=self.report(5,module="B")
        self.assertCountEqual(a.prune(self.state),jobs[:2])
        self.assertFalse((self.state/"artifacts.lock").exists())
        self.assertTrue(all((p/"client.xcresult").is_dir() for p in jobs))
        self.assertCountEqual(a.prune(self.state,apply=True),jobs[:2])
        self.assertEqual(a.prune(self.state,apply=True),[])
        for p in jobs+[other]:
            self.assertEqual((p/"client.xcresult").exists(), p not in jobs[:2])
            self.assertTrue((p/"client.log").exists())
            self.assertTrue((p/"report.json").exists())

    def test_no_disposal_of_failed_pending_release_or_merge_records(self):
        self.report(1,status="BLOCKED")
        self.report(2,status="INCOMPLETE")
        self.report(3,pending=True)
        for i,kind in enumerate(("merge","full","native","attestation"),4):
            self.report(i,kind=kind)
        for i,kind in enumerate(("merge","full","native","attestation","release","distribution"),8):
            self.file(self.report(i).parent/(kind+".json"))
        self.report(21)
        self.report(22)
        self.assertEqual(a.prune(self.state,apply=True),[])

    def test_no_mark_on_reused_skipped_or_unverified_result(self):
        job=self.report(1)
        report=json.loads((job/"report.json").read_bytes())
        del report[a.MARK]
        for proof in ((1,1,True),(0,0,False),ValueError("missing")):
            with patch.object(a,"_receipt",side_effect=[proof]):
                a.mark_quick(job,report)
            self.assertNotIn(a.MARK, report)
        self.file(job/"report.json",json.dumps(report))
        self.report(2)
        self.report(3)
        self.assertEqual(a.prune(self.state),[])

    def test_pin_busy_and_changed_evidence(self):
        first=self.report(1)
        self.file(first/".keep")
        self.file(self.report(2)/"client.log","changed")
        self.file(self.report(3)/"client.xcresult/Data/data.entry","changed")
        fourth=self.report(4)
        self.report(5)
        self.report(6)
        self.busy.return_value=True
        self.assertEqual(a.prune(self.state,apply=True),[])
        self.busy.return_value=False
        self.assertEqual(a.prune(self.state),[fourth])
        self.file(self.state/".keep")
        self.assertEqual(a.prune(self.state,apply=True),[])

    def test_change_while_checking_open_files_prevents_deletion(self):
        first = self.report(1)
        self.report(2)
        self.report(3)
        changed = first/"client.xcresult/Data/data.entry"
        def during_check(bundle):
            self.assertEqual(bundle.parent, first)
            changed.write_text("updated while checking")
            return False
        self.busy.side_effect = during_check
        self.assertEqual(a.prune(self.state, apply=True), [])
        self.assertEqual(changed.read_text(), "updated while checking")

    def test_malformed_history_neither_breaks_cleanup_nor_counts_as_a_newer_result(self):
        jobs = [self.report(i) for i in range(1, 4)]
        for value in ([], None, {"steps": "invalid"}):
            with self.subTest(value=value):
                self.file(jobs[-1]/"report.json", json.dumps(value))
                self.assertEqual(a.prune(self.state, apply=True), [])
                self.assertTrue(all((job/"client.xcresult").is_dir() for job in jobs))

    def test_modified_newer_copy_cannot_replace_an_old_result(self):
        self.report(1)
        self.report(2)
        self.file(self.report(3)/"client.xcresult/notes.txt")
        self.assertFalse(a.prune(self.state,apply=True))

    def test_relocated_bundle_and_symlink_are_preserved(self):
        job=self.report(1)
        bundle=job/"client.xcresult"
        target=self.base/"external"
        bundle.rename(target)
        bundle.symlink_to(target,target_is_directory=True)
        self.report(2)
        self.report(3)
        self.assertFalse(a.prune(self.state,apply=True))
        self.assertTrue((target/"Data/data.entry").exists())

    def test_failure_to_remove_does_not_invalidate_receipt(self):
        self.report(1)
        self.report(2)
        self.report(3)
        with patch.object(a,"_remove",side_effect=OSError("protected")):
            a.maintain(self.state)
        self.assertEqual(len(a.prune(self.state)),1)

    def test_malformed_and_unsuccessful_xcode_record_is_rejected(self):
        bundle=self.report(1)/"client.xcresult"
        fields={"testsCount":"1","testsSkippedCount":"0","testsFailedCount":"0","errorCount":"0"}
        for field,invalid in (("errorCount","1"), ("testsFailedCount","1"),("testsCount","0")):
            metrics={k:{"_value":v} for k,v in dict(fields,**{field:invalid}).items()}
            result=dict(metrics=metrics,actions={"_values":[dict(testPlanName={"_value":"TranslateHUD"},
                        actionResult=dict(status={"_value":"succeeded"}))]})
            with patch.object(subprocess,"run",return_value=subprocess.CompletedProcess([],0,stdout=json.dumps(result))):
                with self.assertRaises(ValueError):
                    a._receipt(bundle)
