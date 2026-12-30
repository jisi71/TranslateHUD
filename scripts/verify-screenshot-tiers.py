#!/usr/bin/env python3
"""核对固定的 93 张截图，按分级基线保留历史空号。可另存 OCR 分类及耗时统计。"""

import argparse
import hashlib
import json
import math
import re
from collections import Counter
from pathlib import Path
from statistics import median


PROJECT = Path(__file__).resolve().parents[1]
BASELINE = PROJECT / "docs" / "截图识别分级基线.json"
GROUPS = {
    "text": ("文字", "测试基线-2026-12-28-v3", 50),
    "table": ("表格", "测试基线-2026-12-28-v3", 43),
}
TIERS = ("P0", "P1", "P2")


def read_cases(path):
    data = json.loads(path.read_bytes())
    if not isinstance(data, dict) or not isinstance(data.get("cases"), list):
        raise ValueError(f"{path.name} 缺少 cases 数组")
    if not all(isinstance(item, dict) for item in data["cases"]):
        raise ValueError(f"{path.name} 条目格式错误")
    if "inputCount" in data and data["inputCount"] != len(data["cases"]):
        raise ValueError(f"{path.name} 声明的数量与实际条目不一致")
    return data["cases"]


def index_cases(rows, group, count):
    entries = {}
    for row in rows:
        i = row.get("index")
        if type(i) is not int or i < 1 or i in entries:
            raise ValueError(f"{group} 编号无效或重复 {i!r}")
        entries[i] = row
    if len(entries) != count:
        raise ValueError(f"{group} 应有 {count} 张，实际 {len(entries)} 张")
    return entries


def verify(root, *, groups=None):
    tiers = read_cases(BASELINE)
    seen = set()
    for row in tiers:
        if set(row) != {"group", "index", "sha256", "tier", "reason"}:
            raise ValueError("分级条目字段不符合基线格式")
        group, tier, digest = row["group"], row["tier"], row["sha256"]
        if not isinstance(group, str) or group not in GROUPS or tier not in TIERS:
            raise ValueError("未知样本组或级别")
        if group == "table" and tier == "P2":
            raise ValueError("固定表格组不得降为 P2")
        if not isinstance(row["reason"], str) or not row["reason"].strip():
            raise ValueError("缺少分级理由")
        if not isinstance(digest, str) or not re.fullmatch("[0-9a-f]{64}", digest) or digest in seen:
            raise ValueError("分级基线含无效或重复的 SHA-256")
        seen.add(digest)

    if groups is not None and (not groups or not set(groups) <= GROUPS.keys()):
        raise ValueError("未知或空的固定截图范围")
    verified = []
    for group, (folder, version, count) in GROUPS.items():
        if groups is not None and group not in groups:
            continue
        directory = root / folder
        baseline = index_cases([r for r in tiers if r["group"] == group], group, count)
        path = directory / version / "图片清单与哈希.json"
        if directory.is_symlink() or path.parent.is_symlink() or path.is_symlink():
            raise ValueError(f"{folder} 样本目录或清单指向链接")
        manifest = read_cases(path)
        inputs = index_cases(manifest, group, count)
        # 以已冻结的样本编号为准，不用条目数推断最大编号。
        if baseline.keys() != inputs.keys():
            missing = sorted(baseline.keys() - inputs.keys())
            extra = sorted(inputs.keys() - baseline.keys())
            raise ValueError(f"{group} 清单与分级基线编号不一致，缺少 {missing}，多出 {extra}")
        for i, sample in sorted(inputs.items()):
            row = baseline[i]
            name = sample.get("file")
            if not isinstance(name, str) or not name or Path(name).name != name or "\\" in name:
                raise ValueError(f"{group}-{i:02} 必须指向第一层图片")
            image = directory / name
            if image.is_symlink() or not image.is_file():
                raise ValueError(f"{group}-{i:02} 缺少原始图片或指向链接")
            if not (sample.get("sha256") == row["sha256"] == hashlib.sha256(image.read_bytes()).hexdigest()):
                raise ValueError(f"{group}-{i:02} 分级基线、清单与图片的哈希不一致")
            verified.append({**row, "file": name})
    return verified


def measure(sample, directory):
    group, i = sample["group"], sample["index"]
    key = f"{group}-{i:02}"
    path = directory / f"{i:02}.json"
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"{key} 缺少识别结果或指向链接")
    result = json.loads(path.read_bytes())
    if not isinstance(result, dict) or type(result.get("index")) is not int or any(
        result.get(field) != sample[field] for field in ("index", "file", "sha256")
    ) or result.get("expectedSHA256") != sample["sha256"]:
        raise ValueError(f"{key} 识别结果的编号、文件名或哈希与清单不一致")
    if result.get("stage") != "complete" or result.get("outcome") != "ready":
        raise ValueError(f"{key} 识别未完成或结果不可用")
    blocks = result.get("blocks")
    if not isinstance(blocks, list) or not blocks or not all(
        isinstance(block, dict) and block.get("type") in ("text", "table") for block in blocks
    ):
        raise ValueError(f"{key} 缺少有效的识别块")
    elapsed = result.get("analysisMS")
    if elapsed is not None and (
        type(elapsed) not in (int, float) or not math.isfinite(elapsed) or elapsed < 0
    ):
        raise ValueError(f"{key} 识别耗时无效")
    # 仅导出分类所需的元数据，不写原文、截图名称或磁盘路径。
    table = any(block["type"] == "table" for block in blocks)
    return {"id": key, "group": group, "tier": sample["tier"], "sha256": sample["sha256"],
            "hasTable": table, "correct": table == (group == "table"), "analysisMS": elapsed}


