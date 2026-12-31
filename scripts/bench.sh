#!/usr/bin/env bash
# tRequest 性能基准 v2：内存四段口径（baseline / peak / steady / released）+ CPU / RT。
#
# 用法：scripts/bench.sh [--skip-build] [--headless] [--strict] [--runs N] [--project PATH] [--out PATH]
#
# 四段口径（每个数值都是 phys_footprint，单位 MB，1 MB = 1024×1024 字节）：
#   baseline  动作前的稳态 footprint：静置 10s 的末 2s 中位（100ms 步采样）。
#   peak      动作窗口内的峰值 footprint：触发动作前起一个 50ms 轮询采样，取窗口内 max。
#   steady    动作完成后的稳态：完成后再等 2s，采 2s（200ms 步）取中位。
#   released  释放动作后的 footprint：释放动作完成后再等 2s，采 2s 取中位。
#   derived   peakDelta     = peak − baseline
#             steadyDelta   = steady − baseline
#             residualDelta = released − baseline
#             recoveredPercent = (peak − released) / (peak − baseline) × 100（peak≈baseline 时记 null）
#   口径说明：allocator 保留（Malloc Large (empty)）与 SwiftUI/AppKit 一次性缓存不还给 OS 的部分都算在
#   residual 里 —— residual ≈ 0 才是真回落；`leaks` 报 0 只说明没有泄漏，不等于内存已还给系统。
#
# 场景（保留 v1 的 10 个、全部改写成四段口径；新增 mode_switch_cycle；r4 起追加 settings_helper / watchdog）：
#   cold_idle / open_demo_project / send_local_request / json_200kb_pretty / mode_switch_cycle /
#   history_window / idle_cpu_10s / image_preview_1200x800 / settings_helper / watchdog
#   + 无窗口 test_suite / self_test / core_json_200kb
#
# 释放动作（released 那一步做什么）：
#   - 响应类（send_local_request / json_200kb_pretty / mode_switch_cycle / image_preview_1200x800）：
#     在侧栏选中另一条请求（AXRow AXSelected=true）→ 响应区回到「还没有响应」（等同用户点别的请求：response = nil）。
#   - history_window：AXPress 关窗按钮（AXCloseButton）→ 窗口数回到 1。
#   - settings_helper：AXPress helper 窗口关窗按钮 → helper 进程退出（等 2s 后采主进程 released）。
#   - cold_idle / open_demo_project / idle_cpu_10s / watchdog：没有释放动作（released = null）。
#
# 进程守护（direct 变体默认开，docs/WATCHDOG.md）：每个 GUI 场景用 bench_helper 的 `quit`（NSRunningApplication.terminate，
# 等价 ⌘Q）正常退出 app —— 正常退出删 running 标记 + 注销 LaunchAgent；SIGTERM/SIGKILL 不跑 willTerminate / atexit，
# 会留下 running 标记被守护 3 秒后重新拉起。bench 自己启动的每个 app 实例都这样收尾。
#
# r4 追加的两个场景（schemaVersion 仍是 2，只在 scenarios 里多两项 + 各自的数值扩展字段，旧字段不变）：
#   - settings_helper：主进程 baseline → 菜单「设置…」拉起 --settings-helper 子进程 → 主进程打开窗口期间 peak / steady、
#     helper 自身 footprint / RSS / CPU → 关 helper 窗口（AXCloseButton）→ helper 进程退出 → 主进程 released
#     （residual_delta_mb / recovered_percent）；再开/关 2 轮（cycle2_* / cycle3_*，helpers_distinct_pids）看主进程是否累计上涨。
#   - watchdog：主进程 baseline（launchd 按 io.github.gabinlin1990.trequest.watchdog 拉起的守护 agent 同时在跑）→
#     采样 agent 自身 footprint / RSS / CPU（10s）→ 正常退出（quit）→ 等 6s 确认 agent 注销、running 标记清掉、
#     没有拉起新主进程 → 重启 app（peak / steady 四段）→ 确认守护 agent 重新拉起（agent_recreate_ms / pid 换新）。
#
# 说明：
#   - footprint = phys_footprint（proc_pid_rusage，和「活动监视器内存」同口径），RSS 只作参考。
#   - 每个 GUI 场景每轮换一个全新进程 + 演示项目临时副本（不改 ~/Projects/mac/tRequest-demo）。
#   - GUI 触发用辅助功能（AXPress / AXSelected，不移动鼠标、不抢前台操作；启动 App 后立刻把前台还给原 App）。
#   - 跑完会把 tRequest 的 recentProjects 偏好（io.github.gabinlin1990.trequest）恢复到开跑前的值，
#     结果记在 JSON 的 recentProjectsRestored；bench 用临时副本项目，不碰用户自己的项目。
#   - hitoolbox_suspected：静置 / 启动轨迹里相邻采样单步上涨 ≥ 20 MB 记为疑似 HIToolbox 输入法菜单事件
#     （实测 ~+35 MB 台阶，见 docs/bench/REPORT-20261231-r2.md §4.1）。它会抬高绝对值；跨轮比较用同一场景的 delta。
#   - 输出 JSON schemaVersion = 2（v1 旧文件保留；v2 每个场景见本脚本末尾汇总段的字段说明）。
#   - 本机实测：长一点的 usleep 会被系统合并到 ~200ms，所以轮询都在 helper 里 500µs 自旋（见 bench_helper.swift）。
#   - --strict（CI 用）：结果写完后检查 JSON —— 任一场景 status=failed（或 headless 模式下没跑成 ok 的
#     test_suite / self_test / core_json_200kb）→ 退出码 1；skipped（例如 GUI 场景）不算失败。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_BIN="build/tRequest.app/Contents/MacOS/tRequest"
DEMO_PROJECT="${TREQUEST_DEMO_PROJECT:-$HOME/Projects/mac/tRequest-demo}"
DEFAULTS_DOMAIN="io.github.gabinlin1990.trequest"
RUNS=3
HEADLESS=0
SKIP_BUILD=0
STRICT=0
OUT=""
ONLY=""          # 只跑指定场景（逗号分隔的场景名；空 = 全部）

# 采样窗口（四段口径，见文件头）
SETTLE_MS=10000           # 静置：窗口出现后 10s
SETTLE_STEP=100           # 静置 / 轨迹采样步长（ms）
BASELINE_WINDOW_MS=2000   # baseline = 静置末 2s 中位
PEAK_STEP=50              # 动作窗口峰值轮询步长（ms）
STEADY_WAIT_S=2           # 动作完成 → 等 2s
STEADY_MS=2000            # 稳态窗口
STEADY_STEP=200
RELEASE_WAIT_S=2          # 释放动作完成 → 等 2s
RELEASE_MS=2000
RELEASE_STEP=200
HITOOLBOX_JUMP_MB=20      # 单步上涨 ≥ 20 MB 记为疑似 HIToolbox 输入法菜单事件
OTHER_REQUEST_NAME="JSON 占位数据"   # 演示项目里第二条请求（释放动作：选中它 → 响应区清空）

usage() {
  cat <<'EOF'
用法：scripts/bench.sh [选项]
  --skip-build     跳过 scripts/build-app.sh（复用已有 build/tRequest.app 与 .build/release）
  --headless       只跑无窗口场景（test.sh / --self-test / Core 微基准），不启动 GUI
  --strict         结果有 failed 场景（或 headless 三场景未全 ok）时退出码 1（CI 用）
  --runs N         GUI 场景每个跑几次（默认 3，取中位数）
  --project PATH   演示项目目录（默认 ~/Projects/mac/tRequest-demo）
  --out PATH       输出 JSON（默认 docs/bench/<短sha>-<YYYYMMDD>.json）
  --only a,b       只跑列出的场景（逗号分隔场景名，如 send_local_request,history_window）
  -h, --help       显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1; shift ;;
    --headless) HEADLESS=1; shift ;;
    --strict) STRICT=1; shift ;;
    --runs) RUNS="${2:?--runs 需要数字}"; shift 2 ;;
    --project) DEMO_PROJECT="${2:?--project 需要目录}"; shift 2 ;;
    --out) OUT="${2:?--out 需要路径}"; shift 2 ;;
    --only) ONLY="${2:?--only 需要场景名}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
  esac
done

# 工具链：和 scripts/test.sh 一样，优先用完整 Xcode 的 Developer 目录
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for candidate in "$(xcode-select -p 2>/dev/null || true)" "/Applications/Xcode.app/Contents/Developer"; do
    if [[ -n "$candidate" && -d "$candidate/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework" ]]; then
      export DEVELOPER_DIR="$candidate"
      break
    fi
  done
fi

SHORT_SHA="$(git rev-parse --short HEAD)"
FULL_SHA="$(git rev-parse HEAD)"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
DATE="$(date +%Y-%m-%d)"
STAMP="$(date +%Y%m%d)"
DIRTY=0
if [[ -n "$(git status --porcelain)" ]]; then DIRTY=1; fi
if [[ -z "$OUT" ]]; then
  OUT="docs/bench/${SHORT_SHA}-${STAMP}.json"
fi
mkdir -p "$(dirname "$OUT")"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/tRequest-bench.XXXXXX")"
RESULTS="$TMP/results"
mkdir -p "$RESULTS"
HELPER="$TMP/bench-helper"
STATS="$TMP/stats.py"
APP_PIDS=()
APP_PID=""
SERVER_PID=""
PREV_FRONTMOST_PID=""
SAMPLER_PID=""
GUI_RAN=0
RECENT_SNAPSHOT_STATE=""
RECENT_RESTORED=0
BASE_FP=""
SETTLE_JUMP_MB="0.00"
SETTLE_JUMP_AT_MS="0"
SETTLE_HIT=0

