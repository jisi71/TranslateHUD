#!/usr/bin/env python3
"""Paired measurements over two loopback HTTP workers, never a production user ledger."""
import argparse
import importlib
import json
import os
from pathlib import Path
import random
import re
import subprocess
import sys
import tempfile

base = Path(__file__).resolve().parent
sys.path.insert(0, str(base/"ci"))
from common import assert_source, checked_source, fingerprint, load, local_config, root, sha, write
import backend
import checks
import metrics

model = importlib.import_module("translation-regression")


def prepare(golden, extra, rounds):
    cases = model.build_cases(True, golden)
    supplements = {}
    if extra:
        for item in load(extra):
            key = item["id"]
            if (not re.fullmatch(r"[A-Za-z0-9_-]{1,48}", key) or key in supplements
                    or any(c["id"] == key for c in cases) or not item["text"].strip()
                    or not item["concepts"] or any(not terms or not all(terms) for terms in item["concepts"])):
                raise ValueError("补充样本需要唯一编号、输入和每项可接受的表达")
            supplements[key] = item
            cases.append(dict(id=key, language="Simplified Chinese (简体中文)", protocol="stream",
                              text=item["text"], lineCount=len(item["text"].splitlines()), modes=["first"],
                              protectedTokens=item.get("protected", [])))
        if not supplements:
            raise ValueError("已指定补充样本文件，但其中没有可配对的样本")
    jobs = []
    rng = random.Random(2698)
    for round_no in range(1, rounds+1):
        tasks = []
        for case in cases:
            stream = case["protocol"] == "stream"
            source = case["text"] if stream else "\n".join(c["text"] for c in case["cells"])
            user = source if stream else json.dumps(case["cells"], ensure_ascii=False)
            for mode in case["modes"]:
                system = "Translate into "+case["language"]+"."
                if mode == "strict":
                    system += " A previous attempt failed."
                if stream:
                    system += " Indexed lines v1."
                body = dict(model="trial", stream=stream, temperature=0.4 if mode == "strict" else 0.2,
                            messages=[dict(role="system", content=system), dict(role="user", content=user)])
                if not stream:
                    body["response_format"] = {"type": "json_object"}
                tasks.append(dict(id=case["id"]+"-"+mode, caseId=case["id"], mode=mode, round=round_no,
                                  group="extra" if case["id"] in supplements else "full", language=case["language"],
                                  inputID=fingerprint([case["language"], user, body]), protocol=case["protocol"],
                                  route="/v1-screenshot/chat/completions" if case.get("isTable") else "/v1/chat/completions",
                                  source=source, body=body, paid=round_no % 2 == 0))
        rng.shuffle(tasks)
        jobs += tasks
    return cases, supplements, jobs


def input_manifest(jobs, golden, extra):
    return dict(inputs=fingerprint(jobs), golden=sha(golden), extraSHA256=sha(extra) if extra else None)


def summarize(output, cases, supplementary, jobs, meta):
    files = [output/f"pair-{i}.json" for i in range(len(jobs))]
    pairs = [load(path) for path in files]
    attempts = {}
    result = dict(meta, results={}, pairDigest=fingerprint([sha(p) for p in files]))
    for name in ("before", "after"):
        where = output/name
        where.mkdir(exist_ok=True)
        raw = []
        for n, (job, pair) in enumerate(zip(jobs, pairs)):
            rec = dict(pair[name])
            if (pair["index"] != n or rec["id"] != job["id"] or rec["round"] != job["round"]
                    or rec["forwarded"] != 1 or not rec["settled"] or not rec["usage"]
                    or rec["meter"]["paid"] != job["paid"]
                    or pair["before"]["meter"]["sourceTokens"] != pair["after"]["meter"]["sourceTokens"]):
                raise ValueError("两方请求、响应或结算凭证不完整，不计为达标")
            rec.update({k: job[k] for k in ("caseId", "mode", "protocol", "language", "group", "inputID")})
            rec["id"] += "-r"+str(job["round"])
            raw.append(rec)
        items, stats, clients, accepted, warned, blocked = model.score_cases(cases, raw, where)
        log = []
        for item, rec, job in zip(items, raw, jobs):
            if rec["caseId"] in supplementary:
                groups = supplementary[rec["caseId"]]["concepts"]
                if not all(any(term in rec["content"] for term in words) for words in groups):
                    item["issues"].append("补充样本关键含义未全部命中")
            if rec["protocol"] == "stream" and rec["firstMS"] is None:
                item["issues"].append("未测到首个可读内容")
            usage = rec["usage"]
            if usage["total_tokens"] != usage["prompt_tokens"] + usage["completion_tokens"]:
                raise ValueError("请求用量分项不完整")
            log.append(dict(sample=job["id"], round=job["round"], attempt=1, inputID=rec["inputID"],
                            protocol=rec["protocol"], group=job["group"], ok=not item["issues"],
                            firstMS=rec["firstMS"], totalMS=rec["totalMS"], tokens=usage["total_tokens"]))
        if len(log) != len(jobs):
            raise ValueError("评分不完整")
        attempts[name] = log
        write(where/"attempts.json", log)
        write(where/"graded.json", items)
        result["results"][name] = dict(stats=stats, settled=sum(r["settled"] for r in raw),
            attemptsSHA256=sha(where/"attempts.json"), gradesSHA256=sha(where/"graded.json"),
            free=sum(not r["meter"]["paid"] for r in raw), paid=sum(r["meter"]["paid"] for r in raw),
            usage={k: sum(r["usage"][k] for r in raw) for k in
                   ["prompt_tokens", "completion_tokens", "prompt_cache_hit_tokens", "prompt_cache_miss_tokens", "total_tokens"]},
            clientChecks={"accepted": accepted, "warnings": warned, "blocked": blocked, "total": len(clients)})
    for group in ["all", "full"] + (["extra"] if supplementary else []):
        compare = metrics.compare(*[[row for row in attempts[side] if group == "all" or row["group"] == group]
                                    for side in ["before", "after"]])
        if group in result:
            raise ValueError("测试分组与配对计划的字段重名，停止写入报告")
        result[group] = compare
        print(group, compare["status"], "通过", compare["before"]["success"], "→", compare["after"]["success"],
              "配对数", compare["paired"]["before"]["cases"] if compare["paired"]["before"] else 0,
              "首字配对", compare["firstTextPairs"])
    write(output/"ab.json", result)
    if result["all"]["status"] != "MEASURED":
        raise ValueError("有退步或缺失指标，保留所有记录待复核")


