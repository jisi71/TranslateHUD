#!/usr/bin/env python3
"""五个专项都要有输入和结论。三张真实截图和九张合成图按来源单列。"""
import argparse
from hashlib import sha256
import importlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

base = importlib.import_module("test-screenshot-regression")
groups = importlib.import_module("test-groups")
# Independent visual transcripts stored next to the local screenshot data.
V1 = {
    "merged.json": "bd7a4ac58b0117e8ecbcbdc08686f7162b73821fb8bc115b95216bf0aa89571f",
    "blue.json": "81880f7609e122524cffa160d76b4808e9f8530f131674fe9c9cd6ae02f7107d",
}
# v2 transcribes the source as printed, including source typos. Retain the
# entire prior revision for a like-for-like audit, with the same assertions.
REFERENCES = {"v1": V1, "v2": {**V1, "blue.json": "fdf141b97dbf2ffaee49481facfafb22e4e2c95389512ec58abfade56912e0a0"}}
REAL = {"merged-table": 1, "blue-table": 2, "orange-table": 3}
GENERATED = {"multi-table": ("multi", 4), "orange-variants": ("variants", 5)}


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def prepare(root, out, report):
    table = root / "表格"
    expected = json.loads((base.PROJECT / "docs/截图识别分级基线.json").read_bytes())["cases"]
    pins = {r["index"]: r["sha256"] for r in expected if r["group"] == "table"}
    manifest = json.loads((table / "测试基线-2026-12-28-v3/图片清单与哈希.json").read_bytes())
    images = {}
    for i in REAL.values():
        row, = [s for s in manifest["cases"] if s["index"] == i]
        if Path(row["file"]).name != row["file"]:
            raise ValueError("表格原图须位于样本目录")
        src = table / row["file"]
        if row["sha256"] != pins[i] or digest(src) != pins[i]:
            raise ValueError(f"固定表格 {i} 身份不符")
        images[i] = src
        report["images"][f"table-{i:02}"] = pins[i]
    ref = table / ("专项参考-" + report["revision"])
    for name, pin in report["references"].items():
        if digest(ref / name) != pin:
            raise ValueError(f"{name} 专项参考不匹配")
    for directory, _ in GENERATED.values():
        (out / directory).mkdir()
    script = base.SCRIPTS / "render-table-scenarios.swift"
    report["generator"] = digest(script)
    base.invoke(out / "generate.log", ["swift", "-module-cache-path", out / "modules", script], cwd=out)
    for directory, count in GENERATED.values():
        files = sorted((out / directory).glob("*.png"))
        hashes = {str(f.relative_to(out)): digest(f) for f in files}
        if len(files) != count or len(set(hashes.values())) != count:
            raise ValueError("生成样本缺失或重复")
        report["images"].update(hashes)
    return {
        "multi-table": dict(TABLE_SAMPLES=out / "multi"),
        "merged-table": dict(MERGED_SAMPLE=images[1], MERGED_EXPECTED=ref / "merged.json"),
        "blue-table": dict(BLUE_SAMPLE=images[2], BLUE_EXPECTED=ref / "blue.json"),
        "orange-table": dict(ORANGE_SAMPLE=images[3]),
        "orange-variants": dict(ORANGE_VARIANTS=out / "variants", VARIANT_LAYOUT="10x6-title"),
    }


def execute(key, env, out, build, tests):
    folder = out / key
    clean = {k: v for k, v in os.environ.items()
             if not k.startswith(("TEST_RUNNER_TRANSLATEHUD_", "TRANSLATEHUD_"))}
    clean.update({"TRANSLATEHUD_" + k: str(v) for k, v in env.items()})
    cmd = [sys.executable, "-B", base.SCRIPTS / "test-groups.py", key,
           "--output", folder, "--xctestrun", build]
    with (out / (key + ".log")).open("xb") as log:
        run = subprocess.run(cmd, env=clean, stdout=log, stderr=subprocess.STDOUT)
    result = json.loads((folder / "summary.json").read_bytes())
    if result["client"] == {tests[key]: "failed"}:
        return "FAIL"
    if run.returncode or result["errors"] or result["client"] != {tests[key]: "passed"}:
        return "INCOMPLETE"
    if key in GENERATED:
        log = (folder / "client.log").read_text(errors="replace")
        pattern = r"^LOCAL_SAMPLE_(\d+) " if key == "multi-table" else r"^VISION_DIRECT_VARIANT (\S+) "
        names = re.findall(pattern, log, re.M)
        if len(names) != len(set(names)) or len(names) != GENERATED[key][1]:
            return "INCOMPLETE"
    return "PASS"


def main():
    os.umask(0o077)
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--root", type=Path, required=True)
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--xctestrun", type=Path)
    p.add_argument("--revision", choices=REFERENCES, default="v2", help="v2 按原图字面复核，v1 重现最初参考")
    args = p.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=False)
    report = dict(status="INCOMPLETE", fixed=REAL, synthetic=list(GENERATED),
                  historicalOriginals=False, revision=args.revision, references=REFERENCES[args.revision], images={},
                  results={k: "INCOMPLETE" for k in [*REAL, *GENERATED]}, errors=[])
    try:
        inputs = prepare(args.root.resolve(), out, report)
        build = args.xctestrun.resolve() if args.xctestrun else base.build(out)
        if not build.is_file():
            raise ValueError("缺少测试构建")
        tests = {m["key"]: name for name, m in groups.catalog()[0].items() if m["group"] == "external"}
        for key, env in inputs.items():
            try:
                report["results"][key] = execute(key, env, out, build, tests)
            except (OSError, ValueError, KeyError) as exc:
                report["errors"].append(f"{key} {exc}")
            print(key, report["results"][key], flush=True)
        states = set(report["results"].values())
        if "INCOMPLETE" not in states:
            report["status"] = "FAIL" if "FAIL" in states else "PASS"
    except (OSError, ValueError, KeyError) as exc:
        report["errors"].append(str(exc))
    finally:
        base.write(out / "summary.json", report)
        for error in report["errors"]:
            print(error, file=sys.stderr)
        print(report["status"], out / "summary.json")
    return {"PASS": 0, "FAIL": 2, "INCOMPLETE": 1}[report["status"]]


if __name__ == "__main__":
    sys.exit(main())
