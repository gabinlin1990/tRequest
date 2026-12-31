#!/usr/bin/env bash
# 本地开发用打包：组装 build/tRequest.app（direct）或 build/tRequest-store.app（store）并做 ad-hoc 签名。
#
# 用法: bash scripts/build-app.sh [--variant direct|store]
#   --variant direct（默认）: 非沙盒直发变体，产物 build/tRequest.app（无 app-sandbox；更新器照常编译）。
#   --variant store:          App Store 沙盒变体，编译注入 `-D TREQUEST_STORE`（更新器整块裁剪），
#                             签名带 tRequest.entitlements（app-sandbox + network.client + user-selected + bookmarks），
#                             产物 build/tRequest-store.app。
#
# ⚠️ 开发构建 vs 发布构建（别混）：
#   - 本脚本（build-app.sh）= 本机调试用：ad-hoc 签名（`-`）、只出当前架构。
#     direct 不带沙盒（调试时常用 `TREQUEST_PROJECT_PATH=/some/dir` 指定项目目录，没开沙盒才不会被挡住）；
#     store 带沙盒（按 App Store 约束跑：数据落在 ~/Library/Containers/io.github.gabinlin1990.trequest/）。
#     要测正式发布包签名（Apple Development + Hardened Runtime + 无 get-task-allow）请用 scripts/make-release.sh。
#   - 产物（direct）：build/tRequest.app（Contents/MacOS/tRequest、Contents/Info.plist、Contents/Resources/、
#     Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist 进程守护 LaunchAgent、PkgInfo）。
#   - 产物（store）： build/tRequest-store.app（同结构但没有 LaunchAgents / 无守护；Info.plist 的 TRequestVariant = store）。
#
# 工具链：默认工具链是 CommandLineTools 时也能编，但 CommandLineTools 的 swift 对
# SwiftUI 代码会报误判（如 Sources/TRequestApp/SidebarView.swift 的 @State 赋值报
# "cannot assign to property: 'self' is immutable" / 类型检查超时），所以和 scripts/test.sh
# 一样：优先用完整 Xcode 的 Developer 目录，找不到才退回当前工具链。
set -euo pipefail

cd "$(dirname "$0")/.."

VARIANT="direct"
while [ $# -gt 0 ]; do
  case "$1" in
    --variant)
      [ -n "${2:-}" ] || { echo "--variant 需要一个值（direct|store）" >&2; exit 2; }
      VARIANT="$2"; shift 2 ;;
    --variant=*) VARIANT="${1#*=}"; shift ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "未知参数：$1（--help 查看用法）" >&2; exit 2 ;;
  esac
done
case "$VARIANT" in
  direct|store) ;;
  *) echo "错误：未知变体 --variant $VARIANT（可选 direct | store）" >&2; exit 2 ;;
esac
echo "==> 变体: ${VARIANT}"

APP_NAME="tRequest"
EXECUTABLE_NAME="TRequestApp"
if [ "$VARIANT" = "store" ]; then
  APP_DIR="build/${APP_NAME}-store.app"
  ENTITLEMENTS="tRequest.entitlements"
else
  APP_DIR="build/${APP_NAME}.app"
  ENTITLEMENTS="Config/tRequest.direct.entitlements"
fi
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

echo "==> swift build -c release（${VARIANT}）"
if [ "$VARIANT" = "store" ]; then
  swift build -c release -Xswiftc -DTREQUEST_STORE
  BIN_DIR="$(swift build -c release -Xswiftc -DTREQUEST_STORE --show-bin-path)"
else
  swift build -c release
  BIN_DIR="$(swift build -c release --show-bin-path)"
fi

