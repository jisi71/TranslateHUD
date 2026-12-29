"""Reject a non-isolated Xcode test host before starting a local regression."""
from pathlib import Path
import plistlib
import re
import subprocess

HOST = "com.qi.TranslateHUD.XCTestHost"


def verify(plan):
    plan = Path(plan)
    app = plan.parent / "Debug/TranslateHUD.app"
    if plan.is_symlink() or app.is_symlink() or plan.suffix != ".xctestrun":
        raise ValueError("请使用独立的本机测试构建")
    try:
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        config = plistlib.loads(plan.read_bytes())
        targets = [t for c in config["TestConfigurations"] for t in c["TestTargets"]]
    except (plistlib.InvalidFileException, OSError, KeyError, TypeError) as error:
        raise ValueError("无法核对测试宿主与清单") from error
    if (len(targets) != 1 or targets[0].get("TestHostBundleIdentifier") != HOST or
            targets[0].get("TestHostPath") != "__TESTROOT__/Debug/TranslateHUD.app" or
            targets[0].get("TestBundlePath") != "__TESTHOST__/Contents/PlugIns/TranslateHUDTests.xctest" or
            info.get("CFBundleIdentifier") != HOST or info.get("CFBundleExecutable") != "TranslateHUD" or
            info.get("TranslateHUDLocalFailureBuild") or info.get("TranslateHUDUpdatesEnabled") not in ("NO", False)):
        raise ValueError("拒绝使用非隔离测试宿主，请用 Config/Tests.xcconfig 重建")
    binary = app / "Contents/MacOS/TranslateHUD"
    tests = app / "Contents/PlugIns/TranslateHUDTests.xctest/Contents/MacOS/TranslateHUDTests"
    if not binary.is_file() or not tests.is_file():
        raise ValueError("缺少测试程序")
    targets = [binary, tests, *binary.parent.glob("*.debug.dylib")]
    for target in targets:
        if target.is_symlink() or not target.resolve().is_relative_to(app.resolve()):
            raise ValueError("测试程序不能是外部链接")
        result = subprocess.run(["/usr/bin/nm", "-u", target], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, timeout=20)
        if result.returncode or not result.stdout.strip():
            raise ValueError("无法核对测试程序的系统依赖")
        if re.search(rb"\b_SecItem(?:CopyMatching|Add|Update|Delete)\b", result.stdout):
            raise ValueError("隔离测试程序仍引用系统钥匙串，拒绝启动")
    return HOST
