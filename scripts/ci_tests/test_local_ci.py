"""Exercise real hooks in a disposable repository and test false-positive PASS cases."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"ci"))
import attest
import checks
import common
import hooks
import impact
import impact_run
import privacy
import testhost


class LocalCI(unittest.TestCase):
    def setUp(self):
        temp=tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir,Path.cwd())
        os.chdir(temp.name)
        self.git("init","-q","-b","main")
        self.git("config","user.name","Test")
        self.git("config","user.email","test@example.invalid")
        for folder in ("表格","文字"):
            Path(folder).mkdir()
        self.save("code.txt","ok")

    def git(self,*args,ok=True):
        p=subprocess.run(["git",*args],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        if (p.returncode==0)!=ok:
            self.fail(f"{args} returned {p.returncode}: {p.stderr.decode()[:400]}")
        return p

    def save(self,filename,body):
        p=Path(filename)
        p.parent.mkdir(parents=True,exist_ok=True)
        p.write_text(body)
        self.git("add","-f","--",filename)
        self.git("commit","-q","-m","fixture")

    def test_forced_add_and_unusual_paths_are_rejected_without_displaying_content(self):
        hooks.install(Path.cwd())
        name="表格/secret\nname.png"
        Path(name).write_text("local")
        self.git("add","-f",name)
        result=self.git("commit","-m","bad",ok=False)
        self.assertNotIn(b"secret",result.stderr)
        self.assertTrue(privacy.private("docs/翻译失败黄金测试集/input"))
        self.assertTrue(privacy.private("x/LocalFailureRegression/stored.json"))
        self.assertTrue(privacy.private(".archify/flow"))
        self.assertTrue(privacy.private("job.xcresult/Data/report"))
        self.assertTrue(privacy.private("raw/validator-input.json"))
        self.assertTrue(privacy.private("config/.env.local"))
        self.assertFalse(privacy.private("backend/.env.example"))
        self.assertFalse(privacy.private("TranslateHUDTests/Fixtures/local.json"))

    def test_same_plan_with_changed_binary_cannot_reuse_validation(self):
        plan = Path("tests.xctestrun")
        plan.write_text("unchanged plan")
        host = Path("Debug/TranslateHUD.app/Contents")
        test = host/"PlugIns/TranslateHUDTests.xctest/Contents/MacOS/TranslateHUDTests"
        test.parent.mkdir(parents=True)
        (host/"MacOS").mkdir()
        (host/"MacOS/TranslateHUD").write_text("app")
        test.write_text("tests")
        first = common.build_id(plan)
        test.write_text("different")
        self.assertNotEqual(common.build_id(plan), first)
        (host/"escaped").symlink_to(Path("code.txt").absolute())
        with self.assertRaises(ValueError):
            common.build_id(plan)

    def test_host_preflight_blocks_shared_identity_stale_plan_and_real_keychain_symbols(self):
        plan = Path("app.xctestrun")
        app = Path("Debug/TranslateHUD.app/Contents")
        program = app/"MacOS/TranslateHUD"
        tests = app/"PlugIns/TranslateHUDTests.xctest/Contents/MacOS/TranslateHUDTests"
        for file in (program, tests):
            file.parent.mkdir(parents=True)
            file.write_text("test binary")
        def write(bundle, planned):
            target = dict(TestHostBundleIdentifier=planned, TestHostPath="__TESTROOT__/Debug/TranslateHUD.app",
                          TestBundlePath="__TESTHOST__/Contents/PlugIns/TranslateHUDTests.xctest")
            plan.write_bytes(plistlib.dumps(dict(TestConfigurations=[dict(TestTargets=[target])])))
            (app/"Info.plist").write_bytes(plistlib.dumps(dict(CFBundleIdentifier=bundle, CFBundleExecutable="TranslateHUD",
                                    TranslateHUDUpdatesEnabled="NO", TranslateHUDLocalFailureBuild="")))
        with patch.object(testhost.subprocess,"run") as run:
            for actual,planned in (("com.qi.TranslateHUD",testhost.HOST),(testhost.HOST,"com.qi.TranslateHUD")):
                write(actual, planned)
                with self.assertRaises(ValueError):testhost.verify(plan)
            run.assert_not_called()
            write(testhost.HOST,testhost.HOST)
            run.return_value.returncode=0
            for line in (b"",b"_SecItemCopyMatching",b"_SecItemAdd",b"_SecItemUpdate",b"_SecItemDelete"):
                run.return_value.stdout=line
                with self.assertRaises(ValueError):testhost.verify(plan)
            run.return_value.stdout=b"_objc_release"
            self.assertEqual(testhost.verify(plan),testhost.HOST)

    def test_history_rejects_a_file_even_after_later_deletion(self):
        self.save(".local-fixtures/forbidden.json","private")
        self.git("rm","-q",".local-fixtures/forbidden.json")
        self.git("commit","-q","-m","remove")
        with self.assertRaises(ValueError):
            privacy.outgoing(common.head(),"0"*40,"origin")

    def test_other_users_hooks_are_not_replaced(self):
        file=Path(".git/hooks/pre-push")
        file.write_text("external")
        with self.assertRaises(ValueError):
            hooks.install(Path.cwd())
        self.assertEqual(file.read_text(),"external")
        self.assertFalse(Path(".git/hooks/pre-commit").exists())

    def test_main_refuses_without_local_run_and_for_unregistered_worktree(self):
        line=f"refs/heads/topic {common.head()} refs/heads/main {'0'*40}"
        for trusted in (False,True):
            with self.assertRaises(ValueError):
                hooks.handle_push("origin",[line],trusted)

    def test_real_push_to_disposable_local_main_requires_exact_current_evidence(self):
        # Exercise Git's installed pre-push hook, without a GitHub account or network.
        remote = Path.cwd()/".git/target.git"
        self.git("init","-q","--bare","-b","main",str(remote))
        self.git("remote","add","origin",str(remote))
        self.git("push","-q","origin","HEAD:main")
        self.save("change.txt","test")
        hooks.install(Path.cwd())
        def push(ok):
            self.git("push","-q","origin","HEAD:main",ok=ok)
        def receipt(kind,**values):
            path=common.folder(kind,common.head())
            common.save_result(path,dict(kind=kind,status="PASS",revision=common.head(),**values))
            return common.sha(path/"report.json")
        push(False)
        receipt("quick")
        self.git("push","-q","origin","HEAD:dev")
        push(False)
        ids={}
        for role in ("release","development"):
            doc={"role":role}
            ids[role]=common.fingerprint(doc)
            folder=common.state()/"baselines"
            common.write(folder/(ids[role]+".json"),doc)
            common.write(folder/(role+".json"),dict(hash=ids[role]))
        full=receipt("full",baselineIDs=ids,pendingPackage=False)
        push(False)
        receipt("attestation",offline="older")
        push(False)
        receipt("attestation",offline=full)
        common.write(folder/"development.json",dict(hash="old"))
        push(False)
        common.write(folder/"development.json",dict(hash=ids["development"]))
        push(True)
        self.assertEqual(self.git("--git-dir="+str(remote),"rev-parse","refs/heads/main").stdout.decode().strip(),
                         common.head())
        self.git("push","-q","origin","+HEAD~1:main",ok=False)

    def test_missing_or_stale_evidence_blocks(self):
        orig=common.checked_source()
        p=common.folder("quick",orig["revision"])
        f=p/"checks.log"
        f.write_text("ok")
        receipt=dict(orig,kind="quick",status="PASS",evidence={"checks.log":common.sha(f)})
        common.save_result(p,receipt)
        common.latest("quick",orig["revision"])
        f.write_text("new")
        with self.assertRaises(ValueError):
            common.latest("quick",orig["revision"])
        self.save("version.txt","v")
        with self.assertRaises(ValueError):
            common.assert_source(orig)
        with self.assertRaises(ValueError):
            common.latest("quick",common.head())

    def test_later_failure_supersedes_prior_pass(self):
        orig=common.checked_source()
        path=common.folder("full",orig["revision"])
        common.save_result(path,dict(orig,kind="full",status="PASS"))
        with self.assertRaises(ValueError):
            common.make_run("full",orig,lambda path,receipt:None)
        self.assertTrue((path/"report.json").is_file())
        with self.assertRaises(ValueError):
            common.latest("full",common.head())

    def test_no_results_or_skips_are_not_success(self):
        file=Path("test.log")
        for text in ("", "Ran 0 tests in 0.2s\n\nOK", "Ran 4 tests in 1s\n\nOK (skipped=1)"):
            file.write_text(text)
            with self.assertRaises(ValueError):
                checks.validate_test_log("test",file)
        file.write_text("# tests 9\n# pass 9\n# fail 0\n# skipped 1\n# cancelled 0\n# todo 0")
        with self.assertRaises(ValueError):
            checks.validate_test_log("backend",file)

    def test_status_is_commit_bound_and_no_private_data_is_sent(self):
        info=common.checked_source()
        base=common.folder("full",common.head())
        common.write(base/"report.json",dict(info,internal="not public",status="PASS"))
        writes=[]
        def endpoint(path,body=None):
            if path=="branches/main":return {"commit":{"sha":common.head()}}
            if "status?" in path:return {"sha":common.head(),"statuses":list(writes)}
            if "statuses/" in path:
                writes.append(body)
                return body
            return {"sha":common.head()}
        with patch.object(attest,"validated",return_value=(base,info)),patch.object(attest,"api",side_effect=endpoint):
            attest.submit()
            attest.submit()
        self.assertEqual(writes,[{"context":attest.CONTEXT,"state":"success"}])

    def test_no_status_when_validation_fails(self):
        with patch.object(attest,"api") as api:
            with self.assertRaises(ValueError):
                attest.submit()
            api.assert_not_called()

    def test_merge_uses_all_changes_and_both_rename_paths(self):
        self.save("TranslateHUD/Speech/First.swift", "one")
        base = common.head()
        self.git("update-ref", "refs/remotes/origin/main", base)
        self.git("mv", "TranslateHUD/Speech/First.swift", "readme.md")
        self.git("commit","-qm","rename")
        self.save("docs/note.md","two")
        tip = common.head()
        self.assertEqual(impact.difference(impact.parent(tip),tip),["docs/note.md"])
        self.assertEqual(impact.difference(impact.main_base(tip),tip),
                         ["TranslateHUD/Speech/First.swift","docs/note.md","readme.md"])
        self.git("update-ref", "refs/remotes/origin/main", tip)
        with self.assertRaises(ValueError):
            impact.main_base(tip)

    def test_scoped_main_push_and_status_without_any_full_receipt(self):
        # All code, remotes and data here live in the disposable repo.
        source = Path(__file__).resolve().parents[2]
        shutil.copytree(source/"scripts/ci", "scripts/ci", ignore=shutil.ignore_patterns("__pycache__"))
        shutil.copyfile(source/"scripts/local-ci.py", "scripts/local-ci.py")
        Path("Config").mkdir()
        shutil.copyfile(source/"Config/test-impact.json", "Config/test-impact.json")
        Path("project.yml").write_text("CURRENT_PROJECT_VERSION: 1\n")
        Path("appcast.xml").write_text("<rss><channel><item><version>1</version></item></channel></rss>")
        self.git("add","-f","scripts","Config","project.yml","appcast.xml")
        self.git("commit","-qm","ci")
        remote = Path.cwd()/".git/target.git"
        self.git("init","-q","--bare","-b","main",str(remote))
        self.git("remote","add","origin",str(remote))
        self.git("push","-q","origin","HEAD:main")
        hooks.install(Path.cwd())
        base = common.head()
        self.save("docs/first.md","first")
        previous = common.head()
        self.save("docs/second.md","second")
        tip = common.head()
        _, quick = common.latest("quick",tip)
        self.assertEqual(quick["files"],["docs/second.md"])
        self.assertEqual(quick["plan"]["checks"],["docs"])
        self.git("push","-q","origin","HEAD:dev")
        self.git("push","-q","origin","HEAD:main",ok=False)
        self.assertFalse((common.state()/"runs"/tip/"full.json").exists())
        path, run = impact_run.execute(True)
        self.assertEqual(run["files"],["docs/first.md","docs/second.md"])
        self.assertEqual(run["base"],base)
        with self.assertRaises(ValueError):
            checks.validated()
        with self.assertRaises(ValueError):
            hooks.module_receipt(tip,previous)
        self.git("push","-q","origin","HEAD:main",ok=False)
        writes=[]
        public=previous
        def endpoint(path, body=None):
            if path=="branches/main":
                return {"commit":{"sha":public}}
            if "status?" in path:
                return {"sha":tip,"statuses":list(writes)}
            if "statuses/" in path:
                writes.append(body)
                return body
            return {"sha":tip}
        with patch.object(attest,"api",side_effect=endpoint):
            with self.assertRaisesRegex(ValueError,"远端主线"):
                attest.submit()
            self.assertEqual(writes,[])
            public=base
            attest.submit()
            self.assertEqual(writes,[{"context":attest.CONTEXT,"state":"success"}])
        oldlog = (path/"diff.log").read_bytes()
        (path/"diff.log").write_bytes(b"changed")
        self.git("push","-q","origin","HEAD:main",ok=False)
        (path/"diff.log").write_bytes(oldlog)
        self.git("push","-q","origin","HEAD:main")
        self.assertEqual(self.git("--git-dir="+str(remote),"rev-parse","refs/heads/main").stdout.decode().strip(),tip)
        self.save("appcast.xml","<rss><channel><item><version>1</version></item></channel></rss>\n")
        # Even a successful module receipt with the right tree cannot authorize a feed.
        updated = common.head()
        fake = common.folder("merge",updated)
        (fake/"diff.log").write_bytes(oldlog)
        common.save_result(fake,dict(run,revision=updated,tree=common.checked_source()["tree"],
                                     base=tip,files=["appcast.xml"]))
        with self.assertRaisesRegex(ValueError,"发布订阅"):
            hooks.module_receipt(updated,tip)
        self.git("push","-q","origin","HEAD:main",ok=False)
