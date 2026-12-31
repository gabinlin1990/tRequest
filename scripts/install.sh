#!/bin/bash
# tRequest 一行安装脚本（安装 direct 非沙盒版）。
#
# 本文件是**模板**（scripts/install.sh）：发版时 scripts/make-release.sh 会把版本号 / zip sha256 /
# 仓库名填进下面的占位符，生成 build/release/install.sh 并作为 Release 资产上传。用户看到的一行命令：
#
#   curl -fsSL https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh | bash
#
# 做什么：
#   1. 下载 direct 版 tRequest-<版本>.zip —— GitHub 优先，失败（网络错误 / HTTP 非 2xx / 超时重试用尽 /
#      sha256 不符）且配置了 Gitee 镜像时才回退 Gitee。慢链路加固：连接超时 20s、单次传输上限 15 分钟
#      （--max-time 900；10.7 MB @ 20 KB/s ≈ 9 分钟）、连续 60s 低于 1 KB/s 判链路已死（--speed-limit 1024
#      --speed-time 60）、每个源失败后按退避重试（2s/4s/8s，最多 4 次）并用 -C - 断点续传（已下的字节不重下）、
#      续传被拒（HTTP 416 / 服务器不支持 Range）时删半成品从头再试；
#   2. 用内嵌的 ZIP_SHA256 校验整份 zip（shasum -a 256；续传后也是整文件校验）；
#   3. ditto 解压到临时目录，校验是 direct 变体（Info.plist 的 TRequestVariant=direct）且版本号一致；
#   4. 装到 /Applications/tRequest.app（无写权限回退 ~/Applications；--install-dir 可覆盖）：
#      目标已存在时按顺序：先 `launchctl bootout` 卸载进程守护 LaunchAgent（agent 不在了就不会拉起任何
#      进程）→ 结束旧的 tRequest（只对从同一路径启动的进程发 SIGTERM，不用 kill -9）→ 清掉残留的守护
#      running 标记（兜底）→ 解压到目标同卷暂存目录 → 旧版移到同卷备份名、新版重命名就位（同卷 mv 原子），
#      失败自动回滚旧版本；
#   5. xattr -dr com.apple.quarantine 清掉隔离属性（之后双击即可打开，不再弹「仍要打开」）；
#   6. 打开 app（--no-open 跳过）。之后由 app 内自更新（AppUpdater + 签名 appcast）。
#
# 依赖：macOS 自带命令（curl / shasum / ditto / xattr / /usr/libexec/PlistBuddy / codesign / pgrep / ps）。
# 兼容 macOS 默认 /bin/bash 3.2（不用关联数组；set -u 下不展开空数组）。
#
# 参数：
#   --version VER        覆盖下载的版本号（默认用内嵌 APP_VERSION；测旧版本时配合 --sha256，
#                        否则内嵌 sha256 对不上，会提示跳过校验）
#   --sha256 HEX         指定期望的 zip sha256（覆盖内嵌 ZIP_SHA256；只在 --version 不等于内嵌版本时有用）
#   --local-zip PATH     不下载，直接用本地 zip（仍做 sha256 校验）
#   --source SRC         github | gitee（默认自动：github 失败且配置了 Gitee 才回退）
#   --from-gitee         等价于 --source gitee
#   --install-dir DIR    装到 DIR/tRequest.app（默认 /Applications，无写权限回退 ~/Applications）
#   --no-open            装完不自动打开 app
#   --dry-run            只打印计划（版本 / sha256 / 下载地址 / 安装路径），不下载不写盘
#   --help               显示本帮助
#
# 环境变量（本地测试 / 自建镜像 / 调试用，正常安装不用设）：
#   TREQUEST_INSTALL_URL_GITHUB / TREQUEST_INSTALL_URL_GITEE
#                        整条覆盖对应源的 zip 下载地址（绕过 GITHUB_REPO / GITEE_REPO 拼装；设了即视为该源可用）
#   TREQUEST_INSTALL_DOWNLOAD_ATTEMPTS / TREQUEST_INSTALL_DOWNLOAD_RETRY_DELAY
#                        覆盖每个源的下载尝试次数（默认 4）/ 首次重试等待秒数（默认 2，之后翻倍，封顶 10）
#
# 退出码：0 成功；1 安装失败（下载 / 校验 / 解压 / 复制失败已回滚）；2 参数或配置错误。
set -euo pipefail

