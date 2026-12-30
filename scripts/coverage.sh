#!/usr/bin/env bash
# 覆盖率统计（零第三方依赖：swift test --enable-code-coverage + Xcode 自带 llvm-cov）。
#
# 用法：bash scripts/coverage.sh [选项]
#   --min <百分比>   总行覆盖率低于该值 → 退出码 1（默认读环境变量 COVERAGE_MIN，未设 = 0，只报告不设门槛）
#   --out <目录>     报告输出目录（默认 .build/coverage，在 .build 下已被 .gitignore 忽略，不入库）
#   --lcov           额外在输出目录写 lcov.info（llvm-cov export -format=lcov）
#   --skip-test      复用上一次 --enable-code-coverage 的 profdata（不重跑测试）
#   --print          打印逐文件覆盖率表（默认只打总览 + 最低的 15 个文件）
#   --help           显示本说明
#
# 统计范围：只算 Sources/TRequestCore + Sources/TRequestApp（Tests / AppUpdater / .build 一律排除）。
# 产物：<out>/coverage.txt（llvm-cov report 全文）、<out>/summary.txt（总览数字）、可选 <out>/lcov.info。
# profdata / 测试二进制由 SwiftPM 放在 .build/ 里（已 gitignore），本脚本不往仓库目录写临时文件。
set -euo pipefail

cd "$(cd "$(dirname "$0")/.." && pwd)"

MIN="${COVERAGE_MIN:-0}"
OUT_DIR=".build/coverage"
WRITE_LCOV=0
SKIP_TEST=0
PRINT_TABLE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --min)
      [[ $# -ge 2 ]] || { echo "coverage.sh: --min 需要一个百分比参数" >&2; exit 2; }
      MIN="$2"; shift 2 ;;
    --min=*)
      MIN="${1#--min=}"; shift ;;
    --out)
      [[ $# -ge 2 ]] || { echo "coverage.sh: --out 需要一个目录参数" >&2; exit 2; }
      OUT_DIR="$2"; shift 2 ;;
    --out=*)
      OUT_DIR="${1#--out=}"; shift ;;
    --lcov)
      WRITE_LCOV=1; shift ;;
    --skip-test)
      SKIP_TEST=1; shift ;;
    --print)
      PRINT_TABLE=1; shift ;;
    -h|--help)
      sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      echo "coverage.sh: 未知参数：$1（--help 看用法）" >&2
      exit 2 ;;
  esac
done

if ! awk -v m="$MIN" 'BEGIN { exit !(m ~ /^[0-9]+(\.[0-9]+)?$/) }'; then
  echo "coverage.sh: --min / COVERAGE_MIN 必须是非负数字（收到：${MIN}）" >&2
  exit 2
fi

# 与 scripts/test.sh 相同的工具链探测：当前 toolchain 找不到 XCTest 时切到完整 Xcode。
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for candidate in "$(xcode-select -p 2>/dev/null || true)" "/Applications/Xcode.app/Contents/Developer"; do
    if [[ -n "${candidate}" && -d "${candidate}/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework" ]]; then
      export DEVELOPER_DIR="${candidate}"
      break
    fi
  done
fi
echo "==> DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)}"

if [[ "$SKIP_TEST" -eq 0 ]]; then
  echo '==> swift test --enable-code-coverage'
  swift test --enable-code-coverage
else
  echo '==> --skip-test：复用已有 profdata'
fi

# --- 找 profdata -----------------------------------------------------------
# `swift test --show-codecov-path` 在不同工具链上可能给 profdata 本身，也可能给 codecov 目录或
# 目录下的 json（Xcode 27 实测：.../codecov/tRequest.json）。三种都兼容，最后兜底在 .build 里找。
CODECOV_PATH="$(swift test --show-codecov-path 2>/dev/null | tail -1 || true)"
PROFDATA=""
if [[ -n "$CODECOV_PATH" ]]; then
  if [[ -f "$CODECOV_PATH" && "$CODECOV_PATH" == *.profdata ]]; then
    PROFDATA="$CODECOV_PATH"
  elif [[ -d "$CODECOV_PATH" && -f "$CODECOV_PATH/default.profdata" ]]; then
    PROFDATA="$CODECOV_PATH/default.profdata"
  elif [[ -f "$CODECOV_PATH" && -f "$(dirname "$CODECOV_PATH")/default.profdata" ]]; then
    PROFDATA="$(dirname "$CODECOV_PATH")/default.profdata"
  fi
fi
if [[ -z "$PROFDATA" || ! -f "$PROFDATA" ]]; then
  PROFDATA="$(find .build -name 'default.profdata' -type f 2>/dev/null | head -1 || true)"
fi
if [[ -z "$PROFDATA" || ! -f "$PROFDATA" ]]; then
  echo "coverage.sh: 找不到 profdata（先跑一次 swift test --enable-code-coverage）" >&2
  exit 1
fi
echo "==> profdata: $PROFDATA"

