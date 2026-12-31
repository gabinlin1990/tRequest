#!/bin/bash
# 打 Release 包（direct / store 双变体，共用同一个 bundle id）。
# 用法: bash scripts/make-release.sh [--variant direct|store] --notes-file <当前版本更新说明.md>
#       或 bash scripts/make-release.sh [--variant direct|store] ["更新说明"]（兼容旧用法）
#       省略 --variant 时读环境变量 VARIANT，仍为空则默认 direct（现有发版流程不变）。
# 变体:
#   direct（默认，非沙盒直发）: entitlements Config/tRequest.direct.entitlements（无 app-sandbox；保留 AppUpdater 自更新）。
#          产物 build/release/tRequest.app、build/release/tRequest-<版本>.zip、build/release/appcast.json
#          （GitHub / Gitee 发布渠道照旧；签名默认 Apple Development，以后可换 Developer ID）。
#          bundle 内含 Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist（进程守护，见 docs/WATCHDOG.md）。
#   store（App Store，沙盒）: entitlements tRequest.entitlements（app-sandbox + network.client + user-selected + bookmarks）；
#          编译注入 -D TREQUEST_STORE（更新器入口 / 进程守护编译期整体裁剪：菜单 / 设置 / 自动检查 / LaunchAgent 都没有）。
#          只本地打包出 build/store-release/tRequest-<版本>-store.zip，不生成 appcast、不发布 GitHub/Gitee。
#          release.sh --variant store 也只做本地打包（强制 skip-publish）。
# 更新说明 / appcast history 的唯一出处：docs/RELEASE_NOTES.md（面向用户，功能 / 修复 / 优化）
#
# 版本号：优先用环境变量 RELEASE_VERSION（release.sh 会先改好 Config/Info.plist 再 export），
#         否则从 Config/Info.plist 的 CFBundleShortVersionString 读。
#
# 签名（照 tShot）：Apple Development 证书（个人团队，Team 47P7D42GZW）+ Hardened Runtime + 关闭基础
#   entitlements 注入（去掉开发签名自动加的 get-task-allow）；不做公证。签名后断言：无 get-task-allow、
#   带 runtime flag、Team 正确、codesign --verify --deep --strict 通过，并按变体断言 entitlements
#   （direct 不得有 app-sandbox；store 必须有 app-sandbox + network.client 且二进制无更新器符号 / 更新源字符串）；
#   不满足直接非 0 退出，防止回归。
#   可用 TREQUEST_SIGN_IDENTITY / TREQUEST_DEVELOPMENT_TEAM 覆盖；store 可用 TREQUEST_STORE_SIGN_IDENTITY 单独覆盖
#   （默认同样自动挑 Apple Development；App Store 正式签名以后用 Apple Distribution 覆盖）；
#   设 TREQUEST_ADHOC=1 退回 ad-hoc（仅本机调试）。
#
# 构建：SwiftPM（没有 xcodeproj），用 Xcode 工具链 `swift build -c release --arch arm64 --arch x86_64`
#   出通用二进制（实测可用）；若通用构建失败会退回本机单架构并在日志里警告。
#
# appcast 签名：~/.config/trequest/appcast-signing-key（TREQUEST_APPCAST_SIGNING_KEY 可覆盖），Ed25519；
#   签名后用仓库里的公钥（scripts/appcast-public-key.txt）自检一遍，验不过不产出 appcast.json。
set -euo pipefail
cd "$(dirname "$0")/.."

PROJECT_NAME="tRequest"
EXECUTABLE_NAME="TRequestApp"
REPO="${TREQUEST_REPO:-gabinlin1990/tRequest}"
MIN_OS="14.0"
APPCAST_SIGNING_TAG="tRequest-appcast-v1"
PUBLIC_KEY_FILE="scripts/appcast-public-key.txt"

VARIANT="${VARIANT:-direct}"
NOTES=""
NOTES_SET=0
while [ $# -gt 0 ]; do
  case "$1" in
    --variant)
      [ -n "${2:-}" ] || { echo "--variant 需要一个值（direct|store）" >&2; exit 2; }
      VARIANT="$2"; shift 2 ;;
    --variant=*) VARIANT="${1#*=}"; shift ;;
    --notes-file)
      [ -n "${2:-}" ] && [ -f "$2" ] || { echo "找不到更新说明文件：${2:-}" >&2; exit 1; }
      NOTES="$(cat "$2")"; NOTES_SET=1; shift 2 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *)
      if [ "$NOTES_SET" = "0" ] && [ -z "$NOTES" ]; then
        NOTES="$1"; NOTES_SET=1; shift
      else
        echo "未知参数：$1（--help 查看用法）" >&2; exit 2
      fi ;;
  esac
done
case "$VARIANT" in
  direct|store) ;;
  *) echo "错误：未知变体 --variant $VARIANT（可选 direct | store）" >&2; exit 2 ;;
esac
echo "==> 变体: $VARIANT"

if [ "$VARIANT" = "store" ]; then
  ENTITLEMENTS="tRequest.entitlements"
  OUT_DIR="build/store-release"
  ZIP_SUFFIX="-store"
else
  ENTITLEMENTS="Config/tRequest.direct.entitlements"
  OUT_DIR="build/release"
  ZIP_SUFFIX=""
fi

