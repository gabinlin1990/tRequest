# tRequest 基准 v2：每场景四段口径（峰值 / 稳态 / 释放）实测（2026-12-31，`chore/bench-v2`）

> 数据：[`038431d-20261231.json`](038431d-20261231.json)（`schemaVersion: 2`）· 上一轮：[`REPORT-20261231-r2.md`](REPORT-20261231-r2.md) / [`3f9a397-20261231.json`](3f9a397-20261231.json)
> 预算 / 判定口径：[`../MEMORY.md`](../MEMORY.md) §2（预算表 + 「判定口径」）· §5.3（四段口径与实测）
> 工具：`bash scripts/bench.sh`（v2，[`../../scripts/bench.sh`](../../scripts/bench.sh)）；辅助工具 `scripts/bench_helper.swift`
>
> **一句话**：用户反馈「怎么感觉没分好峰值和稳态（释放内存）的基准」——v1 每个场景只记一个固定采样点的 footprint 增量。v2 每个场景统一记 **baseline（动作前稳态）→ peak（动作窗口内峰值）→ steady（动作完成后稳态）→ released（释放动作后）** 四段 + 派生增量 / 回收率；11 个场景全部 `ok`（8 个 GUI 四段口径 + 3 个无窗口）。按 §2 判定口径（steady 判 #1 #2 #4 #5 #6 #7，peak 判 #3）：**#4 Pretty 超硬线（steadyΔ +45.57 > 40）、#1/#2 绝对值超线但 3/3 命中 HIToolbox 输入法菜单事件（+~35 MB）；#3 峰值在硬线内（+23.61 ≤ 30）、#5 Raw 擦线（+24.36 ≤ 25）、#6 图片在硬线内（+32.03 ≤ 35）、#7 历史窗关窗只回收 17.9%。**

---

## 1. 四段口径（v2 的定义，JSON `measurement` 段同文）

| 段 | 怎么测 | 备注 |
|---|---|---|
| `baseline` | 动作前静置 10 s（100 ms 步采样）的**末 2 s 中位** | 每轮一个全新进程 |
| `peak` | 触发动作前起一个 **50 ms 轮询采样**（`proc_pid_rusage`），取窗口内 **max** | 窗口长度按场景 4–8 s（覆盖动作 + 收尾） |
| `steady` | 动作**完成后再等 2 s**，采 2 s（200 ms 步）**取中位** | |
| `released` | **释放动作**完成后再等 2 s，采 2 s 取中位 | 没有释放动作的场景记 `null` |

派生（每轮先算，再取 3 轮中位）：`peak_delta_mb = peak − baseline`、`steady_delta_mb = steady − baseline`、`residual_delta_mb = released − baseline`、`recovered_percent = (peak − released) / (peak − baseline) × 100`（`peak − baseline ≤ 0.05 MB` 记 `null`）。

- **单位 / 指标**：MB（1 MB = 1024×1024 B）；`phys_footprint`（`proc_pid_rusage` `RUSAGE_INFO_V4.ri_phys_footprint`，与「活动监视器内存」同口径）；RSS 只作参考。
- **残留口径**：`released` 里包含 allocator 保留不还给 OS 的部分（`Malloc Large (empty)`）与 SwiftUI/AppKit 一次性视图缓存。`leaks` 报 0 只说明没有泄漏，不等于内存已还给系统——所以 v2 用 `residual_delta_mb` / `recovered_percent` 单独表达「释放」。
- **释放动作**：
  - 响应类（`send_local_request` / `json_200kb_pretty` / `mode_switch_cycle` / `image_preview_1200x800`）：在侧栏选中另一条请求「JSON 占位数据」（helper `ax-select`：AXRow `AXSelected=true`）→ 响应区回到「还没有响应」（`response = nil`，等同用户点别的请求）。
  - `history_window`：AXPress 关窗按钮（`AXCloseButton`）→ 窗口数回到 1。
  - `cold_idle` / `open_demo_project` / `idle_cpu_10s`：没有释放动作，`released = null`。