cleanup() {
  local pid
  if [[ -n "${SAMPLER_PID:-}" ]]; then kill -TERM "$SAMPLER_PID" 2>/dev/null || true; fi
  for pid in "${APP_PIDS[@]:-}"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      # 异常退出路径也先正常退出（否则 watchdog running 标记残留会把 app 重新拉起）；helper 还没编出来时退回 SIGTERM。
      if [[ -n "${HELPER:-}" && -x "${HELPER:-}" ]]; then
        "$HELPER" quit "$pid" 4000 >/dev/null 2>&1 || true
      fi
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  if [[ -n "$SERVER_PID" ]]; then kill "$SERVER_PID" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# --- 小工具 ---

jget() { # <json 文件> <表达式：d 是解析后的对象>
  python3 - "$1" "$2" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
print(eval(sys.argv[2], {"__builtins__": {}}, {"d": d}))
PY
}

sub() { # a - b → 2 位小数
  python3 -c "print(round(float('$1') - float('$2'), 2))"
}

mkrun() { # <输出文件> key=value ...
  python3 - "$@" <<'PY'
import json, sys
out, pairs = sys.argv[1], sys.argv[2:]
d = {}
for kv in pairs:
    k, _, v = kv.partition("=")
    try:
        d[k] = json.loads(v)
    except Exception:
        d[k] = v
with open(out, "w") as f:
    json.dump(d, f, ensure_ascii=False)
PY
}

write_scenario() { # <name> <status> [note]
  python3 - "$RESULTS" "$1" "$2" "${3:-}" <<'PY'
import json, os, sys
results_dir, name, status, note = sys.argv[1:5]
runs_dir = os.path.join(results_dir, name + ".runs")
runs = []
if os.path.isdir(runs_dir):
    for fn in sorted(os.listdir(runs_dir)):
        if fn.endswith(".json"):
            with open(os.path.join(runs_dir, fn)) as f:
                runs.append(json.load(f))
data = {"status": status, "runs": runs, "note": note}
with open(os.path.join(results_dir, name + ".json"), "w") as f:
    json.dump(data, f, ensure_ascii=False)
PY
}

screen_locked() {
  # 注意 pipefail：不能写成 `... | grep -q`（grep -q 提前退出会让上游吃 SIGPIPE，整条管道判失败）。
  local dump
  dump="$(ioreg -n Root -d1 -a 2>/dev/null | plutil -p - 2>/dev/null || true)"
  if [[ "$dump" == *'"CGSSessionScreenIsLocked" => true'* ]]; then
    echo 1
  else
    echo 0
  fi
}

# 采样 JSON 统计（读 $HELPER sample 的输出）：
#   median <file> [lo_ms] [hi_ms]   窗口内 footprint 中位（MB）
#   max <file>                      全程 footprint 最大值（MB）
#   at <file> <ms>                  离 <ms> 最近一个采样的 footprint（MB）
#   jump <file> [since_ms]          自 since 起相邻采样最大单步上涨："<MB> <at_ms>"
#   rss <file>                      最后一个采样的 RSS（MB，参考）
cat > "$STATS" <<'PY'
import json, sys

op = sys.argv[1]
path = sys.argv[2]
with open(path) as f:
    doc = json.load(f)
samples = doc.get("samples", [])

def fmt(x):
    return f"{x:.2f}"

if op == "median":
    lo = float(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] else None
    hi = float(sys.argv[4]) if len(sys.argv) > 4 and sys.argv[4] else None
    vals = sorted(s["footprint_mb"] for s in samples
                  if (lo is None or s["t_ms"] >= lo) and (hi is None or s["t_ms"] <= hi))
    if not vals:
        sys.exit(1)
    n = len(vals)
    med = vals[n // 2] if n % 2 else (vals[n // 2 - 1] + vals[n // 2]) / 2.0
    print(fmt(med))
elif op == "max":
    if not samples:
        sys.exit(1)
    print(fmt(max(s["footprint_mb"] for s in samples)))
elif op == "at":
    target = float(sys.argv[3])
    if not samples:
        sys.exit(1)
    best = min(samples, key=lambda s: abs(s["t_ms"] - target))
    print(fmt(best["footprint_mb"]))
elif op == "jump":
    since = float(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] else 0.0
    mx, at, prev = 0.0, 0, None
    for s in samples:
        if s["t_ms"] < since:
            continue
        if prev is not None:
            dv = s["footprint_mb"] - prev
            if dv > mx:
                mx, at = dv, s["t_ms"]
        prev = s["footprint_mb"]
    print(f"{fmt(mx)} {int(at)}")
elif op == "rss":
    print(fmt(samples[-1]["rss_mb"]) if samples else "")
else:
    sys.exit(2)
PY

# 场景是否要跑（--only 为空 = 全跑）
wanted() { # <scenario name>
  [[ -z "$ONLY" ]] && return 0
  [[ ",$ONLY," == *",$1,"* ]]
}

# 单步上涨 ≥ 20 MB → 1（疑似 HIToolbox 输入法菜单事件）
hitoolbox_flag() { # <maxJumpMB>
  python3 -c 'import sys; print(1 if float(sys.argv[1]) >= float(sys.argv[2]) else 0)' "$1" "$HITOOLBOX_JUMP_MB"
}

# --- 环境 / 构建 ---

LOCKED_AT_START="$(screen_locked)"
echo "==> 仓库 ${SHORT_SHA}（${BRANCH}）· ${DATE} · 屏幕锁定=${LOCKED_AT_START}"

BUILD_SECONDS=""
if [[ "$SKIP_BUILD" -eq 1 ]]; then
  if [[ ! -x "$APP_BIN" ]]; then
    echo "缺少 ${APP_BIN}（--skip-build 需要先构建一次）" >&2
    exit 1
  fi
else
  echo "==> 构建 build/tRequest.app（scripts/build-app.sh）"
  BUILD_START="$(date +%s)"
  if ! bash scripts/build-app.sh > "$TMP/build.log" 2>&1; then
    tail -30 "$TMP/build.log" >&2
    exit 1
  fi
  BUILD_SECONDS="$(( $(date +%s) - BUILD_START ))"
  echo "    构建完成 ${BUILD_SECONDS}s"
fi

echo "==> 编译基准辅助工具 bench_helper.swift"
if ! swiftc -O -swift-version 5 -o "$HELPER" scripts/bench_helper.swift \
  -framework AppKit -framework ApplicationServices -framework CoreGraphics \
  > "$TMP/helper-build.log" 2>&1; then
  cat "$TMP/helper-build.log" >&2
  exit 1
fi
"$HELPER" env > "$TMP/env.json"
AX_TRUSTED="$("$HELPER" ax-trust)"

# --- 无窗口场景 ---

run_test_suite() {
  local name=test_suite
  mkdir -p "$RESULTS/$name.runs"
  echo "==> [headless] scripts/test.sh"
  local start_ns end_ns rc=0
  # 注意：本机 python3 的 time.monotonic()/monotonic_ns() 不可靠（返回值被缩放），计时一律用 helper 的单调时钟。
  start_ns="$("$HELPER" now-ns)"
  bash scripts/test.sh > "$TMP/test-suite.log" 2>&1 || rc=$?
  end_ns="$("$HELPER" now-ns)"
  local dur_ms=$(( (end_ns - start_ns) / 1000000 ))
  local parsed
  parsed="$(python3 - "$TMP/test-suite.log" "$rc" "$dur_ms" <<'PY'
import re, sys
log = open(sys.argv[1], errors="replace").read()
rc = int(sys.argv[2]); dur_ms = int(sys.argv[3])
# 每段 "Test Suite 'All tests' passed" 下一行是 Executed N tests, with M failures
blocks = re.findall(r"Test Suite 'All tests' (?:passed|failed)[^\n]*\n\s*Executed (\d+) tests?, with (\d+) failures?", log)
total = sum(int(b[0]) for b in blocks)
failures = sum(int(b[1]) for b in blocks)
print(f"{total} {failures} {len(blocks)}")
PY
)"
  local total failures blocks
  total="$(echo "$parsed" | awk '{print $1}')"
  failures="$(echo "$parsed" | awk '{print $2}')"
  blocks="$(echo "$parsed" | awk '{print $3}')"
  local status=ok
  if [[ "$rc" -ne 0 || "$failures" -ne 0 ]]; then status=failed; fi
  # 失败时把失败用例 / 断言打到 job 日志里：test-suite.log 在 $TMP（跑完即删），CI 上只看到计数看不到是哪个测试。
  if [[ "$status" == failed ]]; then
    echo "--- scripts/test.sh 失败明细（最多 20 行）---"
    grep -E ": error: -\[|Test Case '.*' failed" "$TMP/test-suite.log" | head -20 || true
    echo "--- scripts/test.sh 日志末尾（最多 5 行）---"
    tail -5 "$TMP/test-suite.log" || true
  fi
  mkrun "$RESULTS/$name.runs/run01.json" \
    duration_s="$(python3 -c "print(round($dur_ms / 1000.0, 1))")" \
    exit_code="$rc" tests="$total" failures="$failures" suites="$blocks"
  write_scenario "$name" "$status" "scripts/test.sh：swift build（debug）+ swift test 墙钟；tests=各 .xctest 汇总（Core+App）；无窗口单进程，不适用四段口径"
}

run_self_test() {
  local name=self_test
  mkdir -p "$RESULTS/$name.runs"
  echo "==> [headless] --self-test × $RUNS"
  local i
  for i in $(seq 1 "$RUNS"); do
    local work="$TMP/selftest/run$i"
    mkdir -p "$work"
    local out="$TMP/selftest/out$i.txt"
    local js="$TMP/selftest/run$i.json"
    "$HELPER" run-timed "$out" 5 15000 "$APP_BIN" --self-test "$work" > "$js"
    local summary passed npass ntotal rc
    summary="$(grep -E "self-test: [0-9]+/[0-9]+ passed" "$out" | tail -1 || true)"
    passed="${summary#self-test: }"
    passed="${passed%% *}"
    npass="${passed%%/*}"
    ntotal="${passed##*/}"
    rc="$(jget "$js" 'd["exit_code"]')"
    local status=ok
    if [[ "$rc" != "0" || "${npass:-0}" != "${ntotal:-0}" || "${ntotal:-0}" == "0" ]]; then status=failed; fi
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      exit_code="$rc" passed="${npass:-0}" total="${ntotal:-0}" \
      rt_ms="$(jget "$js" 'd["rt_ms"]')" \
      peak_footprint_mb="$(jget "$js" 'd["peak_footprint_mb"]')" \
      peak_rss_mb="$(jget "$js" 'd["peak_rss_mb"]')" \
      footprint_mb="$(jget "$js" 'd["peak_footprint_mb"]')" \
      rss_mb="$(jget "$js" 'd["peak_rss_mb"]')" \
      cpu_s="$(jget "$js" 'd["cpu_delta_s"]')" \
      status="$status"
  done
  write_scenario "$name" ok "无窗口 --self-test（全新工作目录，短命进程）：rt=进程墙钟；peak_footprint=5ms 轮询 proc_pid_rusage 峰值（baseline/steady/released 不适用）；passed/total 来自末行 self-test: N/N passed"
}

run_core_micro() {
  local name=core_json_200kb
  mkdir -p "$RESULTS/$name.runs"
  echo "==> [headless] Core JSON 微基准（200 KB prettyJSON / tokenize ...）"
  # SwiftPM 不同工具链布局不一样（Xcode 16.4 / Swift 6.1：.build/<arch>-apple-macosx/release，模块可能在
  # Modules/ 下、也可能不产出 libTRequestCore.a；Xcode 27 / Swift 6.4：.build/out/Products/Release +
  # libTRequestCore.a）。先用 --show-bin-path，再在 .build 的 release 目录里兜底找模块 / 静态库；
  # 静态库没有就直接链接 TRequestCore 的 .o。
  local bin_dir
  bin_dir="$(swift build -c release --show-bin-path 2>/dev/null || echo .build/release)"
  local module_dir="" cand
  for cand in "${bin_dir}/TRequestCore.swiftmodule" "${bin_dir}/Modules/TRequestCore.swiftmodule"; do
    if [[ -e "$cand" ]]; then module_dir="$cand"; break; fi
  done
  if [[ -z "$module_dir" ]]; then
    module_dir="$(find .build -ipath '*release*' -name 'TRequestCore.swiftmodule' -print -quit 2>/dev/null || true)"
  fi
  if [[ -z "$module_dir" ]]; then
    module_dir="$(find .build -name 'TRequestCore.swiftmodule' -print -quit 2>/dev/null || true)"
  fi
  local -a link_args=()
  local lib_path=""
  for cand in "${bin_dir}/libTRequestCore.a" ".build/release/libTRequestCore.a"; do
    if [[ -f "$cand" ]]; then lib_path="$cand"; break; fi
  done
  if [[ -z "$lib_path" ]]; then
    lib_path="$(find .build -ipath '*release*' -name 'libTRequestCore.a' -type f -print -quit 2>/dev/null || true)"
  fi
  if [[ -n "$lib_path" ]]; then
    link_args=("$lib_path")
  else
    local -a objs=()
    local o
    while IFS= read -r o; do
      [[ -n "$o" ]] && objs+=("$o")
    done < <(find .build -ipath '*release*' -type f -path '*TRequestCore.build/*.o' 2>/dev/null)
    if [[ ${#objs[@]} -eq 0 ]]; then
      while IFS= read -r o; do
        [[ -n "$o" ]] && objs+=("$o")
      done < <(find .build -ipath '*release*' -type f -name 'TRequestCore.o' 2>/dev/null)
    fi
    if [[ ${#objs[@]} -gt 0 ]]; then link_args=("${objs[@]}"); fi
  fi
  if [[ -z "$module_dir" || ${#link_args[@]} -eq 0 ]]; then
    echo "缺少 TRequestCore 的 release 构建产物（bin_dir=${bin_dir}，module=${module_dir:-无}，link=${#link_args[@]} 个；先跑一次 scripts/build-app.sh）" >&2
    write_scenario "$name" skipped "缺少 release 的 TRequestCore 构建产物（bin_dir=${bin_dir}，module=${module_dir:-无}）"
    return 0
  fi
  local include_dir
  include_dir="$(dirname "$module_dir")"
  if ! swiftc -O -swift-version 5 -I "$include_dir" -I "${bin_dir}" \
    scripts/bench_micro.swift "${link_args[@]}" -o "$TMP/bench-micro" > "$TMP/micro-build.log" 2>&1; then
    cat "$TMP/micro-build.log" >&2
    write_scenario "$name" failed "bench_micro.swift 编译失败"
    return 0
  fi
  local i
  for i in $(seq 1 "$RUNS"); do
    "$TMP/bench-micro" > "$TMP/micro-$i.json"
    python3 - "$TMP/micro-$i.json" "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
run = {
    "json_bytes": m["json_bytes"],
    "iterations": m["iterations"],
    "pretty_bytes": m["pretty_bytes"],
    "token_count": m["token_count"],
    "prettyJSON_ms": m["prettyJSON_ms"]["median"],
    "prettyJSON_ms_min": m["prettyJSON_ms"]["min"],
    "tokenize_ms": m["tokenize_ms"]["median"],
    "tokenize_ms_min": m["tokenize_ms"]["min"],
    "tokenizeRanges_ms": m["tokenizeRanges_ms"]["median"],
    "validateJSON_ms": m["validateJSON_ms"]["median"],
    "minifyJSON_ms": m["minifyJSON_ms"]["median"],
    "max_rss_mb": m["max_rss_mb"],
    "detail": m,
}
json.dump(run, open(sys.argv[2], "w"), ensure_ascii=False)
PY
  done
  write_scenario "$name" ok "bench_micro.swift 链接 release 的 libTRequestCore.a（bin_dir=${bin_dir}）；每个 run 内 15 次取中位，线性扫描确定性输入；json_bytes≈200 KB；无窗口，不适用四段口径"
}

if wanted test_suite; then run_test_suite; fi
if wanted self_test; then run_self_test; fi
if wanted core_json_200kb; then run_core_micro; fi

# --- GUI 场景 ---

GUI_NAMES=(cold_idle open_demo_project send_local_request json_200kb_pretty mode_switch_cycle history_window idle_cpu_10s image_preview_1200x800 settings_helper watchdog)

skip_gui() { # <note>
  local n
  for n in "${GUI_NAMES[@]}"; do write_scenario "$n" skipped "$1"; done
}

restore_frontmost() {
  if [[ "$GUI_RAN" -eq 1 && -n "$PREV_FRONTMOST_PID" && "$PREV_FRONTMOST_PID" != "-1" ]]; then
    "$HELPER" activate "$PREV_FRONTMOST_PID" > /dev/null 2>&1 || true
  fi
}

spawn_app() { # [project path]
  local out
  if [[ $# -ge 1 && -n "$1" ]]; then
    out="$("$HELPER" spawn "$APP_BIN" --env "TREQUEST_PROJECT_PATH=$1")"
  else
    out="$("$HELPER" spawn "$APP_BIN")"
  fi
  printf '%s\n' "$out" > "$TMP/spawn.json"
  APP_PID="$(jget "$TMP/spawn.json" 'd["pid"]')"
  SPAWN_NS="$(jget "$TMP/spawn.json" 'd["ns"]')"
  APP_PIDS+=("$APP_PID")
}

stop_app() {
  local pid="${1:-$APP_PID}"
  [[ -z "$pid" ]] && return 0
  kill -0 "$pid" 2>/dev/null || return 0
  # 正常退出（NSRunningApplication.terminate → applicationWillTerminate / atexit）：direct 变体开着进程守护时，
  # 只有正常退出删 running 标记 + 注销 LaunchAgent；SIGTERM / SIGKILL 会留标记，3 秒后守护把 app 重新拉起。
  "$HELPER" quit "$pid" 6000 > /dev/null 2>&1 || true
  local k
  for k in $(seq 1 40); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
  done
  kill -KILL "$pid" 2>/dev/null || true
  sleep 0.1
}

# ---- 进程发现（settings-helper 子进程 / watchdog agent / 主进程）----

# 当前 APP_PID 的 settings-helper 子进程 pid（Process 直起 → ppid = 主进程；命令行带 --settings-helper）
helper_child_pid() {
  local c args
  for c in $(pgrep -P "$APP_PID" 2>/dev/null || true); do
    args="$(ps -o command= -p "$c" 2>/dev/null || true)"
    case "$args" in *--settings-helper*) echo "$c"; return 0 ;; esac
  done
  return 1
}

wait_helper_pid() { # <timeout_ms> → 输出 pid
  local n=$(( $1 / 20 + 1 )) i p
  for i in $(seq 1 "$n"); do
    if p="$(helper_child_pid)"; then echo "$p"; return 0; fi
    sleep 0.02
  done
  return 1
}

wait_pid_gone() { # <pid> <timeout_ms>
  local pid="$1" n=$(( ${2:-5000} / 20 + 1 )) i
  for i in $(seq 1 "$n"); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.02
  done
  return 1
}

# launchd 管理的守护 agent pid（空的 = 没登记 / 没在跑）
watchdog_agent_pid() {
  launchctl list 2>/dev/null | awk '$3 == "io.github.gabinlin1990.trequest.watchdog" && $1 ~ /^[0-9]+$/ { print $1; exit }'
}

watchdog_label_registered() {
  launchctl list 2>/dev/null | awk '$3 == "io.github.gabinlin1990.trequest.watchdog" { n++ } END { print (n > 0) ? 1 : 0 }'
}

wait_watchdog_pid() { # <timeout_ms> → 输出 agent pid
  local n=$(( $1 / 50 + 1 )) i p
  for i in $(seq 1 "$n"); do
    if p="$(watchdog_agent_pid)"; then echo "$p"; return 0; fi
    sleep 0.05
  done
  return 1
}

# 主进程（非 helper、非 agent，不带 --settings-helper）：argv 路径里带 tRequest.app/Contents/MacOS/tRequest
app_main_pids() {
  ps -axo pid=,command= | awk 'index($0, "tRequest.app/Contents/MacOS/tRequest") > 0 && index($0, "--settings-helper") == 0 { print $1 }'
}

# 守护 agent 进程数（同一二进制 watchdog 模式：argv 是相对的 Contents/MacOS/tRequest，无参数）
watchdog_agent_count() {
  ps -axo command= | awk '$0 == "Contents/MacOS/tRequest" { n++ } END { print n + 0 }'
}

watchdog_marker_present() {
  [[ -f "$HOME/Library/Application Support/tRequest/watchdog/running.json" ]] && echo 1 || echo 0
}

wait_window() { # <min-count> [timeout_ms] → 输出 rt_ms
  local min_count="$1" timeout="${2:-20000}"
  "$HELPER" wait-window "$APP_PID" "$timeout" --since-ns "$SPAWN_NS" --min-count "$min_count" > "$TMP/waitwin.json" || return 1
  [[ "$(jget "$TMP/waitwin.json" 'd["matched"]')" == "True" ]] || return 1
  jget "$TMP/waitwin.json" 'd["rt_ms"]'
}

# 后台峰值采样（动作窗口内 50ms 轮询）；结束用 stop_sampler。
start_sampler() { # <out> <duration_ms>
  "$HELPER" sample "$APP_PID" "$2" "$PEAK_STEP" > "$1" &
  SAMPLER_PID=$!
}

stop_sampler() {
  if [[ -n "${SAMPLER_PID:-}" ]]; then
    wait "$SAMPLER_PID" 2>/dev/null || true
    SAMPLER_PID=""
  fi
}

# 静置 10s 并取四段里的 baseline：导出 BASE_FP（窗口内末 2s 中位）+ SETTLE_* (jump / hitoolbox 启发)。
settle_baseline() { # [settle_ms]
  local ms="${1:-$SETTLE_MS}"
  local lo=$(( ms - BASELINE_WINDOW_MS ))
  "$HELPER" sample "$APP_PID" "$ms" "$SETTLE_STEP" > "$TMP/settle.json" || return 1
  BASE_FP="$(python3 "$STATS" median "$TMP/settle.json" "$lo" "$ms")" || return 1
  local jump
  jump="$(python3 "$STATS" jump "$TMP/settle.json" 0)"
  SETTLE_JUMP_MB="${jump%% *}"
  SETTLE_JUMP_AT_MS="${jump##* }"
  SETTLE_HIT="$(hitoolbox_flag "$SETTLE_JUMP_MB")"
  [[ -n "$BASE_FP" ]]
}

# 显式采一段窗口并取中位（steady / released），stdout 给中位 MB。
measure_window() { # <out> <ms> <step>
  "$HELPER" sample "$APP_PID" "$2" "$3" > "$1" || return 1
  python3 "$STATS" median "$1"
}

# 释放动作（响应类场景共用）：在侧栏选中另一条请求 → 响应区回到「还没有响应」（response = nil）。
release_by_switching_request() {
  local ns
  ns="$("$HELPER" now-ns)"
  "$HELPER" ax-select "$APP_PID" "$OTHER_REQUEST_NAME" > "$TMP/select.json" || return 1
  [[ "$(jget "$TMP/select.json" 'd["selected"]')" == "True" ]] || return 1
  "$HELPER" ax-wait-text "$APP_PID" "还没有响应" 5000 --exact --since-ns "$ns" > "$TMP/none.json" || return 1
  [[ "$(jget "$TMP/none.json" 'd["matched"]')" == "True" ]]
}

copy_demo_project() { # <dest>
  rm -rf "$1"
  cp -R "$DEMO_PROJECT" "$1"
  rm -rf "$1/.git" "$1/.trequest"
}

rewrite_urls() { # <project> <url>：把副本里所有请求的 URL 改成测试服务地址
  python3 - "$1" "$2" <<'PY'
import glob, json, sys
project, url = sys.argv[1], sys.argv[2]
for path in glob.glob(project + "/collections/*.json"):
    with open(path) as f:
        col = json.load(f)
    def walk(items):
        for it in items:
            if it.get("type") == "request":
                it["request"]["url"] = url
            elif it.get("type") == "group":
                walk(it.get("group", {}).get("items", []))
    walk(col.get("items", []))
    with open(path, "w") as f:
        json.dump(col, f, ensure_ascii=False, indent=2)
PY
}

seed_history() { # <project> <port>：写 200 条合成历史（对齐 MEMORY 预算第 7 行「200 条满载」）
  python3 - "$1" "$2" <<'PY'
import datetime, glob, json, os, sys, uuid
project, port = sys.argv[1], sys.argv[2]
files = sorted(glob.glob(project + "/collections/*.json"))
req = None
def find(items):
    for it in items:
        if it.get("type") == "request":
            return it["request"]
        if it.get("type") == "group":
            r = find(it.get("group", {}).get("items", []))
            if r:
                return r
    return None
for path in files:
    with open(path) as f:
        col = json.load(f)
    req = find(col.get("items", []))
    if req:
        break
if not req:
    raise SystemExit("demo project has no request to clone")
preview = json.dumps(
    [{"id": i, "name": f"用户{i}", "email": f"user{i}@example.com", "role": "member", "active": True} for i in range(1, 13)],
    ensure_ascii=False, separators=(",", ":"),
)
base = datetime.datetime(2026, 12, 30, 12, 0, 0)
entries = []
for i in range(200):
    ts = (base - datetime.timedelta(seconds=i * 37)).strftime("%Y-%m-%dT%H:%M:%SZ")
    r = json.loads(json.dumps(req))
    r["id"] = str(uuid.uuid4())
    r["name"] = f"历史请求 {i + 1}"
    r["url"] = f"http://127.0.0.1:{port}/small?page={i + 1}"
    r["queryItems"] = []
    url = r["url"]
    entries.append({
        "id": str(uuid.uuid4()),
        "timestamp": ts,
        "method": "GET",
        "url": url,
        "request": r,
        "finalURL": url,
        "statusCode": 200,
        "durationMs": round(12.0 + (i % 7), 1),
        "byteCount": len(preview.encode("utf-8")),
        "responsePreview": preview,
        "responseContentType": "application/json; charset=utf-8",
    })
out_dir = os.path.join(project, ".trequest", "history")
os.makedirs(out_dir, exist_ok=True)
with open(os.path.join(out_dir, "history.json"), "w") as f:
    json.dump({"schemaVersion": 1, "entries": entries}, f, ensure_ascii=False, indent=2)
PY
}

start_server() {
  python3 scripts/bench_server.py > "$TMP/server.out" 2>&1 &
  SERVER_PID=$!
  local k
  for k in $(seq 1 100); do
    if grep -q '^PORT ' "$TMP/server.out" 2>/dev/null; then break; fi
    sleep 0.05
  done
  PORT="$(awk '/^PORT /{print $2}' "$TMP/server.out")"
  if [[ -z "$PORT" ]]; then
    echo "本地测试服务没起来：" >&2
    cat "$TMP/server.out" >&2 || true
    return 1
  fi
}

# 记录 / 恢复 tRequest 的 recentProjects 偏好（bench 打开的是临时项目副本，会写进最近项目）
snapshot_recent_projects() {
  if defaults export "$DEFAULTS_DOMAIN" - > "$TMP/defaults.before.plist" 2>/dev/null; then
    RECENT_SNAPSHOT_STATE="$(python3 - "$TMP/defaults.before.plist" <<'PY'
import plistlib, sys
try:
    with open(sys.argv[1], "rb") as f:
        d = plistlib.load(f)
except Exception:
    print("absent"); raise SystemExit
if "recentProjects" in d and isinstance(d["recentProjects"], (bytes, bytearray)):
    print("present " + bytes(d["recentProjects"]).hex())
else:
    print("absent")
PY
)"
  else
    RECENT_SNAPSHOT_STATE="absent"
  fi
}

restore_recent_projects() {
  case "$RECENT_SNAPSHOT_STATE" in
    present\ *)
      local hex="${RECENT_SNAPSHOT_STATE#present }"
      if defaults write "$DEFAULTS_DOMAIN" recentProjects -data "$hex" 2>/dev/null; then RECENT_RESTORED=1; fi
      ;;
    absent)
      defaults delete "$DEFAULTS_DOMAIN" recentProjects 2>/dev/null || true
      RECENT_RESTORED=1
      ;;
    *)
      RECENT_RESTORED=0
      ;;
  esac
}

# ---- GUI 场景实现（四段口径）----

run_gui_cold_idle() {
  local name=cold_idle
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    spawn_app || return 1
    local rt
    rt="$(wait_window 1 20000)" || { stop_app; return 1; }
    restore_frontmost
    # 从窗口出现起连续 11s（100ms 步）的轨迹：steady = 9–11s 中位；peak = 整段最高点；另记 1s / 3s / 10s 轨迹点
    "$HELPER" sample "$APP_PID" 11000 "$SETTLE_STEP" > "$TMP/trace.json" || { stop_app; return 1; }
    local steady peak f1 f3 f10 jump jmb jat hit rss cpu_d cpu_pk
    steady="$(python3 "$STATS" median "$TMP/trace.json" 9000 11000)" || { stop_app; return 1; }
    peak="$(python3 "$STATS" max "$TMP/trace.json")"
    f1="$(python3 "$STATS" at "$TMP/trace.json" 1000)"
    f3="$(python3 "$STATS" at "$TMP/trace.json" 3000)"
    f10="$(python3 "$STATS" at "$TMP/trace.json" 10000)"
    jump="$(python3 "$STATS" jump "$TMP/trace.json" 0)"
    jmb="${jump%% *}"; jat="${jump##* }"
    hit="$(hitoolbox_flag "$jmb")"
    rss="$(python3 "$STATS" rss "$TMP/trace.json")"
    cpu_d="$(jget "$TMP/trace.json" 'd["cpu_delta_s"]')"
    cpu_pk="$(jget "$TMP/trace.json" 'd["cpu_peak_pct"]')"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      rt_ms="$rt" baseline_mb=null peak_mb="$peak" steady_mb="$steady" released_mb=null \
      footprint_1s_mb="$f1" footprint_3s_mb="$f3" footprint_10s_mb="$f10" \
      idle_jump_mb="$jmb" idle_jump_at_ms="$jat" hitoolbox_suspected="$hit" \
      rss_mb="$rss" cpu_s="$cpu_d" cpu_peak_pct="$cpu_pk"
  done
  write_scenario "$name" ok "冷启空载（不设 TREQUEST_PROJECT_PATH）：trace 从窗口出现起 11s（100ms 步）。steady=窗口出现后 9–11s 中位（MEMORY §1 的 10s 稳态）；peak=整段最高点（含启动瞬态）；footprint_1s/3s/10s=轨迹点（看台阶跳变）；baseline / released 不适用（n/a）；hitoolbox_suspected=轨迹里单步上涨 ≥20 MB"
}

run_gui_open_demo() {
  local name=open_demo_project
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-demo-$i"
    copy_demo_project "$proj"
    spawn_app "$proj" || return 1
    # 从 posix_spawn 起连续 13s（50ms 步）：peak=启动+加载项目全过程最高点；steady=11–13s 中位（= 基线 B）
    start_sampler "$TMP/startup.json" 13000
    local rt
    if ! rt="$(wait_window 1 20000)"; then stop_sampler; stop_app; return 1; fi
    restore_frontmost
    stop_sampler
    local steady peak f2 jump jmb jat hit rss cpu_d cpu_pk
    steady="$(python3 "$STATS" median "$TMP/startup.json" 11000 13000)" || { stop_app; return 1; }
    peak="$(python3 "$STATS" max "$TMP/startup.json")"
    f2="$(python3 "$STATS" at "$TMP/startup.json" 2000)"
    jump="$(python3 "$STATS" jump "$TMP/startup.json" "$rt")"
    jmb="${jump%% *}"; jat="${jump##* }"
    hit="$(hitoolbox_flag "$jmb")"
    rss="$(python3 "$STATS" rss "$TMP/startup.json")"
    cpu_d="$(jget "$TMP/startup.json" 'd["cpu_delta_s"]')"
    cpu_pk="$(jget "$TMP/startup.json" 'd["cpu_peak_pct"]')"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      rt_ms="$rt" baseline_mb=null peak_mb="$peak" steady_mb="$steady" released_mb=null \
      footprint_2s_mb="$f2" idle_jump_mb="$jmb" idle_jump_at_ms="$jat" hitoolbox_suspected="$hit" \
      rss_mb="$rss" cpu_s="$cpu_d" cpu_peak_pct="$cpu_pk"
  done
  write_scenario "$name" ok "启动即打开演示项目（TREQUEST_PROJECT_PATH=副本）：trace 从 posix_spawn 起 13s（50ms 步）。peak=启动+加载项目过程最高点（baseline n/a：进程从零开始）；steady=spawn 后 11–13s 中位（= 稳态基线 B）；footprint_2s=2s 轨迹点；hitoolbox_suspected 只看窗口出现（rt_ms）之后的轨迹"
}

run_gui_send_request() {
  local name=send_local_request
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-send-$i"
    copy_demo_project "$proj"
    rewrite_urls "$proj" "http://127.0.0.1:$PORT/small"
    spawn_app "$proj" || return 1
    wait_window 1 20000 > /dev/null || { stop_app; return 1; }
    restore_frontmost
    settle_baseline || { stop_app; return 1; }
    local base_fp="$BASE_FP" s_jmb="$SETTLE_JUMP_MB" s_jat="$SETTLE_JUMP_AT_MS" s_hit="$SETTLE_HIT"
    start_sampler "$TMP/send-sample.json" 4000
    if ! "$HELPER" ax-menu "$APP_PID" "发送请求" > "$TMP/menu.json"; then stop_sampler; stop_app; return 1; fi
    local pressed
    pressed="$(jget "$TMP/menu.json" 'd["pressed_ns"]')"
    if [[ "$(jget "$TMP/menu.json" 'd["pressed"]')" != "True" ]]; then stop_sampler; stop_app; return 1; fi
    if ! "$HELPER" ax-wait-text "$APP_PID" "200" 8000 --exact --since-ns "$pressed" > "$TMP/status.json"; then stop_sampler; stop_app; return 1; fi
    local matched rt
    matched="$(jget "$TMP/status.json" 'd["matched"]')"
    rt="$(jget "$TMP/status.json" 'd["rt_ms"]')"
    stop_sampler
    [[ "$matched" == "True" ]] || { stop_app; return 1; }
    local peak cpu_d cpu_pk
    peak="$(python3 "$STATS" max "$TMP/send-sample.json")" || { stop_app; return 1; }
    cpu_d="$(jget "$TMP/send-sample.json" 'd["cpu_delta_s"]')"
    cpu_pk="$(jget "$TMP/send-sample.json" 'd["cpu_peak_pct"]')"
    sleep "$STEADY_WAIT_S"
    local steady
    steady="$(measure_window "$TMP/steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }
    local rss; rss="$(python3 "$STATS" rss "$TMP/steady.json")"
    if ! release_by_switching_request; then stop_app; return 1; fi
    sleep "$RELEASE_WAIT_S"
    local released
    released="$(measure_window "$TMP/released.json" "$RELEASE_MS" "$RELEASE_STEP")" || { stop_app; return 1; }
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      baseline_mb="$base_fp" peak_mb="$peak" steady_mb="$steady" released_mb="$released" \
      rt_ms="$rt" rss_mb="$rss" cpu_s="$cpu_d" cpu_peak_pct="$cpu_pk" \
      idle_jump_mb="$s_jmb" idle_jump_at_ms="$s_jat" hitoolbox_suspected="$s_hit"
  done
  write_scenario "$name" ok "本地 127.0.0.1 /small（~0.5 KB JSON）：baseline=静置 10s 末 2s 中位；peak=AXPress 菜单「发送请求」起 4s 窗口每 50ms 轮询取 max（轮询 AXStaticText=200 为完成信号，rt=按下→200 出现）；steady=完成后等 2s 再采 2s 中位；released=侧栏选中「${OTHER_REQUEST_NAME}」（response = nil、响应区回到「还没有响应」）后等 2s 再采 2s 中位"
}

run_gui_pretty() {
  local name=json_200kb_pretty
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-pretty-$i"
    copy_demo_project "$proj"
    rewrite_urls "$proj" "http://127.0.0.1:$PORT/big"
    spawn_app "$proj" || return 1
    wait_window 1 20000 > /dev/null || { stop_app; return 1; }
    restore_frontmost
    settle_baseline || { stop_app; return 1; }
    local base_fp="$BASE_FP" s_jmb="$SETTLE_JUMP_MB" s_jat="$SETTLE_JUMP_AT_MS" s_hit="$SETTLE_HIT"

    # --- stage raw：发送 → 200 → 虚拟化文本表格出现且显示行数 ≥ 100（完整 Raw 195,894 字符 = 1,633 显示行）---
    start_sampler "$TMP/raw-sample.json" 6000
    "$HELPER" ax-menu "$APP_PID" "发送请求" > "$TMP/menu.json" || { stop_sampler; stop_app; return 1; }
    local pressed; pressed="$(jget "$TMP/menu.json" 'd["pressed_ns"]')"
    [[ "$(jget "$TMP/menu.json" 'd["pressed"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    "$HELPER" ax-wait-text "$APP_PID" "200" 12000 --exact --since-ns "$pressed" > "$TMP/status.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/status.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    local send_rt; send_rt="$(jget "$TMP/status.json" 'd["rt_ms"]')"
    local raw_ns; raw_ns="$("$HELPER" now-ns)"
    # 大文本走按可见行虚拟化（VirtualResponseTextView / NSTableView）：等表格出现且行数 >= 100（≈12,000 字符）就算 Raw 渲染完成。
    "$HELPER" ax-wait-virtual-text-minrows "$APP_PID" 100 8000 --since-ns "$raw_ns" > "$TMP/rawload.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/rawload.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    stop_sampler
    local raw_peak raw_cpu raw_cpuk
    raw_peak="$(python3 "$STATS" max "$TMP/raw-sample.json")"
    raw_cpu="$(jget "$TMP/raw-sample.json" 'd["cpu_delta_s"]')"
    raw_cpuk="$(jget "$TMP/raw-sample.json" 'd["cpu_peak_pct"]')"
    "$HELPER" ax-virtual-text "$APP_PID" > "$TMP/talen.json" || { stop_app; return 1; }
    local raw_rows raw_hash; raw_rows="$(jget "$TMP/talen.json" 'd["rows"]')"; raw_hash="$(jget "$TMP/talen.json" 'd["hash"]')"
    sleep "$STEADY_WAIT_S"
    local raw_steady raw_rss
    raw_steady="$(measure_window "$TMP/raw-steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }
    raw_rss="$(python3 "$STATS" rss "$TMP/raw-steady.json")"

    # --- stage pretty：AXPress「Pretty」→ 虚拟化表格签名哈希变化（完整 Pretty 290,914 字符默认就显示，无「显示全部」）---
    start_sampler "$TMP/pretty-sample.json" 6000
    "$HELPER" ax-press "$APP_PID" "Pretty" > "$TMP/press.json" || { stop_sampler; stop_app; return 1; }
    local ppressed; ppressed="$(jget "$TMP/press.json" 'd["pressed_ns"]')"
    "$HELPER" ax-wait-virtual-text-hash-change "$APP_PID" "$raw_hash" 0 6000 --since-ns "$ppressed" > "$TMP/prettywait.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/prettywait.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    stop_sampler
    local pretty_rt pretty_rows pretty_peak pretty_hash
    pretty_rt="$(jget "$TMP/prettywait.json" 'd["rt_ms"]')"
    pretty_rows="$(jget "$TMP/prettywait.json" 'd["new_rows"]')"
    pretty_hash="$(jget "$TMP/prettywait.json" 'd["new_hash"]')"
    pretty_peak="$(python3 "$STATS" max "$TMP/pretty-sample.json")"
    sleep "$STEADY_WAIT_S"
    local pretty_steady
    pretty_steady="$(measure_window "$TMP/pretty-steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }

    # --- released：侧栏选中另一条请求 → 响应区回到「还没有响应」---
    if ! release_by_switching_request; then stop_app; return 1; fi
    sleep "$RELEASE_WAIT_S"
    local released
    released="$(measure_window "$TMP/released.json" "$RELEASE_MS" "$RELEASE_STEP")" || { stop_app; return 1; }

    # 顶层 peak = 两个阶段里最高；顶层 steady = Pretty 稳态（最后一个稳态；完整文本默认显示，无「显示全部」路径）
    local overall_peak="$raw_peak"
    if python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) > float(sys.argv[2]) else 1)" "$pretty_peak" "$overall_peak"; then overall_peak="$pretty_peak"; fi
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      baseline_mb="$base_fp" peak_mb="$overall_peak" steady_mb="$pretty_steady" released_mb="$released" \
      rt_ms="$send_rt" pretty_rt_ms="$pretty_rt" \
      raw_rss_mb="$raw_rss" cpu_s="$raw_cpu" cpu_peak_pct="$raw_cpuk" \
      stage.raw.peak_mb="$raw_peak" stage.raw.steady_mb="$raw_steady" stage.raw.rows="$raw_rows" \
      stage.pretty.peak_mb="$pretty_peak" stage.pretty.steady_mb="$pretty_steady" stage.pretty.rows="$pretty_rows" \
      idle_jump_mb="$s_jmb" idle_jump_at_ms="$s_jat" hitoolbox_suspected="$s_hit"
  done
  write_scenario "$name" ok "本地 /big（200,070 字节紧凑 JSON；大文本走按可见行虚拟化 NSTableView，完整文本默认显示，无 32k 截断/显示全部）。两段各自 50ms 峰值采样 + 等 2s 后 2s 中位稳态：raw=发送→200→虚拟化表格行数 ≥100（完整 Raw 195,894 字符 = 1,633 行）；pretty=AXPress「Pretty」→ 表格签名哈希变化（完整 Pretty 290,914 字符）。released=侧栏选中「${OTHER_REQUEST_NAME}」清空响应后等 2s 再采 2s。顶层 peak=两段最高、steady=Pretty 稳态；分阶段看 stages。<name>.rows=虚拟化显示行数（按 120 列折行）。全局 cpu_s/cpu_peak_pct 取 raw 过程；rt_ms=发送→200"
}

run_gui_mode_cycle() {
  local name=mode_switch_cycle
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-cycle-$i"
    copy_demo_project "$proj"
    rewrite_urls "$proj" "http://127.0.0.1:$PORT/big"
    spawn_app "$proj" || return 1
    wait_window 1 20000 > /dev/null || { stop_app; return 1; }
    restore_frontmost
    settle_baseline || { stop_app; return 1; }
    local base_fp="$BASE_FP" s_jmb="$SETTLE_JUMP_MB" s_jat="$SETTLE_JUMP_AT_MS" s_hit="$SETTLE_HIT"

    # 发送 + 等 Raw 渲染 → 取初始 Raw 稳态
    start_sampler "$TMP/cycle-send.json" 6000
    "$HELPER" ax-menu "$APP_PID" "发送请求" > "$TMP/menu.json" || { stop_sampler; stop_app; return 1; }
    local pressed; pressed="$(jget "$TMP/menu.json" 'd["pressed_ns"]')"
    "$HELPER" ax-wait-text "$APP_PID" "200" 12000 --exact --since-ns "$pressed" > "$TMP/status.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/status.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    local raw_ns; raw_ns="$("$HELPER" now-ns)"
    "$HELPER" ax-wait-virtual-text-minrows "$APP_PID" 100 8000 --since-ns "$raw_ns" > "$TMP/rawload.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/rawload.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    stop_sampler
    "$HELPER" ax-virtual-text "$APP_PID" > "$TMP/talen.json" || { stop_app; return 1; }
    local cur_hash cur_rows
    cur_hash="$(jget "$TMP/talen.json" 'd["hash"]')"
    cur_rows="$(jget "$TMP/talen.json" 'd["rows"]')"
    sleep "$STEADY_WAIT_S"
    local raw0_steady
    raw0_steady="$(measure_window "$TMP/cycle-raw0-steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }

    # → Pretty
    start_sampler "$TMP/cycle-pretty.json" 5000
    "$HELPER" ax-press "$APP_PID" "Pretty" > "$TMP/press.json" || { stop_sampler; stop_app; return 1; }
    local pns; pns="$(jget "$TMP/press.json" 'd["pressed_ns"]')"
    "$HELPER" ax-wait-virtual-text-hash-change "$APP_PID" "$cur_hash" 0 6000 --since-ns "$pns" > "$TMP/cycle-pretty-wait.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/cycle-pretty-wait.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    stop_sampler
    local pretty_rt pretty_peak pretty_steady
    pretty_rt="$(jget "$TMP/cycle-pretty-wait.json" 'd["rt_ms"]')"
    cur_hash="$(jget "$TMP/cycle-pretty-wait.json" 'd["new_hash"]')"
    pretty_peak="$(python3 "$STATS" max "$TMP/cycle-pretty.json")"
    sleep "$STEADY_WAIT_S"
    pretty_steady="$(measure_window "$TMP/cycle-pretty-steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }

    # → 树状（虚拟化文本表格归 0）
    start_sampler "$TMP/cycle-tree.json" 5000
    "$HELPER" ax-press "$APP_PID" "树状" > "$TMP/press.json" || { stop_sampler; stop_app; return 1; }
    local tns; tns="$(jget "$TMP/press.json" 'd["pressed_ns"]')"
    "$HELPER" ax-wait-virtual-text-count "$APP_PID" 0 6000 --since-ns "$tns" > "$TMP/cycle-tree-wait.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/cycle-tree-wait.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    stop_sampler
    local tree_rt tree_peak tree_steady
    tree_rt="$(jget "$TMP/cycle-tree-wait.json" 'd["rt_ms"]')"
    tree_peak="$(python3 "$STATS" max "$TMP/cycle-tree.json")"
    sleep "$STEADY_WAIT_S"
    tree_steady="$(measure_window "$TMP/cycle-tree-steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }

    # → 切回 Raw（虚拟化文本表格回到 1）
    start_sampler "$TMP/cycle-raw.json" 5000
    "$HELPER" ax-press "$APP_PID" "Raw" > "$TMP/press.json" || { stop_sampler; stop_app; return 1; }
    local rns; rns="$(jget "$TMP/press.json" 'd["pressed_ns"]')"
    "$HELPER" ax-wait-virtual-text-count "$APP_PID" 1 6000 --since-ns "$rns" > "$TMP/cycle-raw-wait.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/cycle-raw-wait.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    stop_sampler
    local raw_rt raw_peak raw_steady
    raw_rt="$(jget "$TMP/cycle-raw-wait.json" 'd["rt_ms"]')"
    raw_peak="$(python3 "$STATS" max "$TMP/cycle-raw.json")"
    sleep "$STEADY_WAIT_S"
    raw_steady="$(measure_window "$TMP/cycle-raw-steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }

    # 释放：清空响应
    if ! release_by_switching_request; then stop_app; return 1; fi
    sleep "$RELEASE_WAIT_S"
    local released
    released="$(measure_window "$TMP/cycle-released.json" "$RELEASE_MS" "$RELEASE_STEP")" || { stop_app; return 1; }

    local overall_peak="$pretty_peak"
    if python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) > float(sys.argv[2]) else 1)" "$tree_peak" "$overall_peak"; then overall_peak="$tree_peak"; fi
    if python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) > float(sys.argv[2]) else 1)" "$raw_peak" "$overall_peak"; then overall_peak="$raw_peak"; fi
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      baseline_mb="$base_fp" peak_mb="$overall_peak" steady_mb="$raw_steady" released_mb="$released" \
      rt_ms="$pretty_rt" raw_initial_steady_mb="$raw0_steady" raw_initial_rows="$cur_rows" \
      stage.pretty.peak_mb="$pretty_peak" stage.pretty.steady_mb="$pretty_steady" stage.pretty.rt_ms="$pretty_rt" \
      stage.tree.peak_mb="$tree_peak" stage.tree.steady_mb="$tree_steady" stage.tree.rt_ms="$tree_rt" \
      stage.raw.peak_mb="$raw_peak" stage.raw.steady_mb="$raw_steady" stage.raw.rt_ms="$raw_rt" \
      idle_jump_mb="$s_jmb" idle_jump_at_ms="$s_jat" hitoolbox_suspected="$s_hit"
  done
  write_scenario "$name" ok "模式循环（/big，大文本为按可见行虚拟化 NSTableView，完整文本默认显示）：发送得初始 Raw 稳态 → Pretty（签名哈希变化）→ 树状（虚拟化文本表格归 0）→ 切回 Raw（虚拟化文本表格回 1）→ 清空响应。每步独立 50ms 峰值采样、等 2s 后 2s 中位稳态；回答「切换峰值是否叠加」：比较 stages 的 peak / steady 与切换前基线（raw_initial_steady=初始 Raw 稳态）。顶层 steady=切回 Raw 后的稳态"
}

