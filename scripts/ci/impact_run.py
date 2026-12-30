"""Run scoped checks on a single exported commit. No network writes or publishing."""
from collections import Counter
from contextlib import nullcontext
import importlib
import shutil
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import unquote, urlsplit
import xml.etree.ElementTree as ET

import artifacts
import checks
import impact
from common import (assert_source, build_id, checked_source, fingerprint, head, latest, load, local_config,
                    make_run, python, root, run_step, sha, state, write)
from privacy import git
from testhost import verify

TOOLS = {
    "hooks": ("test_local_ci.py", "test_impact*.py", "test_artifacts.py"),
    "backend-gate": ("test_backend_gate.py",),
    "release-gate": ("test_release_gate.py",),
    "lab": ("test_lab.py",),
}


def node_result(log, suites):
    total = checks.validate_test_log("backend", log)
    passed = re.findall(r"^ok \d+ - (.+)$", log.read_text(), re.M)
    expected = [name for names in suites.values() for name in names]
    if not expected or len(expected) != total or Counter(passed) != Counter(expected):
        raise ValueError("后端实际执行名单与选测计划不符")
    return total


def client_result(log, methods):
    expected = {key:dict(local=value) for key,value in methods.items()}
    actual = importlib.import_module("test-groups").apple_result(log, expected, require_local=True)
    if not actual or set(actual.values()) != {"passed"}:
        raise ValueError("选中的客户端测试有失败或跳过")
    return len(actual)


def added_links(tree, name, base):
    tree = tree.resolve(strict=True)  # macOS can expose the same temporary directory via /var and /private/var.
    pattern = r"(?<!!)\[[^\]\n]+\]\(([^()\s]+)\)"
    before = subprocess.run(["git", "show", base+":"+name], capture_output=True)
    prior = set(re.findall(pattern, before.stdout.decode(errors="replace"))) if not before.returncode else set()
    for link in set(re.findall(pattern, (tree/name).read_text())) - prior:
        ref = urlsplit(link)
        if ref.scheme or not ref.path or ref.path.startswith("/"):
            continue
        target = ((tree/name).parent/unquote(ref.path)).resolve()
        if not target.is_relative_to(tree) or not target.exists():
            raise ValueError(f"新增文档链接无效 {name} → {ref.path}")


def static_files(tree, paths, base, jobs):
    for name in paths:
        file = tree/name
        if not file.is_file():
            continue
        if "docs" in jobs and file.suffix == ".md" and (name.startswith("docs/") or "/" not in name):
            added_links(tree, name, base)
        if "web" in jobs and name.startswith("website/"):
            if file.suffix == ".html" and not re.search(r"<title\b[^>]*>[^<]+</title>", file.read_text(), re.I):
                raise ValueError(f"网页标题缺失 {name}")
            if file.suffix in (".xml", ".svg"):
                ET.parse(file)
            if not file.stat().st_size and file.name != ".nojekyll":
                raise ValueError(f"网站文件为空 {name}")
        if "syntax" in jobs or "web" in jobs and name.startswith("website/"):
            if file.suffix == ".py":
                compile(file.read_bytes(), name, "exec")
            elif file.suffix == ".json":
                load(file)
            elif file.suffix in (".js", ".mjs", ".cjs"):
                subprocess.run(["node","--check",file],check=True)
            elif file.suffix == ".sh":
                subprocess.run(["bash","-n",file],check=True)
            elif file.suffix == ".swift" and name.startswith("scripts/"):
                subprocess.run(["swiftc","-parse",file],check=True)


def run_tools(run, jobs, pending):
    actions = {
        "inventory": python("test-journeys") + ["summary"],
        "grouping": python("test-grouping-checks"),
        "consistency": python("check-release-consistency") + (["--pre-package"] if pending else []),
        "release-tools": python("test-release-consistency"),
        "updates": ["bash","scripts/test-update-appcast.sh"],
    }
    for action, command in actions.items():
        if action in jobs:
            run(action, command, unittest=action in ("grouping", "release-tools"))
    for job, patterns in TOOLS.items():
        if job in jobs:
            for pattern in patterns:
                run(Path(pattern).stem.rstrip("*"), [sys.executable, "-B", "-m", "unittest", "discover",
                    "-s", "scripts/ci_tests", "-p", pattern], unittest=True)