BIN_PATH="${BIN_DIR}/${EXECUTABLE_NAME}"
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
# 变体标记写进构建产物 Info.plist（运行时诊断用；真判断走编译条件，见 TRequestCore/App/AppVariant.swift）。
/usr/libexec/PlistBuddy -c "Add :TRequestVariant string ${VARIANT}" "${CONTENTS_DIR}/Info.plist" >/dev/null 2>&1 \
  || /usr/libexec/PlistBuddy -c "Set :TRequestVariant ${VARIANT}" "${CONTENTS_DIR}/Info.plist"

# 进程守护 LaunchAgent（仅 direct）：SMAppService.agent 要求 plist 在 Contents/Library/LaunchAgents/<label>.plist，
# 且必须**在签名之前**放进去（签名会封存 bundle 内容；之后再加文件签名校验会失败）。store 变体不放。
WATCHDOG_LABEL="io.github.gabinlin1990.trequest.watchdog"
WATCHDOG_PLIST_SRC="Config/${WATCHDOG_LABEL}.plist"
if [ "$VARIANT" = "direct" ]; then
  if [[ ! -f "${WATCHDOG_PLIST_SRC}" ]]; then
    echo "找不到进程守护 LaunchAgent plist：${WATCHDOG_PLIST_SRC}" >&2
    exit 1
  fi
  # plist 由 AppWatchdog 包的模板 + Scripts/render-watchdog-plist.sh 渲染：构建前重新渲染一份，
  # 与仓库里的 Config/<label>.plist 逐字节比较（防手改 / 配置值漂移；依赖已解析后有 .build/checkouts/AppWatchdog）。
  WATCHDOG_RENDERER=".build/checkouts/AppWatchdog/Scripts/render-watchdog-plist.sh"
  if [[ -f "${WATCHDOG_RENDERER}" ]]; then
    WATCHDOG_RENDERED="$(mktemp "${TMPDIR:-/tmp}/trequest-watchdog-plist.XXXXXX")"
    if ! sh "${WATCHDOG_RENDERER}" --bundle-id "io.github.gabinlin1990.trequest" --executable "${APP_NAME}" --output "${WATCHDOG_RENDERED}" >/dev/null; then
      rm -f "${WATCHDOG_RENDERED}"
      echo "AppWatchdog 的 render-watchdog-plist.sh 渲染失败" >&2
      exit 1
    fi
    if ! cmp -s "${WATCHDOG_RENDERED}" "${WATCHDOG_PLIST_SRC}"; then
      rm -f "${WATCHDOG_RENDERED}"
      echo "Config/${WATCHDOG_LABEL}.plist 与 AppWatchdog 包的 render-watchdog-plist.sh 渲染结果不一致；请用该脚本重新渲染" >&2
      exit 1
    fi
    rm -f "${WATCHDOG_RENDERED}"
  fi
  mkdir -p "${CONTENTS_DIR}/Library/LaunchAgents"
  cp "${WATCHDOG_PLIST_SRC}" "${CONTENTS_DIR}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
  plutil -lint "${CONTENTS_DIR}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist" >/dev/null
fi

echo "==> codesign (ad-hoc，开发用，${VARIANT} 变体)"
codesign --force --sign - --timestamp=none --entitlements "${ENTITLEMENTS}" "${APP_DIR}"
codesign --verify --verbose "${APP_DIR}"

echo "==> 检查签名"
SIGN_INFO="$(codesign -dvvv "${APP_DIR}" 2>&1 || true)"
if ! grep -q "^Signature=adhoc" <<<"${SIGN_INFO}"; then
  echo "签名校验失败：期望 ad-hoc 签名" >&2
  printf '%s\n' "${SIGN_INFO}" >&2
  exit 1
fi
SIGN_ENTITLEMENTS="$(codesign -d --entitlements - "${APP_DIR}" 2>&1 || true)"
if grep -q "com.apple.security.get-task-allow" <<<"${SIGN_ENTITLEMENTS}"; then
  echo "签名校验失败：开发用 ad-hoc 包不应带 get-task-allow" >&2
  exit 1