run_gui_history() {
  local name=history_window
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-history-$i"
    copy_demo_project "$proj"
    seed_history "$proj" "$PORT" || return 1
    spawn_app "$proj" || return 1
    wait_window 1 20000 > /dev/null || { stop_app; return 1; }
    restore_frontmost
    settle_baseline || { stop_app; return 1; }
    local base_fp="$BASE_FP" s_jmb="$SETTLE_JUMP_MB" s_jat="$SETTLE_JUMP_AT_MS" s_hit="$SETTLE_HIT"
    local tns; tns="$("$HELPER" now-ns)"
    start_sampler "$TMP/hist-open.json" 5000
    "$HELPER" ax-menu "$APP_PID" "显示历史…" > "$TMP/menu.json" || { stop_sampler; stop_app; return 1; }
    if ! "$HELPER" wait-window "$APP_PID" 6000 --since-ns "$tns" --min-count 2 > "$TMP/histwin.json"; then stop_sampler; stop_app; return 1; fi
    [[ "$(jget "$TMP/histwin.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    local open_rt; open_rt="$(jget "$TMP/histwin.json" 'd["rt_ms"]')"
    stop_sampler
    local peak_open
    peak_open="$(python3 "$STATS" max "$TMP/hist-open.json")" || { stop_app; return 1; }
    sleep "$STEADY_WAIT_S"
    local steady_open
    steady_open="$(measure_window "$TMP/hist-steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }
    "$HELPER" ax-close-window "$APP_PID" "请求历史" > "$TMP/close.json" || { stop_app; return 1; }
    "$HELPER" ax-wait-window-count "$APP_PID" 1 5000 > "$TMP/closed.json" || { stop_app; return 1; }
    local closed; closed="$(jget "$TMP/closed.json" 'd["matched"]')"
    sleep "$RELEASE_WAIT_S"
    local released
    released="$(measure_window "$TMP/hist-released.json" "$RELEASE_MS" "$RELEASE_STEP")" || { stop_app; return 1; }
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      baseline_mb="$base_fp" peak_mb="$peak_open" steady_mb="$steady_open" released_mb="$released" \
      rt_ms="$open_rt" window_closed="$closed" history_entries=200 \
      idle_jump_mb="$s_jmb" idle_jump_at_ms="$s_jat" hitoolbox_suspected="$s_hit"
  done
  write_scenario "$name" ok "200 条合成历史（responsePreview ~1.1 KB/条）：baseline=静置稳态；peak=AXPress 菜单「显示历史…」起 5s 窗口 50ms 轮询取 max（rt=spawn→窗口数=2）；steady=开窗后等 2s 再采 2s 中位；released=AXPress 关窗按钮（AXCloseButton）→ 窗口数回 1 → 等 2s 再采 2s 中位（「关窗残留」占 peak 增量的百分比 = recovered_percent）"
}

run_gui_idle_cpu() {
  local name=idle_cpu_10s
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-idle-$i"
    copy_demo_project "$proj"
    spawn_app "$proj" || return 1
    wait_window 1 20000 > /dev/null || { stop_app; return 1; }
    restore_frontmost
    settle_baseline 12000 || { stop_app; return 1; }
    local base_fp="$BASE_FP" s_jmb="$SETTLE_JUMP_MB" s_jat="$SETTLE_JUMP_AT_MS" s_hit="$SETTLE_HIT"
    "$HELPER" sample "$APP_PID" 10000 250 > "$TMP/idle.json" || { stop_app; return 1; }
    local cpu_d cpu_pk rss peak steady
    cpu_d="$(jget "$TMP/idle.json" 'd["cpu_delta_s"]')"
    cpu_pk="$(jget "$TMP/idle.json" 'd["cpu_peak_pct"]')"
    rss="$(python3 "$STATS" rss "$TMP/idle.json")"
    peak="$(python3 "$STATS" max "$TMP/idle.json")"
    steady="$(python3 "$STATS" median "$TMP/idle.json" 8000 10000)"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      baseline_mb="$base_fp" peak_mb="$peak" steady_mb="$steady" released_mb=null \
      cpu_s="$cpu_d" cpu_peak_pct="$cpu_pk" rss_mb="$rss" \
      idle_jump_mb="$s_jmb" idle_jump_at_ms="$s_jat" hitoolbox_suspected="$s_hit"
  done
  write_scenario "$name" ok "打开演示项目静置 12s（baseline=末 2s 中位）后连续 10s 的进程 CPU 时间增量（proc_pid_rusage user+system），应 ≈0；steady=这 10s 末 2s 的 footprint 中位（看静置是否漂移）、peak=这 10s 内最高 footprint；无释放动作（released n/a）"
}

run_gui_image() {
  local name=image_preview_1200x800
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-image-$i"
    copy_demo_project "$proj"
    rewrite_urls "$proj" "http://127.0.0.1:$PORT/image"
    spawn_app "$proj" || return 1
    wait_window 1 20000 > /dev/null || { stop_app; return 1; }
    restore_frontmost
    settle_baseline || { stop_app; return 1; }
    local base_fp="$BASE_FP" s_jmb="$SETTLE_JUMP_MB" s_jat="$SETTLE_JUMP_AT_MS" s_hit="$SETTLE_HIT"
    start_sampler "$TMP/image-sample.json" 6000
    "$HELPER" ax-menu "$APP_PID" "发送请求" > "$TMP/menu.json" || { stop_sampler; stop_app; return 1; }
    local pressed; pressed="$(jget "$TMP/menu.json" 'd["pressed_ns"]')"
    "$HELPER" ax-wait-text "$APP_PID" "200" 12000 --exact --since-ns "$pressed" > "$TMP/status.json" || { stop_sampler; stop_app; return 1; }
    [[ "$(jget "$TMP/status.json" 'd["matched"]')" == "True" ]] || { stop_sampler; stop_app; return 1; }
    local rt; rt="$(jget "$TMP/status.json" 'd["rt_ms"]')"
    stop_sampler
    local peak
    peak="$(python3 "$STATS" max "$TMP/image-sample.json")" || { stop_app; return 1; }
    sleep "$STEADY_WAIT_S"
    local steady
    steady="$(measure_window "$TMP/steady.json" "$STEADY_MS" "$STEADY_STEP")" || { stop_app; return 1; }
    if ! release_by_switching_request; then stop_app; return 1; fi
    sleep "$RELEASE_WAIT_S"
    local released
    released="$(measure_window "$TMP/released.json" "$RELEASE_MS" "$RELEASE_STEP")" || { stop_app; return 1; }
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      baseline_mb="$base_fp" peak_mb="$peak" steady_mb="$steady" released_mb="$released" \
      rt_ms="$rt" idle_jump_mb="$s_jmb" idle_jump_at_ms="$s_jat" hitoolbox_suspected="$s_hit"
  done
  write_scenario "$name" ok "本地 /image（1200×800 PNG，132 KB）：baseline=静置稳态；peak=AXPress「发送请求」起 6s 窗口 50ms 轮询取 max（轮询 200 为完成信号）；steady=200 后等 2s（让缩略图解码）再采 2s 中位；released=侧栏选中「${OTHER_REQUEST_NAME}」清空响应后等 2s 再采 2s 中位"
}

# ---- r4 追加：settings-helper 开关 / watchdog 进程守护 ----

# 触发应用菜单「设置…」（⌘, 同一个入口：SettingsHelperBridge.show → 按需拉起 --settings-helper 子进程）。
# 输出 "<helper_pid> <proc_rt_ms> <window_rt_ms>"：proc=按下菜单项→helper 进程出现（ppid=主进程、argv 带 --settings-helper），
# window=按下菜单项→helper 的 AX/CG 窗口出现。
open_settings_helper() {
  "$HELPER" ax-menu "$APP_PID" "设置…" > "$TMP/settings-menu.json" || return 1
  [[ "$(jget "$TMP/settings-menu.json" 'd["pressed"]')" == "True" ]] || return 1
  local pressed; pressed="$(jget "$TMP/settings-menu.json" 'd["pressed_ns"]')"
  local hpid=""
  if ! hpid="$(wait_helper_pid 4000)"; then
    # 菜单 AXPress 偶发没生效（SwiftUI 菜单不在前台时的已知竞态）：再按一次菜单，拿新的 pressed 时间戳
    "$HELPER" ax-menu "$APP_PID" "设置…" > "$TMP/settings-menu.json" || return 1
    [[ "$(jget "$TMP/settings-menu.json" 'd["pressed"]')" == "True" ]] || return 1
    pressed="$(jget "$TMP/settings-menu.json" 'd["pressed_ns"]')"
    hpid="$(wait_helper_pid 8000)" || return 1
  fi
  local proc_ns proc_ms
  proc_ns="$("$HELPER" now-ns)"
  proc_ms=$(( (proc_ns - pressed) / 1000000 ))
  "$HELPER" wait-window "$hpid" 10000 --since-ns "$pressed" --min-count 1 > "$TMP/settings-win.json" || return 1
  [[ "$(jget "$TMP/settings-win.json" 'd["matched"]')" == "True" ]] || return 1
  local win_ms; win_ms="$(jget "$TMP/settings-win.json" 'd["rt_ms"]')"
  printf '%s %s %s\n' "$hpid" "$proc_ms" "$win_ms"
}

# 关 helper 窗口（AXCloseButton）→ helper 进程退出（窗口生命周期 = helper 生命周期）；输出关窗→进程消失 ms。
close_settings_helper() { # <helper_pid>
  local hpid="$1"
  local t0; t0="$("$HELPER" now-ns)"
  # 窗口标题跟 L10n：默认「设置」，切过 English 是 "Settings"；两个都试。
  if ! "$HELPER" ax-close-window "$hpid" "设置" > "$TMP/settings-close.json" 2>/dev/null; then
    if ! "$HELPER" ax-close-window "$hpid" "Settings" > "$TMP/settings-close.json" 2>/dev/null; then
      return 1
    fi
  fi
  [[ "$(jget "$TMP/settings-close.json" 'd["closed"]')" == "True" ]] || return 1
  wait_pid_gone "$hpid" 8000 || return 1
  local t1; t1="$("$HELPER" now-ns)"
  echo $(( (t1 - t0) / 1000000 ))
}

run_gui_settings_helper() {
  local name=settings_helper
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-settings-$i"
    copy_demo_project "$proj"
    spawn_app "$proj" || return 1
    wait_window 1 20000 > /dev/null || { stop_app; return 1; }
    restore_frontmost
    settle_baseline || { stop_app; return 1; }
    local base_fp="$BASE_FP" s_jmb="$SETTLE_JUMP_MB" s_jat="$SETTLE_JUMP_AT_MS" s_hit="$SETTLE_HIT"

    # --- cycle 1：打开设置（拉起 helper）→ 主进程 peak / steady + helper 自身 footprint → 关窗 → helper 退出 → 主进程 released
    start_sampler "$TMP/sh-open-sample.json" 3000
    local info hpid proc_ms win_ms
    info="$(open_settings_helper)" || { echo "  ! settings_helper run $i: cycle1 打开设置失败（helper 进程/窗口未出现）" >&2; stop_sampler; stop_app; return 1; }
    hpid="$(echo "$info" | awk '{print $1}')"
    proc_ms="$(echo "$info" | awk '{print $2}')"
    win_ms="$(echo "$info" | awk '{print $3}')"
    stop_sampler
    local main_peak
    main_peak="$(python3 "$STATS" max "$TMP/sh-open-sample.json")" || { echo "  ! settings_helper run $i: cycle1 主进程采样为空（app 提前退出？）" >&2; stop_app; return 1; }

    "$HELPER" sample "$hpid" 2000 200 > "$TMP/sh-helper-sample.json" || { echo "  ! settings_helper run $i: helper(pid=$hpid) 采样失败" >&2; stop_app; return 1; }
    local h_steady h_peak h_rss h_cpu h_cpuk
    h_steady="$(python3 "$STATS" median "$TMP/sh-helper-sample.json")"
    h_peak="$(python3 "$STATS" max "$TMP/sh-helper-sample.json")"
    h_rss="$(python3 "$STATS" rss "$TMP/sh-helper-sample.json")"
    h_cpu="$(jget "$TMP/sh-helper-sample.json" 'd["cpu_delta_s"]')"
    h_cpuk="$(jget "$TMP/sh-helper-sample.json" 'd["cpu_peak_pct"]')"

    sleep "$STEADY_WAIT_S"
    local main_steady
    main_steady="$(measure_window "$TMP/sh-steady.json" "$STEADY_MS" "$STEADY_STEP")" || { echo "  ! settings_helper run $i: cycle1 主进程 steady 采样为空" >&2; stop_app; return 1; }
    local main_rss; main_rss="$(python3 "$STATS" rss "$TMP/sh-steady.json")"

    local close_ms
    close_ms="$(close_settings_helper "$hpid")" || { echo "  ! settings_helper run $i: cycle1 关 helper 窗口/等 helper 退出失败（pid=$hpid）" >&2; stop_app; return 1; }
    sleep "$RELEASE_WAIT_S"
    local released1
    released1="$(measure_window "$TMP/sh-released.json" "$RELEASE_MS" "$RELEASE_STEP")" || { echo "  ! settings_helper run $i: cycle1 主进程 released 采样为空" >&2; stop_app; return 1; }

    # --- cycle 2、3：再开/关各一轮（每次新 helper 进程），记录关窗后主进程 footprint 看是否累计上涨
    local cyc2="" cyc3="" h2="" h3="" c2="" c3="" cpid="" cclose="" rm="" uniq="$hpid" distinct=1
    for cyc in 2 3; do
      info="$(open_settings_helper)" || { echo "  ! settings_helper run $i: cycle$cyc 打开设置失败" >&2; stop_app; return 1; }
      cpid="$(echo "$info" | awk '{print $1}')"
      case " $uniq " in *" $cpid "*) ;; *) uniq="$uniq $cpid"; distinct=$((distinct + 1)) ;; esac
      "$HELPER" sample "$cpid" 2000 200 > "$TMP/sh-helper-$cyc.json" || { echo "  ! settings_helper run $i: cycle$cyc helper(pid=$cpid) 采样失败" >&2; stop_app; return 1; }
      cclose="$(close_settings_helper "$cpid")" || { echo "  ! settings_helper run $i: cycle$cyc 关 helper 窗口/等 helper 退出失败（pid=$cpid）" >&2; stop_app; return 1; }
      sleep "$RELEASE_WAIT_S"
      rm="$(measure_window "$TMP/sh-released-$cyc.json" "$RELEASE_MS" "$RELEASE_STEP")" || { echo "  ! settings_helper run $i: cycle$cyc 主进程 released 采样为空" >&2; stop_app; return 1; }
      if [[ "$cyc" == 2 ]]; then
        cyc2="$rm"; c2="$cclose"; h2="$(python3 "$STATS" median "$TMP/sh-helper-$cyc.json")"
      else
        cyc3="$rm"; c3="$cclose"; h3="$(python3 "$STATS" median "$TMP/sh-helper-$cyc.json")"
      fi
    done
    local leftover=0
    if helper_child_pid > /dev/null 2>&1; then leftover=1; fi
    local cycles_growth_mb; cycles_growth_mb="$(sub "$cyc3" "$cyc2")"
    local helper_windows; helper_windows="$(jget "$TMP/settings-win.json" 'd["ax_windows"]')"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      baseline_mb="$base_fp" peak_mb="$main_peak" steady_mb="$main_steady" released_mb="$released1" \
      rt_ms="$win_ms" helper_proc_rt_ms="$proc_ms" rss_mb="$main_rss" \
      helper_footprint_mb="$h_steady" helper_peak_footprint_mb="$h_peak" helper_rss_mb="$h_rss" \
      helper_cpu_s="$h_cpu" helper_cpu_peak_pct="$h_cpuk" helper_window_count="$helper_windows" \
      helper_exit_ms="$close_ms" \
      cycle2_released_mb="$cyc2" cycle3_released_mb="$cyc3" \
      helper2_footprint_mb="$h2" helper3_footprint_mb="$h3" helper2_exit_ms="$c2" helper3_exit_ms="$c3" \
      helpers_distinct_pids="$distinct" helpers_leftover_processes="$leftover" cycles_growth_mb="$cycles_growth_mb" \
      idle_jump_mb="$s_jmb" idle_jump_at_ms="$s_jat" hitoolbox_suspected="$s_hit"
  done
  write_scenario "$name" ok "设置窗（--settings-helper 独立进程，docs/SETTINGS-HELPER.md）：baseline=打开项目后静置 10s 末 2s 中位；peak=AXPress 菜单「设置…」起 3s 窗口 50ms 轮询主进程 max（rt_ms=按下→helper 窗口出现，helper_proc_rt_ms=按下→helper 进程出现）；steady=helper 窗口就绪后再等 2s（中间先采 helper 自身 2s footprint/RSS/CPU）再采主进程 2s 中位；released=AXPress helper 窗口 AXCloseButton → helper 进程退出（helper_exit_ms）后等 2s 再采主进程 2s 中位。cycle2/3=再开/关各一轮后的主进程 footprint（helpers_distinct_pids=3 表示每次新 helper 进程、helpers_leftover_processes=0=关窗后无残留 helper）"
}