# Gitee 镜像仓库（release.sh 会 export GITEE_REPO；单独跑本脚本时从 release.conf 读；store 不发布，不需要）
if [ "$VARIANT" = "direct" ] && [ -z "${GITEE_REPO:-}" ] && [ -f scripts/release.conf ]; then
  if ! GITEE_REPO="$(. scripts/release.conf >/dev/null 2>&1; printf '%s' "${GITEE_REPO:-}")"; then
    echo "错误：读取 scripts/release.conf 的 GITEE_REPO 失败（appcast 会缺 Gitee 镜像地址）" >&2
    exit 1
  fi
fi

# 传入整份 docs/RELEASE_NOTES.md（含 ## [Unreleased]）时，自动取 [Unreleased] 下面的正文当 notes；
# release.sh 传的是已经提取好的临时文件（里面没有 ## [Unreleased] 标题），原样使用。
if grep -q '^## \[Unreleased\]' <<<"$NOTES"; then
  NOTES="$(printf '%s\n' "$NOTES" | python3 -c 'import re, sys
text = sys.stdin.read()
m = re.search(r"^## \[Unreleased\][^\n]*\n(.*?)(?=^## \[|\Z)", text, re.S | re.M)
print((m.group(1) if m else text).strip())')"
fi

# ---------- 版本号 ----------
VER="${RELEASE_VERSION:-}"
if [ -z "$VER" ]; then
  VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Config/Info.plist 2>/dev/null || true)"
fi
if [ -z "$VER" ]; then
  echo "无法读取版本号（RELEASE_VERSION 未设置，且 Config/Info.plist 的 CFBundleShortVersionString 读不出来）" >&2
  exit 1
fi
echo "==> 版本: $VER"

if [ ! -f "$ENTITLEMENTS" ]; then
  echo "找不到 entitlements：$ENTITLEMENTS" >&2
  exit 1
fi

# ---------- 工具链 ----------
if [ -z "${DEVELOPER_DIR:-}" ]; then
  if [ -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
fi
command -v swift >/dev/null || { echo "找不到 swift（需要 Xcode 或 CommandLineTools）" >&2; exit 1; }
echo "==> DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)}"

# ---------- 构建（SwiftPM）----------
mkdir -p build
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
BUILD_LOG="build/build-release-${VARIANT}.log"

echo "==> 编译 Release（${VARIANT} 变体，通用二进制 arm64 + x86_64）"
if [ "$VARIANT" = "store" ]; then
  BUILD_CMD=(swift build -c release -Xswiftc -DTREQUEST_STORE --arch arm64 --arch x86_64)
else
  BUILD_CMD=(swift build -c release --arch arm64 --arch x86_64)
fi
if ! "${BUILD_CMD[@]}" > "$BUILD_LOG" 2>&1; then
  echo "警告：通用二进制构建失败，退回本机单架构（$(uname -m)），zip 只含这一种架构" >&2
  tail -20 "$BUILD_LOG" >&2 || true
  if [ "$VARIANT" = "store" ]; then
    BUILD_CMD=(swift build -c release -Xswiftc -DTREQUEST_STORE)
  else
    BUILD_CMD=(swift build -c release)
  fi
  if ! "${BUILD_CMD[@]}" > "$BUILD_LOG" 2>&1; then
    tail -30 "$BUILD_LOG" >&2
    exit 1
  fi
fi
BIN_DIR="$("${BUILD_CMD[@]}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/${EXECUTABLE_NAME}"
[ -x "$BIN_PATH" ] || { echo "找不到构建产物 ${BIN_PATH}" >&2; exit 1; }
echo "==> 架构：$(lipo -archs "$BIN_PATH")"

# ---------- 组装 .app ----------
APP="${OUT_DIR}/${PROJECT_NAME}.app"
CONTENTS="${APP}/Contents"
echo "==> 组装 ${APP}"
mkdir -p "${CONTENTS}/MacOS" "${CONTENTS}/Resources"
cp "$BIN_PATH" "${CONTENTS}/MacOS/${PROJECT_NAME}"
cp Config/Info.plist "${CONTENTS}/Info.plist"
printf 'APPL????' > "${CONTENTS}/PkgInfo"
if [ ! -f Config/AppIcon.icns ]; then
  echo "找不到 Config/AppIcon.icns（图标已入库；丢了可用 swift scripts/make-icon.swift 重新生成）" >&2
  exit 1
fi
cp Config/AppIcon.icns "${CONTENTS}/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "${CONTENTS}/Info.plist" >/dev/null 2>&1 \
  || /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile AppIcon" "${CONTENTS}/Info.plist"
[ -s "${CONTENTS}/Resources/AppIcon.icns" ] || { echo "图标拷贝失败：${CONTENTS}/Resources/AppIcon.icns 为空" >&2; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "${CONTENTS}/Info.plist" 2>/dev/null || true)" = "AppIcon" ] \
  || { echo "Info.plist 的 CFBundleIconFile 不是 AppIcon" >&2; exit 1; }
# 打包用的版本号与 VER 对齐（release.sh 会先改好 Info.plist；单独跑且传了 RELEASE_VERSION 时也不至于不一致）
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VER}" "${CONTENTS}/Info.plist"
# 变体标记写进构建产物 Info.plist（运行时诊断用；真判断走编译条件，见 TRequestCore/App/AppVariant.swift）
/usr/libexec/PlistBuddy -c "Add :TRequestVariant string ${VARIANT}" "${CONTENTS}/Info.plist" >/dev/null 2>&1 \
  || /usr/libexec/PlistBuddy -c "Set :TRequestVariant ${VARIANT}" "${CONTENTS}/Info.plist"

