"""Offline packaging and release checks for the two translation service entry points."""
import os
import re
import stat
import subprocess
import tempfile
import zipfile
from pathlib import Path, PurePosixPath

from common import assert_source, fingerprint, load, root, run_step, sha, write
from privacy import git

ACCOUNT = "trial"
WORKER = "trial-stream-shared"
ENTRY = {ACCOUNT: ("index.js",), WORKER: ("index.js", "workerGate.js", "server.js", "scf_bootstrap")}
TOKENIZER = "src/tokenizers/deepseek-v4/tokenizer.json"
TOKENIZER_SHA = "97d2f31b020d18b5aee5c9b3d5b4efb10ea210f3fe3f7dffe3f1cd90542d6b19"


def isolated(home):
    return dict(PATH=os.environ["PATH"], HOME=str(home), TMPDIR=str(home), LANG="en_US.UTF-8", CI="true")


def install_locked(directory, home):
    """No registry access, lifecycle scripts, shell settings, keys or installed source tree."""
    lock = load(directory/"package-lock.json")["packages"]
    if load(directory/"package.json")["dependencies"] != lock[""]["dependencies"]:
        raise ValueError("运行依赖与锁文件不一致")
    for name, item in lock.items():
        if not name:
            continue
        if (not name.startswith("node_modules/") or ".." in Path(name).parts or
                not item.get("resolved", "").startswith("https://registry.npmjs.org/") or
                not item.get("integrity", "").startswith("sha512-")):
            raise ValueError("未锁定的后端依赖")
    cache = Path(os.environ.get("npm_config_cache") or Path.home()/".npm").resolve()
    cmd = ["npm", "ci", "--offline", "--ignore-scripts", "--no-fund", "--no-audit",
           "--registry=https://registry.npmjs.org", "--cache", str(cache)]
    try:
        subprocess.run(cmd, cwd=directory, env=isolated(home), check=True, timeout=120,
                       stdout=subprocess.DEVNULL)
    except subprocess.CalledProcessError as error:
        raise ValueError("离线依赖未就绪，请先按 backend/README.md 安装两份锁定依赖") from error
    for name, item in lock.items():
        if name and load(directory/name/"package.json")["version"] != item["version"]:
            raise ValueError("离线运行依赖版本不匹配")


def targets():
    value = load(root()/"backend/release-targets.json")
    if set(value) != set(ENTRY):
        raise ValueError("候选只允许 trial 和 trial-stream-shared")
    return value


def tracked_sources():
    folder = root()/"backend"
    files = git("ls-files", "--full-name", "-z", "--", "backend/src").split(b"\0")
    result = {}
    for raw in filter(None, files):
        name = os.fsdecode(raw).removeprefix("backend/")
        path = folder/name
        if not (re.fullmatch(r"src/[\w-]+\.(js|json)", name) or
                re.fullmatch(r"src/tokenizers/deepseek-v4/(tokenizer\.json|LICENSE|UPSTREAM.md|README.md)", name)):
            raise ValueError("后端源码目录包含未登记的文件")
        if path.is_symlink() or not path.is_file():
            raise ValueError("后端源码不能是链接或缺失文件")
        result[name] = sha(path)
    if result.get(TOKENIZER) != TOKENIZER_SHA or "src/translationLexicon.json" not in result:
        raise ValueError("分词器版本不符或缺少翻译词表")
    return result


def package(role, dest, sources):
    project = root()/"backend"
    entry = project/"functions"/role
    packages = entry if role == ACCOUNT else project
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp)
        build = home/"build"
        build.mkdir()
        for name in ("package.json", "package-lock.json"):
            (build/name).write_bytes((packages/name).read_bytes())
        install_locked(build, home)
        deps = load(build/"package.json")["dependencies"]
        write(build/"package.json", {"name": "translatehud-"+role, "private": True,
                                     "main": "index.js", "dependencies": deps})
        entries = {f: entry/f for f in ENTRY[role]}
        entries.update({name: project/name for name in sources})
        entries["package.json"] = build/"package.json"
        for file in (build/"node_modules").rglob("*"):
            parts = file.relative_to(build).parts
            if ".bin" in parts or file.name == ".package-lock.json":
                continue
            if file.is_symlink():
                raise ValueError("运行依赖不能包含外部链接")
            if file.is_file():
                entries[file.relative_to(build).as_posix()] = file
        with zipfile.ZipFile(dest, "x") as archive:
            for name, file in sorted(entries.items()):
                if file.is_symlink() or file.name.startswith(".env") or file.name == ".npmrc":
                    raise ValueError("候选包含不允许的配置或链接")
                mode = 0o755 if name == "scf_bootstrap" else 0o644
                item = zipfile.ZipInfo(name)
                item.create_system = 3
                item.external_attr = (stat.S_IFREG | mode) << 16
                archive.writestr(item, file.read_bytes(), compress_type=zipfile.ZIP_DEFLATED, compresslevel=6)
        return {"sha256": sha(dest), "lock": sha(packages/"package-lock.json"), "files": len(entries),
                "dependencies": deps}