run_gui_watchdog() {
  local name=watchdog
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-watchdog-$i"
    copy_demo_project "$proj"
    spawn_app "$proj" || return 1
    local rt; rt="$(wait_window 1 20000)" || { stop_app; return 1; }
    restore_frontmost
    settle_baseline || { stop_app; return 1; }
    local base_fp="$BASE_FP" s_jmb="$SETTLE_JUMP_MB" s_jat="$SETTLE_JUMP_AT_MS" s_hit="$SETTLE_HIT"
    local helper_cnt_before=0
    if helper_child_pid > /dev/null 2>&1; then helper_cnt_before=1; fi

    # 守护 agent（launchd 管理的 io.github.gabinlin1990.trequest.watchdog：同二进制 + TREQUEST_WATCHDOG_AGENT=1）
    local agent_pid=""; agent_pid="$(wait_watchdog_pid 8000 || true)"
    local agent_present=0 agent_label=0 agent_count=0
    local a_fp="" a_peak="" a_rss="" a_cpu="" a_cpuk=""
    agent_label="$(watchdog_label_registered)"
    agent_count="$(watchdog_agent_count)"
    if [[ -n "$agent_pid" ]]; then
      agent_present=1
      "$HELPER" sample "$agent_pid" 10000 500 > "$TMP/wd-agent-sample.json" || { stop_app; return 1; }
      a_fp="$(python3 "$STATS" median "$TMP/wd-agent-sample.json")"
      a_peak="$(python3 "$STATS" max "$TMP/wd-agent-sample.json")"
      a_rss="$(python3 "$STATS" rss "$TMP/wd-agent-sample.json")"
      a_cpu="$(jget "$TMP/wd-agent-sample.json" 'd["cpu_delta_s"]')"
      a_cpuk="$(jget "$TMP/wd-agent-sample.json" 'd["cpu_peak_pct"]')"
    fi
    local marker_while_running; marker_while_running="$(watchdog_marker_present)"

    # 正常退出（quit = ⌘Q 路径）：守护应删标记 + 注销 agent，且 6s 内不拉起新主进程
    local t_quit0; t_quit0="$("$HELPER" now-ns)"
    if ! "$HELPER" quit "$APP_PID" 8000 > "$TMP/wd-quit.json" 2>/dev/null; then stop_app; return 1; fi
    local agent_gone_ms=0
    if [[ -n "$agent_pid" ]]; then
      wait_pid_gone "$agent_pid" 8000 || true
    fi
    local t_gone; t_gone="$("$HELPER" now-ns)"
    agent_gone_ms=$(( (t_gone - t_quit0) / 1000000 ))
    sleep 6
    local relaunched=0
    if [[ -n "$(app_main_pids)" ]]; then relaunched=1; fi
    local marker_after_quit label_after_quit agent_count_after_quit
    marker_after_quit="$(watchdog_marker_present)"
    label_after_quit="$(watchdog_label_registered)"
    agent_count_after_quit="$(watchdog_agent_count)"

    # 重启 app：重新登记 + 守护 agent 重新拉起（新 pid）
    spawn_app "$proj" || return 1
    local spawn2_ns="$SPAWN_NS"
    start_sampler "$TMP/wd-restart.json" 12000
    local rt2; rt2="$(wait_window 1 20000)" || { stop_sampler; stop_app; return 1; }
    restore_frontmost
    local agent2_pid=""; agent2_pid="$(wait_watchdog_pid 8000 || true)"
    local agent_recreate_ms=""
    if [[ -n "$agent2_pid" ]]; then
      local t_now; t_now="$("$HELPER" now-ns)"
      agent_recreate_ms=$(( (t_now - spawn2_ns) / 1000000 ))
    fi
    stop_sampler
    local restart_peak restart_steady
    restart_peak="$(python3 "$STATS" max "$TMP/wd-restart.json")" || { stop_app; return 1; }
    restart_steady="$(python3 "$STATS" median "$TMP/wd-restart.json" 10000 12000)"
    local agent2_present=0 agent_pid_changed=0 a2_fp="" a2_rss=""
    if [[ -n "$agent2_pid" ]]; then
      agent2_present=1
      if [[ "$agent2_pid" != "$agent_pid" ]]; then agent_pid_changed=1; fi
      "$HELPER" sample "$agent2_pid" 2000 200 > "$TMP/wd-agent2.json" || true
      a2_fp="$(python3 "$STATS" median "$TMP/wd-agent2.json" 2>/dev/null || true)"
      a2_rss="$(python3 "$STATS" rss "$TMP/wd-agent2.json" 2>/dev/null || true)"
    fi
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      baseline_mb="$base_fp" peak_mb="$restart_peak" steady_mb="$restart_steady" released_mb=null \
      rt_ms="$rt" restart_rt_ms="$rt2" rss_mb="$a_rss" \
      watchdog_agent_present="$agent_present" watchdog_label_registered="$agent_label" \
      watchdog_agent_processes="$agent_count" watchdog_footprint_mb="$a_fp" watchdog_peak_footprint_mb="$a_peak" \
      watchdog_rss_mb="$a_rss" watchdog_cpu_s="$a_cpu" watchdog_cpu_peak_pct="$a_cpuk" \
      watchdog_marker_while_running="$marker_while_running" settings_helper_count_before="$helper_cnt_before" \
      watchdog_agent_gone_ms="$agent_gone_ms" watchdog_relaunched_after_quit="$relaunched" \
      watchdog_marker_after_quit="$marker_after_quit" watchdog_label_after_quit="$label_after_quit" \
      watchdog_agent_processes_after_quit="$agent_count_after_quit" \
      watchdog_agent_recreate_ms="${agent_recreate_ms:-0}" watchdog_agent_after_restart_present="$agent2_present" \
      watchdog_agent_pid_changed="$agent_pid_changed" watchdog_after_restart_footprint_mb="$a2_fp" \
      watchdog_after_restart_rss_mb="$a2_rss" \
      idle_jump_mb="$s_jmb" idle_jump_at_ms="$s_jat" hitoolbox_suspected="$s_hit"
  done
  write_scenario "$name" ok "进程守护（direct 默认开，docs/WATCHDOG.md）：baseline=打开项目静置 10s 末 2s 主进程中位（守护 agent 同时在跑，watchdog_agent_present=1）；watchdog_footprint_mb=launchd 管理的 agent 进程 10s 采样中位（watchdog_peak_footprint_mb 峰值、watchdog_rss_mb、watchdog_cpu_s=这 10s CPU 秒）；然后正常退出（quit=⌘Q 路径）等 6s 确认 watchdog_relaunched_after_quit=0、marker 清掉、label 注销（watchdog_agent_gone_ms=退出→agent 进程消失）；重启 app 后 peak=重启起 12s 50ms 轮询主进程 max、steady=10–12s 中位（对比 baseline 看重启后是否更高）、watchdog_agent_recreate_ms=spawn→agent 重新出现、watchdog_agent_pid_changed=1。released n/a（app 已退出）。watchdog_footprint/rss/cpu 是 agent 自己的开销（不计入主进程）"
}

