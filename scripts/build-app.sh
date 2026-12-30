#!/usr/bin/env bash
# 本地开发用打包：组装 build/tRequest.app 并做 ad-hoc 签名（不加沙盒、不带 entitlements）。
#
# ⚠️ 开发构建 vs 发布构建（别混）：
#   - 本脚本（build-app.sh）= 本机调试用：ad-hoc 签名（`-`）、**不开 App Sandbox**、只出当前架构。
#     沙盒里的 App 读不了任意路径；而调试时常用 `TREQUEST_PROJECT_PATH=/some/dir` 指定项目目录，
#     没开沙盒才不会被沙盒挡住。要测沙盒行为/发布包请用 scripts/make-release.sh：
#     它用 Apple Development 证书 + tRequest.entitlements（App Sandbox 开启）签名，
#     沙盒下只能用「用户选择」的目录（NSOpenPanel / 用户授权）访问项目。
#   - 产物：build/tRequest.app（Contents/MacOS/tRequest、Contents/Info.plist、Contents/Resources/、PkgInfo）。
#
# 工具链：默认工具链是 CommandLineTools 时也能编，但 CommandLineTools 的 swift 对
# SwiftUI 代码会报误判（如 Sources/TRequestApp/SidebarView.swift 的 @State 赋值报
# "cannot assign to property: 'self' is immutable" / 类型检查超时），所以和 scripts/test.sh
# 一样：优先用完整 Xcode 的 Developer 目录，找不到才退回当前工具链。
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="tRequest"
EXECUTABLE_NAME="TRequestApp"
APP_DIR="build/${APP_NAME}.app"
CONTENTS_DIR="${APP_DIR}/Contents"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for candidate in "/Applications/Xcode.app/Contents/Developer" "$(xcode-select -p 2>/dev/null || true)"; do
    if [[ -n "${candidate}" && -x "${candidate}/usr/bin/xcodebuild" ]]; then
      export DEVELOPER_DIR="${candidate}"
      break
    fi
  done
fi
echo "==> DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)}"

echo "==> swift build -c release"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${EXECUTABLE_NAME}"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "找不到可执行文件：${BIN_PATH}" >&2
  exit 1
fi

echo "==> 组装 ${APP_DIR}"
rm -rf "${APP_DIR}"
mkdir -p "${CONTENTS_DIR}/MacOS" "${CONTENTS_DIR}/Resources"
cp "${BIN_PATH}" "${CONTENTS_DIR}/MacOS/${APP_NAME}"
cp Config/Info.plist "${CONTENTS_DIR}/Info.plist"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"
if [[ ! -f Config/AppIcon.icns ]]; then
  echo "找不到 Config/AppIcon.icns（图标已入库；丢了可用 swift scripts/make-icon.swift 重新生成）" >&2
  exit 1
fi
cp Config/AppIcon.icns "${CONTENTS_DIR}/Resources/AppIcon.icns"
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "${CONTENTS_DIR}/Info.plist")" != "AppIcon" ]]; then
  echo "Info.plist 的 CFBundleIconFile 不是 AppIcon" >&2
  exit 1
fi

echo "==> codesign (ad-hoc，开发用，不开沙盒)"
codesign --force --sign - --timestamp=none "${APP_DIR}"
codesign --verify --verbose "${APP_DIR}"

echo "==> 检查签名"
SIGN_INFO="$(codesign -dvvv "${APP_DIR}" 2>&1 || true)"
if ! grep -q "^Signature=adhoc" <<<"${SIGN_INFO}"; then
  echo "签名校验失败：期望 ad-hoc 签名" >&2
  printf '%s\n' "${SIGN_INFO}" >&2
  exit 1
fi
if grep -q "com.apple.security.get-task-allow\|com.apple.security.app-sandbox" <(codesign -d --entitlements - "${APP_DIR}" 2>&1 || true); then
  echo "签名校验失败：开发用 ad-hoc 包不应带沙盒 / get-task-allow entitlements" >&2
  exit 1
fi

if [[ ! -x "${CONTENTS_DIR}/MacOS/${APP_NAME}" ]]; then
  echo "可执行文件缺失：${CONTENTS_DIR}/MacOS/${APP_NAME}" >&2
  exit 1
fi

echo "==> 完成：${APP_DIR}"
