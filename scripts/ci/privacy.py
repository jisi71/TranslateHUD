"""Local index/history checks. Never print filenames or payloads on refusal."""
from pathlib import Path
import os
import re
import subprocess
import unicodedata

PRIVATE = {"表格", "文字", "翻译失败黄金测试集", "localfailureregression",
           ".archify", ".translatehud-ci", ".local-fixtures", ".cloudbase"}
FILES = {"sparkle_eddsa_private_key", "sparkle-private-key", "secrets.xcconfig", ".env",
         "responses.json", "validator-input.json", "attempts.json", "cohorts-v1.json"}
OBJECT = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")


def git(*args, cwd=None, data=None):
    return subprocess.run(["git", *args], input=data, stdout=subprocess.PIPE, check=True, cwd=cwd).stdout


def private(path):
    parts = unicodedata.normalize("NFC", os.fsdecode(path)).casefold().replace("\\", "/").split("/")
    return bool(PRIVATE.intersection(parts) or parts[-1] in FILES or
                parts[-1].endswith((".p12", ".pfx", ".mobileprovision")) or
                any(p.endswith(".xcresult") for p in parts) or
                (parts[-1].startswith(".env.") and parts[-1] not in (".env.example", ".env.template")) or
                parts[0] in ("build", "deriveddata", "releases") or
                parts[:2] == ["backend", "data"])


def check_paths(names):
    # Paths in a NUL stream may contain tabs, newlines or invalid UTF-8.
    if any(private(n) for n in names.split(b"\0") if n):
        raise ValueError("发现本机专用资料或凭据路径。请移出提交或推送历史，禁止上传。")


def staged():
    check_paths(git("diff", "--cached", "--no-renames", "--diff-filter=ACMT", "--name-only", "-z"))


def commit_id(oid):
    if not OBJECT.fullmatch(oid):
        raise ValueError("提交标识格式错误")
    return git("rev-parse", "--verify", oid + "^{commit}").decode().strip()


def outgoing(oid, old, remote):
    """Inspect every new tree change, even a private blob deleted in a later commit."""
    tip = commit_id(oid)
    check_paths(git("ls-tree", "-r", "--name-only", "-z", tip))
    args = ["rev-list", tip]
    if remote == "origin":
        args.extend(["--not", "--remotes=origin"])
    elif old.strip("0"):
        args.append("^" + commit_id(old))
    commits = git(*args)
    if commits:
        check_paths(git("diff-tree", "--stdin", "--root", "-m", "-r", "-z", "--no-renames",
                        "--no-commit-id", "--diff-filter=ACMT", "--name-only", data=commits))
    return tip


def root():
    return Path(os.fsdecode(git("rev-parse", "--show-toplevel").rstrip(b"\n")))


def state():
    return Path(os.fsdecode(git("rev-parse", "--path-format=absolute", "--git-common-dir").rstrip(b"\n"))) / "translatehud-ci"