- **多步子场景**（`json_200kb_pretty` / `mode_switch_cycle`）另有 `stages.<name>.{peak_mb, steady_mb, steady_delta_mb, rt_ms, …}`（delta 相对同一场景 baseline）；顶层 `peak` = 各阶段最高、`steady` = 最后一个稳态。
- **`hitoolbox_suspected`**：静置 / 启动轨迹里相邻采样**单步上涨 ≥ 20 MB** 记为疑似 HIToolbox 输入法菜单事件（r2 实测 ~+35 MB 台阶，REPORT-r2 §4.1）；每轮 `idle_jump_mb` / `idle_jump_at_ms`，场景汇总 `hitoolbox_suspected_runs`。

## 2. 环境与版本

| 项 | 值 |
|---|---|
| 机器 | Apple M1 Max（Mac13,1）· 32 GB · arm64 · macOS 27.3.1 · 2 屏 |
| 屏幕 | `IOConsoleLocked=false`，GUI 全程未锁；`caffeinate -d` 在 |
| 仓库 | 分支 `chore/bench-v2`，bench 脚本 commit **038431d**（基于 `main` **be6855b** 的源码；跑时 `dirty=false`） |
| App 构建 | `bash scripts/build-app.sh`（worktree 内构建，98.8 s）→ `build/tRequest.app`；`--skip-build` 跑基准 |
| App 二进制 | `d37e3a304475a8dbfa224541c40c237b9399ade52a1825978c1c08f103318a17`（16,388,736 B） |
| bench 运行 | 12:00:08–12:13:32（13 分 24 秒），每场景 3 轮，`--runs 3 --skip-build`；`recentProjectsRestored=true` |
| 辅助功能 | `axTrusted=true` |

## 3. 总表（3 轮中位）

| 场景 | baseline | peak | steady | released | Δpeak | Δsteady | Δresid | 回收% | RT ms | 状态 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| 冷启空载 | n/a | 80.70 | **80.44** | n/a | — | — | — | — | 574 | ok（HIToolbox 3/3） |
| 打开演示项目（→ B） | n/a | 100.17 | **99.56** | n/a | — | — | — | — | 867 | ok（HIToolbox 3/3） |
| 发送本地请求 0.5 KB | 99.25 | 123.14 | 117.33 | 113.28 | **+23.61** | +17.84 | +13.81 | **41.5%** | 574 | ok（3/3） |
| 200KB JSON Pretty（收尾=显示全部） | 99.38 | 177.78 | 147.95 | 127.59 | **+78.47** | **+48.64** | +28.28 | **64.0%** | 665 | ok（3/3） |
| 模式切换循环（收尾=回 Raw） | 100.11 | 181.91 | 140.47 | 135.27 | +82.02 | +40.58 | +35.38 | 56.9% | 826 | ok（3/3） |
| 历史窗开关（200 条） | 102.27 | 120.02 | 119.81 | 116.88 | +17.60 | **+17.48** | +14.45 | **17.9%** | 508 | ok（3/3） |
| 闲时 CPU 10 s | 100.27 | 100.27 | 100.20 | n/a | 0.00 | −0.07 | — | — | — | ok（CPU 0.000 s / 0.00%） |
| 图片预览 1200×800 | 100.50 | 139.03 | 132.27 | 122.95 | +38.89 | **+32.03** | +22.66 | 41.7% | 648 | ok（3/3） |

无窗口（沿用 v1 口径，不适用四段）：

| 场景 | 结果 |
|---|---|
| `scripts/test.sh` | **2037 tests / 0 fail**，103.8 s，exit 0（2 个 .xctest 汇总） |
| `--self-test` | **12/12 passed**，峰值 footprint **4.64 MB**，峰值 RSS 18.31 MB，RT 中位 43 ms |
| Core JSON 微基准（200 KB） | `prettyJSON` **31.81 ms**、`validateJSON` 25.33、`tokenize` 20.91、`tokenizeRanges` 10.16、`minify` 31.21；进程 max RSS 24.31 MB |

