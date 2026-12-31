#!/usr/bin/env bash
# tRequest 性能基准：内存（phys_footprint）/ CPU / RT。
#
# 用法：scripts/bench.sh [--skip-build] [--headless] [--runs N] [--project PATH] [--out PATH]
#
# 做的事：
#   1. 构建 build/tRequest.app（scripts/build-app.sh，可用 --skip-build 跳过）
#   2. 无窗口部分（锁屏也能跑，--headless 也跑）：
#      - scripts/test.sh：总耗时 + 测试数 / 失败数
#      - --self-test：墙钟 RT、进程 footprint/RSS 峰值、12/12 结果、退出码
#      - Core JSON 微基准：200 KB JSON 的 prettyJSON / tokenize / tokenizeRanges / validateJSON 耗时
#   3. GUI 部分（不带 --headless 且屏幕未锁定时；锁屏时全部标 skipped「待解锁」）：
#      冷启空载 / 打开演示项目 / 发送本地请求 RT / 200 KB JSON Pretty / 历史窗开关回落 /
#      闲时 CPU 10s / 图片预览（1200×800 PNG）
#   4. 写 docs/bench/<短sha>-<YYYYMMDD>.json 并打印表格
#
# 说明：
#   - footprint = phys_footprint（proc_pid_rusage，和「活动监视器内存」同口径），RSS 只作参考。
#   - 每个 GUI 场景每轮换一个全新进程 + 演示项目临时副本（不改 ~/Projects/mac/tRequest-demo）。
#   - GUI 触发用辅助功能（AXPress 菜单/按钮，不移动鼠标、不抢前台操作；启动 App 后立刻把前台还给原 App）。
#   - 本机实测：长一点的 usleep 会被系统合并到 ~200ms，所以轮询都在 helper 里 500µs 自旋（见 bench_helper.swift）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_BIN="build/tRequest.app/Contents/MacOS/tRequest"
DEMO_PROJECT="${TREQUEST_DEMO_PROJECT:-$HOME/Projects/mac/tRequest-demo}"
RUNS=3
HEADLESS=0
SKIP_BUILD=0
OUT=""

usage() {
  cat <<'EOF'
用法：scripts/bench.sh [选项]
  --skip-build     跳过 scripts/build-app.sh（复用已有 build/tRequest.app 与 .build/release）
  --headless       只跑无窗口场景（test.sh / --self-test / Core 微基准），不启动 GUI
  --runs N         GUI 场景每个跑几次（默认 3，取中位数）
  --project PATH   演示项目目录（默认 ~/Projects/mac/tRequest-demo）
  --out PATH       输出 JSON（默认 docs/bench/<短sha>-<YYYYMMDD>.json）
  -h, --help       显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1; shift ;;
    --headless) HEADLESS=1; shift ;;
    --runs) RUNS="${2:?--runs 需要数字}"; shift 2 ;;
    --project) DEMO_PROJECT="${2:?--project 需要目录}"; shift 2 ;;
    --out) OUT="${2:?--out 需要路径}"; shift 2 ;;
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
APP_PIDS=()
APP_PID=""
SERVER_PID=""
PREV_FRONTMOST_PID=""
GUI_RAN=0

