"""Quick checks use a snapshot of the commit. Full checks use a fresh local build."""
from contextlib import contextmanager
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tarfile
import tempfile
import xml.etree.ElementTree as ET
from testhost import verify as verify_test_host

from common import (assert_source, build_id, checked_source, head, latest, load, make_run,
                    python, root, run_step, sha)
from privacy import check_paths, git


def pending_package(tree):
    item = ET.parse(tree/"appcast.xml").find("./channel/item")
    build = re.search(r'^\s*CURRENT_PROJECT_VERSION:\s*["\x27]?(\d+)', (tree/"project.yml").read_text(), re.M)
    if not build or item is None:
        return False
    previous = item.findtext("{*}version","")
    if not previous or not previous.isdigit() or int(build[1]) <= int(previous):
        return False
    if git("show","origin/main:appcast.xml") != (tree/"appcast.xml").read_bytes():
        raise ValueError("待发布资料必须保留主线原有订阅，不能伪造候选订阅")
    return True


def validate_test_log(name, logfile):
    text = logfile.read_text(errors="replace")
    if name == "backend":
        counts = {k: int(v) for k, v in re.findall(
            r"^# (tests|pass|fail|skipped|todo|cancelled) (\d+)$", text, re.M)}
        if set(counts) != {"tests", "pass", "fail", "skipped", "todo", "cancelled"} or not counts["tests"]:
            raise ValueError("后端测试缺少有效统计")
        if counts["pass"] != counts["tests"] or any(counts[k] for k in ("fail", "skipped", "todo", "cancelled")):
            raise ValueError("后端测试存在未通过项")
        return counts["pass"]
    m = re.search(r"^Ran ([1-9]\d*) tests? in ", text, re.M)
    if not m or not text.strip().endswith("\nOK"):
        raise ValueError(f"{name} 缺少有效结果或存在跳过")
    return int(m[1])


@contextmanager
def snapshot(commit):
    """Use only committed files, even when a worktree contains other edits."""
    check_paths(git("ls-tree", "-r", "--name-only", "-z", commit))
    with tempfile.TemporaryDirectory() as temporary:
        base = Path(temporary)
        home, tree = base/"home", base/"source"
        home.mkdir()
        tree.mkdir()
        archive = base/"source.tar"
        subprocess.run(["git", "archive", "--format=tar", "-o", archive, commit], check=True)
        with tarfile.open(archive) as stream:
            if not all(x.isfile() or x.isdir() for x in stream):
                raise ValueError("快检不能安全提取链接或特殊文件")
            stream.extractall(tree, filter="data")
        env = dict(PATH=os.environ["PATH"], HOME=str(home), TMPDIR=temporary,
                   LANG="en_US.UTF-8", CI="true", PYTHONDONTWRITEBYTECODE="1")
        yield tree, home, env


def run_quick(path, rec):
    import backend
    commit = rec["revision"]
    with snapshot(commit) as (tree, home, env):
        base = tree.parent
        files = sorted((tree/"backend/test").glob("*.test.js"))
        if not files:
            raise ValueError("后端测试清单为空")
        pending = pending_package(tree)
        rec["pendingPackage"] = pending
        if pending:
            env["TRANSLATEHUD_CI_PRE_PACKAGE"] = "1"
        # Use the pinned quota tokenizer, never a developer's global modules.
        backend.install_locked(tree/"backend", home)
        actions = {
            "backend": ["node", "--test", "--test-reporter=tap", *files],
            "consistency": python("check-release-consistency") + (["--pre-package"] if pending else []),
            "release-tests": python("test-release-consistency"),
            "group-tests": python("test-grouping-checks"),
            "inventory": python("test-journeys") + ["summary"],
            "ci-tests": [sys.executable, "-B", "-m", "unittest", "discover", "-s", "scripts/ci_tests"],
        }
        # This script changes TeamID temporarily. It must run only in the exported snapshot.
        actions["updates"] = ["bash","scripts/test-update-appcast.sh"]
        env["CLANG_MODULE_CACHE_PATH"] = str(base/"modules")
        errors = []
        for name, cmd in actions.items():
            step = run_step(path, name, cmd, tree, env=env, timeout=180)
            rec["steps"].append(step)
            if not step["code"] and name not in {"inventory", "consistency", "updates"}:
                try:
                    step["passed"] = validate_test_log(name, path/(name+".log"))
                except ValueError as error:
                    errors.append(str(error))
                    step["code"] = 1
            print(name, "失败" if step["code"] else "通过", step.get("passed", ""), flush=True)
        if errors:
            raise ValueError("，".join(errors))
        if head() != commit:
            raise ValueError("执行期间提交已改变")


def release_precheck():
    return make_run("quick", {"revision": head(), "tree": git("rev-parse","HEAD^{tree}").decode().strip()}, run_quick)