PROJECT_NAME="tRequest"
APP_NAME="tRequest"          # 可执行文件名 / 进程名（Contents/MacOS/tRequest）
BUNDLE_NAME="tRequest.app"
# 进程守护 LaunchAgent 标签（与 AppWatchdog 配置 `TRequestWatchdog.configuration.label` 一致：io.github.gabinlin1990.trequest + ".watchdog"）
WATCHDOG_LABEL="io.github.gabinlin1990.trequest.watchdog"

# ---------- 发版时由 scripts/make-release.sh 替换的占位符（GITEE_REPO 留空 = 不启用 Gitee 回退）----------
APP_VERSION="__APP_VERSION__"
ZIP_SHA256="__ZIP_SHA256__"
GITHUB_REPO="__GITHUB_REPO__"
GITEE_REPO="__GITEE_REPO__"

VERSION_OVERRIDE=""
SHA_OVERRIDE=""
LOCAL_ZIP=""
SOURCE="auto"
INSTALL_DIR=""
DO_OPEN=1
DRY_RUN=0

usage() {
  sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'
}

die() { echo "install.sh: $*" >&2; exit 2; }
fail() { echo "install.sh: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --version)      [ $# -ge 2 ] || die "--version needs a value"; VERSION_OVERRIDE="$2"; shift 2 ;;
    --version=*)    VERSION_OVERRIDE="${1#*=}"; shift ;;
    --sha256)       [ $# -ge 2 ] || die "--sha256 needs a value"; SHA_OVERRIDE="$2"; shift 2 ;;
    --sha256=*)     SHA_OVERRIDE="${1#*=}"; shift ;;
    --local-zip)    [ $# -ge 2 ] || die "--local-zip needs a value"; LOCAL_ZIP="$2"; shift 2 ;;
    --local-zip=*)  LOCAL_ZIP="${1#*=}"; shift ;;
    --source)       [ $# -ge 2 ] || die "--source needs a value (github | gitee)"; SOURCE="$2"; shift 2 ;;
    --source=*)     SOURCE="${1#*=}"; shift ;;
    --from-gitee)   SOURCE="gitee"; shift ;;
    --install-dir)  [ $# -ge 2 ] || die "--install-dir needs a value"; INSTALL_DIR="$2"; shift 2 ;;
    --install-dir=*) INSTALL_DIR="${1#*=}"; shift ;;
    --no-open)      DO_OPEN=0; shift ;;
    --dry-run)      DRY_RUN=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "unknown option: $1（--help 查看用法）" ;;
  esac
done

case "$SOURCE" in
  auto|github|gitee) ;;
  *) die "--source 只能是 github 或 gitee（收到：$SOURCE）" ;;
esac

is_placeholder() {
  case "${1:-}" in
    ''|__*__) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- 版本 / 期望 sha256 ----------
VER="${VERSION_OVERRIDE:-$APP_VERSION}"
if is_placeholder "$VER"; then
  echo "install.sh: 这是仓库里的模板（版本号 / sha256 还没注入），不能直接运行。" >&2
  echo "  请用 Release 附件里的 install.sh：https://github.com/gabinlin1990/tRequest/releases/latest" >&2
  echo "  本地测试模板：--version X.Y.Z --sha256 <hex> --local-zip <zip>" >&2
  exit 2
fi
case "$VER" in
  *[!0-9A-Za-z._-]*) die "invalid version string: $VER" ;;
esac

EXPECTED_SHA=""
if [ -n "$SHA_OVERRIDE" ]; then
  EXPECTED_SHA="$(printf '%s' "$SHA_OVERRIDE" | tr 'A-F' 'a-f')"
elif [ "$VER" = "$APP_VERSION" ]; then
  if is_placeholder "$ZIP_SHA256"; then
    die "内嵌 ZIP_SHA256 未注入（模板没经过 make-release.sh 生成？）"
  fi
  EXPECTED_SHA="$ZIP_SHA256"
fi
if [ -n "$EXPECTED_SHA" ]; then
  if ! printf '%s\n' "$EXPECTED_SHA" | grep -Eq '^[0-9a-f]{64}$'; then
    die "not a valid sha256 hex digest: $EXPECTED_SHA"
  fi
fi

# ---------- 下载源 ----------
GITHUB_OK=0
GITEE_OK=0
# 仓库名已注入，或显式设了该源的整条 URL 覆盖（本地测试 / 自建镜像），都算该源可用
if ! is_placeholder "$GITHUB_REPO" || [ -n "${TREQUEST_INSTALL_URL_GITHUB:-}" ]; then GITHUB_OK=1; fi
if ! is_placeholder "$GITEE_REPO" || [ -n "${TREQUEST_INSTALL_URL_GITEE:-}" ]; then GITEE_OK=1; fi