cleanup() {
  local pid
  for pid in "${APP_PIDS[@]:-}"; do
    if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; fi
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

mb() { # 字节 → MB（2 位小数）
  python3 -c "print(round(float('$1') / 1048576.0, 2))"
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
blocks = re.findall(r"Test Suite 'All tests' passed[^\n]*\n\s*Executed (\d+) tests?, with (\d+) failures?", log)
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
  mkrun "$RESULTS/$name.runs/run01.json" \
    duration_s="$(python3 -c "print(round($dur_ms / 1000.0, 1))")" \
    exit_code="$rc" tests="$total" failures="$failures" suites="$blocks"
  write_scenario "$name" "$status" "scripts/test.sh：swift build（debug）+ swift test 墙钟；tests=各 .xctest 汇总（Core+App）"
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
  write_scenario "$name" ok "无窗口 --self-test（全新工作目录）：rt=进程墙钟；peak_footprint=5ms 轮询 proc_pid_rusage 峰值；passed/total 来自末行 self-test: N/N passed"
}

run_core_micro() {
  local name=core_json_200kb
  mkdir -p "$RESULTS/$name.runs"
  echo "==> [headless] Core JSON 微基准（200 KB prettyJSON / tokenize ...）"
  if [[ ! -f ".build/release/libTRequestCore.a" || ! -d ".build/release/TRequestCore.swiftmodule" ]]; then
    echo "缺少 .build/release 的 TRequestCore 构建产物（先跑一次 scripts/build-app.sh）" >&2
    write_scenario "$name" skipped "缺少 .build/release/libTRequestCore.a"
    return 0
  fi
  if ! swiftc -O -swift-version 5 -I .build/release -L .build/release -lTRequestCore \
    scripts/bench_micro.swift -o "$TMP/bench-micro" > "$TMP/micro-build.log" 2>&1; then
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
  write_scenario "$name" ok "bench_micro.swift 链接 .build/release/libTRequestCore.a；每个 run 内 15 次取中位，线性扫描确定性输入；json_bytes≈200 KB"
}

run_test_suite
run_self_test
run_core_micro

# --- GUI 场景 ---

GUI_NAMES=(cold_idle open_demo_project send_local_request json_200kb_pretty history_window idle_cpu_10s image_preview_1200x800)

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
  kill -TERM "$pid" 2>/dev/null || true
  local k
  for k in $(seq 1 60); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
  done
  kill -KILL "$pid" 2>/dev/null || true
  sleep 0.1
}

