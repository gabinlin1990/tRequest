#!/bin/bash
# 打 Release 包 + 生成 appcast.json（自研更新器用，格式与 tShot 相同）。
# 用法: bash scripts/make-release.sh --notes-file <当前版本更新说明.md>
#       或 bash scripts/make-release.sh ["更新说明"]（兼容旧用法）
# 产物: build/release/tRequest.app（已签名）、build/release/tRequest-<版本>.zip、build/release/appcast.json
# 更新说明 / appcast history 的唯一出处：docs/RELEASE_NOTES.md（面向用户，功能 / 修复 / 优化）
#
# 版本号：优先用环境变量 RELEASE_VERSION（release.sh 会先改好 Config/Info.plist 再 export），
#         否则从 Config/Info.plist 的 CFBundleShortVersionString 读。
#
# 签名（照 tShot）：Apple Development 证书（个人团队，Team 47P7D42GZW）+ Hardened Runtime + 关闭基础
#   entitlements 注入（去掉开发签名自动加的 get-task-allow）+ App Sandbox（tRequest.entitlements）；
#   不做公证。签名后断言：无 get-task-allow、带 runtime flag、Team 正确、codesign --verify --deep --strict
#   通过；不满足直接非 0 退出，防止回归。
#   可用 TREQUEST_SIGN_IDENTITY / TREQUEST_DEVELOPMENT_TEAM 覆盖；设 TREQUEST_ADHOC=1 退回 ad-hoc（仅本机调试）。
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
ENTITLEMENTS="tRequest.entitlements"
PUBLIC_KEY_FILE="scripts/appcast-public-key.txt"

# Gitee 镜像仓库（release.sh 会 export GITEE_REPO；单独跑本脚本时从 release.conf 读）
if [ -z "${GITEE_REPO:-}" ] && [ -f scripts/release.conf ]; then
  if ! GITEE_REPO="$(. scripts/release.conf >/dev/null 2>&1; printf '%s' "${GITEE_REPO:-}")"; then
    echo "错误：读取 scripts/release.conf 的 GITEE_REPO 失败（appcast 会缺 Gitee 镜像地址）" >&2
    exit 1
  fi
fi

if [ "${1:-}" = "--notes-file" ]; then
  [ -n "${2:-}" ] && [ -f "$2" ] || { echo "找不到更新说明文件：${2:-}" >&2; exit 1; }
  NOTES="$(cat "$2")"
else
  NOTES="${1:-}"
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
rm -rf build/release
mkdir -p build/release

echo "==> 编译 Release（通用二进制 arm64 + x86_64）"
ARCH_ARGS=(--arch arm64 --arch x86_64)
if ! swift build -c release "${ARCH_ARGS[@]}" > build/build-release.log 2>&1; then
  echo "警告：通用二进制构建失败，退回本机单架构（$(uname -m)），appcast / zip 只含这一种架构" >&2
  tail -20 build/build-release.log >&2 || true
  ARCH_ARGS=()
  if ! swift build -c release > build/build-release.log 2>&1; then
    tail -30 build/build-release.log >&2
    exit 1
  fi
fi
BIN_DIR="$(swift build -c release "${ARCH_ARGS[@]}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/${EXECUTABLE_NAME}"
[ -x "$BIN_PATH" ] || { echo "找不到构建产物 ${BIN_PATH}" >&2; exit 1; }
echo "==> 架构：$(lipo -archs "$BIN_PATH")"

# ---------- 组装 .app ----------
APP="build/release/${PROJECT_NAME}.app"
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

# ---------- 签名 ----------
TEAM="${TREQUEST_DEVELOPMENT_TEAM:-47P7D42GZW}"
SIGN_IDENTITY="${TREQUEST_SIGN_IDENTITY:-}"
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
  echo "==> 签名：${SIGN_IDENTITY}（Team ${TEAM}，Hardened Runtime，App Sandbox，不公证）"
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
if [ "${TREQUEST_ADHOC:-0}" != "1" ]; then
  MISSING=""
  grep -q "com.apple.security.app-sandbox" <<<"$SIGN_ENTITLEMENTS" || MISSING="${MISSING} com.apple.security.app-sandbox"
  grep -q "com.apple.security.network.client" <<<"$SIGN_ENTITLEMENTS" || MISSING="${MISSING} com.apple.security.network.client"
  grep -q "com.apple.security.files.user-selected.read-write" <<<"$SIGN_ENTITLEMENTS" || MISSING="${MISSING} com.apple.security.files.user-selected.read-write"
  if [ -n "$MISSING" ]; then
    echo "发布校验失败：产物 entitlements 缺少：${MISSING}（检查 ${ENTITLEMENTS}）" >&2
    printf '%s\n' "$SIGN_ENTITLEMENTS" >&2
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
echo "==> 签名校验通过（无 get-task-allow，Hardened Runtime 已启用${TEAM:+，Team ${TEAM}}）"

# ---------- 打 zip ----------
echo "==> 打包 zip"
ZIP_NAME="${PROJECT_NAME}-${VER}.zip"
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

echo
echo "完成："
echo "  ${APP}"
echo "  build/release/${ZIP_NAME}"
echo "  build/release/appcast.json"
echo "  sha256 = ${SHA}"
[ -n "$GITEE_ZIP_URL" ] && echo "  镜像 = ${GITEE_ZIP_URL}"
echo
echo "下一步："
echo "  - 完整一键发版（自动升版本 / 提交 / tag / 推送 / GitHub Release）：bash scripts/release.sh"
echo "  - 或手动上传（手动流程需自己保证版本号与 CHANGELOG / RELEASE_NOTES 已归档）："
echo "      git tag v${VER} && git push origin v${VER}"
echo "      gh release create v${VER} build/release/${ZIP_NAME} build/release/appcast.json --title \"v${VER}\" --notes \"${NOTES}\""
echo "      （没有 gh CLI：网页 Releases → Draft a new release → 选 v${VER} → 上传上面两个文件 → Publish）"