# 进程守护 LaunchAgent（仅 direct）：SMAppService.agent 要求 plist 在 Contents/Library/LaunchAgents/<label>.plist，
# 且必须在签名之前放进去（签名封存 bundle 内容；之后再加文件 codesign --verify --deep --strict 会失败）。store 不放。
WATCHDOG_LABEL="io.github.gabinlin1990.trequest.watchdog"
WATCHDOG_PLIST_SRC="Config/${WATCHDOG_LABEL}.plist"
if [ "$VARIANT" = "direct" ]; then
  [ -f "$WATCHDOG_PLIST_SRC" ] || { echo "找不到进程守护 LaunchAgent plist：${WATCHDOG_PLIST_SRC}" >&2; exit 1; }
  # plist 由 AppWatchdog 包的模板 + Scripts/render-watchdog-plist.sh 渲染：重新渲染一份与 Config/<label>.plist
  # 逐字节比较（防手改 / 配置值漂移；依赖已解析后 .build/checkouts/AppWatchdog 存在）。
  WATCHDOG_RENDERER=".build/checkouts/AppWatchdog/Scripts/render-watchdog-plist.sh"
  if [ -f "$WATCHDOG_RENDERER" ]; then
    WATCHDOG_RENDERED="$(mktemp "${TMPDIR:-/tmp}/trequest-watchdog-plist.XXXXXX")"
    if ! sh "$WATCHDOG_RENDERER" --bundle-id "io.github.gabinlin1990.trequest" --executable "${PROJECT_NAME}" --output "$WATCHDOG_RENDERED" >/dev/null; then
      rm -f "$WATCHDOG_RENDERED"
      echo "AppWatchdog 的 render-watchdog-plist.sh 渲染失败" >&2
      exit 1
    fi
    if ! cmp -s "$WATCHDOG_RENDERED" "$WATCHDOG_PLIST_SRC"; then
      rm -f "$WATCHDOG_RENDERED"
      echo "Config/${WATCHDOG_LABEL}.plist 与 AppWatchdog 包的 render-watchdog-plist.sh 渲染结果不一致；请用该脚本重新渲染" >&2
      exit 1
    fi
    rm -f "$WATCHDOG_RENDERED"
  fi
  mkdir -p "${CONTENTS}/Library/LaunchAgents"
  cp "$WATCHDOG_PLIST_SRC" "${CONTENTS}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
  plutil -lint "${CONTENTS}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist" >/dev/null
fi

# ---------- 签名 ----------
TEAM="${TREQUEST_DEVELOPMENT_TEAM:-47P7D42GZW}"
if [ "$VARIANT" = "store" ]; then
  SIGN_IDENTITY="${TREQUEST_STORE_SIGN_IDENTITY:-${TREQUEST_SIGN_IDENTITY:-}}"
else
  SIGN_IDENTITY="${TREQUEST_SIGN_IDENTITY:-}"
fi
if [ "${TREQUEST_ADHOC:-0}" = "1" ]; then
  SIGN_IDENTITY="-"; TEAM=""
  echo "==> 签名：ad-hoc（TREQUEST_ADHOC=1，仅本机调试）"
else
  if [ -z "$SIGN_IDENTITY" ]; then
    # 自动挑本机唯一的 Apple Development 身份（含 Team 校验，避免同名多证书时签错）
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
      | sed -nE 's/^ *[0-9]+\) [0-9A-F]+ "(Apple Development: [^"]+)"$/\1/p' | head -1 || true)"
  fi
  [ -n "$SIGN_IDENTITY" ] || { echo "找不到 Apple Development 签名证书（security find-identity -v -p codesigning 为空）；临时可用 TREQUEST_ADHOC=1" >&2; exit 1; }
  echo "==> 签名：${SIGN_IDENTITY}（Team ${TEAM}，Hardened Runtime，${VARIANT} entitlements，不公证）"
fi

# 只签主可执行文件 + 外层 .app，不用 --deep（没有嵌套代码；--deep 是 Apple 不推荐的偷懒做法）
codesign --force --options runtime --timestamp=none \
  --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" \
  --identifier "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${CONTENTS}/Info.plist")" \
  "${CONTENTS}/MacOS/${PROJECT_NAME}"
codesign --force --options runtime --timestamp=none \
  --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" \
  "${APP}"

# ---------- 发版断言（在打 zip 之前；任何一条失败 → 非 0 退出，release.sh 回滚版本号与文档）----------
echo "==> 校验发布签名（无 get-task-allow + Hardened Runtime + Team + 验签）"
codesign --verify --deep --strict --verbose=2 "${APP}" || { echo "发布校验失败：codesign --verify --deep --strict 未通过" >&2; exit 1; }

SIGN_ENTITLEMENTS="$(codesign -d --entitlements - "${APP}" 2>&1)" || {
  echo "发布校验失败：无法读取产物 entitlements（${APP}）" >&2
  exit 1
}
if grep -q "com.apple.security.get-task-allow" <<<"$SIGN_ENTITLEMENTS"; then
  echo "发布校验失败：产物 entitlements 仍含 com.apple.security.get-task-allow（开发签名会自动注入，必须去掉）" >&2
  printf '%s\n' "$SIGN_ENTITLEMENTS" >&2
  exit 1