# ---- GUI 阶段调度 ----

if [[ "$HEADLESS" -eq 1 ]]; then
  skip_gui "headless 模式（--headless）：未启动 GUI"
elif [[ "$LOCKED_AT_START" -eq 1 || "$(screen_locked)" -eq 1 ]]; then
  skip_gui "待解锁：屏幕锁定（CGSSessionScreenIsLocked）——解锁后重跑本脚本（不带 --headless）"
elif [[ "$AX_TRUSTED" != "true" ]]; then
  skip_gui "辅助功能未授权（AXIsProcessTrusted=false）——无法 AXPress，跳过 GUI"
elif [[ ! -d "$DEMO_PROJECT" ]]; then
  skip_gui "找不到演示项目 ${DEMO_PROJECT}（可用 --project 指定）"
else
  echo "==> GUI 场景（每项 $RUNS 轮，每轮新进程 + 演示项目副本）"
  GUI_RAN=1
  "$HELPER" frontmost > "$TMP/frontmost.json"
  PREV_FRONTMOST_PID="$(jget "$TMP/frontmost.json" 'd["pid"]')"
  snapshot_recent_projects
  start_server || { skip_gui "本地测试服务启动失败"; GUI_RAN=0; }

  if [[ "$GUI_RAN" -eq 1 ]]; then
    if wanted cold_idle && ! run_gui_cold_idle; then write_scenario cold_idle failed "cold_idle 场景执行失败"; fi
    if wanted open_demo_project && ! run_gui_open_demo; then write_scenario open_demo_project failed "open_demo_project 场景执行失败"; fi
    if wanted send_local_request && ! run_gui_send_request; then write_scenario send_local_request failed "send_local_request 场景执行失败"; fi
    if wanted json_200kb_pretty && ! run_gui_pretty; then write_scenario json_200kb_pretty failed "json_200kb_pretty 场景执行失败"; fi
    if wanted mode_switch_cycle && ! run_gui_mode_cycle; then write_scenario mode_switch_cycle failed "mode_switch_cycle 场景执行失败"; fi
    if wanted history_window && ! run_gui_history; then write_scenario history_window failed "history_window 场景执行失败"; fi
    if wanted idle_cpu_10s && ! run_gui_idle_cpu; then write_scenario idle_cpu_10s failed "idle_cpu_10s 场景执行失败"; fi
    if wanted image_preview_1200x800 && ! run_gui_image; then write_scenario image_preview_1200x800 failed "image_preview_1200x800 场景执行失败"; fi
    if wanted settings_helper && ! run_gui_settings_helper; then write_scenario settings_helper failed "settings_helper 场景执行失败"; fi
    if wanted watchdog && ! run_gui_watchdog; then write_scenario watchdog failed "watchdog 场景执行失败"; fi
    restore_frontmost
    restore_recent_projects
  fi