> 绝对数整体带 ~35 MB 的 HIToolbox 事件（3/3 轮，见 §6）：如冷启 80.4 ≈ 无事件 45.3；打开项目 99.6 ≈ 无事件 64.4。跨轮比较用同一场景的 delta。

## 4. 分阶段（stages，中位；delta 相对同场景 baseline）

**200KB JSON（`json_200kb_pretty`）**——baseline 99.38：

| 阶段 | peak | Δpeak | steady | Δsteady | text_len | RT |
|---|---:|---:|---:|---:|---:|---:|
| raw（发送 → 200 → 文本区 ≥20k） | 129.39 | +30.08 | 123.67 | **+24.36** | 32,000 | 665 ms（发送→200） |
| pretty（AXPress「Pretty」→ 哈希变化） | 177.78 | **+78.47** | 144.88 | **+45.57** | 32,000 | 687 ms |
| show_all（AXPress「显示全部」→ ≥100k） | 175.95 | +76.64 | 147.95 | +48.64 | 290,914 | 75 ms |
| 清空响应（released） | — | — | — | — | — | 等 2 s 采 2 s |

- Raw 稳态 **+24.36**（与 r2 的 +20.96 同量级，含首次响应面板固定成本 +15–20）。
- Pretty 稳态 **+45.57**（相对 Raw 再增 **+21.21**，r2 为 +21.86 → 没有回归，也没有变好）。
- **切换瞬时峰值**：Raw→Pretty 阶段 +78.47、显示全部 +76.64（r2 单点 188.0 = B+69 量级）——`NSTextView`（TextKit 1）在重建 / 展开瞬间的峰值，比稳态高 ~30 MB；这是要观察的峰值项（遗留：Pretty 按行虚拟化）。
- 清空响应后 released 127.59（residual **+28.28**，回收 64%）——但这轮波动大：3 轮 residual `[+28.28, −7.63, +31.58]`（第 2 轮 released 91.75 低于 baseline，回收 110%）；见 §7。

**模式切换循环（`mode_switch_cycle`）**——baseline 100.11，初始 Raw 稳态 124.74（+24.63）：

| 阶段 | peak | Δpeak | steady | Δsteady | RT |
|---|---:|---:|---:|---:|---:|
| Pretty | 181.91 | **+82.02** | 148.77 | **+48.88** | 826 ms |
| 树状（AXTextArea 归 0） | 156.13 | +56.24 | 137.28 | +37.39 | 536 ms |
| 回 Raw（AXTextArea 回 1） | 146.11 | +46.22 | 140.47 | +40.58 | 311 ms |
| 清空响应 | — | — | — | — | released 135.27（+35.38，回收 56.9%） |

- **峰值不叠加**：三次切换的瞬时峰值都 ≤ 切 Pretty 的 +82.02（后续 +56 / +46 反而更低）——即不会「切一次涨一截」。
- **稳态**：Pretty 稳态 148.77 比初始 Raw（124.74）高 24.0；切树状 / 回 Raw 后稳态 +37～+41，**比初始 Raw（+24.6）高约 13–16 MB，没有回落到初始 Raw 水平**（一次切换后就回不去）。
- 轮次波动：第 1 轮 Pretty peakΔ 只有 +40.46（steady 110.8），第 2/3 轮 +82.02/+82.72（steady 148.8/149.7）——双峰，中位取后两轮量级；见 §7。

## 5. 预算对照（按 §2「判定口径」）

