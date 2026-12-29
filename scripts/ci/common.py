"""Local evidence lives under the common git directory, never in a distributable tree."""
import hashlib
import json
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

from privacy import git, state, root


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def load(path):
    return json.loads(path.read_bytes())


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False, sort_keys=True,
                                     separators=(",", ":"), allow_nan=False).encode()).hexdigest()


def build_id(plan):
    """Bind the XCTest plan to its compiled host, resources and test bundle."""
    host = plan.parent / "Debug/TranslateHUD.app"
    binary = host / "Contents/MacOS/TranslateHUD"
    test = host / "Contents/PlugIns/TranslateHUDTests.xctest/Contents/MacOS/TranslateHUDTests"
    if (plan.is_symlink() or host.is_symlink() or not plan.is_file() or
            not binary.is_file() or not test.is_file()):
        raise ValueError("测试清单、客户端或测试程序缺失")
    entries = {}
    for file in sorted(host.rglob("*")):
        name = str(file.relative_to(host))
        if file.is_symlink():
            if not file.resolve(strict=True).is_relative_to(host.resolve()):
                raise ValueError("测试程序引用了包外文件")
            entries[name] = ["link", str(file.readlink())]
        elif file.is_file():
            entries[name] = ["file", sha(file)]
    return fingerprint({"plan": sha(plan), "host": entries})


def write(path, data):
    path.parent.mkdir(mode=0o700, exist_ok=True, parents=True)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as f:
        json.dump(data, f, ensure_ascii=False, indent=2, allow_nan=False)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name, path)


def head():
    return git("rev-parse", "--verify", "HEAD").decode().strip()


def checked_source():
    paths = git("status", "--porcelain=v1", "-z", "--untracked-files=normal")
    if paths:
        raise ValueError("工作目录存在改动，请提交待测代码，或从干净的独立工作目录运行。")
    return dict(revision=head(), tree=git("rev-parse", "HEAD^{tree}").decode().strip())


def assert_source(info):
    current = checked_source()
    if any(info.get(k) != v for k, v in current.items()):
        raise ValueError("源码与测试记录不一致，请重新运行。")


def local_config():
    path = state() / "local.json"
    return load(path) if path.exists() else {}


def folder(kind, revision):
    parent = state() / "runs" / revision
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix=kind + "-", dir=parent))


def save_result(path, report):
    write(path / "report.json", report)
    pointer = path.parent / (report["kind"] + ".json")
    write(pointer, {"folder": path.name, "hash": sha(path / "report.json")})


def latest(kind, revision, *, require_pass=True):
    parent = state() / "runs" / revision
    pointer = parent / (kind + ".json")
    if not pointer.is_file():
        raise ValueError(f"当前提交缺少 {kind} 记录。")
    info = load(pointer)
    path = parent / info["folder"]
    if path.resolve().parent != parent.resolve() or path.is_symlink():
        raise ValueError("本机记录位置无效")
    if sha(path / "report.json") != info["hash"]:
        raise ValueError("记录校验不符")
    data = load(path / "report.json")
    if data["kind"] != kind or data["revision"] != revision or (require_pass and data["status"] != "PASS"):
        raise ValueError(f"{kind} 未通过或不属于本次提交。")
    for relative, digest in data.get("evidence", {}).items():
        item = path / relative
        if not item.resolve().is_relative_to(path.resolve()) or sha(item) != digest:
            raise ValueError(f"{kind} 的证据已改变")
    return path, data


def run_step(dirpath, name, argv, cwd, *, env=None, extra_env=None, timeout=3600):
    log = dirpath / (name + ".log")
    start = time.monotonic()
    clean = env if env is not None else {k: v for k, v in os.environ.items()
        if not k.startswith(("GIT_", "TRANSLATEHUD_", "TEST_RUNNER_TRANSLATEHUD_", "TRIAL_",
                             "TRANSLATION_", "CLOUDBASE_", "TCB_", "QUALITY_FEEDBACK_", "SPARKLE_",
                             "DEEPSEEK_", "OPENAI_", "GH_", "GITHUB_", "TENCENTCLOUD_"))}
    if extra_env:
        clean = dict(clean, **extra_env)
    with log.open("xb") as f:
        p = subprocess.run(argv, stdout=f, stderr=subprocess.STDOUT, cwd=cwd, env=clean, timeout=timeout)
    return dict(name=name, code=p.returncode, elapsed=round(time.monotonic()-start, 3), digest=sha(log))


def python(name):
    return [sys.executable, "-B", "scripts/" + name + ".py"]


def make_run(kind, info, worker):
    path = folder(kind, info["revision"])
    record = dict(info, version=1, kind=kind, status="INCOMPLETE", started=now(), steps=[], evidence={})
    save_result(path, record)
    print(f"本机 {kind} · {info['revision'][:10]} · 记录 {path}", flush=True)
    try:
        worker(path, record)
        if not record["steps"] or any(x["code"] for x in record["steps"]):
            raise ValueError(f"{kind} 有失败或遗漏，请查看本次日志。")
        record["status"] = "PASS"
    except (Exception, KeyboardInterrupt) as exc:
        record.update(status="BLOCKED", error=str(exc) or type(exc).__name__)
        raise
    finally:
        record["ended"] = now()
        record["evidence"].update({step["name"]+".log":step["digest"] for step in record["steps"]})
        save_result(path, record)
        print(f"{kind} {record['status']}", flush=True)
    return path, record
