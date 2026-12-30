"""Retain test evidence. Only scratch directories created by this invocation are disposable."""
from contextlib import contextmanager, nullcontext
import hashlib
import json
import os
import platform
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

CACHES = ("Build/Intermediates.noindex", "Index.noindex", "CompilationCache.noindex",
          "ModuleCache.noindex", "SDKStatCaches.noindex", "SDKExplicitPrecompiledModules")
RETAIN = 2
MARK = "managedXCTestV1"


def _warn(exc):
    # Cleanup must never convert a test failure to success or invalidate a good receipt.
    print(f"测试产物未自动清理，已保留待核对。{exc}", file=sys.stderr)


def _identity(path):
    st = path.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or path.resolve() != path:
        raise ValueError("测试目录所有者、类型或实际路径不符")
    return st.st_dev, st.st_ino


def _pinned(path):
    return os.path.lexists(path/".keep")


def _remove(path, expected):
    if (not shutil.rmtree.avoids_symlink_attacks or _identity(path) != expected or _pinned(path)
            or any(path.rglob(".keep")) or any(path.rglob("*.xcresult"))):
        raise ValueError("测试目录已更换或标记了保留")
    shutil.rmtree(path)


@contextmanager
def build_directory(run):
    """Only take ownership of fresh builds. Never prune a supplied xctestrun or existing DD."""
    dd = Path(run).resolve()/"DerivedData"
    try:
        dd.mkdir(mode=0o700)
    except FileExistsError:
        if dd.is_symlink() or not dd.is_dir():
            raise ValueError("构建目录无效")
        yield dd
        return
    owner = _identity(dd)
    yield dd  # a failed build leaves its original diagnostics and intermediates intact
    try:
        if _identity(dd) != owner or _pinned(dd) or _pinned(dd.parent):
            return
        for name in CACHES:
            part = dd/name
            if not os.path.lexists(part):
                continue
            if part.parent.is_symlink() or part.is_symlink():
                raise ValueError("构建缓存含有目录链接")
            _remove(part, _identity(part))
    except (OSError, ValueError) as exc:
        _warn(exc)


def _receipt(bundle):
    """Use the non-mutating Xcode reader, not the report indexer that edits database.sqlite3."""
    if (bundle.is_symlink() or not bundle.is_dir() or (bundle/"Info.plist").is_symlink()
            or not (bundle/"Info.plist").is_file() or (bundle/"Data").is_symlink()
            or not (bundle/"Data").is_dir()):
        raise ValueError("缺少完整的测试结果包")
    result = subprocess.run(["xcrun","xcresulttool","get","object","--legacy","--path",bundle,
                             "--format","json","--compact"], capture_output=True, check=True, timeout=30)
    data = json.loads(result.stdout)
    metrics = data["metrics"]
    action, = data["actions"]["_values"]
    response = action["actionResult"]
    count = int(metrics["testsCount"]["_value"])
    if (count <= 0 or int(metrics["testsFailedCount"]["_value"]) or int(metrics["errorCount"]["_value"])
            or response["status"]["_value"] != "succeeded" or action["testPlanName"]["_value"] != "TranslateHUD"):
        raise ValueError("测试未完整通过")
    coverage = response.get("coverage", {})
    if not isinstance(coverage, dict) or not isinstance(coverage.get("hasCoverageData", {}), dict):
        raise ValueError("覆盖率信息格式无效")
    return count, int(metrics["testsSkippedCount"]["_value"]), bool(
        coverage.get("archiveRef") and coverage.get("reportRef")
        and str(coverage.get("hasCoverageData", {}).get("_value")).lower() == "true")


@contextmanager
def execution(bundle):
    """Give each test-without-building its own scratch space and a separate permanent result."""
    bundle = Path(bundle).absolute()
    if os.path.lexists(bundle):
        raise ValueError("不覆盖已有测试结果")
    run = bundle.parent.resolve()
    scratch = Path(tempfile.mkdtemp(prefix=".xctest-work-", dir=run))
    owner = _identity(scratch)
    yield ["-derivedDataPath", str(scratch), "-resultBundlePath", str(bundle)]
    try:
        if _identity(scratch) != owner or _pinned(run) or _pinned(scratch):
            return
        _, skipped, coverage = _receipt(bundle)
        if skipped or ((scratch/"Build/ProfileData").exists() and not coverage):
            return
        # Build products are never expected in test-only scratch. Preserve unexpected output.
        if (scratch/"Build/Products").exists():
            return
        _remove(scratch, owner)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        _warn(exc)


