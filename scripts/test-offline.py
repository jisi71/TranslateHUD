#!/usr/bin/env python3
"""发布候选的离线自动检查。继续收集独立组的结果，任何必测组不通过均返回非零。"""
import argparse
import hashlib
import importlib
import json
import os
from pathlib import Path
import subprocess
import sys

base = importlib.import_module("test-screenshot-regression")
sys.path.insert(0, str(Path(__file__).resolve().parent/"ci"))
from common import build_id


def main():
    os.umask(0o077)
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--root", type=Path, required=True)
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--golden-cases", type=Path)
    p.add_argument("--xctestrun", type=Path, help="复用同一份测试构建，省略时生成标准测试构建")
    p.add_argument("--require-local", action="store_true", help="要求本机条件编译的测试也在构建中")
    args = p.parse_args()
    run = args.output.resolve()
    root = args.root.resolve()
    golden = args.golden_cases.resolve() if args.golden_cases else root / "docs/翻译失败黄金测试集/cases.json"
    run.mkdir(parents=True, exist_ok=False)
    report = dict(status="INCOMPLETE", checks={}, scope="仅离线自动检查。真实模型、实机、签名及上线另行验收。")

    def check(name, script, *options):
        cmd = [sys.executable, "-B", base.SCRIPTS / script, *options]
        print("开始", name, flush=True)
        with (run / (name + ".log")).open("xb") as log:
            result = subprocess.run(cmd, cwd=base.PROJECT, stdout=log, stderr=subprocess.STDOUT)
        report["checks"][name] = result.returncode
        print(name, "通过" if not result.returncode else f"阻断，见 {name}.log", flush=True)

    try:
        build = args.xctestrun.resolve() if args.xctestrun else base.build(run, include_local=args.require_local)
        report["isolatedHost"] = base.verify_test_host(build)
        report["buildOrigin"] = "external" if args.xctestrun else "fresh"
        report["localChecksRequired"] = args.require_local
        report["xctestrunSHA256"] = hashlib.sha256(build.read_bytes()).hexdigest()
        if not args.xctestrun:
            report["buildID"] = build_id(build)
        report["revision"] = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=base.PROJECT, text=True).strip()
        report["trackedChanges"] = bool(subprocess.check_output(
            ["git", "status", "--porcelain", "--untracked-files=normal"], cwd=base.PROJECT))
        shared = ["--xctestrun", build]
        local = ["--require-local"] if args.require_local else []
        check("daily", "test-groups.py", "daily", *local, *shared, "--output", run / "daily")
        check("inventory", "test-journeys.py", "--daily", run / "daily")
        check("screenshots", "test-groups.py", "screenshots", "--root", root, *shared, "--output", run / "screenshots")
        check("tables", "test-table-fixtures.py", "--root", root, *shared, "--output", run / "tables")
        check("golden", "test-history.py", "--root", root, "--golden-cases", golden, *shared, "--output", run / "golden")
        if not args.xctestrun and report["buildID"] != build_id(build):
            raise ValueError("测试期间客户端或测试程序发生改变")
        report["status"] = "BLOCKED" if any(report["checks"].values()) else "PASS"
    finally:
        base.write(run / "summary.json", report)
        print(report["status"], run / "summary.json", report["scope"])
    return int(report["status"] != "PASS")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