SOURCES=""
case "$SOURCE" in
  auto)
    if [ "$GITHUB_OK" = "1" ]; then SOURCES="github"; fi
    if [ "$GITEE_OK" = "1" ]; then SOURCES="${SOURCES:+$SOURCES }gitee"; fi
    ;;
  github)
    [ "$GITHUB_OK" = "1" ] || die "GITHUB_REPO 未配置（模板没注入仓库名）"
    SOURCES="github"
    ;;
  gitee)
    [ "$GITEE_OK" = "1" ] || die "这个版本的 install.sh 没有配置 Gitee 镜像（GITEE_REPO 为空）；改用 --source github"
    SOURCES="gitee"
    ;;
esac
if [ -z "$SOURCES" ] && [ -z "$LOCAL_ZIP" ]; then
  die "没有可用的下载源（GITHUB_REPO / GITEE_REPO 都没配置）"
fi

url_for() {
  case "$1" in
    github)
      # 环境变量整条覆盖（本地限速服务器实测 / 自建镜像用）；默认按仓库名拼 GitHub Release 地址
      if [ -n "${TREQUEST_INSTALL_URL_GITHUB:-}" ]; then printf '%s' "$TREQUEST_INSTALL_URL_GITHUB"; return 0; fi
      printf 'https://github.com/%s/releases/download/v%s/%s-%s.zip' "$GITHUB_REPO" "$VER" "$PROJECT_NAME" "$VER"
      ;;
    gitee)
      if [ -n "${TREQUEST_INSTALL_URL_GITEE:-}" ]; then printf '%s' "$TREQUEST_INSTALL_URL_GITEE"; return 0; fi
      printf 'https://gitee.com/%s/releases/download/v%s/%s-%s.zip' "$GITEE_REPO" "$VER" "$PROJECT_NAME" "$VER"
      ;;
  esac
}

# ---------- 安装目标 ----------
if [ -n "$INSTALL_DIR" ]; then
  case "$INSTALL_DIR" in
    "~")   INSTALL_DIR="$HOME" ;;
    "~/"*) INSTALL_DIR="${HOME}/${INSTALL_DIR#\~/}" ;;
  esac
  DEST_DIR="$INSTALL_DIR"
elif [ -d /Applications ] && [ -w /Applications ]; then
  DEST_DIR="/Applications"
else
  DEST_DIR="${HOME}/Applications"
fi
TARGET="${DEST_DIR}/${BUNDLE_NAME}"

# ---------- 计划打印（dry-run 用同一份）----------
print_plan() {
  echo "tRequest installer (direct build) — dry run"
  printf '  %-12s %s\n' "version:" "$VER"
  printf '  %-12s %s\n' "sha256:" "${EXPECTED_SHA:-（未指定，将跳过校验）}"
  if [ -n "$LOCAL_ZIP" ]; then
    printf '  %-12s %s\n' "zip:" "${LOCAL_ZIP}（本地文件，不下载）"
  else
    for SRC in $SOURCES; do
      printf '  %-12s %s\n' "download:" "$(url_for "$SRC")"
    done
  fi
  printf '  %-12s %s\n' "install-to:" "$TARGET"
  printf '  %-12s %s\n' "open:" "$([ "$DO_OPEN" = "1" ] && echo yes || echo no)"
  echo "  steps: download → sha256 verify → extract (ditto) → check TRequestVariant=direct + version"
  echo "         → bootout process-watchdog agent (launchctl bootout gui/$(id -u)/${WATCHDOG_LABEL})"
  echo "         → quit old tRequest from this path (if any) → clear stale watchdog running marker"
  echo "         → stage on target volume → atomic swap (backup + rename; rollback on failure)"
  echo "         → clear quarantine → open"
}

if [ "$DRY_RUN" = "1" ]; then
  if [ -n "$LOCAL_ZIP" ] && [ ! -f "$LOCAL_ZIP" ]; then
    fail "local zip not found: $LOCAL_ZIP"
  fi
  print_plan
  exit 0
fi

if [ -z "$EXPECTED_SHA" ]; then
  echo "==> Warning: no sha256 pinned for v${VER}; skipping integrity check（未指定 --sha256）" >&2
fi