def summary(rows):
    times = sorted(r["analysisMS"] for r in rows if r["analysisMS"] is not None)
    timing = {"count": len(times), "median": None, "p95": None}
    if times:
        # 线性插值，单次运行内每张图的 analysisMS 计一次。
        pos = (len(times) - 1) * 0.95
        lower, upper = times[int(pos)], times[math.ceil(pos)]
        timing.update(median=round(median(times), 3),
                      p95=round(lower + (upper - lower) * (pos - int(pos)), 3))
    correct = sum(r["correct"] for r in rows)
    return {
        "count": len(rows), "correct": correct,
        "accuracyPercent": round(100 * correct / len(rows), 2) if rows else None,
        "falseTables": [r["id"] for r in rows if not r["correct"] and r["group"] == "text"],
        "missedTables": [r["id"] for r in rows if not r["correct"] and r["group"] == "table"],
        "analysisMS": timing,
    }


def report_for(samples, directories):
    for group, directory in directories.items():
        if directory.is_symlink() or not directory.is_dir():
            raise ValueError(f"{group} 识别结果目录无效")
        expected = {f"{r['index']:02}.json" for r in samples if r["group"] == group}
        if {path.name for path in directory.glob("*.json")} != expected:
            raise ValueError(f"{group} 识别结果目录缺少清单文件或混入额外 JSON")
    rows = [measure(r, directories[r["group"]]) for r in samples]
    groups = {}
    for group in GROUPS:
        items = [r for r in rows if r["group"] == group]
        groups[group] = {**summary(items), "byTier": {
            tier: summary([r for r in items if r["tier"] == tier]) for tier in TIERS
        }}
    return {
        "scope": "仅统计是否生成表格及识别耗时，不验收文字、结构或上线条件。P2 单列观察，不设上线门槛。",
        "p95Method": "按 (n-1) × 0.95 线性插值，仅统计提供 analysisMS 的记录",
        "all": summary(rows),
        "byTier": {tier: summary([r for r in rows if r["tier"] == tier]) for tier in TIERS},
        "byGroup": groups,
        "ordinaryText": summary([r for r in rows if r["group"] == "text" and r["tier"] != "P2"]),
        "cases": rows,
    }


def show(title, data):
    timing = data["analysisMS"]
    elapsed = "无耗时数据"
    if timing["count"]:
        elapsed = f"计时 {timing['count']} 张，中位数 {timing['median']} ms，P95 {timing['p95']} ms"
    print(f"{title} {data['correct']}/{data['count']}（{data['accuracyPercent']}%），{elapsed}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=PROJECT, help="包含文字、表格两个目录的样本根目录")
    parser.add_argument("--text-ocr", type=Path, help="文字组每图 JSON 目录")
    parser.add_argument("--table-ocr", type=Path, help="与当前清单编号一致的表格组每图 JSON 目录，保留空号")
    parser.add_argument("--output", type=Path, help="分类统计 JSON 新文件，不覆盖既有结果")
    args = parser.parse_args()
    options = (args.text_ocr, args.table_ocr, args.output)
    if any(options) and not all(options):
        parser.error("--text-ocr、--table-ocr、--output 必须同时提供")
    try:
        samples = verify(args.root)
        if args.output:
            report = report_for(samples, {"text": args.text_ocr, "table": args.table_ocr})
            with args.output.open("x", encoding="utf-8") as out:
                json.dump(report, out, ensure_ascii=False, indent=2)
                out.write("\n")
    except (OSError, ValueError) as exc:
        parser.exit(1, f"分级基线核验失败，{exc}\n")
    counts = {folder: Counter(r["tier"] for r in samples if r["group"] == group)
              for group, (folder, _, _) in GROUPS.items()}
    counts["合计"] = sum(counts.values(), Counter())
    for name, items in counts.items():
        print(name, sum(items.values()), *(f"{tier}={items[tier]}" for tier in TIERS))
    print("分级、编号与原图哈希一致。此检查不评价识别质量。")
    if args.output:
        show("全部分类正确", report["all"])
        for tier, data in report["byTier"].items():
            show(f"{tier} 分类正确", data)
        ordinary = report["ordinaryText"]
        show("P0 + P1 文字未误判", ordinary)
        print("普通文字误表", ordinary["falseTables"])
        show("表格组出表", report["byGroup"]["table"])
        print("未出表", report["byGroup"]["table"]["missedTables"])
        print("P2 特殊场景误表", report["byTier"]["P2"]["falseTables"])
        print(report["scope"])


if __name__ == "__main__":
    main()