| # | 预算行 | 判定段 | 实测 | 目标 | 硬线 | 判定 |
|---|---|---|---:|---:|---:|---|
| 1 | 冷启空载 | steady（绝对值） | **80.44** | ≤50 | 70 | **超硬线 10.4**；3/3 命中 HIToolbox（+35.14 台阶，@303 ms）→ 扣事件 ≈ **45.3**（符合 r2 手动 47.4–48.0）。不据此改硬线 |
| 2 | 打开项目 → B | steady（绝对值） | **99.56**（B） | ≤65 | 85 | **超硬线 14.6**；3/3 命中 HIToolbox（+35.12，窗口出现后 ~0.3 s）→ 扣事件 ≈ **64.4**（≈ 93a9800 的 66.70）。不据此改硬线 |
| 3 | 发请求中峰值 | **peak**（`peak_delta_mb`） | **+23.61**（peak 123.14） | ≤ B+15 | B+30 | **超目标 / 硬线内**（余量 6.39）；steadyΔ +17.84、residualΔ +13.81（回收 41.5%）。与 r2 峰值 +22.17 持平（首次响应面板固定成本） |
| 4 | 200 KB JSON Pretty | **steady**（`stage.pretty.steady_delta_mb`） | **+45.57** | ≤ B+20 | B+40 | **超硬线 5.57**（按预算表字面：从 B 起算）；相对 Raw 再增 +21.21（r2 +21.86，持平）。遗留：Pretty 视图按行虚拟化（#89 在跟） |
| 5 | 同一响应 Raw / Text | **steady**（`stage.raw.steady_delta_mb`） | **+24.36** | ≤ B+12 | B+25 | **硬线内擦线**（余量 0.64）；超目标 12.4。含首次响应面板固定成本 |
| 6 | 图片预览 1200×800 | **steady**（`steady_delta_mb`） | **+32.03** | ≤ B+20 | B+35 | **超目标 / 硬线内**（余量 2.97）；r2 的相对增量为 +30.44，同量级 |
| 7 | 历史窗（200 条） | **steady**（`steady_delta_mb`）+ released | **+17.48** / released +14.45，回收 **17.9%** | ≤ B+15 / 关窗回落 ≥2/3 | B+25 | **超目标 2.48 / 硬线内**；关窗只回收 17.9%（r2 的「关窗残留」同样存在：一次性 SwiftUI/AppKit 缓存，0 leaks） |
| 8 | 凭证窗 | — | 未测 | — | — | bench 未含此场景 |
| 9 / 10 | 常驻 30 min / 长跑 8 h | — | 未测 | — | — | 本轮未做 |
| 11 | 大响应 30 MB | — | 未测 | — | — | 本轮未做 |

**附带观察（不设硬线）**：
- **切换瞬时峰值**（Pretty 阶段 / 模式循环）：+78～+82 —— 是稳态增量的 ~1.7 倍；「打开 200 KB JSON」用户能感知的是切换那一刻的峰值，建议后续单独定一个观察阈值。
- **释放 / 残留**：响应类 41–64%、历史窗 17.9%。「清空响应」之后残留 +13.8～+35.4（`send` +13.81、`json` +28.28、`cycle` +35.38、`image` +22.66）说明首次响应面板 / 文本视图的成本大部分**不还给系统**（allocator 缓存 / 一次性视图）；不是泄漏（0 leaks）。
- **闲时**：CPU 10 s = 0.000 s、峰值 0.00%；footprint steadyΔ −0.07（静置不漂移）。

## 6. HIToolbox 输入法菜单事件（测量干扰）

- 本轮 8 个 GUI 场景里 **7 个 3/3 轮命中**（`hitoolbox_suspected_runs=3`）、`idle_cpu_10s` 命中 1/3（另 2 轮单步上涨 17–18 MB，刚低于 20 MB 阈值，也应是同一事件）。
- 判定：`idle_jump_mb` 35.1（多数 = 35.14，个别 27.8–58.9 是台阶与启动分配重叠）、`idle_jump_at_ms` 200–500 ms（从静置 / 窗口出现起算，即启动后 ~1.5 s）。
- 结论同 r2 §4.1：与 tRequest 代码无关（系统为输入法装菜单栏，留 ~35 MB `Malloc Large (empty)`），**绝对数不可跨轮直接比**；v2 的 delta 都是相对同一进程 baseline 的，不受它影响。**本轮没有为此改硬线。**
- v2 新增 `hitoolbox_suspected_runs` / `idle_jump_mb` / `idle_jump_at_ms` 记录，报告里能一眼看出哪些场景被它抬高。