def validate_offline(folder, revision):
    summary = load(folder/"summary.json")
    if (summary.get("status") != "PASS" or summary["revision"] != revision
            or summary["trackedChanges"] is not False or summary.get("buildOrigin") != "fresh"
            or summary.get("localChecksRequired") is not True
            or summary["checks"] != dict(daily=0, inventory=0, screenshots=0, tables=0, golden=0)):
        raise ValueError("离线汇总、提交或构建不匹配")
    daily = load(folder/"daily/summary.json")
    shots = load(folder/"screenshots/summary.json")
    tables = load(folder/"tables/summary.json")
    history = load(folder/"golden/summary.json")
    if daily["errors"] or daily["notCompiled"] or not daily["client"] or set(daily["client"].values()) != {"passed"}:
        raise ValueError("日常检查不完整")
    for item in daily["backend"].values():
        if not item["tests"] or item["tests"] != item["pass"]:
            raise ValueError("后端检查不完整")
    if (shots["status"] != "COMPLETE" or shots["ready"] != shots["count"] or
            shots["combined"]["count"] != shots["count"] + shots["tableEvidence"]["count"] or
            not shots["checks"] or not all(v is True for v in shots["checks"].values())):
        raise ValueError("截图执行或质量未通过")
    if (tables["status"] != "PASS" or len(tables["results"]) != 5
            or set(tables["results"].values()) != {"PASS"} or history["status"] != "PASS"
            or history["onlineRequests"] != 0 or len(history["results"]) != 5):
        raise ValueError("表格专项或离线回包不完整")
    product, = (folder/"DerivedData/Build/Products").glob("*.xctestrun")
    if summary.get("isolatedHost") != verify_test_host(product):
        raise ValueError("没有核对测试宿主隔离")
    if sha(product) != summary["xctestrunSHA256"] or build_id(product) != summary["buildID"]:
        raise ValueError("测试构建与记录的版本不一致")
    return dict(daily=len(daily["client"]) + sum(v["pass"] for v in daily["backend"].values()),
                screenshots=shots["combined"]["count"], tables=len(tables["results"]),
                recordings=len(history["results"]), testPlan=summary["xctestrunSHA256"], buildID=summary["buildID"])


def full(samples):
    import backend, baseline
    info = checked_source()
    fast_path, fast = release_precheck()
    def worker(path, rec):
        rec["quick"] = sha(fast_path/"report.json")
        rec["pendingPackage"] = fast["pendingPackage"]
        rec["platform"] = dict(macOS=platform.mac_ver()[0], machine=platform.machine(),
                               xcode=subprocess.check_output(["xcodebuild","-version"],text=True).strip())
        offline = path/"offline"
        # No user-supplied .xctestrun. The local test host cannot record production failures.
        rec["steps"].append(run_step(path, "offline", python("test-offline") +
            ["--root", samples, "--require-local", "--output", offline], root()))
        rec["results"] = validate_offline(offline, rec["revision"])
        rec["services"] = backend.stage(path/"services", info, rec)
        data = baseline.snapshot(offline/"screenshots",offline/"screenshots",samples)
        rec["measured"] = data["timing"]
        rec["counts"] = data["counts"]
        comparison = baseline.compare_both(data)
        from common import write
        write(path/"comparison.json",comparison)
        rec["baselineIDs"] = comparison["baselineIDs"]
        rec["evidence"]["comparison.json"] = sha(path/"comparison.json")
        files = ["summary.json","daily/summary.json","inventory.log","screenshots/summary.json",
                 "screenshots/tier.json","screenshots/quality.json","tables/summary.json","golden/summary.json"]
        rec["evidence"].update({"offline/"+f: sha(offline/f) for f in files})
        assert_source(rec)
        if not comparison["passed"]:
            raise ValueError("出现单图退步或未经核对的内容变化，详见 comparison.json")
    return make_run("full", info, worker)


def validated():
    import backend, baseline
    from common import fingerprint
    source = checked_source()
    p, info = latest("full", source["revision"])
    assert_source(info)
    backend.checked_manifest(p, info)
    quick_path, _ = latest("quick", source["revision"])
    if sha(quick_path/"report.json") != info["quick"]:
        # Re-running a quick test must not hide a failure or alter a full result.
        if load(quick_path/"report.json")["tree"] != info["tree"]:
            raise ValueError("最近快检对应的源码已变更")
    if validate_offline(p/"offline", info["revision"]) != info["results"]:
        raise ValueError("离线结果不匹配")
    if info.get("baselineIDs")!={k:fingerprint(baseline.current(k)) for k in baseline.TYPES}:
        raise ValueError("基线已更新，请重新运行完整回归")
    return p, info