# ---------- 临时工作目录 ----------
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/trequest-install.XXXXXX")"
KEEP_WORK_DIR=0
STAGING_DIR=""        # 目标同卷暂存目录（${DEST_DIR}/.tRequest-install.XXXXXX）
STAGED_APP=""         # 暂存的新 app（${STAGING_DIR}/${BUNDLE_NAME}）
BACKUP_DIR=""         # 目标同卷备份目录（${DEST_DIR}/.tRequest-backup.XXXXXX）
BACKUP_APP=""         # 备份里的旧 app（${BACKUP_DIR}/${BUNDLE_NAME}）
INSTALL_COMMITTED=0   # 1 = 新版已经原子就位（备份可以删）
KEEP_BACKUP=0         # 1 = 回滚失败，保留备份目录给用户手动恢复
cleanup() {
  local rc=$?
  trap - EXIT
  # 暂存目录是脚本自己的中间产物，总是清掉（成功时 app 已经 mv 走了，剩下空目录；失败时删掉半成品）
  if [ -n "${STAGING_DIR:-}" ] && [ -d "$STAGING_DIR" ]; then
    rm -rf "$STAGING_DIR" 2>/dev/null || true
  fi
  # 备份目录：换成功 → 删；意外中断（还没换成功、也没回滚）→ 目标位置缺失时把旧版放回去再删；
  # 回滚失败（KEEP_BACKUP=1）或放不回旧版 → 保留备份并把路径告诉用户
  if [ -n "${BACKUP_DIR:-}" ] && [ -d "$BACKUP_DIR" ]; then
    if [ "$INSTALL_COMMITTED" = "1" ]; then
      rm -rf "$BACKUP_DIR" 2>/dev/null || true
    elif [ "$KEEP_BACKUP" != "1" ] && [ -n "${BACKUP_APP:-}" ] && [ -d "$BACKUP_APP" ] && [ ! -e "$TARGET" ]; then
      if mv "$BACKUP_APP" "$TARGET" 2>/dev/null; then
        echo "==> Previous version restored at ${TARGET}" >&2
      else
        echo "install.sh: previous app kept at ${BACKUP_APP}" >&2
      fi
    fi
    if [ "$KEEP_BACKUP" != "1" ] && [ -d "$BACKUP_DIR" ] && [ -z "$(ls -A "$BACKUP_DIR" 2>/dev/null || true)" ]; then
      rmdir "$BACKUP_DIR" 2>/dev/null || true
    fi
  fi
  if [ "$KEEP_WORK_DIR" != "1" ] && [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------- 取 zip（下载或本地）----------
ZIP_PATH=""
if [ -n "$LOCAL_ZIP" ]; then
  [ -f "$LOCAL_ZIP" ] || fail "local zip not found: $LOCAL_ZIP"
  ZIP_PATH="$LOCAL_ZIP"
  echo "==> Using local zip: $ZIP_PATH"
else
  command -v curl >/dev/null 2>&1 || fail "curl not found"

  # ---------- 下载加固参数（慢链路 / 弱网）----------
  # 旧版 `--connect-timeout 15 --max-time 300` 在本机实测的 20–30 KB/s 链路上装不完 10.7 MB 的包
  # （300s 只能下 ~6–9 MB）→ 改成：
  #   --connect-timeout 20                 连不上就别干等
  #   --max-time 900                       单次传输上限 15 分钟（10.7 MB @ 20 KB/s ≈ 9 分钟，留余量；
  #                                        10.7 MB @ 12 KB/s ≈ 15 分钟）
  #   --speed-limit 1024 --speed-time 60   连续 60s 平均速度 < 1 KB/s → 判定链路已死，提前失败重试
  #                                        （不干等 15 分钟）
  #   -C -                                 断点续传：目标文件已有一部分就从当前大小接着下（Range: bytes=N-）
  #   -w '%{http_code}'                    拿 HTTP 状态码：区分 404 等 4xx（不重试，直接换源）与 416
  #                                        （续传范围越界 → 删半成品从头下）
  # 重试放在脚本自己的循环里（每次重试都带 -C - 续传，指数退避 2s → 4s → 8s，封顶 10s）：
  #   实测 curl 8.14 自带的 --retry/--retry-all-errors 重试时不会带 Range 续传（重新从 0 下载），
  #   慢链路下等于白下，所以不用 curl 的内部重试，只保留 -f（HTTP 非 2xx 失败）/ -L（跟重定向）/
  #   -sS（静默但显示错误）。
  # 换源规则：一个源重试用尽 / 明确的 4xx / 删半成品从头下仍失败 / sha256 不符 → 才切下一个源（从头下）。
  DOWNLOAD_ATTEMPTS="${TREQUEST_INSTALL_DOWNLOAD_ATTEMPTS:-4}"
  DOWNLOAD_RETRY_DELAY="${TREQUEST_INSTALL_DOWNLOAD_RETRY_DELAY:-2}"
  case "$DOWNLOAD_ATTEMPTS" in
    ''|*[!0-9]*|0) die "invalid TREQUEST_INSTALL_DOWNLOAD_ATTEMPTS: ${DOWNLOAD_ATTEMPTS}（需要 ≥1 的整数）" ;;
  esac
  case "$DOWNLOAD_RETRY_DELAY" in
    ''|*[!0-9]*) die "invalid TREQUEST_INSTALL_DOWNLOAD_RETRY_DELAY: ${DOWNLOAD_RETRY_DELAY}（需要 ≥0 的整数秒）" ;;
  esac
  DOWNLOAD_CONNECT_TIMEOUT=20
  DOWNLOAD_MAX_TIME=900
  DOWNLOAD_SPEED_LIMIT=1024
  DOWNLOAD_SPEED_TIME=60

  # 文件字节数（不存在 / 0 字节 → 0）
  file_size() {
    if [ -f "$1" ]; then wc -c < "$1" | tr -d ' '; else echo 0; fi
  }

  # 从一个源下载到 $dest（带 -C - 续传、重试、续传边界处理）。
  # 调用方保证进入时 $dest 不存在（换源一定从头下）。成功返回 0；失败返回 1（原因写进 DL_ERR，并删掉半成品）。
  download_from_source() {
    local src="$1" url="$2" dest="$3"
    local tries=0 rc=0 code="" delay="$DOWNLOAD_RETRY_DELAY" partial=0
    while [ "$tries" -lt "$DOWNLOAD_ATTEMPTS" ]; do
      tries=$((tries + 1))
      # 0 字节 / 不存在的文件对 -C - 没意义：删掉让 curl 从头下
      [ -s "$dest" ] || rm -f "$dest"
      partial="$(file_size "$dest")"
      rc=0
      # 注意：每次都带 -C -；curl 退出码非 0 时仍会把最后收到的 HTTP 状态码打到 stdout（-w）
      code="$(curl -fsSL --connect-timeout "$DOWNLOAD_CONNECT_TIMEOUT" --max-time "$DOWNLOAD_MAX_TIME" \
                   --speed-limit "$DOWNLOAD_SPEED_LIMIT" --speed-time "$DOWNLOAD_SPEED_TIME" \
                   -C - -w '%{http_code}' -o "$dest" "$url")" || rc=$?
      DL_HTTP_CODE="${code:-000}"
      # 续传被拒 / 范围越界：33 = 服务器不支持 Range（忽略 Range 回了 200）/ 36 = Range 不被接受 /
      # HTTP 416 = 请求范围越界（本地半成品 ≥ 远端文件，例如上次其实下完了但没校验过）。
      # 注意：HTTP 416 时 curl 8.x 把「已经下完」当成功返回退出码 0（实测），所以必须先看状态码再看退出码
      # → 删掉半成品，下一次从头下（不等待）
      if [ "$DL_HTTP_CODE" = "416" ] || [ "$rc" -eq 33 ] || [ "$rc" -eq 36 ]; then
        echo "    resume rejected from ${src}（curl exit ${rc}, HTTP ${DL_HTTP_CODE}）；discarding partial file and retrying from scratch" >&2
        rm -f "$dest"
        continue
      fi
      if [ "$rc" -eq 0 ]; then
        if [ "$partial" != "0" ]; then
          echo "    downloaded from ${src}（HTTP ${DL_HTTP_CODE}，resumed from ${partial} bytes）"
        else
          echo "    downloaded from ${src}（HTTP ${DL_HTTP_CODE}）"
        fi
        return 0
      fi
      # 明确的 4xx（404 没有这个资产 / 403 被拒 / 401 等；408、429 除外）：重试没意义，直接让调用方换源
      case "$DL_HTTP_CODE" in
        4*)
          if [ "$DL_HTTP_CODE" != "408" ] && [ "$DL_HTTP_CODE" != "429" ]; then
            echo "    ${src} returned HTTP ${DL_HTTP_CODE}（not retrying this source）" >&2
            break
          fi
          ;;
      esac
      if [ "$tries" -lt "$DOWNLOAD_ATTEMPTS" ]; then
        # 失败后文件里留下的字节数 = 下一次续传的起点（刚下到的部分不丢）
        local kept
        kept="$(file_size "$dest")"
        echo "    attempt ${tries}/${DOWNLOAD_ATTEMPTS} from ${src} failed（curl exit ${rc}, HTTP ${DL_HTTP_CODE}）；retrying in ${delay}s（${kept} bytes kept for resume）" >&2
        sleep "$delay"
        delay=$((delay * 2))
        if [ "$delay" -gt 10 ]; then delay=10; fi
      fi
    done
    DL_ERR="download failed after ${tries} attempt(s): ${url}（last curl exit ${rc}, HTTP ${DL_HTTP_CODE}）"
    rm -f "$dest"
    return 1
  }

  LAST_ERR=""
  DL_ERR=""
  DL_HTTP_CODE=""
  for SRC in $SOURCES; do
    URL="$(url_for "$SRC")"
    CANDIDATE="${WORK_DIR}/${PROJECT_NAME}-${VER}.zip"
    rm -f "$CANDIDATE"
    echo "==> Downloading ${URL}"
    echo "    （慢链路会自动重试并从断点续传；单次传输上限 ${DOWNLOAD_MAX_TIME}s，连续 ${DOWNLOAD_SPEED_TIME}s 低于 $((DOWNLOAD_SPEED_LIMIT / 1024)) KB/s 判链路已死）"
    if ! download_from_source "$SRC" "$URL" "$CANDIDATE"; then
      echo "    download failed from ${SRC}, trying next source if any" >&2
      LAST_ERR="$DL_ERR"
      continue
    fi
    if [ -n "$EXPECTED_SHA" ]; then
      ACTUAL="$(shasum -a 256 "$CANDIDATE" | awk '{print $1}')"
      if [ "$ACTUAL" != "$EXPECTED_SHA" ]; then
        echo "    sha256 mismatch from ${SRC}: expected ${EXPECTED_SHA}, got ${ACTUAL}" >&2
        LAST_ERR="sha256 mismatch: ${URL}"
        rm -f "$CANDIDATE"
        continue
      fi
    fi
    ZIP_PATH="$CANDIDATE"
    break
  done
  if [ -z "$ZIP_PATH" ]; then
    fail "could not download tRequest v${VER}（${LAST_ERR:-no source available}）"
  fi
