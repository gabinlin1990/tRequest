#!/usr/bin/env bash
# 组装 build/tRequest.app 并做 ad-hoc 本地签名。
# 只依赖 swift build（不需要选中完整 Xcode，CLT 足够）。
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="tRequest"
EXECUTABLE_NAME="TRequestApp"
APP_DIR="build/${APP_NAME}.app"
CONTENTS_DIR="${APP_DIR}/Contents"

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

echo "==> codesign (ad-hoc)"
codesign --force --sign - --timestamp=none "${APP_DIR}"
codesign --verify --verbose "${APP_DIR}"

if [[ ! -x "${CONTENTS_DIR}/MacOS/${APP_NAME}" ]]; then
  echo "可执行文件缺失：${CONTENTS_DIR}/MacOS/${APP_NAME}" >&2
  exit 1
fi

echo "==> 完成：${APP_DIR}"
