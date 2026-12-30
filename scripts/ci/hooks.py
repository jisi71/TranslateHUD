"""Install only into a repository with no other hooks of the same names."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from common import fingerprint, head, latest, load, local_config, root, sha, state, write
from privacy import check_paths, git, outgoing, staged

HOOKS = ("pre-commit", "post-commit", "pre-push")
SCRIPT = """#!/bin/sh
# TranslateHUD local gate v1
set -eu
exec python3 -I -B "$(git rev-parse --path-format=absolute --git-common-dir)/translatehud-ci/hook/entry.py" NAME "$@"
"""
ENTRY = """import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from hooks import main
main()
"""


def install(samples):
    samples = samples.resolve(strict=True)
    if not (samples/"表格").is_dir() or not (samples/"文字").is_dir():
        raise ValueError("请选择含文字、表格及黄金集的本机目录")
    if subprocess.run(["git","config","--get","core.hooksPath"], stdout=subprocess.DEVNULL).returncode != 1:
        raise ValueError("已有自定义 hooksPath，不能覆盖")
    base = state()
    base.mkdir(mode=0o700, exist_ok=True)
    hooks = base.parent/"hooks"
    hooks.mkdir(exist_ok=True)
    for name in HOOKS:
        item = hooks/name
        if item.is_symlink() or (item.exists() and item.read_text() != SCRIPT.replace("NAME",name)):
            raise ValueError(f"存在其他 {name} 钩子，保留原配置")
    private_dir = base/"hook"
    if private_dir.is_symlink():
        raise ValueError("钩子目录不能指向其他目录")
    private_dir.mkdir(mode=0o700, exist_ok=True)
    # Worktrees share the privacy hook. Only explicitly registered directories execute checks.
    for name in ("common.py","privacy.py","hooks.py"):
        tmp = private_dir/(name+".new")
        shutil.copyfile(Path(__file__).with_name(name), tmp)
        os.replace(tmp, private_dir/name)
    (private_dir/"entry.py").write_text(ENTRY)
    cfg = local_config()
    cfg.setdefault("trusted", {})[str(root())] = {"samples":str(samples)}
    write(base/"local.json", cfg)
    for name in HOOKS:
        with tempfile.NamedTemporaryFile("w", dir=hooks, delete=False) as tmp:
            tmp.write(SCRIPT.replace("NAME",name))
        os.chmod(tmp.name,0o700)
        os.replace(tmp.name,hooks/name)
    print("已启用提交检查。本机快检仅在登记的工作目录执行。")


def verify_baselines(run):
    folder = state()/"baselines"
    for role in ("release", "development"):
        key = load(folder/(role+".json"))["hash"]
        if (key != run.get("baselineIDs",{}).get(role) or
                fingerprint(load(folder/(key+".json"))) != key):
            raise ValueError("基线已变化，需重新验证并同步状态")


def module_receipt(tip, base):
    path, run = latest("merge", tip)
    if (not base.strip("0") or run.get("base") != base or
            run.get("tree") != git("rev-parse",tip+"^{tree}").decode().strip()):
        raise ValueError("提交或主线与本机选测版本不同，需重新核对累计差异")
    diff = git("diff","--no-renames","--name-only","-z",base,tip,"--")
    files = sorted(os.fsdecode(x) for x in diff.split(b"\0") if x)
    plan = run.get("plan", {})
    if (not files or files != run.get("files") or not plan.get("modules")
            or run.get("scopeID") != fingerprint(plan) or not run.get("steps")
            or any(s["code"] or run["evidence"].get(s["name"]+".log") != s["digest"] for s in run["steps"])):
        raise ValueError("本机选测记录不完整或与分支改动不一致")
    steps = {step["name"]:step for step in run["steps"]}
    if "diff" not in steps or len(steps) != len(run["steps"]):
        raise ValueError("选测缺少差异检查或重复记账")
    for name, count in (("client",len(plan["client"])), ("backend",sum(map(len,plan["backend"].values())))):
        if count and steps.get(name,{}).get("passed") != count:
            raise ValueError("通过数与选测计划不一致")
    if "appcast.xml" in files or run.get("pendingPackage") is not False:
        raise ValueError("发布订阅和待公证版本不能仅凭模块测试同步")
    for name in {"tables","golden"}.intersection(plan["checks"]):
        if steps.get(name,{}).get("passed") != 5:
            raise ValueError("样本专项记录不完整")
    if {"text", "grid", "screenshots"}.intersection(plan["checks"]):
        if "screenshots" not in steps or "comparison.json" not in run["evidence"]:
            raise ValueError("缺少截图执行或对比记录")
        verify_baselines(run)
    return path, run


def handle_push(remote, lines, trusted):
    for line in lines:
        ref, oid, target, old = line.strip().split()
        if not oid.strip("0"):
            if target == "refs/heads/main":
                raise ValueError("拒绝删除主线")
            continue
        tip = outgoing(oid, old, remote)
        if target == "refs/heads/main":
            if not trusted or tip != head():
                raise ValueError("仅允许从登记的本机目录同步当前已验收提交")
            if old.strip("0") and subprocess.run(["git","merge-base","--is-ancestor",old,tip]).returncode:
                raise ValueError("主线只允许快进")
            latest("quick",tip)
            _, status = latest("attestation",tip)
            if status.get("validation") == "merge":
                path, run = module_receipt(tip, old)
                if status.get("base") != old:
                    raise ValueError("主线与回传状态时不一致")
            else:
                path, run = latest("full",tip)
                verify_baselines(run)
            if status.get("offline") != sha(path/"report.json"):
                raise ValueError("最近验证结果尚未回传")
            if run.get("pendingPackage") is not False:
                raise ValueError("待公证版本不能同步到主线")
        elif trusted and target.startswith("refs/heads/"):
            latest("quick",tip)


def main():
    os.umask(0o077)
    try:
        mode = sys.argv[1]
        trusted = str(root()) in local_config().get("trusted",{})
        if mode == "pre-commit":
            staged()
        elif mode == "pre-push":
            handle_push(sys.argv[2], sys.stdin, trusted)
        elif mode == "post-commit" and trusted:
            # Never invoke from an unregistered clone, rebase, or detached worktree.
            if subprocess.run(["git","symbolic-ref","-q","HEAD"],stdout=subprocess.DEVNULL).returncode:
                return
            if any(Path(os.fsdecode(git("rev-parse","--git-path",name).strip())).exists()
                   for name in ("rebase-merge","rebase-apply","sequencer")):
                return
            target = root()/"scripts/local-ci.py"
            if not target.is_file() or target.is_symlink() or git("status","--porcelain","--","scripts"):
                raise ValueError("未运行快检，缺少受信任的脚本或存在未提交脚本")
            env = {k:v for k,v in os.environ.items() if not k.startswith("GIT_")}
            subprocess.run([sys.executable,"-I","-B",target,"quick"],check=True,env=env)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        sys.exit(f"本机检查未通过。{exc}")
