#!/usr/bin/env python3
"""Local-only dataset management. No release, network writes, or replacement of original inputs."""
import argparse
from pathlib import Path
import os
import sys
import subprocess
sys.path.insert(0, str(Path(__file__).resolve().parent/"ci"))
import baseline, cohorts
import metrics
from common import load, sha, state, write, latest, head, fingerprint
from privacy import git


def main():
    os.umask(0o077)
    parser=argparse.ArgumentParser(description=__doc__)
    sub=parser.add_subparsers(dest="action",required=True)
    ref=sub.add_parser("register")
    ref.add_argument("--role", choices=baseline.TYPES, required=True)
    ref.add_argument("--offline", type=Path,required=True,help="已审核的完整离线目录，旧发布版本用来提供同一套输入")
    ref.add_argument("--samples",type=Path,required=True)
    ref.add_argument("--label",required=True)
    ref.add_argument("--previous-hash")
    ref.add_argument("--tag")
    ref.add_argument("--legacy-export",type=Path,help="缺少局部重识别计数的旧版测试导出")
    seal=sub.add_parser("seal")
    seal.add_argument("--lab",type=Path,required=True)
    seal.add_argument("--samples",type=Path,required=True)
    seal.add_argument("--reference",type=Path,required=True)
    pair=sub.add_parser("pair")
    pair.add_argument("--lab",type=Path,required=True)
    pair.add_argument("--lot",required=True)
    pair.add_argument("--before",required=True,type=Path)
    pair.add_argument("--after",required=True,type=Path)
    pair.add_argument("--out",type=Path,required=True)
    sub.add_parser("show")
    perf=sub.add_parser("performance",help="比较两组同输入、同轮次的本机尝试记录")
    perf.add_argument("before",type=Path)
    perf.add_argument("after",type=Path)
    perf.add_argument("--out",type=Path,required=True)
    args=parser.parse_args()
    if args.action=="performance":
        if args.out.exists():
            raise ValueError("请使用新的报告路径")
        comparison=metrics.compare(load(args.before),load(args.after))
        write(args.out,comparison)
        print(comparison["status"],comparison["changes"],comparison["unverified"])
        if comparison["status"]!="MEASURED":
            raise ValueError("存在质量退步或缺失的耗时、用量，不能计为性能验收通过")
    elif args.action=="register":
        report=load(args.offline/"summary.json")
        if (report["status"]!="PASS" or report["trackedChanges"] is not False or
                report["checks"]!=dict(daily=0,inventory=0,screenshots=0,tables=0,golden=0)):
            raise ValueError("不能用缺失、有改动或未通过的测试记录登记基线")
        revision=git("rev-parse","--verify",report["revision"]+"^{commit}").decode().strip()
        if revision!=report["revision"]:
            raise ValueError("测试报告未绑定完整提交")
        if (args.role=="release") != bool(args.tag):
            raise ValueError("正式基线需绑定已审核发布标签，开发基线使用测试记录")
        if args.tag:
            tag=git("rev-parse","--verify","refs/tags/"+args.tag+"^{commit}").decode().strip()
            if tag!=revision and not args.legacy_export:
                raise ValueError("发布标签与测试记录不符")
            revision=tag
        if args.legacy_export and not args.tag:
            raise ValueError("旧版计时兼容只限发布标签")
        inputs=args.offline/"screenshots"
        data=baseline.snapshot(args.legacy_export or inputs,inputs,args.samples,legacy=bool(args.legacy_export))
        print("基线冻结",baseline.freeze(args.role,revision,data,args.label,previous=args.previous_hash))
    elif args.action=="show":
        for role in baseline.TYPES:
            record=baseline.current(role)
            print(role,record["revision"],record["label"],fingerprint(record),record["snapshot"]["counts"])
    elif args.action=="seal":
        data=cohorts.freeze(args.lab.resolve(),args.reference.resolve(),args.samples.resolve())
        print("固定图",data["regression"]["count"],"黄金集",data["regression"]["goldenCases"])
        for name,item in data["lots"].items():
            print(name,item["purpose"],item["count"],item["layout"])
    else:
        r=cohorts.run_pair(args.lab.resolve(),args.lot,args.before.resolve(),args.after.resolve(),args.out.resolve())
        print("执行完成",r["count"],"评分变化",len(r["differences"]),"结果见本机 summary.json")


if __name__=="__main__":
    try: main()
    except (ValueError,OSError,KeyError,subprocess.SubprocessError) as error:
        sys.exit("无法完成。"+str(error))