def main():
    os.umask(0o077)
    ap = argparse.ArgumentParser(description=__doc__)
    modes = ap.add_mutually_exclusive_group(required=True)
    for name in ("plan", "simulate", "run", "score"):
        modes.add_argument("--"+name, action="store_true")
    ap.add_argument("--worker", type=Path)
    ap.add_argument("--out", type=Path)
    ap.add_argument("--extra", type=Path, help="已批准的本机补充样本，含中译关键含义")
    ap.add_argument("--rounds", type=int, choices=range(1,6), default=1)
    ap.add_argument("--node", default="node", help="与目标函数运行时相符的 Node.js")
    args = ap.parse_args()
    if root() != base.parent:
        ap.error("命令不属于本工作区")
    os.chdir(base.parent)
    golden = Path(local_config()["trusted"][str(root())]["samples"])/"docs/翻译失败黄金测试集/cases.json"
    cases, extra, jobs = prepare(golden, args.extra, args.rounds)
    print(f"每版 {len(jobs)} 条，计划共 {2*len(jobs)} 次。两侧各自一次调用，不自动补发。", flush=True)
    if args.plan:
        return
    if not args.out or not args.worker:
        ap.error("请提供已核对的第 6 版函数包和本机专用输出目录")
    out = args.out.resolve()
    if out.is_relative_to(root()) and not out.is_relative_to(root()/"build"):
        ap.error("请使用工作树外或 build 下的私有目录")
    reference = backend.targets()[backend.WORKER]["baselineSHA256"]
    if sha(args.worker) != reference:
        ap.error("基线哈希变化，请审核实际包")
    full, run = checks.validated()
    manifest = backend.checked_manifest(full, run)
    meta = dict(revision=run["revision"], baseline=reference, manifest=run["services"],
                candidate=manifest["artifacts"][backend.WORKER]["sha256"], rounds=args.rounds,
                cases=len(cases), perSide=len(jobs), **input_manifest(jobs, golden, args.extra))
    if args.score:
        prior = load(out/"plan.json")
        if not all(prior.get(k) == v for k, v in meta.items()) or prior["simulation"]:
            ap.error("已有数据与提交或计划不匹配")
        summarize(out, cases, extra, jobs, prior)
        return
    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory() as temp:
        tmp = Path(temp)
        backend.extract_verified(args.worker, reference, tmp/"before")
        backend.unpack(full/"services", tmp/"after", manifest)
        node_version = subprocess.check_output([args.node, "--version"], env=backend.isolated(tmp), text=True).strip()
        if args.simulate:
            endpoint, engine, key = "https://api.deepseek.com/v1/chat/completions", "deepseek-flash", "fixture"
        else:
            endpoint, engine, key = model.load_provider_config()
        meta.update(model=engine, simulation=args.simulate, node=node_version)
        write(out/"plan.json", meta)
        config = dict(before=str(tmp/"before"), after=str(tmp/"after"/backend.WORKER), jobs=jobs, output=str(out),
                      simulation=args.simulate, endpoint=endpoint, model=engine, key=key)
        with (out/"probe.log").open("xb") as f:
            proc = subprocess.run([args.node, root()/"backend/deployment-tests/compare-services.cjs"],
                                  input=json.dumps(config, ensure_ascii=False).encode(), env=backend.isolated(tmp),
                                  cwd=tmp, stdout=f, stderr=subprocess.STDOUT, timeout=120*len(jobs))
        if proc.returncode:
            raise ValueError("对照中止，逐对记录已保留。请先检查回执，勿自动补发。")
    assert_source(run)
    if args.simulate:
        print("模拟传输完成。没有模型调用，不生成质量分数。")
    else:
        summarize(out, cases, extra, jobs, meta)


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError, TypeError, subprocess.SubprocessError) as error:
        sys.exit("未放行。"+str(error))