def _hash(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _seal(bundle):
    """Bind retention to the original result bytes. An added file or changed link opts out."""
    _identity(bundle)
    if {p.name for p in bundle.iterdir()} != {"Data","Info.plist"} or (bundle/"Info.plist").is_symlink():
        raise ValueError("结果目录包含其他内容")
    _identity(bundle/"Data")
    digest = hashlib.sha256()
    for f in [bundle/"Info.plist", *sorted((bundle/"Data").iterdir())]:
        if (not stat.S_ISREG(f.lstat().st_mode) or f.stat().st_nlink != 1 or
                not f.name.startswith(("data.","refs.","Info.plist"))):
            raise ValueError("不处理未知文件或链接")
        digest.update(os.fsencode(f.name)+b"\0"+_hash(f).encode())
    return digest.hexdigest()


def mark_quick(run, report):
    """Only an explicitly managed quick result can expire. The log remains permanent."""
    if report["kind"] != "quick" or report.get("pendingPackage") is not False:
        return
    try:
        bundle = run/"client.xcresult"
        count, skipped, _ = _receipt(bundle)
        if not skipped and count == len(report["plan"]["client"]) and not _pinned(run):
            report[MARK] = {"digest":_seal(bundle), "identity":list(_identity(bundle)),
                            "platform":[platform.system(),platform.release(),platform.machine()]}
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        _warn(exc)


def _eligible(run):
    rev = run.parent
    if (not re.fullmatch("[0-9a-f]{40,64}",rev.name) or not re.fullmatch("quick-[a-z0-9_-]+",run.name)
            or run.resolve() != run or _pinned(run) or _pinned(rev) or _pinned(run/"client.xcresult")):
        return None
    if any(p.name.startswith(("merge", "full", "attestation", "native", "release", "distribution", "package"))
           for p in rev.iterdir()):
        return None
    file = run/"report.json"
    if file.is_symlink() or not file.is_file() or not (run/"client.xcresult").is_dir():
        return None
    r = json.loads(file.read_bytes())
    if not isinstance(r, dict):
        return None
    if (not isinstance(r.get(MARK), dict) or r.get("kind") != "quick" or r.get("status") != "PASS"
            or r[MARK].get("identity") != list(_identity(run/"client.xcresult"))
            or r.get("pendingPackage") is not False or r.get("revision") != rev.name
            or not isinstance(r.get("ended"),str) or not r["ended"] or not r.get("steps")
            or not isinstance(r.get("plan"),dict) or not isinstance(r["plan"].get("client"),dict)
            or not isinstance(r["steps"],list) or not isinstance(r.get("evidence"),dict)
            or not r["plan"]["client"] or any(not isinstance(s,dict) or s.get("code") != 0 for s in r["steps"])
            or not any(s["name"]=="client" and s.get("passed")==len(r["plan"]["client"])
                       and "reusedFrom" not in s for s in r["steps"])):
        return None
    if (any("client.xcresult" in name for name in r["evidence"]) or (run/"client.log").is_symlink()
            or _hash(run/"client.log") != r["evidence"]["client.log"]):
        return None
    return r


def _open_bundle(bundle):
    """Only retire an idle result. A failed file-usage query is inconclusive."""
    query = subprocess.run(["/usr/sbin/lsof","-nP","-Fn","+D",bundle],
                           capture_output=True,timeout=15)
    return bool(query.returncode != 1 or query.stdout or query.stderr)


def prune(state, *, apply=False):
    """Only expire redundant, unmodified successful quick bundles. Never touch logs or release runs."""
    import fcntl
    root = Path(state).absolute()
    runs = root/"runs"
    if not runs.is_dir() or _pinned(root) or _pinned(runs):
        return []
    _identity(root)
    _identity(runs)
    removed = []
    guard = (os.fdopen(os.open(root/"artifacts.lock",os.O_WRONLY|os.O_CREAT|os.O_NOFOLLOW,0o600),"w")
             if apply else nullcontext())
    with guard as lock:
        if apply:
            fcntl.flock(lock,fcntl.LOCK_EX)
        groups = {}
        for run in runs.glob("*/quick-*"):
            if run.is_symlink() or not run.is_dir():
                continue
            try:
                r = _eligible(run)
                if r:
                    key = json.dumps([r["plan"],r[MARK]["platform"]],sort_keys=True)
                    groups.setdefault(key,[]).append((r["ended"],run,r[MARK]))
            except (OSError, KeyError, ValueError, TypeError):
                continue
        for key, group in groups.items():
            if len(group) <= RETAIN:
                continue
            kept = 0
            for _,run,seal in sorted(group,reverse=True):
                bundle = run/"client.xcresult"
                try:
                    original = _identity(bundle)
                    if _seal(bundle) != seal.get("digest"):
                        continue
                    if kept < RETAIN:
                        kept += 1
                        continue
                    if _open_bundle(bundle):
                        continue
                    if apply:
                        current = _eligible(run)
                        # The occupancy check can take seconds. A user may have edited the
                        # report, changed the test plan or pinned the run in the meantime.
                        if (not current or current[MARK] != seal
                                or json.dumps([current["plan"], seal["platform"]],sort_keys=True) != key
                                or _seal(bundle) != seal["digest"]
                                or _pinned(root) or _pinned(runs)):
                            continue
                        _remove(bundle, original)
                    removed.append(run)
                except (OSError, KeyError, ValueError, TypeError, subprocess.SubprocessError) as exc:
                    _warn(exc)
    return removed


def maintain(state):
    try:
        retired = prune(state, apply=True)
        if retired:
            print(f"已清理 {len(retired)} 份重复的日常成功结果包，保留日志和验证记录。")
    except (OSError, ValueError, KeyError, TypeError) as exc:
        _warn(exc)
