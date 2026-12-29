#!/usr/bin/env python3
"""对本机固定表格评分。文字与结构分开统计，不修改参考，不导出原文。"""

import argparse
import json
import unicodedata
from hashlib import sha256
from pathlib import Path


PROJECT = Path(__file__).resolve().parents[1]
VERSION = "测试基线-2026-12-28-v3"
SPAN_FIELDS = ("row", "column", "rowCount", "columnCount")


def read_json(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"缺少文件或指向链接，{path.name}")
    raw = path.read_bytes()
    doc = json.loads(raw)
    if not isinstance(doc, dict):
        raise ValueError(f"不是 JSON 对象，{path.name}")
    return doc, sha256(raw).hexdigest()


def indexed(rows):
    if not isinstance(rows, list) or not rows:
        raise ValueError("缺少清单条目")
    result = {}
    for row in rows:
        i = row.get("index") if isinstance(row, dict) else None
        if type(i) is not int or i <= 0 or i in result:
            raise ValueError(f"无效或重复编号 {i!r}")
        result[i] = row
    return result


def normalized(text):
    return "".join(unicodedata.normalize("NFKC", text).split())


def distance(a, b):
    if a == b:
        return 0
    if len(a) < len(b):
        a, b = b, a
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i]
        for j, y in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[-1] + 1, prev[j - 1] + (x != y)))
        prev = cur
    return prev[-1]


def text_score(actual, expected, has_table):
    if not isinstance(expected, str) or not (ref := normalized(expected)):
        raise ValueError("缺少有效文字参考")
    edits = distance(actual, ref)
    return dict(referenceChars=len(ref), edits=edits, rate=edits / len(ref),
                passed=has_table and edits * 20 < len(ref))


def grid(table):
    """Validate spans and count each physical cell once, including true empty cells."""
    rows, spans = table.get("rows"), table.get("spans")
    if (not isinstance(rows, list) or not rows or not isinstance(spans, list)
            or not all(isinstance(r, list) and r and len(r) == len(rows[0])
                       and all(isinstance(v, str) for v in r) for r in rows)):
        raise ValueError("缺少矩形网格或合并范围")
    h, w = len(rows), len(rows[0])
    cells = {(r, c): (1, 1, normalized(v)) for r, row in enumerate(rows) for c, v in enumerate(row)}
    occupied, boxes = set(), set()
    for span in spans:
        if not isinstance(span, dict) or any(type(span.get(k)) is not int for k in SPAN_FIELDS):
            raise ValueError("无效合并坐标")
        r, c, nr, nc = (span[k] for k in SPAN_FIELDS)
        if min(r, c) < 0 or min(nr, nc) < 1 or nr * nc <= 1 or r + nr > h or c + nc > w:
            raise ValueError("合并范围无效或越界")
        boxes.add((r, c, nr, nc))
        for y in range(r, r + nr):
            for x in range(c, c + nc):
                if (y, x) in occupied:
                    raise ValueError("合并范围重叠")
                occupied.add((y, x))
                if (y, x) != (r, c):
                    if rows[y][x]:
                        raise ValueError("被覆盖的单元格仍有文字")
                    del cells[y, x]
        cells[r, c] = (nr, nc, normalized(rows[r][c]))
    return (h, w), boxes, cells, "".join("".join(row) for row in rows)


def compare_grid(ref, tables):
    shape, spans, cells, _ = ref
    # Each annotated image expects one table. Do not pick the closest of multiple candidates.
    actual_shape, actual_spans, actual_cells, _ = tables[0] if len(tables) == 1 else (None, set(), {}, "")
    errors = sorted(pos for pos, cell in cells.items() if actual_cells.get(pos) != cell)
    correct = len(cells) - len(errors)
    structure = shape == actual_shape and spans == actual_spans
    return dict(gridOK=structure, exactTable=structure and not errors,
                expectedShape=shape, actualShape=actual_shape, expectedSpans=sorted(spans),
                actualSpans=sorted(actual_spans), matchedSpans=len(spans & actual_spans),
                expectedCells=len(cells), correctCells=correct, cellAccuracy=correct / len(cells),
                incorrectPositions=errors)


def evaluate_case(ref, result):
    if result.get("stage") != "complete" or result.get("outcome") != "ready":
        raise ValueError("识别未完成")
    blocks = result.get("blocks")
    if not isinstance(blocks, list) or not blocks:
        raise ValueError("无识别结果")
    tables, fragments = [], []
    for block in blocks:
        kind = block.get("type") if isinstance(block, dict) else None
        if kind == "table":
            tables.append(grid(block))
            fragments.append(tables[-1][3])
        elif kind == "text" and isinstance(block.get("text"), str):
            fragments.append(block["text"])
        else:
            raise ValueError("无效的识别块")
    actual = normalized("".join(fragments))
    mode = ref.get("mode")
    if mode not in ("draft", "reviewed", "supplemental"):
        raise ValueError("未知参考类型")
    historical = None
    if mode != "reviewed" or "historicalText" in ref:
        historical = text_score(actual, ref.get("historicalText"), bool(tables))
    structure = None
    reviewed = historical
    if mode != "draft":
        reference_grid = grid(ref)
        structure = compare_grid(reference_grid, tables)
        reviewed = text_score(actual, reference_grid[3], bool(tables))
    return dict(index=ref["index"], sha256=ref["sha256"], mode=mode, tableCount=len(tables),
                outputChars=len(actual), historical=historical, structure=structure,
                primary=reviewed if mode == "reviewed" else historical, includingSupplement=reviewed)