fi
if [ "$VARIANT" = "store" ]; then
  # store：必须有 app-sandbox + 网络 + 用户选择文件 / 书签权限（tRequest 是 API 客户端，store 版也联网）
  MISSING=""
  grep -q "com.apple.security.app-sandbox" <<<"$SIGN_ENTITLEMENTS" || MISSING="${MISSING} com.apple.security.app-sandbox"
  grep -q "com.apple.security.network.client" <<<"$SIGN_ENTITLEMENTS" || MISSING="${MISSING} com.apple.security.network.client"
  grep -q "com.apple.security.files.user-selected.read-write" <<<"$SIGN_ENTITLEMENTS" || MISSING="${MISSING} com.apple.security.files.user-selected.read-write"
  grep -q "com.apple.security.files.bookmarks.app-scope" <<<"$SIGN_ENTITLEMENTS" || MISSING="${MISSING} com.apple.security.files.bookmarks.app-scope"
  if [ -n "$MISSING" ]; then
    echo "发布校验失败：store 产物 entitlements 缺少：${MISSING}（检查 ${ENTITLEMENTS}）" >&2
    printf '%s\n' "$SIGN_ENTITLEMENTS" >&2
    exit 1
  fi
  # 更新器入口必须已在编译期裁剪：二进制里不能有 AppUpdaterSupport 符号，也不能有 appcast / 更新源字符串
  STORE_BINARY="${APP}/Contents/MacOS/${PROJECT_NAME}"
  if [ -n "$(nm "$STORE_BINARY" 2>/dev/null | grep -E 'AppUpdaterSupport' || true)" ]; then
    echo "发布校验失败：store 产物二进制仍含更新器符号（AppUpdaterSupport；检查 -DTREQUEST_STORE 与 #if !TREQUEST_STORE）" >&2
    exit 1
  fi
  STORE_UPDATER_STRINGS="$(strings "$STORE_BINARY" | grep -E 'tRequest-appcast-v1|gabinlin1990/tRequest/releases|gitee.com/api/v5' || true)"
  if [ -n "$STORE_UPDATER_STRINGS" ]; then
    echo "发布校验失败：store 产物二进制仍含更新源字符串（appcast / releases URL）" >&2
    printf '%s\n' "$STORE_UPDATER_STRINGS" | head -5 >&2
    exit 1
  fi
  # 进程守护（direct-only）必须已在编译期整体裁剪：bundle 里没有 LaunchAgents plist，二进制没有守护符号 / 字符串
  if [ -e "${APP}/Contents/Library/LaunchAgents" ]; then
    echo "发布校验失败：store 产物不应包含 Contents/Library/LaunchAgents（进程守护只给 direct）" >&2
    exit 1
  fi
  # 注：SwiftPM 会把依赖包（AppWatchdog / AppUpdaterCore 等）的模块元数据静态链进来（未引用的类型也留元数据符号），
  # 所以这里查的是 tRequest 自己的守护类型（TRequestWatchdog*，-D TREQUEST_STORE 下整块不编译）；
  # 包里的 TREQUEST_WATCHDOG_AGENT / trequest.watchdog 字面量不存在（由宿主配置运行时派生），下面的字符串断言兜底。
  if [ -n "$(nm "$STORE_BINARY" 2>/dev/null | grep -E 'TRequestWatchdog' || true)" ]; then
    echo "发布校验失败：store 产物二进制仍含进程守护符号（TRequestWatchdog*；检查 -DTREQUEST_STORE 与 #if !TREQUEST_STORE）" >&2
    exit 1
  fi
  STORE_WATCHDOG_STRINGS="$(strings "$STORE_BINARY" | grep -E 'TREQUEST_WATCHDOG_AGENT|trequest\.watchdog' || true)"
  if [ -n "$STORE_WATCHDOG_STRINGS" ]; then
    echo "发布校验失败：store 产物二进制仍含进程守护字符串（环境变量 / LaunchAgent 标签）" >&2
    printf '%s\n' "$STORE_WATCHDOG_STRINGS" | head -5 >&2
    exit 1
  fi
