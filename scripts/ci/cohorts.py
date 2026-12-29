"""A private lab. Pin references before any recognition. Reserve lots are single-use."""
from collections import Counter
import json
from pathlib import Path
import re
import sys
import subprocess
import unicodedata

from common import build_id, fingerprint, load, now, sha, state, write
import baseline as bench

ALLOWED_SOURCES = {"original-synthetic","reviewed-local","licensed"}
CATALOG = "cohorts-v1.json"


def content_hash(paragraphs, rows):
    s = "".join(paragraphs) + "".join(cell for row in rows for cell in row)
    s = "".join(unicodedata.normalize("NFKC",s).casefold().split())
    if not s:
        raise ValueError("参考内容为空")
    return fingerprint(s)


def inspect_lot(directory):
    if not re.fullmatch(r"[a-zA-Z0-9_-]{1,50}",directory.name) or directory.is_symlink():
        raise ValueError("样本批次名称或路径无效")
    inputs = directory/"images"
    if inputs.is_symlink() or (directory/"source.json").is_symlink() or (inputs/"manifest.json").is_symlink():
        raise ValueError("样本批次拒绝链接文件")
    spec = load(directory/"source.json")
    data = load(inputs/"manifest.json")
    if (data["sourceSHA256"] != sha(directory/"source.json") or data["datasetId"] != spec["version"]
            or spec["purpose"] not in ("development","blind") or spec["purpose"] != data["purpose"]
            or len(spec["cases"]) != len(data["cases"]) or not spec["cases"]):
        raise ValueError("来源版本、用途或清单不一致")
    rows = []
    for i,(item,row) in enumerate(zip(spec["cases"],data["cases"]),1):
        file = inputs/row["file"]
        if (Path(row["file"]).name!=row["file"] or file.is_symlink() or sha(file)!=row["sha256"]
                or row["index"]!=i or item["id"]!=row["key"] or row["source"] not in ALLOWED_SOURCES
                or row["source"]!=item["source"] or row["layout"]!=item["layout"]
                or row["holdout"] is not (spec["purpose"]=="blind")
                or row["paragraphs"]!=item["left"]+item["right"] or row["rows"]!=item["rows"]
                or row["columnBreak"]!=len(item["left"]) or row["group"]!=("table" if row["rows"] else "text")
                or (row["group"]=="text" and row["columns"] != (2 if item["right"] else 1))
                or row["tier"] not in bench.tiers.TIERS):
            raise ValueError("图片身份、来源或参考内容不符")
        if row["source"]!="original-synthetic" and not item.get("reviewedBy"):
            raise ValueError("非合成样本必须登记授权及独立校对来源")
        rows.append(dict(id=row["key"],sha256=row["sha256"],source=row["source"],layout=row["layout"],
                         truth=content_hash(row["paragraphs"],row["rows"])))
    return dict(id=data["datasetId"],purpose=spec["purpose"],manifest=sha(inputs/"manifest.json"),
                count=len(rows), cases=rows, layout=dict(Counter(c["layout"] for c in rows)))


def verify_disjoint(lots, regression, known_text=()):
    keys, hashes, truth, names = set(), set(regression), set(known_text), set()
    for batch in lots.values():
        if batch["id"] in names:
            raise ValueError("重复样本集版本")
        names.add(batch["id"])
        for item in batch["cases"]:
            if item["id"] in keys or item["sha256"] in hashes or item["truth"] in truth:
                raise ValueError("分组间存在重复编号、图像或相同参考文字")
            keys.add(item["id"])
            hashes.add(item["sha256"])
            truth.add(item["truth"])


