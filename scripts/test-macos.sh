#!/bin/bash
# 保留原生 XCTest 全量与选择参数。分组运行示例见 docs/测试分类与入口.md。
#
# Xcode 27.2+ Debug 默认逐文件编译时，ExyteGrid 1.5.0 会缺少私有 @State
# 初始化符号。本脚本通过 XCODE_XCCONFIG_FILE 加载 Config/Tests.xcconfig，
# 让含 SPM 包在内的全部 target 使用整体编译。
#
# 用法：
#   ./scripts/test-macos.sh
#   ./scripts/test-macos.sh -only-testing:TranslateHUDTests/TranslationQualityTests
#
# 额外参数会原样传给 xcodebuild。可用 TRANSLATEHUD_TEST_DERIVED_DATA
# 覆盖 DerivedData 路径。与未隔离的历史构建使用不同目录。

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

XCCONFIG="${ROOT_DIR}/Config/Tests.xcconfig"
DERIVED_DATA="${TRANSLATEHUD_TEST_DERIVED_DATA:-${TMPDIR:-/tmp}/translatehud-xctest-host}"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "客户端单元测试需要在 macOS 上运行。" >&2
    exit 1
fi

for command_name in xcodegen xcodebuild; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "需要先安装 ${command_name}。" >&2
        if [[ "$command_name" == "xcodegen" ]]; then
            echo "可执行：brew install xcodegen" >&2
        fi
        exit 1
    fi
done

if [[ ! -f "$XCCONFIG" ]]; then
    echo "找不到 $XCCONFIG" >&2
    exit 1
fi

# Mirror the installed per-user/per-host opt-in only for the offline client suite.
# The test host never receives the recording build ID and cannot append to real history.
LOCAL_CONDITION=""
INSTALLED_INFO="/Applications/TranslateHUD.app/Contents/Info.plist"
if [[ -f "$INSTALLED_INFO" ]]; then
    SIGNED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :TranslateHUDLocalFailureBuild' "$INSTALLED_INFO" 2>/dev/null || true)"
    if [[ -n "$SIGNED_BUILD" && "$SIGNED_BUILD" == "$(defaults -currentHost read com.qi.TranslateHUD LocalFailureRecordingBuild 2>/dev/null || true)" &&
          "$(/usr/libexec/PlistBuddy -c 'Print :TranslateHUDUpdatesEnabled' "$INSTALLED_INFO" 2>/dev/null || true)" == NO ]]; then
        LOCAL_CONDITION=TRANSLATEHUD_LOCAL_FAILURES
        echo "→ 包含本机翻译失败样本的只读离线回放"
    fi
fi

if [[ $# -eq 0 ]]; then
    echo "→ 此入口会枚举所有客户端测试，外部样本和诊断工具可能显示为跳过。"
    echo "→ 分组运行可用 python3 -B scripts/test-groups.py daily，截图回归另用 screenshots。"
fi
echo "→ 生成 Xcode 工程..."
xcodegen generate

echo "→ 运行客户端单元测试（DerivedData: ${DERIVED_DATA}）..."
XCODE_XCCONFIG_FILE="$XCCONFIG" xcodebuild test \
    -project TranslateHUD.xcodeproj \
    -scheme TranslateHUD \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED_DATA" \
    TRANSLATEHUD_LOCAL_CONDITION="$LOCAL_CONDITION" \
    CODE_SIGNING_ALLOWED=NO \
    "$@"