fi

LOCKED_AT_GUI="$(screen_locked)"

# 四段口径的说明（写进 JSON 的 measurement 段，数值与上面常量一致）
cat > "$TMP/measurement.json" <<EOF
{
  "unit": "MB = 1024×1024 字节",
  "metric": "phys_footprint（proc_pid_rusage RUSAGE_INFO_V4 ri_phys_footprint，和「活动监视器内存」同口径）；RSS 只作参考",
  "baseline": "动作前稳态：静置 ${SETTLE_MS} ms（每 ${SETTLE_STEP} ms 采样）末 ${BASELINE_WINDOW_MS} ms 的中位 footprint",
  "peak": "动作窗口内的峰值：触发动作前起一个每 ${PEAK_STEP} ms 的轮询采样，取窗口内最大 footprint",
  "steady": "动作完成后稳态：完成后再等 ${STEADY_WAIT_S} s，采 ${STEADY_MS} ms（每 ${STEADY_STEP} ms）取中位",
  "released": "释放动作后：释放动作完成后再等 ${RELEASE_WAIT_S} s，采 ${RELEASE_MS} ms 取中位",
  "derived": {
    "peak_delta_mb": "peak − baseline",
    "steady_delta_mb": "steady − baseline",
    "residual_delta_mb": "released − baseline",
    "recovered_percent": "(peak − released) / (peak − baseline) × 100；peak − baseline ≤ 0.05 MB 时记 null"
  },
  "residual_scope": "released 里包含 allocator 保留不还给 OS 的内存（Malloc Large (empty)）与 SwiftUI/AppKit 一次性视图缓存；leaks 0 只说明没有泄漏，不等于已归还系统",
  "hitoolbox_suspected": "静置/启动轨迹里相邻采样单步上涨 ≥ ${HITOOLBOX_JUMP_MB} MB 记为疑似 HIToolbox 输入法菜单事件（实测 ~+35 MB 台阶，见 docs/bench/REPORT-20261231-r2.md §4.1）；它抬高绝对值，跨轮比较用同一场景的 delta",
  "release_actions": {
    "response_scenarios": "send_local_request / json_200kb_pretty / mode_switch_cycle / image_preview_1200x800：侧栏选中另一条请求「${OTHER_REQUEST_NAME}」（AXRow AXSelected=true）→ 响应区回到「还没有响应」（response = nil）",
    "history_window": "AXPress 关窗按钮（AXCloseButton）→ 窗口数回到 1",
    "settings_helper": "AXPress helper 窗口关窗按钮（AXCloseButton）→ --settings-helper 进程退出（等 2s 再采主进程 released）；再开/关 2 轮记 cycle2/cycle3_released_mb",
    "watchdog": "无 released（released = null）：正常退出 app（bench_helper quit = NSRunningApplication.terminate / ⌘Q 路径）→ 守护 agent 注销、等 6s 确认不拉起 → 重启 app 记 peak / steady 与 agent 重建",
    "none": "cold_idle / open_demo_project / idle_cpu_10s / watchdog 没有释放动作（released = null）"
  },
  "app_termination": "所有 GUI 场景收尾用 bench_helper quit（NSRunningApplication.terminate，等价 ⌘Q）：direct 变体的进程守护只在正常退出时删 running 标记 + 注销 LaunchAgent，SIGTERM/SIGKILL 会被守卫在 3 秒后重新拉起",
  "r4_extensions": "schemaVersion 2 内追加：新场景 settings_helper / watchdog；settings_helper 扩展字段 helper_footprint_mb / helper_peak_footprint_mb / helper_rss_mb / helper_cpu_s / helper_proc_rt_ms / helper_exit_ms / cycle2_released_mb / cycle3_released_mb / helpers_distinct_pids / helpers_leftover_processes；watchdog 扩展字段 watchdog_agent_present / watchdog_label_registered / watchdog_agent_processes / watchdog_footprint_mb / watchdog_peak_footprint_mb / watchdog_rss_mb / watchdog_cpu_s / watchdog_agent_gone_ms / watchdog_relaunched_after_quit / watchdog_marker_after_quit / watchdog_label_after_quit / watchdog_agent_recreate_ms / watchdog_agent_pid_changed / watchdog_after_restart_footprint_mb（agent 自身内存不计入主进程）",
  "stages": "json_200kb_pretty / mode_switch_cycle 是多步子场景：stages.<name>.{peak_mb, steady_mb, peak_delta_mb, steady_delta_mb} 相对同一场景的 baseline；顶层 peak = 各阶段最高、steady = 最后一个稳态",
  "recent_projects": "bench 用临时项目副本，结束把 tRequest 的 recentProjects 偏好恢复到开跑前的值（recentProjectsRestored）"
}
EOF

