#!/usr/bin/env python3
"""Index XCTest methods and run self-contained checks or one explicit local entry."""
import argparse
from collections import Counter
from contextlib import nullcontext
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from ci.testhost import verify as verify_test_host
from ci import artifacts

ROOT = Path(__file__).resolve().parents[1]
CATALOG = ROOT / "Config/test-groups.json"
GROUPS = {"product": "常规自动检查", "bundled": "样本回归 · 内置",
          "external": "样本回归 · 外部", "diagnostic": "开发诊断"}
LOCAL = "TRANSLATEHUD_LOCAL_FAILURES"
PREFIX = "TEST_RUNNER_TRANSLATEHUD_"
DECLARATION = re.compile(
    r"^(?:(?:final )?(?:class|extension) (\w+)(?:\s*:\s*XCTestCase)?\s*\{|"
    r"\s*func\s+(test\w+)\s*\()", re.M)
RESULT = re.compile(r"Test Case '-\[TranslateHUDTests\.(\w+) (test\w+)\]' (passed|failed|skipped)")


def catalog():
    config = json.loads(CATALOG.read_bytes())
    methods = {}
    for source in sorted((ROOT / "TranslateHUDTests").rglob("*.swift")):
        code = source.read_text()
        suite = None
        for match in DECLARATION.finditer(code):
            if match[1]:
                suite = match[1]
                continue
            name = f"{suite}/{match[2]}"
            if not suite or name in methods:
                raise ValueError(f"测试归属缺失或重复 {name}")
            methods[name] = dict(group="product", source=str(source.relative_to(ROOT)),
                                 line=code.count("\n", 0, match.start(2)) + 1,
                                 local=code.startswith("#if " + LOCAL))
    if not methods:
        raise ValueError("未发现 XCTest 方法")

    def assign(name, group, **meta):
        if name not in methods or methods[name]["group"] != "product":
            raise ValueError(f"分组中有不存在或重复的入口 {name}")
        methods[name].update(group=group, **meta)

    for suite, members in config["bundled"].items():
        names = ([k for k in methods if k.startswith(suite + "/")] if members == ["*"]
                 else [f"{suite}/{key}" for key in members])
        if not names:
            raise ValueError(f"找不到样本组 {suite}")
        for name in names:
            assign(name, "bundled")
    keys = {"list", "json", "daily", "product", "bundled"}
    for group in ("external", "diagnostic"):
        for key, entry in config[group].items():
            if key in keys:
                raise ValueError(f"入口名称重复 {key}")
            keys.add(key)
            assign(entry["test"], group, key=key, **entry)
    backend = {p.name: "product" for p in sorted((ROOT / "backend/test").glob("*.test.js"))}
    for filename in config["backendBundled"]:
        if filename not in backend:
            raise ValueError(f"找不到后端样本 {filename}")
        backend[filename] = "bundled"
    return methods, backend


def listing(methods, backend):
    for group, label in GROUPS.items():
        entries = [m for m in methods.values() if m["group"] == group]
        print(f'{label}　客户端 {len(entries)} 项（含本机条件编译 {sum(m["local"] for m in entries)} 项）'
              f'　后端 {list(backend.values()).count(group)} 个文件')
        for entry in entries:
            if "key" in entry:
                inputs = ", ".join("TRANSLATEHUD_" + k for k in entry["inputs"])
                if entry["key"] == "screenshots":
                    inputs = "--root 样本根目录 --output 新目录"
                if entry["key"] == "recorded-responses":
                    inputs = "使用 scripts/test-history.py --golden-cases 路径 --output 新目录"
                print(f'  {entry["key"]}　{entry["purpose"]}　{inputs}')


