#!/usr/bin/env python3
"""执行固定 93 张和补充 66 张，另列 16 张有独立参考的表格。"""

import argparse
import hashlib
import importlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from ci.testhost import verify as verify_test_host
from ci import artifacts


SCRIPTS = Path(__file__).resolve().parent
PROJECT = SCRIPTS.parent
SELECTOR = "TranslateHUDTests/ScreenshotDatasetExportTests/testExportLocalAnalysisPrefix"
FIXTURES = {
    "fresh": (20, "render-screenshot-fixtures", []),
    "confirm": (10, "render-screenshot-fixtures", ["--confirm"]),
    "novel": (24, "render-local-ocr-fixtures", []),
    "brand": (12, "render-ocr-brand-stress", []),
}


def write(path, value):
    with path.open("x", encoding="utf-8") as out:
        json.dump(value, out, ensure_ascii=False, allow_nan=False, indent=2)
        out.write("\n")


def invoke(log, command, *, cwd=PROJECT, **extra):
    # Several diagnostic tests use the same DATASET keys. Do not inherit
    # their switches or input/output paths from a developer shell.
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("TRANSLATEHUD_", "TEST_RUNNER_TRANSLATEHUD_"))}
    env.update(extra)
    with log.open("xb") as output:
        result = subprocess.run(command, cwd=cwd, env=env, stdout=output, stderr=subprocess.STDOUT)
    if result.returncode:
        raise ValueError(f"{command[0]} 退出码 {result.returncode}，详见 {log.name}")


def build(run, *, include_local=False):
    invoke(run / "xcodegen.log", ["xcodegen", "generate", "--spec", "project.yml"])
    with artifacts.build_directory(run) as derived:
        invoke(run / "build.log", [
            "xcodebuild", "build-for-testing", "-project", "TranslateHUD.xcodeproj",
            "-scheme", "TranslateHUD", "-destination", "platform=macOS", "-derivedDataPath", derived,
            "CODE_SIGNING_ALLOWED=NO",
            "TRANSLATEHUD_LOCAL_CONDITION=" + ("TRANSLATEHUD_LOCAL_FAILURES" if include_local else ""),
            "TRANSLATEHUD_LOCAL_FAILURE_BUILD=",
            "-skipPackageUpdates",
        ], XCODE_XCCONFIG_FILE=str(PROJECT / "Config/Tests.xcconfig"))
        products = list((derived / "Build/Products").glob("*.xctestrun"))
        if len(products) != 1:
            raise ValueError("构建必须生成唯一的 xctestrun")
        verify_test_host(products[0])
    return products[0]


def generate(run, name):
    count, renderer, args = FIXTURES[name]
    binary = run / renderer
    if not binary.exists():
        invoke(run / f"{renderer}.log", ["swiftc", SCRIPTS / f"{renderer}.swift", "-o", binary])
    images = run / "generated" / name
    images.mkdir(parents=True)
    invoke(run / f"{name}-render.log", [binary, *args], cwd=images)
    return images, images / "manifest.json", count


def export(product, dest, images, manifest):
    verify_test_host(product)
    dest.mkdir()
    log = dest / "run.log"
    with artifacts.execution(dest / "session.xcresult") as outputs:
        invoke(log, [
            "xcodebuild", "test-without-building", "-xctestrun", product,
            "-destination", "platform=macOS", "-parallel-testing-enabled", "NO",
            f"-only-testing:{SELECTOR}", *outputs,
        ], TEST_RUNNER_TRANSLATEHUD_DATASET_INPUT=str(images),
           TEST_RUNNER_TRANSLATEHUD_DATASET_MANIFEST=str(manifest),
           TEST_RUNNER_TRANSLATEHUD_DATASET_OUTPUT=str(dest / "ocr"),
           TEST_RUNNER_TRANSLATEHUD_DATASET_METRICS="1", TEST_RUNNER_TRANSLATEHUD_DATASET_BOXES="1")
        # xcodebuild can exit 0 when a selector matches nothing or a test skips.
        outcomes = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped)",
                              log.read_text(errors="replace"))
        bundle, suite, method = SELECTOR.split("/")
        if outcomes != [(f"{bundle}.{suite} {method}", "passed")]:
            raise ValueError(f"{dest.name} 未单独通过指定的截图测试，请检查 run.log")