fi

# ---------- 校验 sha256 ----------
if [ -n "$EXPECTED_SHA" ]; then
  ACTUAL_SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
  if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    fail "sha256 mismatch for ${ZIP_PATH}
  expected: ${EXPECTED_SHA}
  actual:   ${ACTUAL_SHA}
Nothing was installed."
  fi
  echo "==> sha256 verified: ${ACTUAL_SHA}"
else
  echo "==> sha256: skipped（no digest pinned for v${VER}）"
fi

# ---------- 解压 + 校验变体 / 版本号 ----------
EXTRACT_DIR="${WORK_DIR}/extract"
mkdir -p "$EXTRACT_DIR"
echo "==> Extracting"
if ! ditto -x -k "$ZIP_PATH" "$EXTRACT_DIR"; then
  fail "failed to extract ${ZIP_PATH}"
fi
NEW_APP="${EXTRACT_DIR}/${BUNDLE_NAME}"
if [ ! -d "$NEW_APP" ] || [ ! -f "${NEW_APP}/Contents/Info.plist" ]; then
  fail "archive does not contain ${BUNDLE_NAME}/Contents/Info.plist"
fi
VARIANT_FOUND="$(/usr/libexec/PlistBuddy -c 'Print :TRequestVariant' "${NEW_APP}/Contents/Info.plist" 2>/dev/null || true)"
if [ "$VARIANT_FOUND" != "direct" ]; then
  fail "refusing to install: archive is not the direct build (TRequestVariant='${VARIANT_FOUND:-missing}'). This installer only installs the non-sandboxed direct variant."
