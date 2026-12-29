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
import checks
import hooks


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action",required=True)
    install = sub.add_parser("install", help="安装本机 Git 检查，登记当前工作目录")
    install.add_argument("--samples", type=Path, required=True)
    sub.add_parser("privacy", help="检查暂存区与待同步历史")
    sub.add_parser("quick", help="只测试当前已提交的源码，使用临时目录")
    full = sub.add_parser("full", help="干净构建并执行五组离线回归")
    full.add_argument("--samples",type=Path)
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
    elif args.action == "quick":
        checks.quick()
    elif args.action == "full":
        samples = args.samples or local_config().get("trusted",{}).get(str(root()),{}).get("samples")
        if not samples:
            raise ValueError("请指定本机样本目录 --samples")
        checks.full(Path(samples).resolve(strict=True))
    elif args.action == "attest":
        import attest
        attest.submit()
    elif args.action == "status":
        for name in ("quick","full","attestation"):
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
