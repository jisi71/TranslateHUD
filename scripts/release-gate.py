#!/usr/bin/env python3
"""Local-only candidate report and roll-out checks. Does not publish or notarize."""
import argparse
from pathlib import Path
import json
import os
import subprocess
import sys
sys.path.insert(0,str(Path(__file__).resolve().parent/"ci"))
import release
from common import root, write, load, state, now, fingerprint


def main():
    os.umask(0o077)
    parser=argparse.ArgumentParser(description=__doc__)
    sub=parser.add_subparsers(dest="action",required=True)
    sub.add_parser("native",help="在当前离线验收的构建上运行客户端、后端原始全量")
    sub.add_parser("distribution",help="分发前核对最终提交、验收记录和三个附件，不联网")
    template=sub.add_parser("template",help="生成待填写的本机验收清单")
    template.add_argument("--out",type=Path,required=True)
    for key in ("report","authorize","packaged"):
        cmd=sub.add_parser(key)
        cmd.add_argument("--review",type=Path)
        cmd.add_argument("--interval",type=int,default=86400)
        if key=="report":
            cmd.add_argument("--out",type=Path)
    monitor=sub.add_parser("observe",help="只读本机脱敏统计，发现异常停止扩大发布")
    monitor.add_argument("--baseline",type=Path,required=True)
    monitor.add_argument("--window",type=Path,required=True)
    monitor.add_argument("--out",type=Path,required=True)
    args=parser.parse_args()
    if root()!=Path(__file__).resolve().parents[1]:
        raise ValueError("命令不属于本工作目录")
    if getattr(args,"out",None) and args.out.exists():
        raise ValueError("报告已存在，请改用新路径")
    if args.action=="native":
        release.native()
        return
    if args.action=="distribution":
        print(json.dumps(release.distribution(),ensure_ascii=False,indent=2))
        return
    if args.action=="template":
        write(args.out,release.review_template())
        return
    if args.action=="observe":
        from rollout import decide
        outcome=decide(load(args.baseline),load(args.window))
        write(args.out,outcome)
        print(outcome["decision"],outcome["reasons"])
        if outcome["decision"]!="REVIEW_FOR_EXPANSION": sys.exit(2)
        return
    if args.interval < 0 or args.interval > 604800:
        raise ValueError("无效的推送间隔")
    report=release.readiness(args.review.resolve() if args.review else None)
    report["intervalSeconds"]=args.interval
    if report["evidenceID"]:
        report["evidenceID"]=fingerprint({"proof":report["evidenceID"],"intervalSeconds":args.interval})
    if args.action=="report":
        if args.out: write(args.out,report)
        print(json.dumps(report,ensure_ascii=False,indent=2))
        if report["blocking"]:sys.exit(2)
        return
    release.require_approved(report,os.environ.get("TRANSLATEHUD_RELEASE_APPROVAL"))
    if args.action=="packaged":
        dest=root()/"releases"
        files=release.verify_assets(dest,report["version"],report["build"],args.interval)
        manifest={"evidenceID":report["evidenceID"],"revision":report["revision"],"version":report["version"],
                  "build":report["build"],"intervalSeconds":args.interval,"assets":files,"checkedAt":now()}
        write(state()/"packages"/report["evidenceID"]/(fingerprint(manifest)+".json"),manifest)
        (dest/"SHA256SUMS").write_text("".join(f"{h}  {name}\n" for name,h in files.items()))
        print("公证流程已校验三项附件并记录哈希，仍未分发。")


if __name__=="__main__":
    try: main()
    except (OSError,ValueError,KeyError,TypeError,subprocess.SubprocessError) as error:
        sys.exit(f"未放行。{error}")