# --- 汇总 + 写 JSON + 打印表格 ---

python3 - "$RESULTS" "$OUT" "$TMP/env.json" \
  "$FULL_SHA" "$SHORT_SHA" "$BRANCH" "$DIRTY" "$DATE" "$RUNS" "$HEADLESS" \
  "$LOCKED_AT_START" "$LOCKED_AT_GUI" "${BUILD_SECONDS:-}" "$APP_BIN" "$DEMO_PROJECT" \
  "$AX_TRUSTED" "$TMP/measurement.json" "$RECENT_RESTORED" "$ONLY" <<'PY'
import datetime, hashlib, json, os, sys

(
    results_dir, out_path, env_path, full_sha, short_sha, branch, dirty, date, runs_arg,
    headless, locked_start, locked_gui, build_seconds, app_bin, demo_project, ax_trusted,
    measurement_path, recent_restored, only_arg,
) = sys.argv[1:20]
only_names = {x.strip() for x in only_arg.split(",") if x.strip()}

env = json.load(open(env_path))
measurement = json.load(open(measurement_path))
app_bytes = open(app_bin, "rb").read()
app_sha = hashlib.sha256(app_bytes).hexdigest()

ORDER = [
    ("cold_idle", "冷启空载"),
    ("open_demo_project", "打开演示项目"),
    ("send_local_request", "发送本地请求"),
    ("json_200kb_pretty", "200KB JSON Pretty"),
    ("mode_switch_cycle", "模式切换循环"),
    ("history_window", "历史窗开关"),
    ("idle_cpu_10s", "闲时 CPU 10s"),
    ("image_preview_1200x800", "图片预览 1200×800"),
    ("settings_helper", "设置 helper 开关"),
    ("watchdog", "进程守护 watchdog"),
    ("test_suite", "scripts/test.sh"),
    ("self_test", "--self-test"),
    ("core_json_200kb", "Core JSON 微基准"),
]