else
  # direct：非沙盒，不得带 app-sandbox（也不该带沙盒专属的 network.client / user-selected / bookmarks 键）
  if grep -q "com.apple.security.app-sandbox" <<<"$SIGN_ENTITLEMENTS"; then
    echo "发布校验失败：direct 产物 entitlements 不应含 com.apple.security.app-sandbox（检查 ${ENTITLEMENTS}）" >&2
    printf '%s\n' "$SIGN_ENTITLEMENTS" >&2
    exit 1
  fi
  if grep -q "com.apple.security.network.client" <<<"$SIGN_ENTITLEMENTS"; then
    echo "发布校验失败：direct 产物 entitlements 不应含沙盒专属的 com.apple.security.network.client（检查 ${ENTITLEMENTS}）" >&2
    exit 1
  fi
  # direct：进程守护 LaunchAgent plist 必须在 bundle 内（位置 / Label / BundleProgram 与代码常量一致），
  # 且二进制里确实带守护入口（环境变量名）——否则打包后 SMAppService.agent 找不到 plist，守护静默失效。
  WATCHDOG_PLIST_DST="${APP}/Contents/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
  if [ ! -f "$WATCHDOG_PLIST_DST" ]; then
    echo "发布校验失败：direct 产物缺少进程守护 plist（${WATCHDOG_PLIST_DST}）" >&2
    exit 1
  fi
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$WATCHDOG_PLIST_DST" 2>/dev/null || true)" != "$WATCHDOG_LABEL" ]; then
    echo "发布校验失败：LaunchAgent plist 的 Label 不是 ${WATCHDOG_LABEL}" >&2
    exit 1
  fi
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :BundleProgram' "$WATCHDOG_PLIST_DST" 2>/dev/null || true)" != "Contents/MacOS/${PROJECT_NAME}" ]; then
    echo "发布校验失败：LaunchAgent plist 的 BundleProgram 不是 Contents/MacOS/${PROJECT_NAME}" >&2
    exit 1
  fi
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables:TREQUEST_WATCHDOG_AGENT' "${WATCHDOG_PLIST_DST}" 2>/dev/null || true)" != "1" ]; then
    echo "发布校验失败：LaunchAgent plist 的 EnvironmentVariables 里没有 TREQUEST_WATCHDOG_AGENT=1" >&2
    exit 1
  fi
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables' "${WATCHDOG_PLIST_DST}" 2>/dev/null | grep -c '=' || true)" != "1" ]; then
    echo "发布校验失败：LaunchAgent plist 的 EnvironmentVariables 必须只有 TREQUEST_WATCHDOG_AGENT 一项" >&2
    exit 1
  fi
  for wd_field in "ThrottleInterval=10" "RunAtLoad=true" "KeepAlive=true" "LimitLoadToSessionType=Aqua" "ProcessType=Background"; do
    wd_key="${wd_field%%=*}"
    wd_want="${wd_field#*=}"
    wd_got="$(/usr/libexec/PlistBuddy -c "Print :${wd_key}" "${WATCHDOG_PLIST_DST}" 2>/dev/null || true)"
    if [ "${wd_got}" != "${wd_want}" ]; then
      echo "发布校验失败：LaunchAgent plist 的 ${wd_key} 不是 ${wd_want}（实际：${wd_got}）" >&2
      exit 1
    fi
  done
  if /usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "${WATCHDOG_PLIST_DST}" >/dev/null 2>&1; then
    echo "发布校验失败：LaunchAgent plist 不应带 ProgramArguments（用 BundleProgram + 环境变量进守护模式）" >&2
    exit 1
  fi
  # 守护入口在二进制里：AppWatchdog 包的配置在运行时由 bundle id 派生环境变量键（TREQUEST + _WATCHDOG_AGENT，
  # 两段都是 Swift 小字符串，内联在代码里、不会作为整串出现在 strings 输出），所以查：① 已编译链接的
  # TRequestWatchdog* 类型（direct-only 的守护接线）；② 包内 LaunchAgent plist 的路径字面量。
  if [ -z "$(nm "${APP}/Contents/MacOS/${PROJECT_NAME}" 2>/dev/null | grep -E 'TRequestWatchdog' || true)" ]; then
    echo "发布校验失败：direct 产物二进制里找不到进程守护入口（TRequestWatchdog* 符号）" >&2
    exit 1
  fi
  if [ -z "$(strings "${APP}/Contents/MacOS/${PROJECT_NAME}" | grep -F 'Contents/Library/LaunchAgents/' || true)" ]; then
    echo "发布校验失败：direct 产物二进制里找不到 AppWatchdog 的 LaunchAgent plist 路径（Contents/Library/LaunchAgents/）" >&2
    exit 1
  fi
fi

SIGN_FLAGS="$(codesign -dvvv "${APP}" 2>&1 || true)"
if ! grep -Eq 'flags=0x[0-9a-fA-F]+\([^)]*runtime' <<<"$SIGN_FLAGS"; then
  echo "发布校验失败：产物未启用 Hardened Runtime（codesign flags 缺少 runtime）" >&2
  printf '%s\n' "$SIGN_FLAGS" >&2
  exit 1
fi
if [ -n "$TEAM" ]; then
  if ! grep -q "^TeamIdentifier=${TEAM}$" <<<"$SIGN_FLAGS"; then
    echo "发布校验失败：签名 Team 不是 ${TEAM}" >&2
    printf '%s\n' "$SIGN_FLAGS" >&2
    exit 1
  fi
  if ! grep -q "^Authority=Apple Development" <<<"$SIGN_FLAGS"; then
    echo "发布校验失败：签名证书不是 Apple Development" >&2
    printf '%s\n' "$SIGN_FLAGS" >&2
    exit 1
  fi
fi
echo "==> 签名校验通过（${VARIANT}：无 get-task-allow，Hardened Runtime 已启用${TEAM:+，Team ${TEAM}}；entitlements 断言通过）"

# ---------- store 变体：只本地打包（不生成 appcast、不发布）----------
if [ "$VARIANT" = "store" ]; then
  echo "==> 打包 store zip（本地产出，不发布 GitHub/Gitee）"
  ZIP_NAME="${PROJECT_NAME}-${VER}${ZIP_SUFFIX}.zip"
  ditto -c -k --keepParent "$APP" "${OUT_DIR}/${ZIP_NAME}"
  SHA=$(shasum -a 256 "${OUT_DIR}/${ZIP_NAME}" | awk '{print $1}')
  echo
  echo "完成（store 变体）："
  echo "  ${APP}"
  echo "  ${OUT_DIR}/${ZIP_NAME}"
  echo "  sha256 = ${SHA}"
  echo
  echo "说明：store 版不生成 appcast、不生成 install.sh（一行安装脚本只装 direct 版）、不上传 GitHub/Gitee。"
  echo "      App Store 上传请用 Xcode Organizer（archive → Distribute App → App Store Connect）"
  echo "      或 Transporter（见 docs/DISTRIBUTION.md）。"
  exit 0
fi

# ---------- 打 zip ----------
echo "==> 打包 zip"
ZIP_NAME="${PROJECT_NAME}-${VER}${ZIP_SUFFIX}.zip"
ditto -c -k --keepParent "$APP" "build/release/${ZIP_NAME}"
SHA=$(shasum -a 256 "build/release/${ZIP_NAME}" | awk '{print $1}')
ZIP_URL="https://github.com/${REPO}/releases/download/v${VER}/${ZIP_NAME}"
GITEE_ZIP_URL=""
if [ -n "${GITEE_REPO:-}" ]; then
  GITEE_ZIP_URL="https://gitee.com/${GITEE_REPO}/releases/download/v${VER}/${ZIP_NAME}"
