#!/usr/bin/env python3
"""Build, replay and verify local service packages. Never upload or switch a route."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent/"ci"))
from common import (assert_source, checked_source, latest, make_run, root, sha, load, fingerprint)
import backend
import checks


def compare(args):
    full, run = checks.validated()
    manifest = backend.checked_manifest(full, run)
    info = checked_source()

    def worker(path, report):
        report["full"] = sha(full/"report.json")
        report["packages"] = run["services"]
        report["baselines"] = {}
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            orig, staged = tmp/"reference", tmp/"candidate"
            for role, filename in ((backend.ACCOUNT, args.account), (backend.WORKER, args.worker)):
                digest = manifest["targets"][role]["baselineSHA256"]
                backend.extract_verified(filename, digest, orig/role)
                report["baselines"][role] = digest
            backend.unpack(full/"services", staged, manifest)
            report["passed"] = backend.test_packages(path, report, staged, tmp, orig)
        assert_source(info)
        print("线上基线与候选包离线对照通过", report["passed"])

    make_run("backend-compare", info, worker)


def verify():
    full, run = checks.validated()
    manifest = backend.checked_manifest(full, run)
    return full, run, manifest


def report(args):
    """No human approval is inferred from unit tests or a readiness report."""
    from release import verify_model
    from common import local_config
    full, run, manifest = verify()
    revision = run["revision"]
    native, client = latest("native", revision)
    compared, parity = latest("backend-compare", revision)
    if (sha(full/"report.json") != client["offline"] or client["offline"] != parity["full"]
            or run["services"] != parity["packages"]):
        raise ValueError("基线回放、原始复跑和服务包须来自同一轮完整验证")
    samples = Path(local_config()["trusted"][str(root())]["samples"])
    model_report = load(args.model)
    verify_model(model_report, revision, samples/"docs/翻译失败黄金测试集/cases.json")
    backend.verify_comparison(args.ab, manifest, run, model_report)
    evidence = {"revision": revision, "tree": run["tree"], "native": sha(native/"report.json"),
                "full": client["offline"], "parity": sha(compared/"report.json"),
                "manifest": run["services"], "model": sha(args.model), "comparison": sha(args.ab)}
    print(json.dumps(dict(**evidence, targets=manifest["targets"], artifacts=manifest["artifacts"],
                          packages=str(full/"services"), offlineChecks=parity["passed"],
                          evidenceID=fingerprint(evidence), status="READY_FOR_SERVICE_REVIEW",
                          deployed=False, pending=["实机与服务对照复核", "检查当前生产包、账号、路由和回退配置", "独立发布授权"]),
                     ensure_ascii=False, indent=2))


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("stage", help="仅在本机生成和验证双入口候选，不能发布")
    sub.add_parser("verify", help="校验当前完整回归中封存的两份包")
    ab = sub.add_parser("compare", help="仅在本机回放已核对的两份线上包与候选包")
    ab.add_argument("--worker", type=Path, required=True)
    ab.add_argument("--account", type=Path, required=True)
    review = sub.add_parser("report", help="核对正式评估前的测试记录与候选摘要")
    review.add_argument("--model", type=Path, required=True)
    review.add_argument("--ab", type=Path, required=True, help="同一提交两套本机服务的真实配对结果 ab.json")
    args = parser.parse_args()
    if root() != Path(__file__).resolve().parents[1]:
        raise ValueError("必须在对应的工作区内执行")
    os.chdir(root())
    if args.command == "compare":
        compare(args)
    elif args.command == "stage":
        info = checked_source()

        def worker(path, rec):
            rec["services"] = backend.stage(path/"services", info, rec)

        path, _ = make_run("backend-stage", info, worker)
        print("开发候选，正式核对使用 full 的双包", path/"services")
    elif args.command == "verify":
        path, _, manifest = verify()
        print(json.dumps({"path": str(path/"services"), **manifest}, ensure_ascii=False, indent=2))
    else:
        report(args)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        sys.exit("未放行。" + str(exc))