def sample_results(run, path, report, jobs, product, samples):
    def evidence(key):
        item = path/key
        report["evidence"][key] = sha(item)
        return load(item)
    common = ["--root", samples, "--xctestrun", product]
    for name, command in (("tables", python("test-table-fixtures")),
                          ("golden", python("test-history") + ["--golden-cases", samples/"docs/翻译失败黄金测试集/cases.json"])):
        if name not in jobs:
            continue
        step = run(name, command + common + ["--output", path/name], native=True)
        data = evidence(name+"/summary.json")
        if data["status"] != "PASS" or len(data["results"]) != 5 or (
            name == "tables" and set(data["results"].values()) != {"PASS"}
            or name == "golden" and data["onlineRequests"] != 0):
            raise ValueError(f"{name} 执行不完整")
        step["passed"] = len(data["results"])
    if not jobs & {"text", "grid", "screenshots"}:
        return
    import baseline
    groups = None if "screenshots" in jobs else sorted(
        key for key, job in (("text","text"), ("table","grid")) if job in jobs)
    folder = path/"screenshots"
    cmd = (python("ci/impact_run") + ["fixed", *groups] if groups else python("test-screenshot-regression"))
    run("screenshots", cmd + common + ["--run", folder], native=True)
    result = evidence("screenshots/summary.json")
    if (result["status"] != "COMPLETE" or result["ready"] != result["count"]
            or not result["checks"] or not all(v is True for v in result["checks"].values())):
        raise ValueError("所选截图未完成或质量未通过")
    data = baseline.snapshot(folder, folder, samples, fixed_groups=groups)
    comparison = baseline.compare_both(data, fixed_groups=groups)
    write(path/"comparison.json", comparison)
    evidence("comparison.json")
    report.update(baselineIDs=comparison["baselineIDs"], counts=data["counts"], measured=data["timing"])
    if not comparison["passed"]:
        raise ValueError("选中截图出现退步或待复核差异，详见 comparison.json")


def reusable(record):
    """Allow only identical, successful checks from this very commit, never from a parent."""
    if record["kind"] == "merge":
        try:
            folder, receipt = latest("quick", record["revision"])
        except (OSError, ValueError, KeyError):
            return None, {}
        if (receipt.get("tree") == record["tree"] and receipt.get("plan") and
                fingerprint(receipt["plan"]) == receipt.get("scopeID")):
            return folder, receipt
    return None, {}


def run_scope(path, record):
    revision, base = record["revision"], record["base"]
    paths = impact.difference(base, revision)
    with checks.snapshot(revision) as (tree, home, env):
        scope = impact.plan(paths, tree)
        record.update(files=paths, plan=scope, scopeID=fingerprint(scope))
        impact.describe(scope)
        jobs = set(scope["checks"])
        pending = checks.pending_package(tree)
        record["pendingPackage"] = pending
        if pending:
            env["TRANSLATEHUD_CI_PRE_PACKAGE"] = "1"
        env["CLANG_MODULE_CACHE_PATH"] = str(tree.parent/"modules")

        previous, quick = reusable(record)
        prior = {s["name"]:s for s in quick.get("steps", [])}
        same = {key for key in ("client", "backend") if scope[key] and
                scope[key] == quick.get("plan",{}).get(key) and key in prior}
        if jobs & (impact.SAMPLES | {"build"}) or "build" not in prior:
            same.discard("client")

        def run(name, command, *, native=False, unittest=False, cwd=tree):
            if name in prior and (unittest or name in same or name=="build" and "client" in same):
                log = name+".log"
                if prior[name]["code"] or quick["evidence"].get(log) != prior[name]["digest"]:
                    raise ValueError("提交快检日志不完整")
                shutil.copyfile(previous/log, path/log)
                if sha(path/log) != prior[name]["digest"]:
                    raise ValueError("复用期间快检日志变化")
                step = dict(prior[name], reusedFrom=sha(previous/"report.json"))
            else:
                step = run_step(path, name, command, cwd, env=None if native else env,
                                timeout=3600 if native else 240)
            record["steps"].append(step)
            if step["code"]:
                raise ValueError(f"{name} 未通过，详见 {name}.log")
            if unittest:
                step["passed"] = checks.validate_test_log(name, path/(name+".log"))
            if name not in ("client","backend","screenshots","tables","golden"):
                print(name, "复用同提交记录" if "reusedFrom" in step else "通过",
                      step.get("passed",""), flush=True)
            return step

        run("diff", ["git","diff","--check",base,revision,"--"], cwd=root())
        static_files(tree, paths, base, jobs)
        run_tools(run, jobs, pending)
        if scope["backend"]:
            import backend
            if "backend" not in same:
                backend.install_locked(tree/"backend", home)
            files = ["backend/test/"+name for name in scope["backend"]]
            step = run("backend", ["node","--test","--test-reporter=tap",*files])
            step["passed"] = node_result(path/"backend.log", scope["backend"])
        samples = None
        if jobs & impact.SAMPLES:
            directory = local_config().get("trusted",{}).get(str(root()),{}).get("samples")
            if not directory:
                raise ValueError("本次选测需要本机样本，请先登记样本目录")
            samples = Path(directory).resolve(strict=True)
        if scope["client"] or samples or "build" in jobs:
            work = tree.parent/"test"
            run("build", python("ci/impact_run")+["build",work,str(int(any(scope["client"].values())))],native=True)
            if "client" in same:
                record.update(host=quick["host"], buildID=quick["buildID"])
                product = None
            else:
                product, = (work/"DerivedData/Build/Products").glob("*.xctestrun")
                record.update(host=verify(product), buildID=build_id(product))
            if scope["client"]:
                filters = ["-only-testing:TranslateHUDTests/"+k for k in scope["client"]]
                session = (nullcontext([]) if "client" in same
                           else artifacts.execution(path/"client.xcresult"))
                with session as outputs:
                    step = run("client", ["xcodebuild","test-without-building","-xctestrun",str(product),
                        "-destination","platform=macOS","-parallel-testing-enabled","NO",*outputs,*filters],native=True)
                    sys.path.insert(0, str(tree/"scripts"))
                    try:
                        step["passed"] = client_result(path/"client.log", scope["client"])
                        if "client" not in same:
                            artifacts.mark_quick(path, record)
                    finally:
                        sys.path.pop(0)
            if samples:
                sample_results(run, path, record, jobs, product, samples)
        for step in record["steps"]:
            if step["name"] in ("client","backend","tables","golden","screenshots"):
                print(step["name"], "复用同提交记录" if "reusedFrom" in step else "通过",
                      step.get("passed",record.get("counts",{}).get("images","")), flush=True)
    if record["kind"] == "merge":
        assert_source(record)
        if impact.main_base(revision) != base or record["pendingPackage"]:
            raise ValueError("主线发生变化或仍待公证，不能放行")
    elif head() != revision:
        raise ValueError("选测期间提交已变化")