fi
if [ "$VARIANT" = "store" ]; then
  # store：必须有 app-sandbox + network.client（tRequest 是 API 客户端，联网是核心功能）
  for key in com.apple.security.app-sandbox com.apple.security.network.client com.apple.security.files.user-selected.read-write com.apple.security.files.bookmarks.app-scope; do
    if ! grep -q "$key" <<<"${SIGN_ENTITLEMENTS}"; then
      echo "签名校验失败：store 变体 entitlements 缺少 ${key}（检查 ${ENTITLEMENTS}）" >&2
      exit 1
    fi
  done
  # 更新器入口必须已在编译期裁剪
  STORE_BINARY="${CONTENTS_DIR}/MacOS/${APP_NAME}"
  if [ -n "$(nm "${STORE_BINARY}" 2>/dev/null | grep -E 'AppUpdaterSupport' || true)" ]; then
    echo "签名校验失败：store 变体二进制仍含 AppUpdaterSupport 符号（检查 -D TREQUEST_STORE 与 #if !TREQUEST_STORE）" >&2
    exit 1
  fi
  STORE_UPDATER_STRINGS="$(strings "${STORE_BINARY}" | grep -E 'tRequest-appcast-v1|gabinlin1990/tRequest/releases' || true)"
  if [ -n "${STORE_UPDATER_STRINGS}" ]; then
    echo "签名校验失败：store 变体二进制仍含更新源 / 签名域字符串" >&2
    printf '%s\n' "${STORE_UPDATER_STRINGS}" | head -5 >&2
    exit 1
  fi
  # 进程守护必须已在编译期整体裁剪：bundle 里没有 LaunchAgents plist，二进制没有守护符号 / 环境变量 / 标签
  if [[ -e "${CONTENTS_DIR}/Library/LaunchAgents" ]]; then
    echo "签名校验失败：store 变体不应包含 Contents/Library/LaunchAgents（进程守护只给 direct）" >&2
    exit 1
  fi
  # 注：SwiftPM 会把依赖包（AppWatchdog / AppUpdaterCore 等）的模块元数据静态链进来（未引用的类型也留元数据符号），
  # 所以这里查的是 tRequest 自己的守护类型（TRequestWatchdog / TRequestWatchdogController / TRequestWatchdogProbe）
  # ——它们在 -D TREQUEST_STORE 下整块不编译；包里的 TREQUEST_WATCHDOG_AGENT / trequest.watchdog 字面量
  # 也不存在（由宿主配置在运行时派生），下面的字符串断言进一步兜底。
  if [ -n "$(nm "${STORE_BINARY}" 2>/dev/null | grep -E 'TRequestWatchdog' || true)" ]; then
    echo "签名校验失败：store 变体二进制仍含进程守护符号（TRequestWatchdog*；检查 -D TREQUEST_STORE 与 #if !TREQUEST_STORE）" >&2
    exit 1
  fi
  STORE_WATCHDOG_STRINGS="$(strings "${STORE_BINARY}" | grep -E 'TREQUEST_WATCHDOG_AGENT|trequest\.watchdog' || true)"
  if [ -n "${STORE_WATCHDOG_STRINGS}" ]; then
    echo "签名校验失败：store 变体二进制仍含进程守护字符串（环境变量 / LaunchAgent 标签）" >&2
    printf '%s\n' "${STORE_WATCHDOG_STRINGS}" | head -5 >&2
    exit 1
  fi