# --- 找测试二进制（XCTest bundle；每个 bundle 都要作为 -object 传给 llvm-cov） ---
BIN_DIR="$(swift build --show-bin-path 2>/dev/null | tail -1)"
TEST_BINARIES=()
if [[ -n "$BIN_DIR" && -d "$BIN_DIR" ]]; then
  while IFS= read -r bin; do
    [[ -n "$bin" ]] && TEST_BINARIES+=("$bin")
  done < <(find "$BIN_DIR" -maxdepth 4 -type f -path '*.xctest/Contents/MacOS/*' -perm -111 2>/dev/null | sort)
fi
if [[ "${#TEST_BINARIES[@]}" -eq 0 ]]; then
  echo "coverage.sh: 在 ${BIN_DIR:-.build} 下找不到 *.xctest 测试二进制" >&2
  exit 1
fi
echo "==> 测试二进制: ${#TEST_BINARIES[@]} 个（${TEST_BINARIES[*]##*/}）"

# llvm-cov 参数：第一个二进制作为主可执行文件，其余用 -object 追加；只保留 Sources/ 下两个模块。
LLVM_COV_ARGS=("${TEST_BINARIES[0]}")
for extra in "${TEST_BINARIES[@]:1}"; do
  LLVM_COV_ARGS+=(-object "$extra")
done
IGNORE_REGEX='(\.build/|/Tests/|checkouts)'

mkdir -p "$OUT_DIR"
REPORT_FILE="$OUT_DIR/coverage.txt"

echo '==> llvm-cov report'
xcrun llvm-cov report "${LLVM_COV_ARGS[@]}" \
  -instr-profile="$PROFDATA" \
  -ignore-filename-regex="$IGNORE_REGEX" > "$REPORT_FILE"

# --- 解析 TOTAL 行 ---------------------------------------------------------
# llvm-cov report 默认列（不带 --show-*-summary 时固定）：
#   TOTAL 区域总数 区域未覆盖 区域% 函数总数 函数未覆盖 函数执行% 行总数 行未覆盖 行% 分支总数 分支未覆盖 分支%
# 也就是 $1=TOTAL，$2..$4=区域，$5..$7=函数，$8..$10=行，$11..$13=分支。
read -r LINE_TOTAL LINE_MISSED LINE_COVER REGION_COVER FUNC_COVER < <(
  awk '$1 == "TOTAL" { printf "%s %s %s %s %s\n", $8, $9, $10, $4, $7; exit }' "$REPORT_FILE"
)

if [[ -z "${LINE_COVER:-}" || -z "${LINE_TOTAL:-}" ]]; then
  echo "coverage.sh: 解析 llvm-cov report 的 TOTAL 行失败（见 ${REPORT_FILE}）" >&2
  exit 1
fi

LINE_COVERED=$((LINE_TOTAL - LINE_MISSED))

{
  echo "line_coverage=${LINE_COVER}"
  echo "lines_covered=${LINE_COVERED}"
  echo "lines_total=${LINE_TOTAL}"
  echo "lines_missed=${LINE_MISSED}"
  echo "region_coverage=${REGION_COVER}"
  echo "function_coverage=${FUNC_COVER}"
} > "$OUT_DIR/summary.txt"

echo
echo "==> 覆盖率（Sources/TRequestCore + Sources/TRequestApp）"
printf '    行   %s  （%s / %s 行，未覆盖 %s）\n' "$LINE_COVER" "$LINE_COVERED" "$LINE_TOTAL" "$LINE_MISSED"
printf '    区域 %s\n' "$REGION_COVER"
printf '    函数 %s\n' "$FUNC_COVER"

if [[ "$PRINT_TABLE" -eq 1 ]]; then
  echo
  cat "$REPORT_FILE"
else
  echo
  echo "==> 行覆盖率最低的 15 个文件"
  awk 'NR > 2 && NF >= 13 && $1 != "TOTAL" && $1 !~ /^-+$/ && $10 ~ /%$/ {
         v = $10; gsub("%", "", v); printf "    %6.2f%%  %s\n", v, $1
       }' "$REPORT_FILE" | sort -n | head -15
fi

if [[ "$WRITE_LCOV" -eq 1 ]]; then
  echo
  echo "==> llvm-cov export -format=lcov → $OUT_DIR/lcov.info"
  xcrun llvm-cov export -format=lcov "${LLVM_COV_ARGS[@]}" \
    -instr-profile="$PROFDATA" \
    -ignore-filename-regex="$IGNORE_REGEX" > "$OUT_DIR/lcov.info"
fi

echo
echo "==> 报告已写入：${REPORT_FILE}（总览：$OUT_DIR/summary.txt）"

# --- 门槛 ------------------------------------------------------------------
if awk -v v="$LINE_COVER" -v m="$MIN" 'BEGIN { exit !(v + 0 < m + 0) }'; then
  echo "==> 覆盖率 ${LINE_COVER} 低于门槛 ${MIN}%" >&2
  exit 1
fi
if [[ "$MIN" != "0" ]]; then
  echo "==> 覆盖率 ${LINE_COVER} ≥ 门槛 ${MIN}%"
fi
echo '==> coverage 完成'