def regression(root, run, product, summary):
    # Reuse the same validation and scoring functions as the standalone tools.
    tiers = importlib.import_module("verify-screenshot-tiers")
    local = importlib.import_module("score-local-ocr")
    tables = importlib.import_module("score-screenshot-tables")
    fixtures = importlib.import_module("score-screenshot-fixtures")
    inputs = {name: (root / folder, root / folder / version / "图片清单与哈希.json", count)
              for name, (folder, version, count) in tiers.GROUPS.items()}
    groups = summary["groups"]
    for name, (_, _, count) in inputs.items():
        groups[name] = dict(count=count, ready=0)
    for name, (count, _, _) in FIXTURES.items():
        groups[name] = dict(count=count, ready=0)
    summary["count"] = sum(g["count"] for g in groups.values())
    samples = tiers.verify(root)
    ref = inputs["table"][1].with_name("表格参考.json")
    if not ref.is_file() or ref.is_symlink():
        raise ValueError("缺少第三版表格参考文件")
    if product is not None and (not product.is_file() or product.suffix != ".xctestrun"):
        raise ValueError("指定的 xctestrun 文件无效")

    for name in FIXTURES:
        inputs[name] = generate(run, name)
    product = product or build(run)
    summary["xctestrunSHA256"] = hashlib.sha256(product.read_bytes()).hexdigest()
    all_cases = []
    for name, (images, manifest, count) in inputs.items():
        print(f"开始识别 {name} 组 {count} 张", flush=True)
        dest = run / name
        export(product, dest, images, manifest)
        # evaluate() checks the exact output set, image and result identities,
        # input hashes, stage=complete, outcome=ready and positive timings.
        metrics = local.evaluate(manifest, images, dest / "ocr")
        cases = metrics["cases"]
        if len(cases) != count:
            raise ValueError(f"{name} 应有 {count} 张，实际 {len(cases)} 张")
        write(run / f"{name}-local.json", metrics)
        groups[name].update(metrics["summary"]["all"], ready=len(cases),
                            manifestSHA256=metrics["manifestSHA256"])
        all_cases.extend(cases)
        summary["ready"] += len(cases)
        if name in FIXTURES:
            score = fixtures.evaluate(manifest, dest / "ocr")
            write(run / f"{name}-score.json", score)
            groups[name]["quality"] = score["summary"]["all"]["overall"]

    if len({c["sha256"] for c in all_cases}) != summary["count"]:
        raise ValueError("跨组图片重复，不能计入独立样本数")
    summary["metrics"] = local.summary(all_cases)
    tier = tiers.report_for(samples, {k: run / k / "ocr" for k in tiers.GROUPS})
    write(run / "tier.json", tier)
    quality = tables.evaluate(root, run / "table/ocr")
    write(run / "quality.json", quality)
    data = quality["summary"]
    summary["classification"] = {k: tier[k] for k in ("all", "byTier", "ordinaryText")}
    summary["structure"] = data["structure"]
    summary["quality"] = {k: data[k] for k in ("detected", "primary", "includingSupplement")}
    checks = dict(ordinaryTextNoFalseTable=not tier["ordinaryText"]["falseTables"],
                  primaryTableRateAbove90=data["primary"]["passed"] * 10 > data["count"] * 9)
    extra = table_evidence(run, product, {row["sha256"] for row in all_cases}, checks)
    summary["tableEvidence"] = extra["summary"]["all"]
    summary["combined"] = local.summary(all_cases + extra["cases"])
    summary.update(status="COMPLETE", checks=checks)
    print(f"识别完成 {summary['ready']}/{summary['count']} 张，固定组分类正确 "
          f"{tier['all']['correct']}/{tier['all']['count']}，表格文字主口径达标 "
          f"{data['primary']['passed']}/{data['count']}。输出完成不代表整图质量已验收。")
    return 0 if all(checks.values()) else 2


def table_evidence(run, product, seen, checks):
    # Keep the historical 159-image denominator stable. The extra cohort has
    # complete ground truth, including intentional blanks and legal near matches.
    review = run / "evidence"
    review.mkdir()
    renderer = review / "render"
    invoke(review / "compile.log", ["swiftc", SCRIPTS / "render-table-evidence.swift", "-o", renderer])
    images = review / "images"
    images.mkdir()
    invoke(review / "render.log", [renderer], cwd=images)
    manifest = images / "manifest.json"
    export(product, review / "results", images, manifest)
    extra = importlib.import_module("score-table-evidence").evaluate(manifest, review / "results/ocr")
    if seen & {row["sha256"] for row in extra["cases"]}:
        raise ValueError("新旧样本出现重复图片")
    write(review / "score.json", extra)
    measured = extra["summary"]["all"]
    checks["extraTableStructure"] = measured["structure"]["gridCorrect"] == measured["count"]
    checks["extraIndependentBlanks"] = measured["structure"]["correctBlanks"] == measured["structure"]["expectedBlanks"]
    checks["extraTableText"] = measured["textPassed"] == measured["count"]
    print(f'新增表格 {measured["count"]} 张，结构正确 {measured["structure"]["gridCorrect"]}，'
          f'逐格正确 {measured["structure"]["correctCells"]}/{measured["structure"]["expectedCells"]}')
    return extra


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="含表格、文字的样本根目录")
    parser.add_argument("--run", type=Path, required=True, help="本机新建或空白输出目录")
    parser.add_argument("--xctestrun", type=Path, help="复用已生成的客户端测试构建")
    args = parser.parse_args()
    os.umask(0o077)
    run = args.run.resolve()
    run.mkdir(parents=True, exist_ok=True)
    if any(run.iterdir()):
        parser.error("--run 必须为新目录或空目录，已有结果不会覆盖")
    summary = dict(status="INCOMPLETE", groups={}, ready=0,
                   scope="本机识别与自动评分。结构仅覆盖有网格参考的图片，文字参考未独立人工验收。")
    try:
        return regression(args.root.resolve(), run, args.xctestrun and args.xctestrun.resolve(), summary)
    except (OSError, ValueError, KeyError, TypeError) as exc:
        print(f"截图回归未完成，{exc}", file=sys.stderr)
        return 1
    finally:
        write(run / "summary.json", summary)


if __name__ == "__main__":
    sys.exit(main())