fi

# ---------- 生成 appcast.json ----------
echo "==> 生成 appcast.json"
APPCAST_PAYLOAD="$(mktemp "${TMPDIR:-/tmp}/${PROJECT_NAME}-appcast-payload.XXXXXX")"
APPCAST_TMP="$(mktemp "${TMPDIR:-/tmp}/${PROJECT_NAME}-appcast.XXXXXX")"
trap 'rm -f "$APPCAST_PAYLOAD" "$APPCAST_TMP"' EXIT
python3 - "$VER" "$ZIP_URL" "$GITEE_ZIP_URL" "$SHA" "$NOTES" "$APPCAST_PAYLOAD" "$APPCAST_SIGNING_TAG" "$MIN_OS" <<'PY' > "$APPCAST_TMP"
import json, re, sys
version, zip_url, gitee_zip_url, sha, notes, payload_path, signing_tag, min_os = sys.argv[1:9]
notes = notes.strip()
zip_mirrors = [gitee_zip_url] if gitee_zip_url else []
# history：从 docs/RELEASE_NOTES.md 摘出每个已发布版本的**用户可见**说明（新→旧）；
# 跨版本更新时客户端会把「当前版本之后到目标版本」的所有版本说明都列出来（与 tShot 的 UpdateFeed.notesSince 同规则）。
history = []
# 这份文件是 history 的唯一出处：读不到时 appcast 会整段缺跨版本说明，不能静默吞掉 → 直接失败
notes_source = "docs/RELEASE_NOTES.md"
try:
    with open(notes_source, encoding="utf-8") as fh:
        release_notes = fh.read()
except OSError as exc:
    sys.exit(f"错误：无法读取 {notes_source}（appcast history 的唯一出处）：{exc}")
for match in re.finditer(r"^## \[(\d+\.\d+\.\d+)\][^\n]*\n(.*?)(?=^## \[|\Z)", release_notes, re.S | re.M):
    entry_version = match.group(1).strip()
    body = match.group(2).strip()
    if body:
        history.append({"version": entry_version, "notes": body})
if not history:
    # 首个版本还没归档时（直接跑 make-release.sh，没走 release.sh 的归档步骤）：用 [Unreleased] 的正文
    # 当作当前版本的 history 条目，并明确警告；history 仍为空（没有任何说明）才失败。
    unreleased = re.search(r"^## \[Unreleased\][^\n]*\n(.*?)(?=^## \[|\Z)", release_notes, re.S | re.M)
    unreleased_body = unreleased.group(1).strip() if unreleased else ""
    if not unreleased_body:
        sys.exit(f"错误：{notes_source} 里没有任何 ## [x.y.z] 版本的说明，[Unreleased] 也是空的（appcast history 会为空）")
    print(f"警告：{notes_source} 里还没有已归档的 ## [x.y.z]（首个版本尚未归档？），暂用 [Unreleased] 作为 history 的 {version} 条目", file=sys.stderr)
    history.append({"version": version, "notes": unreleased_body})
doc = {
    "version": version,
    "minOS": min_os,
    "zipURL": zip_url,
    "sha256": sha,
    "notes": notes,
}
if zip_mirrors:
    doc["zipMirrors"] = zip_mirrors
doc["history"] = history

# 签名原文（与 tShot 的 UpdateFeed.signingPayload 逐字节一致，只是域分隔符换成 tRequest-appcast-v1）：
# 版本头 + 每字段「UTF-8 字节数:值\n」；顺序：version / minOS / zipURL / sha256 / notes /
# zipMirrors 数量与各地址 / history 数量与各条 version+notes
def field(value):
    data = str(value).encode("utf-8")
    return f"{len(data)}:".encode("utf-8") + data + b"\n"

parts = [(signing_tag + "\n").encode("utf-8")]
parts.append(field(version))
parts.append(field(min_os))
parts.append(field(zip_url))
parts.append(field(sha))
parts.append(field(notes))
parts.append(field(len(zip_mirrors)))
for mirror in zip_mirrors:
    parts.append(field(mirror))
parts.append(field(len(history)))
for entry in history:
    parts.append(field(entry["version"]))
    parts.append(field(entry["notes"]))
with open(payload_path, "wb") as fh:
    fh.write(b"".join(parts))

print(json.dumps(doc, ensure_ascii=False, indent=2))
PY

echo "==> 签名 appcast.json（Ed25519，公钥固定在 App 内）"
SIGN_KEY="${TREQUEST_APPCAST_SIGNING_KEY:-$HOME/.config/trequest/appcast-signing-key}"
if [ ! -f "$SIGN_KEY" ]; then
  echo "找不到 appcast 签名私钥：$SIGN_KEY" >&2
  echo "生成一次：swift scripts/appcast-sign.swift generate-key \"$SIGN_KEY\"，把输出的公钥写进 scripts/appcast-public-key.txt（并同步进 App 的更新器配置）；私钥务必备份、不要提交进仓库。" >&2
  exit 1
fi
if ! SIGNATURE="$(swift scripts/appcast-sign.swift sign "$SIGN_KEY" "$APPCAST_PAYLOAD")"; then
  echo "发布校验失败：appcast 签名失败（scripts/appcast-sign.swift sign 非 0 退出），未产出 build/release/appcast.json" >&2
  exit 1
