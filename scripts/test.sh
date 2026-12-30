#!/usr/bin/env bash
# 编译 + 单测（提交前必跑）。
set -euo pipefail

cd "$(dirname "$0")/.."

# XCTest 只随完整 Xcode 提供（CommandLineTools 里没有）。
# 当前选中的 toolchain 找不到 XCTest 时，自动切到 Xcode 的 Developer 目录。
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for candidate in "$(xcode-select -p 2>/dev/null || true)" "/Applications/Xcode.app/Contents/Developer"; do
    if [[ -n "${candidate}" && -d "${candidate}/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework" ]]; then
      export DEVELOPER_DIR="${candidate}"
      break
    fi
  done
fi
echo "==> DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)}"

echo "==> swift build"
swift build

echo "==> swift test"
swift test

echo "==> 全部通过"