def summarize(cases):
    summary = dict(count=len(cases), detected=sum(c["tableCount"] > 0 for c in cases))
    for key in ("primary", "includingSupplement", "historical"):
        group = [c for c in cases if c[key] is not None]
        failures = [c["index"] for c in group if not c[key]["passed"]]
        passed = len(group) - len(failures)
        summary[key] = dict(count=len(group), passed=passed, failed=failures,
                            passRate=passed / len(group) if group else None)
    grids = [c["structure"] for c in cases if c["structure"] is not None]
    total = sum(g["expectedCells"] for g in grids)
    correct = sum(g["correctCells"] for g in grids)
    summary["structure"] = dict(count=len(grids), gridCorrect=sum(g["gridOK"] for g in grids),
                                exactTables=sum(g["exactTable"] for g in grids),
                                expectedCells=total, correctCells=correct,
                                cellAccuracy=correct / total if total else None,
                                expectedSpans=sum(len(g["expectedSpans"]) for g in grids),
                                actualSpans=sum(len(g["actualSpans"]) for g in grids),
                                matchedSpans=sum(g["matchedSpans"] for g in grids))
    return summary


def evaluate(root, ocr):
    images = root / "表格"
    folder = images / VERSION
    if any(p.is_symlink() or not p.is_dir() for p in (images, folder, ocr)):
        raise ValueError("表格、基线或输出目录无效")
    manifest, manifest_hash = read_json(folder / "图片清单与哈希.json")
    reference, ref_hash = read_json(folder / "表格参考.json")
    if (reference.get("schemaVersion") != 1 or reference.get("manifestSHA256") != manifest_hash
            or reference.get("datasetId") != manifest.get("datasetId")):
        raise ValueError("参考版本、数据集或清单哈希不一致")
    tiers, _ = read_json(PROJECT / "docs" / "截图识别分级基线.json")
    table_tiers = indexed([r for r in tiers["cases"] if r["group"] == "table"])
    samples, refs = indexed(manifest["cases"]), indexed(reference["cases"])
    if (samples.keys() != refs.keys() or samples.keys() != table_tiers.keys()
            or any(doc.get("inputCount") != len(samples) for doc in (manifest, reference))
            or len(set(r["sha256"] for r in samples.values())) != len(samples)):
        raise ValueError("清单、分级与参考编号不一致，或存在重复图片")
    if {p.name for p in ocr.glob("*.json")} != {f"{i:02}.json" for i in samples}:
        raise ValueError("识别结果缺失或含清单以外的 JSON 文件")
    cases = []
    for i, item in sorted(samples.items()):
        result, output_hash = read_json(ocr / f"{i:02}.json")
        name, digest = item["file"], item["sha256"]
        if (not isinstance(name, str) or not name or Path(name).name != name or "\\" in name
                or (images / name).is_symlink() or digest != sha256((images / name).read_bytes()).hexdigest()
                or digest != table_tiers[i]["sha256"] or result.get("expectedSHA256") != digest
                or type(result.get("index")) is not int or result["index"] != i
                or any(row.get("file") != name or row.get("sha256") != digest for row in (refs[i], result))):
            raise ValueError(f"编号 {i} 的原图、参考或识别结果与清单不匹配")
        try:
            cases.append(dict(evaluate_case(refs[i], result), outputSHA256=output_hash))
        except ValueError as exc:
            raise ValueError(f"编号 {i}，{exc}") from exc
    return dict(datasetId=manifest["datasetId"], manifestSHA256=manifest_hash, referenceSHA256=ref_hash,
                scoringSHA256=sha256(Path(__file__).read_bytes()).hexdigest(),
                definitions=dict(
                    text="按块序与表格行序拼接，NFKC 后移除空白。出表且编辑距离除以参考长度严格小于 5% 才达标。",
                    primary="已更新参考和新图按视觉复核评分。补充参考在本栏保留同图原始分数。",
                    includingSupplement="主口径再纳入补充视觉参考。历史初稿与新视觉参考均未经独立人工验收。",
                    historical="只统计同编号、同文件、同哈希的旧参考，新图不计入。",
                    structure="只统计带网格参考的图。单表行列数及全部合并范围必须一致。单元格按左上坐标、跨度和归一文字完全匹配，含真实空格，合并覆盖位不重复计数。坐标从零开始。"),
                summary=summarize(cases), cases=cases)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=PROJECT, help="包含表格目录的样本根目录")
    parser.add_argument("--ocr", type=Path, required=True, help="整组 testExportLocalAnalysisPrefix 结果")
    parser.add_argument("--output", type=Path, required=True, help="写入新 JSON，不覆盖既有结果")
    args = parser.parse_args()
    try:
        result = evaluate(args.root, args.ocr)
        with args.output.open("x", encoding="utf-8") as out:
            json.dump(result, out, ensure_ascii=False, indent=2, allow_nan=False)
            out.write("\n")
    except (OSError, KeyError, TypeError, ValueError) as exc:
        parser.exit(1, f"表格评分失败，{exc}\n")
    print(json.dumps(result["summary"], ensure_ascii=False))


if __name__ == "__main__":
    main()