fi
SIGNATURE="$(printf '%s' "$SIGNATURE" | tr -d '\r\n')"
[ -n "$SIGNATURE" ] || { echo "发布校验失败：appcast 签名为空，未产出 build/release/appcast.json" >&2; exit 1; }

# 自检：用仓库里记录的公钥验一遍签名（私钥用错 / 公钥文件没同步时在这里就炸）
[ -f "$PUBLIC_KEY_FILE" ] || { echo "找不到 appcast 公钥文件：$PUBLIC_KEY_FILE（签名自检需要）" >&2; exit 1; }
APPCAST_PUBLIC_KEY="$(tr -d ' \r\n' < "$PUBLIC_KEY_FILE")"
VERIFY_RESULT="$(swift scripts/appcast-sign.swift verify "$APPCAST_PUBLIC_KEY" "$APPCAST_PAYLOAD" "$SIGNATURE" 2>&1 || true)"
if [ "$VERIFY_RESULT" != "true" ]; then
  echo "发布校验失败：appcast 签名自检未通过（verify 输出：${VERIFY_RESULT:-空}）；检查私钥与 ${PUBLIC_KEY_FILE} 是否配对" >&2
  exit 1
fi
echo "==> appcast 验签自检通过（公钥 ${APPCAST_PUBLIC_KEY}）"

if ! python3 - "$APPCAST_TMP" "$SIGNATURE" <<'PY'
import json, sys
path, signature = sys.argv[1:3]
with open(path, encoding="utf-8") as fh:
    doc = json.load(fh)
doc["signature"] = signature.strip()
with open(path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
then
  echo "发布校验失败：写入 appcast 签名失败，未产出 build/release/appcast.json" >&2
  exit 1
fi
mv -f "$APPCAST_TMP" build/release/appcast.json

# ---------- 生成 install.sh（一行安装脚本：模板 scripts/install.sh 注入版本 / zip sha256 / 仓库）----------
# 用户一行命令：curl -fsSL https://github.com/<REPO>/releases/latest/download/install.sh | bash
# 内嵌 APP_VERSION / ZIP_SHA256 是这一版 zip 的真实值（脚本只认这个 sha256 的包）；GITEE_REPO 为空则不启用 Gitee 回退。
echo "==> 生成 install.sh（内嵌版本 ${VER} 与 zip sha256）"
INSTALL_TEMPLATE="scripts/install.sh"
[ -f "$INSTALL_TEMPLATE" ] || { echo "发布校验失败：找不到一行安装脚本模板 ${INSTALL_TEMPLATE}" >&2; exit 1; }
if ! python3 - "$INSTALL_TEMPLATE" "build/release/install.sh" "$VER" "$SHA" "$REPO" "${GITEE_REPO:-}" <<'PY'
import sys

template_path, out_path, version, sha, github_repo, gitee_repo = sys.argv[1:7]
with open(template_path, encoding="utf-8") as fh:
    text = fh.read()
for key, value in (
    ("__APP_VERSION__", version),
    ("__ZIP_SHA256__", sha),
    ("__GITHUB_REPO__", github_repo),
    ("__GITEE_REPO__", gitee_repo),
):
    if key not in text:
        sys.exit(f"错误：scripts/install.sh 模板缺少占位符 {key}")
    text = text.replace(key, value)
with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(text)
PY
then
  echo "发布校验失败：生成 build/release/install.sh 失败" >&2
  exit 1
fi
chmod +x build/release/install.sh

# install.sh 断言：占位符全部替换 / 语法 / 内嵌版本与 sha256 跟 zip 实际值一致 / dry-run 输出 / 本地 zip 冒烟安装
if grep -qE '__APP_VERSION__|__ZIP_SHA256__|__GITHUB_REPO__|__GITEE_REPO__' build/release/install.sh; then
  echo "发布校验失败：build/release/install.sh 里还有未替换的占位符" >&2
  exit 1
fi
bash -n build/release/install.sh || { echo "发布校验失败：build/release/install.sh 语法错误（bash -n 未通过）" >&2; exit 1; }
# 进程守护兼容断言（替换前先停 agent + 同卷暂存 + 原子 mv 替换）：生成的 install.sh 必须带这几段，且 Label 与打包 plist 一致
INSTALL_WATCHDOG_LABEL="$(sed -n 's/^WATCHDOG_LABEL="\(.*\)"$/\1/p' build/release/install.sh | head -1)"
if [ "$INSTALL_WATCHDOG_LABEL" != "$WATCHDOG_LABEL" ]; then
  echo "发布校验失败：install.sh 的 WATCHDOG_LABEL（${INSTALL_WATCHDOG_LABEL:-空}）与 LaunchAgent Label（${WATCHDOG_LABEL}）不一致" >&2
  exit 1
fi
for expected in 'launchctl bootout "gui/${uid}/${WATCHDOG_LABEL}"' 'mktemp -d "${DEST_DIR}/.tRequest-install.XXXXXX"' 'mktemp -d "${DEST_DIR}/.tRequest-backup.XXXXXX"' 'mv "$STAGED_APP" "$TARGET"' 'download_from_source()' '-C - -w' 'DOWNLOAD_MAX_TIME=900'; do
  if ! grep -qF -- "$expected" build/release/install.sh; then
    echo "发布校验失败：install.sh 缺少进程守护 / 原子替换必需片段：${expected}" >&2
    exit 1
  fi
done
INSTALL_SHA="$(sed -n 's/^ZIP_SHA256="\(.*\)"$/\1/p' build/release/install.sh | head -1)"
if [ "$INSTALL_SHA" != "$SHA" ]; then
  echo "发布校验失败：install.sh 内嵌 ZIP_SHA256（${INSTALL_SHA:-空}）与 zip 实际 sha256（${SHA}）不一致" >&2
  exit 1
fi
INSTALL_VER="$(sed -n 's/^APP_VERSION="\(.*\)"$/\1/p' build/release/install.sh | head -1)"
if [ "$INSTALL_VER" != "$VER" ]; then
  echo "发布校验失败：install.sh 内嵌 APP_VERSION（${INSTALL_VER:-空}）与版本号（${VER}）不一致" >&2
  exit 1
fi
INSTALL_DRY_OUT="$(bash build/release/install.sh --dry-run)"
for expected in "version:" "$VER" "$SHA" "$ZIP_URL" "bootout process-watchdog agent" "atomic swap"; do
  if ! printf '%s\n' "$INSTALL_DRY_OUT" | grep -qF -- "$expected"; then
    echo "发布校验失败：install.sh --dry-run 输出缺少「${expected}」" >&2
    printf '%s\n' "$INSTALL_DRY_OUT" >&2
    exit 1
  fi
done
if [ -n "${GITEE_ZIP_URL:-}" ]; then
  printf '%s\n' "$INSTALL_DRY_OUT" | grep -qF -- "https://gitee.com/${GITEE_REPO}/releases/download/v${VER}/${ZIP_NAME}" \
    || { echo "发布校验失败：install.sh --dry-run 输出缺少 Gitee 回退地址" >&2; exit 1; }
fi

# 冒烟安装：用刚打好的 zip 走一遍 --local-zip 安装到临时目录（--no-open，不碰 /Applications、不打开 GUI）
INSTALL_SMOKE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${PROJECT_NAME}-install-smoke.XXXXXX")"
INSTALL_SMOKE_LOG="${INSTALL_SMOKE_DIR}/install.log"
INSTALL_SMOKE_APP="${INSTALL_SMOKE_DIR}/Applications/${PROJECT_NAME}.app"
trap 'rm -f "$APPCAST_PAYLOAD" "$APPCAST_TMP" "${INSTALL_SMOKE_LOG:-}"; [ -n "${INSTALL_SMOKE_DIR:-}" ] && rm -rf "$INSTALL_SMOKE_DIR"' EXIT
if ! bash build/release/install.sh --local-zip "build/release/${ZIP_NAME}" --install-dir "${INSTALL_SMOKE_DIR}/Applications" --no-open > "$INSTALL_SMOKE_LOG" 2>&1; then
  echo "发布校验失败：install.sh 冒烟安装失败（--local-zip ... --no-open）" >&2
  cat "$INSTALL_SMOKE_LOG" >&2
  exit 1
fi
if [ ! -f "${INSTALL_SMOKE_APP}/Contents/Info.plist" ]; then
  echo "发布校验失败：install.sh 冒烟安装后找不到 ${INSTALL_SMOKE_APP}/Contents/Info.plist" >&2
  cat "$INSTALL_SMOKE_LOG" >&2
  exit 1
fi
SMOKE_VARIANT="$(/usr/libexec/PlistBuddy -c 'Print :TRequestVariant' "${INSTALL_SMOKE_APP}/Contents/Info.plist" 2>/dev/null || true)"
SMOKE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INSTALL_SMOKE_APP}/Contents/Info.plist" 2>/dev/null || true)"
if [ "$SMOKE_VARIANT" != "direct" ] || [ "$SMOKE_VERSION" != "$VER" ]; then
  echo "发布校验失败：install.sh 冒烟装出的 app 不对（TRequestVariant=${SMOKE_VARIANT:-空}，版本=${SMOKE_VERSION:-空}）" >&2
  exit 1