def child_env(methods, entry):
    env = os.environ.copy()
    names = {k for item in methods.values() for k in item.get("inputs", []) + item.get("optional", [])}
    # Shared DATASET_* variables can activate several incompatible probes.
    supplied = {}
    for k in names:
        plain = env.pop("TRANSLATEHUD_" + k, "")
        value = env.pop(PREFIX + k, "") or plain
        if value:
            supplied[k] = value
    for k in entry.get("inputs", []) + entry.get("optional", []):
        if k in supplied:
            env[PREFIX + k] = supplied[k]
    missing = ["TRANSLATEHUD_" + k for k in entry.get("inputs", []) if k not in supplied]
    if missing:
        raise ValueError("未执行，缺少 " + ", ".join(missing))
    return env


def apple_result(log, expected, require_local=False):
    text = log.read_text(errors="replace")
    records = RESULT.findall(text)
    actual = {f"{s}/{m}": state for s, m, state in records}
    # The installed host opt-in controls whether local-failure tests exist.
    include_local = require_local or any(expected[k]["local"] for k in actual if k in expected)
    planned = {k for k, v in expected.items() if include_local or not v["local"]}
    if not records or len(records) != len(actual) or planned != actual.keys():
        raise ValueError(f"客户端执行清单不一致，缺少 {sorted(planned - actual.keys())[:5]}，"
                         f"多出 {sorted(actual.keys() - planned)[:5]}，请核对构建和日志")
    totals = re.findall(r"Executed (\d+) tests?,", text)
    if not totals or int(totals[-1]) != len(actual):
        raise ValueError("XCTest 汇总与逐项记录不符")
    return actual


def node_result(log):
    text = log.read_text(errors="replace")
    totals = {key: int(value) for key, value in re.findall(
        r"^# (tests|pass|fail|skipped|todo|cancelled) (\d+)$", text, re.M)}
    if not totals.get("tests") or totals.get("pass") != totals["tests"]:
        raise ValueError(f"后端测试未全部通过 {totals}")
    return totals