def extract_verified(file, digest, dest):
    if file.is_symlink() or sha(file) != digest:
        raise ValueError("函数包与登记的摘要不匹配")
    dest.mkdir(mode=0o700, parents=True, exist_ok=False)
    with zipfile.ZipFile(file) as archive:
        for item in archive.infolist():
            path = PurePosixPath(item.filename)
            if path.is_absolute() or ".." in path.parts or "\\" in item.filename:
                raise ValueError("函数包中含非法路径")
            # npm's command links are not loaded by either runtime. Exclude the
            # whole bin directory from both the snapshot and the test sandbox.
            if "node_modules" in path.parts and ".bin" in path.parts:
                continue
            if stat.S_ISLNK(item.external_attr >> 16):
                raise ValueError("函数包中含链接")
            if not item.is_dir():
                output = dest/path
                output.parent.mkdir(parents=True, exist_ok=True)
                with output.open("xb") as stream:
                    stream.write(archive.read(item))
                if item.filename == "scf_bootstrap" and item.external_attr >> 16 & 0o111:
                    output.chmod(0o755)


def unpack(path, folder, report):
    for role in ENTRY:
        extract_verified(path/(role+".zip"), report["artifacts"][role]["sha256"], folder/role)
        files = {p.relative_to(folder/role).as_posix(): sha(p)
                 for p in (folder/role/"src").rglob("*") if p.is_file()}
        if fingerprint(files) != report["sources"]:
            raise ValueError("部署包的共享源码不匹配")
    if not os.access(folder/WORKER/"scf_bootstrap", os.X_OK):
        raise ValueError("缺少可执行的 HTTP 函数入口")


def test_packages(path, record, packages, tmp, baseline=None):
    from checks import validate_test_log
    backend = root()/"backend"
    deploy = backend/"deployment-tests"
    env = dict(isolated(tmp), TRIAL_CANDIDATE_ROOT=str(packages/WORKER),
               TRIAL_DIRECT_WORKER_ROOT=str(packages/WORKER),
               TRIAL_DAILY_QUOTA_ROOT=str(packages/WORKER), TRIAL_ACCOUNT_ROOT=str(packages/ACCOUNT),
               TRIAL_RETRY_TEST_ROOT=str(packages/WORKER/"src"), TRIAL_SPEED_TEST_ROOT=str(packages/WORKER/"src"))
    files = [deploy/n for n in ("daily-quota.test.js", "trial-worker-direct-routes.test.js",
                               "trial-stream-tokenizer-warm.test.js", "staged-services.test.js")]
    files += [backend/"test"/n for n in ("retryWaiver.test.js", "translationSpeed.test.js")]
    if baseline is not None:
        env.update(TRIAL_BASELINE_ROOT=str(baseline/WORKER), TRIAL_ACCOUNT_BASELINE=str(baseline/ACCOUNT),
                   TRIAL_SPEED_BASELINE_ROOT=str(baseline/WORKER/"src"))
        files.extend([deploy/"trial-stream-quota-timing.test.js", deploy/"service-parity.test.js"])
    cmd = ["node", "--test", "--test-reporter=tap", *files]
    step = run_step(path, "service-tests", cmd, root(), env=env, timeout=180)
    record["steps"].append(step)
    record["evidence"]["service-tests.log"] = step["digest"]
    if step["code"]:
        raise ValueError("候选包测试失败，见 service-tests.log")
    return validate_test_log("backend", path/"service-tests.log")


def stage(directory, source, record):
    assert_source(source)
    directory.mkdir(mode=0o700)
    sources = tracked_sources()
    manifest = {"revision": source["revision"], "tree": source["tree"], "targets": targets(),
                "sources": fingerprint(sources), "artifacts": {}}
    for role in ENTRY:
        manifest["artifacts"][role] = package(role, directory/(role+".zip"), sources)
    with tempfile.TemporaryDirectory() as work:
        packages = Path(work)/"packages"
        unpack(directory, packages, manifest)
        manifest["packageTests"] = test_packages(directory.parent, record, packages, Path(work))
    assert_source(source)
    write(directory/"manifest.json", manifest)
    for name in ("manifest.json", *(role+".zip" for role in ENTRY)):
        record["evidence"]["services/"+name] = sha(directory/name)
    print("离线双包检查通过", manifest["packageTests"], flush=True)
    return sha(directory/"manifest.json")