wait_window() { # <min-count> [timeout_ms] → 输出 rt_ms
  local min_count="$1" timeout="${2:-20000}"
  "$HELPER" wait-window "$APP_PID" "$timeout" --since-ns "$SPAWN_NS" --min-count "$min_count" > "$TMP/waitwin.json" || return 1
  [[ "$(jget "$TMP/waitwin.json" 'd["matched"]')" == "True" ]] || return 1
  jget "$TMP/waitwin.json" 'd["rt_ms"]'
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

# ---- GUI 场景实现 ----

run_gui_cold_idle() {
  local name=cold_idle
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    spawn_app || return 1
    local rt
    rt="$(wait_window 1 20000)" || { stop_app; return 1; }
    restore_frontmost
    "$HELPER" sample "$APP_PID" 2000 100 > "$TMP/s2.json" || { stop_app; return 1; }
    local fp2 peak2
    fp2="$(jget "$TMP/s2.json" 'd["samples"][-1]["footprint_mb"]')"
    peak2="$(jget "$TMP/s2.json" 'd["peak_footprint_mb"]')"
    "$HELPER" sample "$APP_PID" 8000 250 > "$TMP/s10.json" || { stop_app; return 1; }
    local fp10 rss10 cpu10 cpupk
    fp10="$(jget "$TMP/s10.json" 'd["samples"][-1]["footprint_mb"]')"
    rss10="$(jget "$TMP/s10.json" 'd["samples"][-1]["rss_mb"]')"
    cpu10="$(jget "$TMP/s10.json" 'd["samples"][-1]["cpu_s"]')"
    cpupk="$(python3 -c 'import json,sys
a=json.load(open(sys.argv[1]))["cpu_peak_pct"]; b=json.load(open(sys.argv[2]))["cpu_peak_pct"]
print(max(a,b))' "$TMP/s2.json" "$TMP/s10.json")"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      rt_ms="$rt" \
      footprint_mb="$fp10" \
      footprint_2s_mb="$fp2" \
      rss_mb="$rss10" \
      cpu_s="$cpu10" \
      cpu_peak_pct="$cpupk" \
      peak_footprint_mb="$peak2"
  done
  write_scenario "$name" ok "冷启空载（不设 TREQUEST_PROJECT_PATH）：rt=spawn→窗口出现；footprint_2s=窗口出现后 2s；footprint_mb=窗口出现后 ~10s 稳态（MEMORY §1 定义）"
}

run_gui_open_demo() {
  local name=open_demo_project
  mkdir -p "$RESULTS/$name.runs"
  local i
  for i in $(seq 1 "$RUNS"); do
    local proj="$TMP/proj-demo-$i"
    copy_demo_project "$proj"
    spawn_app "$proj" || return 1
    local rt
    rt="$(wait_window 1 20000)" || { stop_app; return 1; }
    restore_frontmost
    "$HELPER" sample "$APP_PID" 2000 100 > "$TMP/s2.json" || { stop_app; return 1; }
    local fp2 rss2
    fp2="$(jget "$TMP/s2.json" 'd["samples"][-1]["footprint_mb"]')"
    rss2="$(jget "$TMP/s2.json" 'd["samples"][-1]["rss_mb"]')"
    "$HELPER" sample "$APP_PID" 8000 250 > "$TMP/s10.json" || { stop_app; return 1; }
    local fp10 rss10 cpu10 cpupk
    fp10="$(jget "$TMP/s10.json" 'd["samples"][-1]["footprint_mb"]')"
    rss10="$(jget "$TMP/s10.json" 'd["samples"][-1]["rss_mb"]')"
    cpu10="$(jget "$TMP/s10.json" 'd["samples"][-1]["cpu_s"]')"
    cpupk="$(python3 -c 'import json,sys
a=json.load(open(sys.argv[1]))["cpu_peak_pct"]; b=json.load(open(sys.argv[2]))["cpu_peak_pct"]
print(max(a,b))' "$TMP/s2.json" "$TMP/s10.json")"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      rt_ms="$rt" \
      footprint_mb="$fp10" \
      footprint_2s_mb="$fp2" \
      rss_mb="$rss10" \
      rss_2s_mb="$rss2" \
      cpu_s="$cpu10" \
      cpu_peak_pct="$cpupk"
  done
  write_scenario "$name" ok "打开演示项目（TREQUEST_PROJECT_PATH=演示项目副本，自动选中第一个请求）：footprint_mb=静置 ~10s → 基线 B；footprint_2s=2s 值；rt=启动→窗口"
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
    "$HELPER" sample "$APP_PID" 10000 500 > "$TMP/settle.json" || { stop_app; return 1; }
    local base_fp
    base_fp="$(jget "$TMP/settle.json" 'd["samples"][-1]["footprint_mb"]')"
    "$HELPER" sample "$APP_PID" 6000 100 > "$TMP/send-sample.json" &
    local sample_job=$!
    local pressed
    if ! "$HELPER" ax-menu "$APP_PID" "发送请求" > "$TMP/menu.json"; then
      wait "$sample_job" || true; stop_app; return 1
    fi
    pressed="$(jget "$TMP/menu.json" 'd["pressed_ns"]')"
    if [[ "$(jget "$TMP/menu.json" 'd["pressed"]')" != "True" ]]; then
      wait "$sample_job" || true; stop_app; return 1
    fi
    if ! "$HELPER" ax-wait-text "$APP_PID" "200" 8000 --exact --since-ns "$pressed" > "$TMP/status.json"; then
      wait "$sample_job" || true; stop_app; return 1
    fi
    local matched; matched="$(jget "$TMP/status.json" 'd["matched"]')"
    wait "$sample_job" || true
    [[ "$matched" == "True" ]] || { stop_app; return 1; }
    local rt peak last_fp last_rss cpu_d cpu_pk
    rt="$(jget "$TMP/status.json" 'd["rt_ms"]')"
    peak="$(jget "$TMP/send-sample.json" 'd["peak_footprint_mb"]')"
    last_fp="$(jget "$TMP/send-sample.json" 'd["samples"][-1]["footprint_mb"]')"
    last_rss="$(jget "$TMP/send-sample.json" 'd["samples"][-1]["rss_mb"]')"
    cpu_d="$(jget "$TMP/send-sample.json" 'd["cpu_delta_s"]')"
    cpu_pk="$(jget "$TMP/send-sample.json" 'd["cpu_peak_pct"]')"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      rt_ms="$rt" \
      baseline_footprint_mb="$base_fp" \
      footprint_mb="$last_fp" \
      rss_mb="$last_rss" \
      peak_footprint_mb="$peak" \
      peak_delta_mb="$(sub "$peak" "$base_fp")" \
      cpu_s="$cpu_d" \
      cpu_peak_pct="$cpu_pk"
  done
  write_scenario "$name" ok "本地 127.0.0.1 服务 /small（~0.5 KB JSON）：AXPress 菜单「发送请求」→ 轮询 AXStaticText=200；rt=按下菜单→状态行出现（AX 20ms 轮询粒度）；100ms 采样 6s 取峰值"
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
    "$HELPER" sample "$APP_PID" 10000 500 > "$TMP/settle.json" || { stop_app; return 1; }
    local base_fp
    base_fp="$(jget "$TMP/settle.json" 'd["samples"][-1]["footprint_mb"]')"
    "$HELPER" ax-menu "$APP_PID" "发送请求" > "$TMP/menu.json" || { stop_app; return 1; }
    local pressed; pressed="$(jget "$TMP/menu.json" 'd["pressed_ns"]')"
    "$HELPER" ax-wait-text "$APP_PID" "200" 12000 --exact --since-ns "$pressed" > "$TMP/status.json" || { stop_app; return 1; }
    [[ "$(jget "$TMP/status.json" 'd["matched"]')" == "True" ]] || { stop_app; return 1; }
    local raw_ns; raw_ns="$("$HELPER" now-ns)"
    # 默认渲染上限 32,000 字符（ResponseTextRenderPolicy）：等文本区出现并填满（>= 20,000 字符）就算 Raw 渲染完成。
    "$HELPER" ax-wait-textarea-minlen "$APP_PID" 20000 8000 --since-ns "$raw_ns" > "$TMP/rawload.json" || { stop_app; return 1; }
    [[ "$(jget "$TMP/rawload.json" 'd["matched"]')" == "True" ]] || { stop_app; return 1; }
    sleep 1
    "$HELPER" rusage "$APP_PID" > "$TMP/rawusage.json" || { stop_app; return 1; }
    local raw_fp raw_rss
    raw_fp="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(round(d["footprint_bytes"]/1048576.0,2))' "$TMP/rawusage.json")"
    raw_rss="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(round(d["rss_bytes"]/1048576.0,2))' "$TMP/rawusage.json")"
    "$HELPER" ax-textarea-hash "$APP_PID" > "$TMP/talen.json" || { stop_app; return 1; }
    local raw_len raw_hash
    raw_len="$(jget "$TMP/talen.json" 'd["max_len"]')"
    raw_hash="$(jget "$TMP/talen.json" 'd["hash"]')"
    "$HELPER" sample "$APP_PID" 4000 100 > "$TMP/pretty-sample.json" &
    local sample_job=$!
    if ! "$HELPER" ax-press "$APP_PID" "Pretty" > "$TMP/press.json"; then
      wait "$sample_job" || true; stop_app; return 1
    fi
    local ppressed; ppressed="$(jget "$TMP/press.json" 'd["pressed_ns"]')"
    # Raw / Pretty 都按 32,000 字符渲染 → 长度可能相同，所以按「文本内容哈希变了」判断渲染完成。
    if ! "$HELPER" ax-wait-textarea-hash-change "$APP_PID" "$raw_hash" 0 6000 --since-ns "$ppressed" > "$TMP/prettywait.json"; then
      wait "$sample_job" || true; stop_app; return 1
    fi
    local pmatched; pmatched="$(jget "$TMP/prettywait.json" 'd["matched"]')"
    wait "$sample_job" || true
    [[ "$pmatched" == "True" ]] || { stop_app; return 1; }
    local rt pretty_len peak
    rt="$(jget "$TMP/prettywait.json" 'd["rt_ms"]')"
    pretty_len="$(jget "$TMP/prettywait.json" 'd["new_len"]')"
    peak="$(jget "$TMP/pretty-sample.json" 'd["peak_footprint_mb"]')"
    sleep 1
    "$HELPER" rusage "$APP_PID" > "$TMP/prettyusage.json" || { stop_app; return 1; }
    local pretty_fp pretty_rss
    pretty_fp="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(round(d["footprint_bytes"]/1048576.0,2))' "$TMP/prettyusage.json")"
    pretty_rss="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(round(d["rss_bytes"]/1048576.0,2))' "$TMP/prettyusage.json")"
    local cpu_d cpu_pk
    cpu_d="$(jget "$TMP/pretty-sample.json" 'd["cpu_delta_s"]')"
    cpu_pk="$(jget "$TMP/pretty-sample.json" 'd["cpu_peak_pct"]')"
    # 可选：点「显示全部」渲染完整 Pretty 文本（默认上限之外的展开路径），量 opt-in 的峰值占用。
    local expanded_fp="" expanded_len=0
    "$HELPER" ax-press "$APP_PID" "显示全部" > "$TMP/expand.json" || { stop_app; return 1; }
    if [[ "$(jget "$TMP/expand.json" 'd["pressed"]')" == "True" ]]; then
      local expand_ns; expand_ns="$("$HELPER" now-ns)"
      "$HELPER" ax-wait-textarea-minlen "$APP_PID" 100000 8000 --since-ns "$expand_ns" > "$TMP/expandwait.json" || { stop_app; return 1; }
      if [[ "$(jget "$TMP/expandwait.json" 'd["matched"]')" == "True" ]]; then
        sleep 1
        "$HELPER" rusage "$APP_PID" > "$TMP/expandedusage.json" || { stop_app; return 1; }
        expanded_fp="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(round(d["footprint_bytes"]/1048576.0,2))' "$TMP/expandedusage.json")"
        expanded_len="$(jget "$TMP/expandwait.json" 'd["max_len"]')"
      fi
    fi
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      rt_ms="$rt" \
      baseline_footprint_mb="$base_fp" \
      footprint_mb="$pretty_fp" \
      rss_mb="$pretty_rss" \
      raw_footprint_mb="$raw_fp" \
      raw_rss_mb="$raw_rss" \
      raw_text_len="$raw_len" \
      pretty_text_len="$pretty_len" \
      peak_footprint_mb="$peak" \
      expanded_footprint_mb="${expanded_fp:-0}" \
      expanded_text_len="$expanded_len" \
      raw_delta_mb="$(sub "$raw_fp" "$base_fp")" \
      pretty_delta_mb="$(sub "$pretty_fp" "$raw_fp")" \
      peak_delta_mb="$(sub "$peak" "$raw_fp")" \
      cpu_s="$cpu_d" \
      cpu_peak_pct="$cpu_pk"
  done
  write_scenario "$name" ok "本地 /big（200,070 字节紧凑 JSON）：默认 Raw 按渲染上限 32,000 字符显示（ResponseTextRenderPolicy）→ 记 raw_footprint；AXPress「Pretty」→ 文本内容哈希变化为渲染完成；rt=按下→内容变化（30ms 轮询，高亮绘制在其后，峰值采样 100ms 覆盖 4s）；点「显示全部」后 expanded_footprint=渲染完整 Pretty（290,914 字符）的 footprint"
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
    "$HELPER" sample "$APP_PID" 10000 500 > "$TMP/settle.json" || { stop_app; return 1; }
    local base_fp
    base_fp="$(jget "$TMP/settle.json" 'd["samples"][-1]["footprint_mb"]')"
    local tns; tns="$("$HELPER" now-ns)"
    "$HELPER" ax-menu "$APP_PID" "显示历史…" > "$TMP/menu.json" || { stop_app; return 1; }
    if ! "$HELPER" wait-window "$APP_PID" 6000 --since-ns "$tns" --min-count 2 > "$TMP/histwin.json"; then
      stop_app; return 1
    fi
    [[ "$(jget "$TMP/histwin.json" 'd["matched"]')" == "True" ]] || { stop_app; return 1; }
    local open_rt; open_rt="$(jget "$TMP/histwin.json" 'd["rt_ms"]')"
    "$HELPER" sample "$APP_PID" 2000 200 > "$TMP/hist-open.json" || { stop_app; return 1; }
    local fp_open peak_open
    fp_open="$(jget "$TMP/hist-open.json" 'd["samples"][-1]["footprint_mb"]')"
    peak_open="$(jget "$TMP/hist-open.json" 'd["peak_footprint_mb"]')"
    "$HELPER" ax-close-window "$APP_PID" "请求历史" > "$TMP/close.json" || { stop_app; return 1; }
    "$HELPER" ax-wait-window-count "$APP_PID" 1 5000 > "$TMP/closed.json" || { stop_app; return 1; }
    local closed; closed="$(jget "$TMP/closed.json" 'd["matched"]')"
    "$HELPER" sample "$APP_PID" 2000 200 > "$TMP/hist-closed.json" || { stop_app; return 1; }
    local fp_closed
    fp_closed="$(jget "$TMP/hist-closed.json" 'd["samples"][-1]["footprint_mb"]')"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      rt_ms="$open_rt" \
      baseline_footprint_mb="$base_fp" \
      footprint_mb="$fp_open" \
      peak_footprint_mb="$peak_open" \
      delta_open_mb="$(sub "$fp_open" "$base_fp")" \
      footprint_after_close_mb="$fp_closed" \
      delta_after_close_mb="$(sub "$fp_closed" "$base_fp")" \
      window_closed="$closed" \
      history_entries=200
  done
  write_scenario "$name" ok "200 条合成历史（responsePreview ~1.1 KB/条）：AXPress 菜单「显示历史…」→ 2s 后 footprint 增量；AXPress 关闭按钮（AXCloseButton）→ 2s 后看是否回落（验证 Q5 关窗释放）"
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
    "$HELPER" sample "$APP_PID" 12000 500 > "$TMP/settle.json" || { stop_app; return 1; }
    "$HELPER" sample "$APP_PID" 10000 250 > "$TMP/idle.json" || { stop_app; return 1; }
    local cpu_d cpu_pk last_fp last_rss
    cpu_d="$(jget "$TMP/idle.json" 'd["cpu_delta_s"]')"
    cpu_pk="$(jget "$TMP/idle.json" 'd["cpu_peak_pct"]')"
    last_fp="$(jget "$TMP/idle.json" 'd["samples"][-1]["footprint_mb"]')"
    last_rss="$(jget "$TMP/idle.json" 'd["samples"][-1]["rss_mb"]')"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      cpu_s="$cpu_d" \
      cpu_peak_pct="$cpu_pk" \
      footprint_mb="$last_fp" \
      rss_mb="$last_rss"
  done
  write_scenario "$name" ok "打开演示项目静置 12s 后连续 10s 的进程 CPU 时间增量（proc_pid_rusage user+system），应 ≈0"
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
    "$HELPER" sample "$APP_PID" 10000 500 > "$TMP/settle.json" || { stop_app; return 1; }
    local base_fp
    base_fp="$(jget "$TMP/settle.json" 'd["samples"][-1]["footprint_mb"]')"
    "$HELPER" ax-menu "$APP_PID" "发送请求" > "$TMP/menu.json" || { stop_app; return 1; }
    local pressed; pressed="$(jget "$TMP/menu.json" 'd["pressed_ns"]')"
    "$HELPER" ax-wait-text "$APP_PID" "200" 12000 --exact --since-ns "$pressed" > "$TMP/status.json" || { stop_app; return 1; }
    [[ "$(jget "$TMP/status.json" 'd["matched"]')" == "True" ]] || { stop_app; return 1; }
    local rt; rt="$(jget "$TMP/status.json" 'd["rt_ms"]')"
    sleep 2
    "$HELPER" sample "$APP_PID" 1500 100 > "$TMP/image-sample.json" || { stop_app; return 1; }
    local fp peak
    fp="$(jget "$TMP/image-sample.json" 'd["samples"][-1]["footprint_mb"]')"
    peak="$(jget "$TMP/image-sample.json" 'd["peak_footprint_mb"]')"
    stop_app
    mkrun "$RESULTS/$name.runs/$(printf 'run%02d' "$i").json" \
      rt_ms="$rt" \
      baseline_footprint_mb="$base_fp" \
      footprint_mb="$fp" \
      peak_footprint_mb="$peak" \
      delta_mb="$(sub "$fp" "$base_fp")" \
      peak_delta_mb="$(sub "$peak" "$base_fp")"
  done
  write_scenario "$name" ok "本地 /image（1200×800 PNG，132 KB）：200 状态出现后等 2s 让缩略图解码，再采 1.5s；delta=预览后 vs 基线 B"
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
  start_server || { skip_gui "本地测试服务启动失败"; GUI_RAN=0; }

  if [[ "$GUI_RAN" -eq 1 ]]; then
    if ! run_gui_cold_idle; then write_scenario cold_idle failed "cold_idle 场景执行失败"; fi
    if ! run_gui_open_demo; then write_scenario open_demo_project failed "open_demo_project 场景执行失败"; fi
    if ! run_gui_send_request; then write_scenario send_local_request failed "send_local_request 场景执行失败"; fi
    if ! run_gui_pretty; then write_scenario json_200kb_pretty failed "json_200kb_pretty 场景执行失败"; fi
    if ! run_gui_history; then write_scenario history_window failed "history_window 场景执行失败"; fi
    if ! run_gui_idle_cpu; then write_scenario idle_cpu_10s failed "idle_cpu_10s 场景执行失败"; fi
    if ! run_gui_image; then write_scenario image_preview_1200x800 failed "image_preview_1200x800 场景执行失败"; fi
    restore_frontmost
  fi
fi

LOCKED_AT_GUI="$(screen_locked)"

# --- 汇总 + 写 JSON + 打印表格 ---

python3 - "$RESULTS" "$OUT" "$TMP/env.json" \
  "$FULL_SHA" "$SHORT_SHA" "$BRANCH" "$DIRTY" "$DATE" "$RUNS" "$HEADLESS" \
  "$LOCKED_AT_START" "$LOCKED_AT_GUI" "${BUILD_SECONDS:-}" "$APP_BIN" "$DEMO_PROJECT" \
  "$AX_TRUSTED" <<'PY'
import datetime, hashlib, json, os, sys

(
    results_dir, out_path, env_path, full_sha, short_sha, branch, dirty, date, runs_arg,
    headless, locked_start, locked_gui, build_seconds, app_bin, demo_project, ax_trusted,
) = sys.argv[1:17]

env = json.load(open(env_path))
app_bytes = open(app_bin, "rb").read()
app_sha = hashlib.sha256(app_bytes).hexdigest()

ORDER = [
    ("cold_idle", "冷启空载"),
    ("open_demo_project", "打开演示项目"),
    ("send_local_request", "发送本地请求"),
    ("json_200kb_pretty", "200KB JSON Pretty"),
    ("history_window", "历史窗开关"),
    ("idle_cpu_10s", "闲时 CPU 10s"),
    ("image_preview_1200x800", "图片预览 1200×800"),
    ("test_suite", "scripts/test.sh"),
    ("self_test", "--self-test"),
    ("core_json_200kb", "Core JSON 微基准"),
]

STANDARD = ("footprint_mb", "rss_mb", "cpu_s", "cpu_peak_pct", "rt_ms")

scenarios = {}
for name, _label in ORDER:
    path = os.path.join(results_dir, name + ".json")
    if not os.path.exists(path):
        continue
    data = json.load(open(path))
    runs = data.get("runs", [])
    entry = {
        "status": data.get("status", "ok"),
        "note": data.get("note", ""),
        "runs": len(runs),
    }
    numeric_keys = set()
    for r in runs:
        for k, v in r.items():
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                numeric_keys.add(k)
    for k in sorted(numeric_keys):
        vals = sorted(
            r[k] for r in runs
            if isinstance(r.get(k), (int, float)) and not isinstance(r.get(k), bool)
        )
        if not vals:
            continue
        n = len(vals)
        med = vals[n // 2] if n % 2 else (vals[n // 2 - 1] + vals[n // 2]) / 2.0
        entry[k] = round(med, 3) if isinstance(med, float) and not float(med).is_integer() else med
    for k in STANDARD:
        entry.setdefault(k, None)
    entry["samples"] = runs
    scenarios[name] = entry

doc = {
    "schemaVersion": 1,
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
print(f"==> 结果：{out_path}")
print(f"    commit {short_sha} · {env.get('chip', '')} · macOS {env.get('osVersion', '')} · 屏幕 {env.get('screens', '')} · 锁定={bool(int(locked_start))}")
print()
header = f"{'场景':<22} {'footprint':>10} {'RSS':>8} {'CPU s':>8} {'CPU pk%':>8} {'RT ms':>8} {'样本':>4}  状态/备注"
print(header)
print("-" * 110)
for name, label in ORDER:
    e = scenarios.get(name)
    if not e:
        print(f"{label:<22} {'-':>10} {'-':>8} {'-':>8} {'-':>8} {'-':>8} {'-':>4}  未运行")
        continue
    print(
        f"{label:<22} {fmt(e.get('footprint_mb')):>10} {fmt(e.get('rss_mb')):>8} "
        f"{fmt(e.get('cpu_s'), 3):>8} {fmt(e.get('cpu_peak_pct'), 1):>8} {fmt(e.get('rt_ms'), 0):>8} "
        f"{e.get('runs', 0):>4}  {e.get('status', '')}"
    )
print()
print("备注 / 附加指标：")
SKIP = set(STANDARD) | {"status", "note", "runs", "samples"}
for name, label in ORDER:
    e = scenarios.get(name)
    if not e:
        continue
    extras = []
    for k in sorted(e):
        if k in SKIP:
            continue
        v = e[k]
        if isinstance(v, (int, float)) and not isinstance(v, bool):
            extras.append(f"{k}={fmt(v, 3) if isinstance(v, float) else v}")
    line = f"- {label} [{e.get('status')}]"
    if extras:
        line += " " + ", ".join(extras[:12])
    print(line)
    if e.get("note"):
        print(f"    {e['note']}")
print()
PY

echo "==> 清理：临时目录 / 测试服务 / 测试启动的 App 实例"
