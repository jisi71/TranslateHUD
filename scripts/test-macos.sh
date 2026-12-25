#!/bin/bash
# 在 macOS 上跑 TranslateHUD 客户端单元测试。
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
# 覆盖 DerivedData 路径（默认 /tmp/thud-test）。

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

XCCONFIG="${ROOT_DIR}/Config/Tests.xcconfig"
DERIVED_DATA="${TRANSLATEHUD_TEST_DERIVED_DATA:-/tmp/thud-test}"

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

echo "→ 生成 Xcode 工程..."
xcodegen generate

echo "→ 运行客户端单元测试（DerivedData: ${DERIVED_DATA}）..."
XCODE_XCCONFIG_FILE="$XCCONFIG" xcodebuild test \
    -project TranslateHUD.xcodeproj \
    -scheme TranslateHUD \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    "$@"