fi
VERSION_FOUND="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${NEW_APP}/Contents/Info.plist" 2>/dev/null || true)"
if [ "$VERSION_FOUND" != "$VER" ]; then
  fail "version mismatch: expected ${VER}, archive contains '${VERSION_FOUND:-unknown}'"
fi
if ! codesign --verify --deep --strict "$NEW_APP" 2>/dev/null; then
  echo "==> Warning: code signature check failed (continuing; release builds are Apple Development signed, not notarized)" >&2
fi

# ---------- 安装目录可写性 ----------
if [ ! -d "$DEST_DIR" ]; then
  mkdir -p "$DEST_DIR" || fail "cannot create install directory: ${DEST_DIR}"
fi
[ -w "$DEST_DIR" ] || fail "install directory is not writable: ${DEST_DIR}（换 --install-dir 或手动处理权限）"

# ---------- 正常退出旧的 tRequest（只针对从 TARGET 启动的进程）----------
# 按可执行文件路径匹配：从别的路径运行的同名 app（例如开发构建）不受影响。
target_pids() {
  local pids pid comm
  pids="$(pgrep -x "$APP_NAME" 2>/dev/null || true)"
  [ -n "$pids" ] || return 0
  for pid in $pids; do
    comm="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
    case "$comm" in
      "${TARGET}/Contents/MacOS/"*) printf '%s ' "$pid" ;;
    esac
  done
  return 0
}