FOUR_STAGE = ("baseline_mb", "peak_mb", "steady_mb", "released_mb")
DERIVED = ("peak_delta_mb", "steady_delta_mb", "residual_delta_mb", "recovered_percent")
STANDARD = ("rt_ms", "cpu_s", "cpu_peak_pct", "rss_mb")
TS_KEYS = STANDARD + ("duration_s",)   # headless 场景的常用标量

def median2(vals):
    vals = sorted(vals)
    n = len(vals)
    if n == 0:
        return None
    m = vals[n // 2] if n % 2 else (vals[n // 2 - 1] + vals[n // 2]) / 2.0
    return round(m, 2) if not float(m).is_integer() else int(m)

def is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)

def derive(d, baseline=None):
    b = d.get("baseline_mb") if baseline is None else baseline
    p = d.get("peak_mb")
    s = d.get("steady_mb")
    r = d.get("released_mb")
    if b is not None and p is not None:
        d["peak_delta_mb"] = round(p - b, 2)
    if b is not None and s is not None:
        d["steady_delta_mb"] = round(s - b, 2)
    if b is not None and r is not None:
        d["residual_delta_mb"] = round(r - b, 2)
    if None not in (b, p, r) and (p - b) > 0.05:
        d["recovered_percent"] = round((p - r) / (p - b) * 100.0, 1)

def flatten_stage_keys(run):
    """把 mkrun 写出的 stage.<name>.<field> 平铺键收成 run["stages"]。"""
    stages = {}
    for k in [k for k in run if k.startswith("stage.")]:
        _, stage_name, field = k.split(".", 2)
        stages.setdefault(stage_name, {})[field] = run.pop(k)
    if stages:
        run["stages"] = stages

filtered_order = [(n, l) for (n, l) in ORDER if not only_names or n in only_names]

scenarios = {}
for name, _label in filtered_order:
    path = os.path.join(results_dir, name + ".json")
    if not os.path.exists(path):
        continue
    data = json.load(open(path))
    runs = data.get("runs", [])
    for r in runs:
        flatten_stage_keys(r)
        derive(r)
        base = r.get("baseline_mb")
        for st in r.get("stages", {}).values():
            derive(st, baseline=base)
    entry = {
        "status": data.get("status", "ok"),
        "note": data.get("note", ""),
        "runs": len(runs),
    }
    numeric_keys = set()
    for r in runs:
        for k, v in r.items():
            if is_num(v):
                numeric_keys.add(k)
    for k in sorted(numeric_keys):
        entry[k] = median2([r[k] for r in runs if is_num(r.get(k))])
    # 疑似 HIToolbox 事件：按轮计数，不进中位数（避免 0/1 中位误读成「有一半概率」）
    entry.pop("hitoolbox_suspected", None)
    if any("hitoolbox_suspected" in r for r in runs):
        entry["hitoolbox_suspected_runs"] = sum(1 for r in runs if r.get("hitoolbox_suspected"))
    # 多步场景：stages 里每个数值字段取各轮中位
    stage_names = []
    for r in runs:
        for sn in r.get("stages", {}):
            if sn not in stage_names:
                stage_names.append(sn)
    if stage_names:
        stages_out = {}
        for sn in stage_names:
            subs = [r["stages"][sn] for r in runs if sn in r.get("stages", {})]
            fields = sorted({k for s in subs for k, v in s.items() if is_num(v)})
            stages_out[sn] = {k: median2([s[k] for s in subs if is_num(s.get(k))]) for k in fields}
        entry["stages"] = stages_out
    for k in FOUR_STAGE + DERIVED:
        entry.setdefault(k, None)
    for k in STANDARD:
        entry.setdefault(k, None)
    entry["samples"] = runs
    scenarios[name] = entry

doc = {
    "schemaVersion": 2,
    "schema": "bench-v2: baseline / peak / steady / released",
    "commit": full_sha,
    "shortCommit": short_sha,
    "branch": branch,
    "dirty": bool(int(dirty)),
    "date": date,
    "generatedAt": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "mode": "headless" if int(headless) else "full",
    "screenLockedAtStart": bool(int(locked_start)),
    "screenLockedAtGui": bool(int(locked_gui)),
    "runsPerScenario": int(runs_arg),
    "axTrusted": ax_trusted == "true",
    "buildSeconds": int(build_seconds) if build_seconds else None,
    "recentProjectsRestored": bool(int(recent_restored)),
    "measurement": measurement,
    "app": {"path": app_bin, "binarySha256": app_sha, "binaryBytes": len(app_bytes)},
    "demoProject": demo_project,
    "host": env,
    "scenarios": scenarios,
}
with open(out_path, "w") as f:
    json.dump(doc, f, ensure_ascii=False, indent=2)

# 打印表格
def fmt(v, digits=2):
    if v is None:
        return "-"
    if isinstance(v, float):
        return f"{v:.{digits}f}"
    return str(v)

print()
print("==> 结果：" + out_path)
print(f"    commit {short_sha} · {env.get('chip', '')} · macOS {env.get('osVersion', '')} · 屏幕 {env.get('screens', '')} · 锁定={bool(int(locked_start))} · recentProjectsRestored={bool(int(recent_restored))}")
print()
head = (f"{'场景':<20} {'base':>7} {'peak':>7} {'steady':>7} {'rel':>7} "
        f"{'Δpeak':>7} {'Δsteady':>7} {'Δresid':>7} {'回收%':>7} {'RT ms':>6}  状态")
print(head)
print("-" * 104)
for name, label in filtered_order:
    e = scenarios.get(name)
    if not e:
        print(f"{label:<20} 未运行")
        continue
    print(
        f"{label:<20} {fmt(e.get('baseline_mb')):>7} {fmt(e.get('peak_mb')):>7} "
        f"{fmt(e.get('steady_mb')):>7} {fmt(e.get('released_mb')):>7} "
        f"{fmt(e.get('peak_delta_mb')):>7} {fmt(e.get('steady_delta_mb')):>7} "
        f"{fmt(e.get('residual_delta_mb')):>7} {fmt(e.get('recovered_percent'), 1):>7} "
        f"{fmt(e.get('rt_ms'), 0):>6}  {e.get('status', '')}"
    )

print()
print("分阶段（stages，中位；delta 相对该场景 baseline）：")
any_stage = False
for name, label in filtered_order:
    e = scenarios.get(name)
    if not e or not e.get("stages"):
        continue
    any_stage = True
    for sn, sv in e["stages"].items():
        parts = [f"{k}={fmt(v, 3) if isinstance(v, float) else v}" for k, v in sv.items()]
        print(f"  - {label} · {sn}: " + ", ".join(parts))
if not any_stage:
    print("  （无）")

print()
print("备注 / 附加指标：")
SKIP = set(FOUR_STAGE) | set(DERIVED) | set(STANDARD) | {"status", "note", "runs", "samples", "stages"}
for name, label in filtered_order:
    e = scenarios.get(name)
    if not e:
        continue
    extras = []
    for k in sorted(e):
        if k in SKIP:
            continue
        v = e[k]
        if is_num(v):
            extras.append(f"{k}={fmt(v, 3) if isinstance(v, float) else v}")
    line = f"- {label} [{e.get('status')}]"
    if extras:
        line += " " + ", ".join(extras[:24])
    print(line)
    if e.get("note"):
        print(f"    {e['note']}")
print()
PY

echo "==> 清理：临时目录 / 测试服务 / 测试启动的 App 实例"

if [[ "$STRICT" -eq 1 ]]; then
  echo "==> 严格检查（--strict）：场景失败或 headless 三场景未全 ok → 退出码 1"
  if ! python3 - "$OUT" "$HEADLESS" "$ONLY" <<'PY'
import json, sys
out_path, headless, only_arg = sys.argv[1:4]
try:
    doc = json.load(open(out_path))
except Exception as e:
    print(f"失败：读不到结果 JSON {out_path}: {e}")
    sys.exit(1)
sc = doc.get("scenarios", {})
bad = {}
for k, v in sc.items():
    if v.get("status") == "failed":
        bad[k] = "failed"
if int(headless):
    wanted = ["test_suite", "self_test", "core_json_200kb"]
    only = {x.strip() for x in only_arg.split(",") if x.strip()}
    if only:
        wanted = [w for w in wanted if w in only]
    for w in wanted:
        e = sc.get(w)
        if not e:
            bad[w] = "缺失"
        elif e.get("status") != "ok" and w not in bad:
            bad[w] = e.get("status")
if bad:
    print("严格检查未通过：" + "；".join(f"{k}（{bad[k]}）" for k in sorted(bad)))
    sys.exit(1)
ran = [k for k, v in sc.items() if v.get("status") == "ok"]
skipped = [k for k, v in sc.items() if v.get("status") == "skipped"]
print(f"严格检查通过：ok={len(ran)}（{', '.join(ran)}），skipped={len(skipped)}")
PY
  then
    exit 1
  fi
fi
