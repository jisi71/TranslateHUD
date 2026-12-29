#!/usr/bin/env python3
"""查看各产品流程的自动检查，或与 daily 已有日志对账。不会运行测试或发布。"""
import argparse
import ast
from collections import Counter
import importlib
import json
from pathlib import Path
import re
import sys

groups = importlib.import_module("test-groups")
ROOT = groups.ROOT
CONFIG = ROOT / "Config/test-journeys.json"


def node_titles(path, candidate):
    """Index the repository's literal titles and parameterized top-level loops."""
    loop = None
    for line_no, line in enumerate(path.read_text().splitlines(), 1):
        if line and not line[0].isspace():
            loop = re.match(r"for \(const (\w+) of (\[.+\])\) \{", line)
        if not re.match(r"\s*test\b", line):
            continue
        location = f"{path.name} L{line_no}"
        title = re.match(r"""\s*test\((['"\x60])(.+?)\1,\s""", line)
        if not title:
            raise ValueError(f"请登记新的 Node 测试声明形式 {location}")
        name = title[2]
        if not line[0].isspace():
            if title[1] == chr(96) and "$" in name:
                raise ValueError(f"无法静态展开测试名 {location}")
            yield name, line_no
        elif (path.name, name) in candidate:
            candidate.remove((path.name, name))
        elif loop:
            token = re.search(r"\$\{(\w+)(?: \? '([^']+)' : '([^']+)')?\}", name)
            if not token or token[1] != loop[1] or name.count("$") != 1:
                raise ValueError(f"请核对循环生成的 Node 标题 {location}")
            for value in ast.literal_eval(loop[2]) if not token[2] else json.loads(loop[2]):
                replacement = (token[2] if value else token[3]) if token[2] else value
                yield name.replace(token[0], replacement), line_no
        else:
            raise ValueError(f"请登记条件测试 {location}")


def inventory(cfg):
    labels, suites, overrides = {}, {}, {}
    for item in cfg["journeys"]:
        key = item["id"]
        if key in labels:
            raise ValueError(f"流程重复 {key}")
        labels[key] = item["label"]
        for platform in ("client", "backend"):
            for suite in item.get(platform, []):
                if suite in suites:
                    raise ValueError(f"测试类或文件重复 {suite}")
                suites[suite] = key
    for key, changes in cfg["overrides"].items():
        for suite, names in changes.items():
            for name in names:
                if key not in labels or (suite, name) in overrides:
                    raise ValueError(f"流程不存在或重复归类 {suite}/{name}")
                overrides[suite, name] = key
    rows = []
    seen = set()

    def add(platform, suite, name, source, line, group, local=False):
        if suite not in suites or (suite, name) in seen:
            raise ValueError(f"未登记或重复的检查 {suite}/{name}")
        seen.add((suite, name))
        key = overrides.pop((suite, name), suites[suite])
        if group == "diagnostic":
            key = "diagnostic"
        rows.append(dict(platform=platform, suite=suite, name=name, source=source,
                         line=line, group=group, journey=key, label=labels[key], local=local))

    client, backend = groups.catalog()
    for identifier, item in client.items():
        add("client", *identifier.split("/", 1), item["source"], item["line"], item["group"], item["local"])
    candidates = {(f, n) for f, names in cfg["candidateOnly"].items() for n in names}
    for filename, group in backend.items():
        path = ROOT / "backend/test" / filename
        for name, line in node_titles(path, candidates):
            add("backend", filename, name, str(path.relative_to(ROOT)), line, group)
    stale = suites.keys() - {r["suite"] for r in rows}
    if stale or overrides or candidates:
        raise ValueError(f"映射与代码不一致 {sorted(stale)} {sorted(overrides)} {sorted(candidates)}")
    return rows


def verify_daily(rows, folder):
    """Require every default daily ID exactly once. Check names even if totals match."""
    summary = json.loads((folder / "summary.json").read_bytes())
    if summary.get("action") != "daily" or summary.get("errors") != []:
        raise ValueError("需要完整、无错误的 daily 目录")
    regular = [r for r in rows if r["group"] in ("product", "bundled")]
    client = {r["suite"] + "/" + r["name"]: r for r in regular if r["platform"] == "client"}
    local = {k for k, r in client.items() if r["local"]}
    missing = set(summary["notCompiled"])
    if missing and missing != local:
        raise ValueError("只有未编入整组本机测试才允许单列")
    actual = groups.apple_result(folder / "client.log", client, require_local=not missing)
    if (actual != summary["client"] or actual.keys() != client.keys() - missing
            or set(actual.values()) != {"passed"}):
        raise ValueError("客户端实际执行结果、清单与汇总不一致或未全部通过")
    for group in ("product", "bundled"):
        path = folder / (group + ".tap")
        names = [r["name"] for r in regular if r["platform"] == "backend" and r["group"] == group]
        found = re.findall(r"^ok \d+ - (.+)$", path.read_text(), re.M)
        totals = groups.node_result(path)
        if (totals != summary["backend"][group] or totals["tests"] != len(names)
                or len(set(names)) != len(names) or Counter(found) != Counter(names)
                or any(totals.get(key, 0) for key in ("fail", "skipped", "cancelled", "todo"))):
            raise ValueError(f"后端 {group} 名单与日志不一致或未全部通过")
    print(f"日常日志逐项一致 {len(regular) - len(missing)} 项，未编入本机条件 {len(missing)} 项。"
          "外部样本和诊断另列。", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["summary", "json", "plan"], nargs="?", default="summary")
    parser.add_argument("--daily", type=Path, help="核对已有 daily 输出目录")
    args = parser.parse_args()
    cfg = json.loads(CONFIG.read_bytes())
    if args.action == "plan":
        if args.daily:
            parser.error("plan 仅显示要求，使用 summary --daily 对账")
        print("按实际改动叠加以下要求。仅列计划，没有执行或判定通过。")
        for stage, trigger, check in cfg["plan"]:
            print(f"{stage} | {trigger} | {check}")
        return
    rows = inventory(cfg)
    if args.daily:
        verify_daily(rows, args.daily)
    if args.action == "json":
        print(json.dumps(rows, ensure_ascii=False, indent=2))
        return
    print("流程 | 常规检查 | 内置样本 | 外部入口 | 诊断 | 合计")
    for item in [*cfg["journeys"], {"id": None, "label": "全部"}]:
        counts = Counter(r["group"] for r in rows if not item["id"] or item["id"] == r["journey"])
        print(item["label"], *(counts[key] for key in groups.GROUPS), sum(counts.values()), sep=" | ")
    print("数量按源代码中自动检查和入口计。功能数、图片数和实测通过数分别统计。")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, SyntaxError) as error:
        sys.exit(str(error))