def checked_manifest(path, full):
    f = path/"services/manifest.json"
    manifest = load(f)
    if (sha(f) != full["services"] or manifest["revision"] != full["revision"] or
            manifest["tree"] != full["tree"] or manifest["targets"] != targets() or
            manifest["sources"] != fingerprint(tracked_sources()) or manifest["packageTests"] < 1):
        raise ValueError("服务端候选版本或打包证据已变化")
    for role in ENTRY:
        a = path/"services"/(role+".zip")
        if a.is_symlink() or sha(a) != manifest["artifacts"][role]["sha256"]:
            raise ValueError("候选函数包变化")
    return manifest


def verify_comparison(file, manifest, run, model):
    """Recompute coverage and paired regressions. Never treat a dry run as provider evidence."""
    import metrics
    report = load(file)
    plan = load(file.parent/"plan.json")
    reference = manifest["targets"][WORKER]["baselineSHA256"]
    if (report["simulation"] is not False or not all(report.get(k) == v for k, v in plan.items()) or
            report["revision"] != run["revision"] or report["manifest"] != run["services"] or
            report["candidate"] != manifest["artifacts"][WORKER]["sha256"] or report["baseline"] != reference or
            report["model"] != model["model"] or report["golden"] != model["goldenSHA256"]):
        raise ValueError("配对结果与实际版本、模型或测试集不一致")
    required = {(row["id"], n) for row in model["items"] for n in range(1, report["rounds"] + 1)}
    if not required or type(report["perSide"]) is not int or report["perSide"] < len(required):
        raise ValueError("缺少完整的对照组")
    pair_files = [file.parent/f"pair-{i}.json" for i in range(report["perSide"])]
    if fingerprint([sha(p) for p in pair_files]) != report["pairDigest"]:
        raise ValueError("配对回包摘要不一致")
    pairs = [load(p) for p in pair_files]
    groups = []
    for side in ("before", "after"):
        info = report["results"][side]
        attempts = file.parent/side/"attempts.json"
        graded = file.parent/side/"graded.json"
        rows = load(attempts)
        grades = load(graded)
        if (info["settled"] != report["perSide"] or len(rows) != report["perSide"] or len(grades) != len(rows) or
                sha(attempts) != info["attemptsSHA256"] or sha(graded) != info["gradesSHA256"] or
                {(x["sample"], x["round"]) for x in rows if x["group"] == "full"} != required):
            raise ValueError("配对输入、用量或评分不完整")
        for i, (row, item, pair) in enumerate(zip(rows, grades, pairs)):
            rec = pair[side]
            if (pair["index"] != i or rec["id"] != row["sample"] or rec["round"] != row["round"] or
                    rec["forwarded"] != 1 or rec["settled"] is not True or rec["status"] != 200 or
                    rec["meter"]["receipts"] != 1 or rec["meter"]["events"] != 1 or
                    pair["before"]["meter"]["sourceTokens"] != pair["after"]["meter"]["sourceTokens"] or
                    rec["usage"]["total_tokens"] != row["tokens"] or rec["totalMS"] != row["totalMS"] or
                    rec["firstMS"] != row["firstMS"] or item["id"] != f'{rec["id"]}-r{rec["round"]}' or
                    row["ok"] != (not item["issues"]) or row["group"] not in ("full", "extra")):
                raise ValueError("配对结果与逐条回执、耗时或评分不符")
        groups.append(rows)
    has_extra = report["perSide"] > len(required)
    if has_extra != bool(plan["extraSHA256"]) or has_extra != ("extra" in report):
        raise ValueError("补充样本与分组信息不完整")
    for name in (["full", "extra"] if has_extra else ["full"]):
        selected = [[row for row in rows if row["group"] == name] for rows in groups]
        if metrics.compare(*selected) != report[name]:
            raise ValueError("分组对照与逐条结果不符")
    paired = metrics.compare(*groups)
    if paired != report["all"] or paired["status"] != "MEASURED":
        raise ValueError("同一输入存在退步或记录缺失，须复核后再决定发布")
