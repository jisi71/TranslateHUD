"""Resolve a Git diff to tests. A plan is never a test receipt."""
from collections import defaultdict
from fnmatch import fnmatchcase
import json
import os
import subprocess

from common import head, load, python, root
from privacy import check_paths, git

ACTIONS = {"docs", "web", "syntax", "inventory", "grouping", "hooks", "backend-gate",
           "release-gate", "lab", "consistency", "updates", "release-tools", "build",
           "text", "grid", "screenshots", "tables", "golden"}
SAMPLES = {"text", "grid", "screenshots", "tables", "golden"}


def main_base(revision):
    base = git("rev-parse", "--verify", "refs/remotes/origin/main^{commit}").decode().strip()
    if base == revision or subprocess.run(["git", "merge-base", "--is-ancestor", base, revision]).returncode:
        raise ValueError("合入需在 origin/main 上有新的快进提交，请先核对主线")
    return base


def parent(revision):
    ids = git("rev-list", "--parents", "-n", "1", revision).decode().split()
    if len(ids) > 1:
        return ids[1]
    if git("rev-parse", "--is-shallow-repository").strip() == b"true":
        raise ValueError("浅克隆缺少提交的父版本")
    return git("hash-object", "-t", "tree", "--stdin", data=b"").decode().strip()


def names(raw):
    check_paths(raw)
    return sorted({os.fsdecode(item) for item in raw.split(b"\0") if item})


def difference(base, revision):
    # Both sides of a rename matter, even if the contents are identical.
    return names(git("diff", "--no-renames", "--name-only", "-z", base, revision, "--"))


def catalog(tree):
    return json.loads(subprocess.check_output(python("test-journeys")+["json"], cwd=tree))


def plan(paths, tree, *, rules=None, rows=None):
    rules = load(tree/"Config/test-impact.json") if rules is None else rules
    if not paths:
        raise ValueError("没有可检查的文件差异")
    checks, modules, wanted, files = set(), set(), set(), set()
    for path in paths:
        matched = False
        for label, spec in rules.items():
            if not any(fnmatchcase(path, pattern) for pattern in spec["paths"]):
                continue
            if (not (set(spec) - {"paths"}) or set(spec) - {"paths","checks","client","backend"}
                    or any(not isinstance(v, list) or not v for v in spec.values())):
                raise ValueError(f"无效的选测规则 {label}")
            matched = True
            modules.add(label)
            checks.update(spec.get("checks", []))
            for platform in ("client", "backend"):
                wanted.update((platform, key) for key in spec.get(platform, []))
        if path.startswith(("TranslateHUDTests/", "backend/test/")) and path.endswith((".swift", ".test.js")):
            if (tree/path).is_file():
                files.add(path)
            elif not matched:
                # A removed test must have an explicit replacement, not a zero-case PASS.
                raise ValueError(f"测试文件已移除，请在选测表登记替代覆盖 {path}")
        elif not matched:
            raise ValueError(f"请先在 Config/test-impact.json 归类 {path}")
    if checks - ACTIONS:
        raise ValueError(f"无法执行的选测步骤 {sorted(checks - ACTIONS)}")
    selected = {}
    if files or wanted:
        by_selector, by_file = defaultdict(list), defaultdict(list)
        for row in rows if rows is not None else catalog(tree):
            if row["group"] not in ("product", "bundled"):
                continue
            for match in (row["suite"], "@" + row["journey"], "@" + row["journey"] + "/" + row["suite"]):
                by_selector[row["platform"], match].append(row)
            by_file[row["source"]].append(row)
        def include(items):
            for row in items:
                selected[row["suite"],row["name"]] = row
        for pair in sorted(wanted):
            if not by_selector[pair]:
                raise ValueError(f"选测项没有可执行测试 {pair[1]}")
            include(by_selector[pair])
        for path in sorted(files):
            if by_file[path]:
                include(by_file[path])
                modules.add("改动的测试")
            elif not any(label in modules and any(fnmatchcase(path, p) for p in spec["paths"])
                         for label, spec in rules.items()):
                raise ValueError(f"未登记可执行测试 {path}")
    if "screenshots" in checks:
        checks -= {"text", "grid"}
    client, node = {}, defaultdict(list)
    for key, row in sorted(selected.items()):
        if row["platform"] == "client":
            client["/".join(key)] = row["local"]
        else:
            node[row["suite"]].append(row["name"])
    if not (client or node or checks):
        raise ValueError("未选中任何检查")
    return dict(modules=sorted(modules), checks=sorted(checks), client=client, backend=dict(node))


def describe(scope):
    print("涉及", "、".join(scope["modules"]))
    if scope["client"]:
        print("客户端", len(scope["client"]), "项", " ".join(sorted({k.split('/')[0] for k in scope["client"]})))
    if scope["backend"]:
        print("后端", sum(map(len,scope["backend"].values())), "项", " ".join(scope["backend"]))
    if scope["checks"]:
        print("专项与工具", " ".join(scope["checks"]))
    print("另查改动格式和隐私路径。", flush=True)


def preview(merge):
    rev = head()
    dirty = names(git("diff","--no-renames","--name-only","-z","HEAD","--")
                  + git("ls-files","--others","--exclude-standard","-z"))
    if merge:
        if dirty:
            raise ValueError("合入计划只适用于已提交的干净工作树")
        base = main_base(rev)
        paths = difference(base, rev)
        label = f"合入 {base[:10]}..{rev[:10]}"
    elif dirty:
        paths, label = dirty, "工作区"
    else:
        paths, label = difference(parent(rev), rev), f"提交 {rev[:10]}"
    print(f"预览 {label} · {len(paths)} 个文件 · 未执行测试")
    describe(plan(paths, root()))
