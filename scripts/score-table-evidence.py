#!/usr/bin/env python3
"""Offline scoring for the independently rendered table-evidence-v1 inputs."""
import argparse
from collections import Counter
import importlib
import json
from pathlib import Path


local = importlib.import_module("score-local-ocr")
tables = importlib.import_module("score-screenshot-tables")
GROUPS = {"light": 3, "dark": 3, "blank": 4, "han": 6}


def text_metrics(chars, edits):
    return dict(referenceChars=chars, edits=edits, errorRate=edits / chars,
                accuracy=max(0, 1 - edits / chars))


def score(ref, data):
    grid = tables.grid(ref)
    blocks = data["blocks"]
    found = [tables.grid(b) for b in blocks if b["type"] == "table"]
    observed = tables.normalized(local.extract(blocks)[0])
    text = tables.text_score(observed, grid[3], bool(found))
    structure = tables.compare_grid(grid, found)
    misses = set(structure["incorrectPositions"])
    # Physical blanks must remain independent. Covered coordinates do not
    # count as blank cells. Multiline fields carry the repeated Chinese text.
    blanks = [pos for pos, (_, _, value) in grid[2].items() if not value]
    multiline = [(r, c) for r, row in enumerate(ref["rows"])
                 for c, value in enumerate(row) if "\n" in value]
    structure.update(expectedBlanks=len(blanks), correctBlanks=len(set(blanks) - misses),
                     multilineCells=len(multiline), correctMultiline=len(set(multiline) - misses))
    return dict(group=ref["group"], tableCount=len(found), structure=structure,
                exactImage=structure["exactTable"] and len(blocks) == 1, textPass=text["passed"],
                text=text_metrics(text["referenceChars"], text["edits"]))


def summarize(group):
    structure = tables.summarize([dict(structure=row["structure"], tableCount=row["tableCount"],
                                      primary=None, historical=None, includingSupplement=None)
                                  for row in group])["structure"]
    for key in ("expectedBlanks", "correctBlanks", "multilineCells", "correctMultiline"):
        structure[key] = sum(r["structure"][key] for r in group)
    structure["gridAccuracy"] = structure["gridCorrect"] / len(group)
    metrics = local.summary(group)
    return dict(count=len(group), detected=sum(r["tableCount"] > 0 for r in group),
                exactImages=sum(r["exactImage"] for r in group),
                textPassed=sum(r["textPass"] for r in group), structure=structure,
                text=text_metrics(sum(r["text"]["referenceChars"] for r in group),
                                  sum(r["text"]["edits"] for r in group)),
                analysisMS=metrics["analysisMS"], localOCR=metrics["localOCR"],
                narrowOCR=metrics["narrowOCR"])


def evaluate(manifest, ocr):
    doc, digest = tables.read_json(manifest)
    # The common checks require exactly one successful export per distinct,
    # hash-matched source, measured with the standard screenshot timer.
    readback = local.evaluate(manifest, manifest.parent, ocr)
    refs = doc["cases"]
    if (doc.get("datasetId") != "TranslateHUD-table-evidence-v1"
            or digest != readback["manifestSHA256"]
            or Counter(r["group"] for r in refs) != GROUPS
            or [r["index"] for r in refs] != list(range(1, sum(GROUPS.values()) + 1))):
        raise ValueError("Unexpected reference version, group or order")
    cases = []
    for ref, measured in zip(refs, readback["cases"]):
        data, output_hash = tables.read_json(ocr / f"{ref['index']:02}.json")
        if output_hash != measured["outputSHA256"]:
            raise ValueError("OCR results changed while scoring")
        cases.append(dict(measured, **score(ref, data)))
    summary = dict(all=summarize(cases))
    for key in GROUPS:
        summary[key] = summarize([r for r in cases if r["group"] == key])
    return dict(datasetId=doc["datasetId"], manifestSHA256=digest,
                scoringSHA256=local.digest(local.read(Path(__file__))),
                localScoringSHA256=readback["scorerSHA256"],
                gridScoringSHA256=local.digest(local.read(Path(tables.__file__))),
                definitions=dict(reference=doc["provenance"],
                                 text="按块与行序拼接、NFKC 归一并去空白。字准确率为 1 减编辑距离与参考字数之比，最低为 0。"
                                      "按图统计达标时须出表且差异严格小于 5%。",
                                 structure="单表行列与全部跨度一致。单元格按左上坐标、跨度和归一文字匹配。"
                                           "真实空格和多行字段另列。整图完全正确还要求没有多余的文字块。",
                                 timing=readback["definitions"]),
                summary=summary, cases=cases)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("manifest", "ocr", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    try:
        result = evaluate(args.manifest, args.ocr)
        with args.output.open("x", encoding="utf-8") as output:
            json.dump(result, output, indent=2, ensure_ascii=False, allow_nan=False)
            output.write("\n")
        print(json.dumps(result["summary"]["all"], allow_nan=False))
    except (OSError, KeyError, TypeError, ValueError) as exc:
        parser.exit(1, f"Scoring failed: {exc}\n")


if __name__ == "__main__":
    main()