def freeze(lab, reference, samples):
    if (lab/CATALOG).exists():
        raise ValueError("批次已冻结，请创建新版本，不能重新封存已看过的样本")
    lots={p.parent.name:inspect_lot(p.parent) for p in sorted(lab.glob("*/source.json"))}
    if {v["purpose"] for v in lots.values()} != {"development","blind"}:
        raise ValueError("需要开发批次和未曝光批次")
    regression=bench.current("development")["snapshot"]["cases"]
    truth=set()
    for path in [*reference.glob("generated/*/manifest.json"),reference/"evidence/images/manifest.json"]:
        for item in load(path)["cases"]:
            if item.get("paragraphs") or item.get("rows"):
                truth.add(content_hash(item.get("paragraphs",[]),item.get("rows",[])))
    verify_disjoint(lots,regression,truth)
    golden=samples/"docs/翻译失败黄金测试集/cases.json"
    history=load(golden)["cases"]
    if len(set(c["id"] for c in history))!=len(history):
        raise ValueError("黄金集编号重复")
    data=dict(version=1,created=now(),lots=lots,regression=dict(count=len(regression),
              identity=fingerprint(sorted(regression)),goldenSHA=sha(golden), goldenCases=len(history),
              recordings=sum("recordedResponse" in c for c in history)))
    for lot in lots.values():
        for k in lot["cases"]:
            if (state()/"exposed"/k["truth"]).exists() and lot["purpose"]=="blind":
                raise ValueError("已使用过的样本不能进入盲测")
    write(lab/CATALOG,data)
    write(state()/"cohorts"/(fingerprint(data)+".json"),data)
    return data


def claim(lab, name, destination):
    catalog=load(lab/CATALOG)
    if load(state()/"cohorts"/(fingerprint(catalog)+".json")) != catalog:
        raise ValueError("批次未封存")
    if name not in catalog["lots"]:
        raise ValueError("批次不在冻结清单中")
    item=catalog["lots"][name]
    if inspect_lot(lab/name)!=item:
        raise ValueError("封存后有改动")
    destination.mkdir(mode=0o700,parents=True,exist_ok=False)
    exposed=state()/"exposed"
    exposed.mkdir(mode=0o700,parents=True,exist_ok=True)
    for row in item["cases"]:
        path=exposed/row["truth"]
        if item["purpose"]=="blind" or not path.exists():
            # Exclusive before the first attempt. A crash or failure consumes the blind lot too.
            with path.open("x") as f:
                json.dump({"firstUse":now(),"lot":item["id"],"output":str(destination)},f)
    return item


def run_pair(lab,name,before,after,dest):
    if not before.is_file() or not after.is_file() or before.samefile(after):
        raise ValueError("需要两份可区分的本地测试构建")
    inputs=lab/name/"images"
    manifest=inputs/"manifest.json"
    for plan in (before,after):
        bench.shots.verify_test_host(plan)
    builds={"before":build_id(before),"after":build_id(after)}
    if builds["before"] == builds["after"]:
        raise ValueError("两组测试程序完全相同，不能作为版本对照")
    item=claim(lab,name,dest)
    report=dict(status="INCOMPLETE",purpose=item["purpose"],id=item["id"],count=item["count"],
                manifest=item["manifest"],builds=builds,arms={})
    write(dest/"summary.json",report)
    for arm,product in (("before",before),("after",after)):
        if inspect_lot(lab/name)!=item:
            raise ValueError("封存后输入发生变化")
        out=dest/arm
        bench.shots.export(product,out,inputs,manifest)
        if build_id(product) != builds[arm] or inspect_lot(lab/name)!=item:
            raise ValueError("对照期间构建或输入发生改变")
        score=bench.fixtures.evaluate(manifest,out/"ocr")
        local=bench.extra.local.evaluate(manifest,inputs,out/"ocr")
        if len(score["cases"])!=item["count"] or any(not x["ready"] for x in score["cases"]):
            raise ValueError("未覆盖整个批次")
        write(out/"score.json",score)
        rows=score["cases"]
        report["arms"][arm]=dict(summary=score["summary"]["all"]["overall"],
             correctClassification=sum(x["classified"] for x in rows),
             correctDualOrder=sum(x.get("orderOK") is True for x in rows),
             exactTables=sum(x.get("exactTable") is True for x in rows),
             localOCR=local["summary"]["all"]["localOCR"],digest=sha(out/"score.json"))
        write(dest/"summary.json",report)
    a,b=[load(dest/arm/"score.json")["cases"] for arm in ("before","after")]
    tracked=("classified","edits","orderOK","deletions","extraLineMatches","boundaryF1","gridOK","correctCells")
    report["differences"]=[x["index"] for x,y in zip(a,b) if any(x.get(k)!=y.get(k) for k in tracked)]
    report["status"]="COMPLETE"
    write(dest/"summary.json",report)
    return report
