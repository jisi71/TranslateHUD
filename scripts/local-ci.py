#!/usr/bin/env python3
"""TranslateHUD local CI. Network writes require the separate attest command."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent/"ci"))
from common import head, latest, local_config, root, state
from privacy import staged, outgoing, git
import artifacts
import checks
import impact
import impact_run
import hooks


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action",required=True)
    install = sub.add_parser("install", help="安装本机 Git 检查，登记当前工作目录")
    install.add_argument("--samples", type=Path, required=True)
    sub.add_parser("privacy", help="检查暂存区与待同步历史")
    plan = sub.add_parser("plan", help="预览工作区或最近提交所需的模块测试，不执行")
    plan.add_argument("--merge", action="store_true", help="按相对 origin/main 的累计改动预览")
    sub.add_parser("quick", help="只测试当前提交改到的模块，使用导出快照")
    sub.add_parser("merge", help="验证主线到当前提交所涉及的模块，不合并或推送")
    full = sub.add_parser("full", help="干净构建并执行五组离线回归")
    full.add_argument("--samples",type=Path)
    sub.add_parser("artifacts", help="只看可回收的旧成功快检包，不删除")
    sub.add_parser("status", help="查看当前提交的实际结果")
    sub.add_parser("attest", help="显式将本机检查状态写入已同步的 GitHub 提交")
    args = parser.parse_args()
    if root().resolve() != Path(__file__).resolve().parents[1]:
        raise ValueError("工作目录与命令所在项目不同")
    os.chdir(root())
    if args.action == "install":
        hooks.install(args.samples)
    elif args.action == "privacy":
        staged()
        outgoing(head(),"0"*40,"origin")
        print("已检查当前提交、未同步历史和暂存路径")
    elif args.action == "plan":
        impact.preview(args.merge)
    elif args.action in ("quick", "merge"):
        impact_run.execute(args.action == "merge")
    elif args.action == "full":
        samples = args.samples or local_config().get("trusted",{}).get(str(root()),{}).get("samples")
        if not samples:
            raise ValueError("请指定本机样本目录 --samples")
        checks.full(Path(samples).resolve(strict=True))
    elif args.action == "attest":
        import attest
        attest.submit()
    elif args.action == "artifacts":
        candidates = artifacts.prune(state())
        print(f"符合自动回收条件的历史快检包 {len(candidates)} 份，仅预览。")
        for run in candidates:
            print(run/"client.xcresult")
    elif args.action == "status":
        for name in ("quick","merge","full","attestation"):
            try:
                path, result = latest(name,head(),require_pass=False)
                print(name,result["status"],result["ended"] if "ended" in result else "未完成",path)
            except ValueError as error:
                print(name,error)


if __name__=="__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit("执行已取消，本次结果不放行。")
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit("未放行。"+str(error))