else
  if grep -q "com.apple.security.app-sandbox" <<<"${SIGN_ENTITLEMENTS}"; then
    echo "签名校验失败：direct 变体不应带 app-sandbox（检查 ${ENTITLEMENTS}）" >&2
    exit 1
  fi
  # direct：进程守护 LaunchAgent plist 必须在 bundle 内（SMAppService.agent 要求的位置与 Label）
  WATCHDOG_PLIST_DST="${CONTENTS_DIR}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
  if [[ ! -f "${WATCHDOG_PLIST_DST}" ]]; then
    echo "签名校验失败：direct 变体缺少进程守护 plist（${WATCHDOG_PLIST_DST}）" >&2
    exit 1
  fi
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :Label' "${WATCHDOG_PLIST_DST}" 2>/dev/null || true)" != "${WATCHDOG_LABEL}" ]; then
    echo "签名校验失败：LaunchAgent plist 的 Label 不是 ${WATCHDOG_LABEL}" >&2
    exit 1
  fi
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :BundleProgram' "${WATCHDOG_PLIST_DST}" 2>/dev/null || true)" != "Contents/MacOS/${APP_NAME}" ]; then
    echo "签名校验失败：LaunchAgent plist 的 BundleProgram 不是 Contents/MacOS/${APP_NAME}" >&2
    exit 1
  fi
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables:TREQUEST_WATCHDOG_AGENT' "${WATCHDOG_PLIST_DST}" 2>/dev/null || true)" != "1" ]; then
    echo "签名校验失败：LaunchAgent plist 的 EnvironmentVariables 里没有 TREQUEST_WATCHDOG_AGENT=1" >&2
    exit 1
  fi
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables' "${WATCHDOG_PLIST_DST}" 2>/dev/null | grep -c '=' || true)" != "1" ]; then
    echo "签名校验失败：LaunchAgent plist 的 EnvironmentVariables 必须只有 TREQUEST_WATCHDOG_AGENT 一项" >&2
    exit 1
  fi
  for wd_field in "ThrottleInterval=10" "RunAtLoad=true" "KeepAlive=true" "LimitLoadToSessionType=Aqua" "ProcessType=Background"; do
    wd_key="${wd_field%%=*}"
    wd_want="${wd_field#*=}"
    wd_got="$(/usr/libexec/PlistBuddy -c "Print :${wd_key}" "${WATCHDOG_PLIST_DST}" 2>/dev/null || true)"
    if [ "${wd_got}" != "${wd_want}" ]; then
      echo "签名校验失败：LaunchAgent plist 的 ${wd_key} 不是 ${wd_want}（实际：${wd_got}）" >&2
      exit 1
    fi
  done
  if /usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "${WATCHDOG_PLIST_DST}" >/dev/null 2>&1; then
    echo "签名校验失败：LaunchAgent plist 不应带 ProgramArguments（用 BundleProgram + 环境变量进守护模式）" >&2
    exit 1
  fi
  # 守护入口在二进制里：AppWatchdog 包的配置在运行时由 bundle id 派生环境变量键（TREQUEST + _WATCHDOG_AGENT，
  # 两段都是 Swift 小字符串，内联在代码里、不会作为整串出现在 strings 输出），所以查：① 已编译链接的
  # TRequestWatchdog* 类型（direct-only 的守护接线）；② 包内 LaunchAgent plist 的路径字面量。
  if [ -z "$(nm "${CONTENTS_DIR}/MacOS/${APP_NAME}" 2>/dev/null | grep -E 'TRequestWatchdog' || true)" ]; then
    echo "签名校验失败：direct 变体二进制里找不到进程守护入口（TRequestWatchdog* 符号）" >&2
    exit 1
  fi
  if [ -z "$(strings "${CONTENTS_DIR}/MacOS/${APP_NAME}" | grep -F 'Contents/Library/LaunchAgents/' || true)" ]; then
    echo "签名校验失败：direct 变体二进制里找不到 AppWatchdog 的 LaunchAgent plist 路径（Contents/Library/LaunchAgents/）" >&2
    exit 1
  fi
fi

if [[ ! -x "${CONTENTS_DIR}/MacOS/${APP_NAME}" ]]; then
  echo "可执行文件缺失：${CONTENTS_DIR}/MacOS/${APP_NAME}" >&2
  exit 1
fi

echo "==> 完成（${VARIANT}）：${APP_DIR}"