## 7. 轮次波动（3 轮的离散度，如实记录）

v2 每轮 3 次取中位；以下场景轮间离散度大，解读时看 `samples[]`：

| 场景 / 字段 | 3 轮原值 | 说明 |
|---|---|---|
| `json_200kb_pretty` released | 127.59 / **91.75** / 131.02 → residual `[+28.28, −7.63, +31.58]` | 1 轮 released 低于 baseline（回收 110%）；其余 +28～+32（63–64%）。疑似 allocator 有时把 `Malloc Large (empty)` / 大文本视图存储还给系统 |
| `mode_switch_cycle` pretty peak / steady | peakΔ `[+40.46, +82.02, +82.72]`；steady `[110.8, 148.8, 149.7]` | 第 1 轮 Pretty 阶段峰值与稳态都低（双峰）；中位取到 2/3 轮的量级 |
| `image_preview` 第 3 轮 | peakΔ +11.58、steadyΔ −5.87、residualΔ −15.14（baseline 含 58.94 台阶） | 该轮 baseline 里的事件台阶随后被回收 → 三个 delta 全负（回收 230%）；前 2 轮 +38.9/+39.2、steady +32.0/+32.4 |
| `cold_idle` / `open_demo_project` | steady 80.25–81.02 / 99.34–99.70 | 稳定（同一事件台阶） |
| `send_local_request` | peakΔ 23.09–23.89、residualΔ 13.09–14.03 | 稳定（±0.5） |
| `history_window` | steadyΔ 15.00–17.54、residualΔ 12.09–14.61 | 较稳定；第 1 轮 baseline 偏高（107.02） |

→ 结论：**峰值 / 稳态在小响应场景很稳（±0.5 MB），大文本切换与「released」离散大（±15–30 MB）**；需要 tighter 数值时多跑 `--runs 5` 或看 `samples[]` 分布，不要拿单轮给结论。

## 8. 遗留 / 未测

- **#4 Pretty 超硬线**（steadyΔ +45.57）：r2 的遗留（32k 字符 ≈1,300 行 → NSTextView 文档层 ~22 MB IOSurface）未动；`#89`（`perf-render-virtualize`）在跟。
- **首次响应面板固定成本**（+15–20）：Raw 稳态 +24.36 里大头是它，未拆完。
- **历史窗关窗残留**（+14.45，回收 17.9%）：0 leaks、一次性视图图缓存；要真回落得换掉 SwiftUI 历史窗（未动）。
- **释放后的残留 / 波动**：`released` 离散度大（见 §7），需要时加大 `--runs`；`leaks` 结论沿用 r2（0 leaks），本轮未重跑 `leaks`。
- **bench 未含**：凭证窗（#8）、常驻 30 min / 发 200 次（#9）、8 小时长跑（#10）、大响应 30 MB（#11）。
- `scripts/test.sh` 在 bench 里耗时 103.8 s（比 r2 的 81.5 s 慢 ~22 s；本轮 worktree 首次 debug 构建 + 与 GUI 场景相邻，未单独复核）。
- bench 跑完恢复 `recentProjects`：`recentProjectsRestored=true`（恢复为开跑前快照，已验证里面没有 bench 的临时项目路径）。

## 9. 复现

```bash
cd ~/Projects/mac/tRequest-worktrees/chore/bench-v2     # 或合并后的 main
git rev-parse --short HEAD                              # 038431d（bench 脚本）；App 源码 = be6855b
bash scripts/build-app.sh                               # 98.8 s → build/tRequest.app
bash scripts/bench.sh --skip-build                      # 全量 → docs/bench/<sha>-<YYYYMMDD>.json（13.5 min）
bash scripts/bench.sh --skip-build --only send_local_request,json_200kb_pretty --runs 1   # 只跑指定场景调试
bash scripts/bench.sh --headless                        # 只跑无窗口三场景
```