# ---------- 进程守护（direct 变体的 LaunchAgent，见 docs/WATCHDOG.md）----------
# 主进程异常退出后由 launchd（SMAppService.agent，Label = WATCHDOG_LABEL）拉起同一个二进制（watchdog 模式）。
# 系统没有「更新中暂停 KeepAlive」这种开关，标准做法是替换前先把 agent 从当前登录会话卸载：
#   launchctl bootout gui/<uid>/<label>
# agent 不在了就不会拉起任何进程；未登记 / 已卸载 / 命令不存在 / 返回非 0 都不影响安装（`|| true`）。
# 新 app 启动时 WatchdogController 会自己重新 SMAppService.agent.register 并加载守护。
WATCHDOG_MARKER="${HOME}/Library/Application Support/tRequest/watchdog/running.json"

stop_watchdog_agent() {
  local uid
  uid="$(id -u 2>/dev/null || true)"
  [ -n "$uid" ] || return 0
  echo "==> Stopping process-watchdog agent（launchctl bootout gui/${uid}/${WATCHDOG_LABEL}）"
  launchctl bootout "gui/${uid}/${WATCHDOG_LABEL}" >/dev/null 2>&1 || true
  return 0
}

# 兜底清残留的 running 标记（bootout 之后 agent 已经不在，但 SIGTERM 结束的旧进程走不到
# applicationWillTerminate、删不到标记，上次异常退出也可能留下陈旧标记）：
#   - 标记 pid 属于本次刚结束的旧进程（参数）→ 删；
#   - 标记 pid 已经不存在（陈旧残留）→ 删；
#   - 标记 pid 属于别的活进程（例如从别的路径跑的同名 app 写的）或解析不出 pid → 不动；
#   - 文件本来就不存在（正常退出已删）→ 静默返回。
# 只删 running.json 本身，不碰 watchdog 目录里别的文件（state.json 崩溃计数 / 暂停状态由 App 自己管）。
# 路径与字段以 AppWatchdog 包的 WatchdogStore（configuration.applicationSupportSubdirectory = tRequest /
# runningMarkerFileName）为准，InstallScriptTests 会对照 Core 常量校验。
clear_watchdog_running_marker() {
  [ -f "$WATCHDOG_MARKER" ] || return 0
  local pid marker_pid
  marker_pid="$(sed -nE 's/.*"pid"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' "$WATCHDOG_MARKER" 2>/dev/null | head -1 || true)"
  [ -n "$marker_pid" ] || return 0
  for pid in "$@"; do
    if [ -n "$pid" ] && [ "$marker_pid" = "$pid" ]; then
      if rm -f "$WATCHDOG_MARKER" 2>/dev/null; then
        echo "==> Cleared process-watchdog running marker（pid ${marker_pid}；won't be relaunched during install）"
      fi
      return 0
    fi
  done
  # 标记的 pid 已经不在了（ps 查不到）→ 陈旧残留，删掉
  if ! /bin/ps -p "$marker_pid" -o pid= >/dev/null 2>&1; then
    if rm -f "$WATCHDOG_MARKER" 2>/dev/null; then
      echo "==> Cleared stale process-watchdog running marker（pid ${marker_pid} is gone）"
    fi
  fi
  return 0
}

# 覆盖安装旧版时才需要动守护 / 结束旧进程（自定义 --install-dir 新建目录不碰别处正在跑的 app）。
# 顺序固定：bootout 守护 agent → SIGTERM 结束旧进程（匹配目标路径）→ 清残留 running 标记（兜底）
#          → 同卷暂存 + 原子替换 → 清 quarantine → open（新 app 启动后重新登记守护）。
if [ -d "$TARGET" ]; then
  stop_watchdog_agent
  OLD_PIDS="$(target_pids)"
  if [ -n "$OLD_PIDS" ]; then
    echo "==> Quitting running tRequest from ${TARGET}（pid: ${OLD_PIDS% }）"
    # 正常退出：SIGTERM（不用 kill -9，也不经由 AppleScript，避免自动化授权弹框 / 卡住）
    # shellcheck disable=SC2086
    kill -TERM $OLD_PIDS 2>/dev/null || true
    WAITED=0
    while [ -n "$(target_pids)" ] && [ "$WAITED" -lt 20 ]; do
      sleep 0.5
      WAITED=$((WAITED + 1))
    done
    if [ -n "$(target_pids)" ]; then
      fail "tRequest is still running from ${TARGET}; quit it and run the installer again"
    fi
  fi
  # shellcheck disable=SC2086
  clear_watchdog_running_marker $OLD_PIDS