def execute(merge):
    source = checked_source() if merge else dict(revision=head(), tree=git("rev-parse","HEAD^{tree}").decode().strip())
    base = (impact.main_base if merge else impact.parent)(source["revision"])
    result = make_run("merge" if merge else "quick", dict(source, base=base), run_scope)
    if artifacts.MARK in result[1]:
        artifacts.maintain(state())
    return result


def fixed(args, shots):
    """Only render and export the requested groups. Full regression uses its own entry."""
    tiers = importlib.import_module("verify-screenshot-tiers")
    local = importlib.import_module("score-local-ocr")
    samples = tiers.verify(args.root, groups=args.groups)
    folder = args.run
    folder.mkdir()
    checks = {}
    for group in args.groups:
        name, version, count = tiers.GROUPS[group]
        directory = args.root/name
        manifest = directory/version/"图片清单与哈希.json"
        shots.export(args.xctestrun, folder/group, directory, manifest)
        result = local.evaluate(manifest,directory,folder/group/"ocr")
        shots.write(folder/(group+"-local.json"),result)
        checks[group] = len(result["cases"]) == count
    tier = tiers.report_for(samples, {g:folder/g/"ocr" for g in args.groups})
    shots.write(folder/"tier.json", tier)
    extra = 0
    if "text" in args.groups:
        checks["ordinaryTextNoFalseTable"] = not tier["ordinaryText"]["falseTables"]
    if "table" in args.groups:
        result = importlib.import_module("score-screenshot-tables").evaluate(args.root, folder/"table/ocr")
        shots.write(folder/"quality.json",result)
        quality = result["summary"]
        checks["primaryTableRateAbove90"] = quality["primary"]["passed"]*10 > quality["count"]*9
        extra = len(shots.table_evidence(folder, args.xctestrun, {x["sha256"] for x in samples}, checks)["cases"])
    shots.write(folder/"summary.json", dict(status="COMPLETE", groups=args.groups, count=len(samples)+extra,
                ready=tier["all"]["count"]+extra, checks=checks))
    if not all(checks.values()):
        raise ValueError("所选截图不达标")


if __name__ == "__main__":
    # Run build and sample tools from the archive, never from uncommitted source.
    import argparse
    sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
    shots = importlib.import_module("test-screenshot-regression")
    if sys.argv[1] == "build":
        work = Path(sys.argv[2])
        work.mkdir()
        try:
            shots.build(work, include_local=sys.argv[3]=="1")
        finally:
            for log in sorted(work.glob("*.log")):
                print(log.read_text(errors="replace"))
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("groups", nargs="+", choices=("text","table"))
        for field in ("root","run","xctestrun"):
            parser.add_argument("--"+field, required=True, type=Path)
        fixed(parser.parse_args(sys.argv[2:]), shots)