def execute(args, methods, backend):
    entries = {v["key"]: v for v in methods.values() if "key" in v}
    entry = entries.get(args.action, {})
    if entry:
        selected = {entry["test"]: entry}
    else:
        groups = {"product", "bundled"} if args.action == "daily" else {args.action}
        selected = {k: m for k, m in methods.items() if m["group"] in groups}
    env = child_env(methods, entry)
    if args.output:
        folder = args.output.resolve()
        folder.mkdir(mode=0o700, parents=True, exist_ok=False)
    else:
        folder = Path(tempfile.mkdtemp(prefix="translatehud-check-"))
    print(f"本次日志目录 {folder}", flush=True)
    if args.xctestrun:
        verify_test_host(args.xctestrun.resolve())
        apple = ["xcodebuild", "test-without-building", "-xctestrun", str(args.xctestrun.resolve()),
                 "-destination", "platform=macOS"]
    else:
        apple = ["bash", str(ROOT / "scripts/test-macos.sh")]
    if len(selected) > len(methods) / 2:
        filters = ["-skip-testing:TranslateHUDTests/" + k for k in sorted(methods.keys() - selected.keys())]
    else:
        filters = ["-only-testing:TranslateHUDTests/" + k for k in sorted(selected)]
    results = {"action": args.action, "client": {}, "backend": {}, "errors": []}

    if args.action == "failure-history":
        # No archive is created until the first real failure. Avoid an empty
        # XCTest invocation. Leave all input handling to the guarded Swift reader.
        archive = Path.home() / "Library/Application Support/TranslateHUD/LocalFailureRegression"
        try:
            archive.lstat()
        except FileNotFoundError:
            results.update(status="NO_SAMPLES", records=0)
            results["errors"].append("本机没有自动归档，未启动回放，不能计为通过。历史服务回包请用 test-history.py")
            (folder / "summary.json").write_text(json.dumps(results, ensure_ascii=False, indent=2) + "\n")
            raise ValueError(results["errors"][0])

    def run(cmd, filename):
        log = folder / filename
        with log.open("x") as f:
            process = subprocess.run(cmd, cwd=ROOT, env=env, stdout=f, stderr=subprocess.STDOUT)
        if process.returncode:
            results["errors"].append(f"命令退出码 {process.returncode}，见 {log}")
        return log

    try:
        session = artifacts.execution(folder/"client.xcresult") if args.xctestrun else nullcontext([])
        with session as outputs:
            log = run(apple + ["-parallel-testing-enabled", "NO", *outputs] + filters, "client.log")
            actual = apple_result(log, selected, args.require_local or bool(entry.get("local")))
        results["client"] = actual
        if args.action == "failure-history":
            line = re.search(r"^LOCAL_FAILURE_REPLAY (.+)$", log.read_text(errors="replace"), re.M)
            if line is None:
                raise ValueError("本机回放缺少汇总")
            counts = {key: int(value) for key, value in re.findall(r"(\w+)=(\d+)", line[1])}
            results["replay"] = counts
            if not counts["records"]:
                results["status"] = "INCOMPLETE" if counts.get("invalid") else "NO_SAMPLES"
                raise ValueError("没有可回放的本机记录，未覆盖")
            print(f'本机归档 {counts["records"]} 条，已检查文本 {counts["counted"]} 份、图片 {counts["images"]} 张，译文质量未验证')
        results["notCompiled"] = sorted(selected.keys() - actual.keys())
        for group, label in GROUPS.items():
            counts = Counter(v for k, v in actual.items() if selected[k]["group"] == group)
            if counts:
                print(f"{label}　客户端通过 {counts['passed']}，失败 {counts['failed']}，跳过 {counts['skipped']}")
        if results["notCompiled"]:
            print(f"未编入本机条件测试 {len(results['notCompiled'])} 项")
        if any(v != "passed" for v in actual.values()):
            raise ValueError("存在失败或未执行的选定测试，请核对 client.log")
    except (OSError, ValueError) as exc:
        results["errors"].append(str(exc))

    if not entry:
        for group in sorted(groups):
            files = ["backend/test/" + f for f, g in backend.items() if g == group]
            try:
                if not files:
                    raise ValueError("后端测试文件为空")
                log = run(["node", "--test", "--test-reporter=tap", *files], f"{group}.tap")
                totals = node_result(log)
                results["backend"][group] = totals
                print(f"{GROUPS[group]}　后端通过 {totals['pass']}，失败 0，跳过 0")
            except (OSError, ValueError) as exc:
                results["errors"].append(str(exc))
        print("另列外部样本和开发诊断。运行本组不会执行外部图片、在线模型或发布验收。")
    else:
        print("本次只核对所选入口。导出成功不等于内容质量通过。")
    (folder / "summary.json").write_text(json.dumps(results, ensure_ascii=False, indent=2) + "\n")
    if results["errors"]:
        raise ValueError("\n".join(results["errors"]))


def main():
    os.umask(0o077)
    methods, backend = catalog()
    cases = [m["key"] for m in methods.values() if "key" in m]
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("action", nargs="?", default="list", choices=["list", "json", "daily", "product", "bundled", *cases])
    p.add_argument("--output", type=Path, help="运行结果写入全新目录，默认使用独立临时目录")
    p.add_argument("--xctestrun", type=Path, help="可选，使用与测试源码相符的现有本机构建")
    p.add_argument("--require-local", action="store_true", help="所选分组必须包含其本机条件测试")
    p.add_argument("--root", type=Path, help="screenshots 专用，含表格、文字两个目录的素材根目录")
    args = p.parse_args()
    if args.action == "screenshots":
        if not args.root or not args.output or args.require_local:
            p.error("请为完整截图回归指定 --root 样本根目录 --output 新目录")
        cmd = [sys.executable, "-B", str(ROOT / "scripts/test-screenshot-regression.py"),
               "--root", str(args.root), "--run", str(args.output)]
        if args.xctestrun:
            cmd += ["--xctestrun", str(args.xctestrun)]
        sys.exit(subprocess.call(cmd))
    if args.root:
        p.error("--root 只用于 screenshots")
    if args.action == "list":
        listing(methods, backend)
    elif args.action == "json":
        print(json.dumps(dict(client=methods, backend=backend), ensure_ascii=False, indent=2))
    else:
        execute(args, methods, backend)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(str(error))