fi
if xattr -lr "${INSTALL_SMOKE_APP}" 2>/dev/null | grep -q 'com.apple.quarantine'; then
  echo "发布校验失败：install.sh 冒烟装出的 app 仍带 com.apple.quarantine" >&2
  exit 1
fi
rm -f "$INSTALL_SMOKE_LOG"
rm -rf "$INSTALL_SMOKE_DIR"
INSTALL_SMOKE_DIR=""
echo "==> install.sh 校验通过（占位符已替换 / bash -n / 内嵌版本与 sha256 对齐 / dry-run 输出 / 本地 zip 冒烟安装到临时目录）"

echo
echo "完成："
echo "  ${APP}"
echo "  build/release/${ZIP_NAME}"
echo "  build/release/appcast.json"
echo "  build/release/install.sh"
echo "  sha256 = ${SHA}"
[ -n "$GITEE_ZIP_URL" ] && echo "  镜像 = ${GITEE_ZIP_URL}"
echo
echo "下一步："
echo "  - 完整一键发版（自动升版本 / 提交 / tag / 推送 / GitHub Release）：bash scripts/release.sh"
echo "  - 或手动上传（手动流程需自己保证版本号与 CHANGELOG / RELEASE_NOTES 已归档）："
echo "      git tag v${VER} && git push origin v${VER}"
echo "      gh release create v${VER} build/release/${ZIP_NAME} build/release/appcast.json build/release/install.sh --title \"v${VER}\" --notes \"${NOTES}\""
echo "      （没有 gh CLI：网页 Releases → Draft a new release → 选 v${VER} → 上传上面三个文件 → Publish；"
echo "        一行安装命令：curl -fsSL https://github.com/${REPO}/releases/latest/download/install.sh | bash）"