fi

# ---------- 目标同卷暂存 + 原子替换（失败回滚）----------
# 1) 新版先拷到目标同目录的隐藏暂存目录（同卷）：${DEST_DIR}/.tRequest-install.XXXXXX
#    —— 复制阶段的任何失败都不碰现有 ${TARGET}；
# 2) 旧版 mv 到同目录隐藏备份目录（同卷 rename 原子）：${DEST_DIR}/.tRequest-backup.XXXXXX
# 3) 暂存的新版 mv 到 ${TARGET}（同卷 rename，原子：要么旧版、要么新版，不会出现「半装」状态）；
#    失败（含测试注入 TREQUEST_INSTALL_TEST_FAIL_INSTALL=1）→ rollback 把旧版 mv 回去。
# 暂存 / 备份目录都在成功后清掉，不留残渣。
echo "==> Staging new version on the target volume"
STAGING_DIR="$(mktemp -d "${DEST_DIR}/.tRequest-install.XXXXXX")" || fail "cannot create staging directory in ${DEST_DIR}"
STAGED_APP="${STAGING_DIR}/${BUNDLE_NAME}"
if [ "${TREQUEST_INSTALL_TEST_FAIL_STAGE:-0}" = "1" ]; then
  fail "could not stage new version into ${STAGING_DIR} (test injection; existing ${TARGET} untouched)"
fi
if ! ditto "$NEW_APP" "$STAGED_APP"; then
  fail "could not stage new version into ${STAGING_DIR} (existing ${TARGET} untouched)"
fi

if [ -d "$TARGET" ]; then
  BACKUP_DIR="$(mktemp -d "${DEST_DIR}/.tRequest-backup.XXXXXX")" || fail "cannot create backup directory in ${DEST_DIR}"
  BACKUP_APP="${BACKUP_DIR}/${BUNDLE_NAME}"
  echo "==> Backing up existing ${TARGET} (for rollback)"
  if ! mv "$TARGET" "$BACKUP_APP"; then
    fail "could not move existing ${TARGET} aside (check permissions / open files)"
  fi
fi

rollback() {
  echo "==> Install failed — restoring the previous version" >&2
  rm -rf "$TARGET"
  if [ -n "$BACKUP_APP" ] && [ -d "$BACKUP_APP" ]; then
    if ! mv "$BACKUP_APP" "$TARGET" 2>/dev/null; then
      KEEP_BACKUP=1
      KEEP_WORK_DIR=1
      echo "install.sh: rollback failed; previous app kept at ${BACKUP_APP}" >&2
      return 0
    fi
    echo "==> Previous version restored at ${TARGET}" >&2
    rm -rf "$BACKUP_DIR" 2>/dev/null || true
    BACKUP_DIR=""
  fi
  return 0
}

echo "==> Installing to ${TARGET}"
INSTALL_OK=1
if [ "${TREQUEST_INSTALL_TEST_FAIL_INSTALL:-0}" = "1" ]; then
  INSTALL_OK=0    # 测试注入：只用于回滚测试，正常安装不会设置
elif ! mv "$STAGED_APP" "$TARGET"; then
  INSTALL_OK=0
fi
if [ "$INSTALL_OK" != "1" ]; then
  rollback
  exit 1
fi
# 新版已原子就位：备份可以丢了
INSTALL_COMMITTED=1
if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
  rm -rf "$BACKUP_DIR" 2>/dev/null || true
fi
BACKUP_DIR=""

# ---------- 清掉 quarantine ----------
Q_BEFORE="$(xattr -lr "$TARGET" 2>/dev/null | grep -c 'com.apple.quarantine' || true)"
xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
Q_AFTER="$(xattr -lr "$TARGET" 2>/dev/null | grep -c 'com.apple.quarantine' || true)"
if [ "$Q_AFTER" != "0" ]; then
  echo "==> Warning: com.apple.quarantine still present on ${Q_AFTER} file(s); you may need to right-click → Open once" >&2
else
  echo "==> Cleared com.apple.quarantine（${Q_BEFORE} file(s) had it）"
fi

echo
echo "tRequest v${VER} installed to ${TARGET}"
echo "  direct build (not sandboxed) — future updates are handled in-app"

if [ "$DO_OPEN" = "1" ]; then
  echo "==> Opening ${TARGET}"
  if ! open "$TARGET"; then
    echo "==> Warning: installed, but failed to open the app — open it from Finder / Applications." >&2
  fi
fi
exit 0
