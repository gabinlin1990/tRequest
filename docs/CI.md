# CI 与工程化检查

> 相关：[路线图](ROADMAP.md) · [发版流程](RELEASE.md) · [架构](ARCHITECTURE.md) · [安全基线](SECURITY.md)
> CI 只做**验证**（单测 / 静态检查 / 覆盖率 / 开发打包），不做发布。发版仍在维护者本机跑（见 §5）。

## 1. GitHub Actions（`.github/workflows/ci.yml`）

| 项 | 值 |
|---|---|
| 触发 | `push` 到 `main`、`pull_request`、`workflow_dispatch`（手动） |
| 并发 | `concurrency: ci-${{ github.workflow }}-${{ github.ref }}`，`cancel-in-progress: true`（同一 ref 只留最新一次） |
| 权限 | `permissions: contents: read`（最小权限；不写 issue / package / release） |
| runner | `macos-15-intel`（GitHub 托管 x86_64 镜像：macOS 15.8.3 / 默认 Xcode 16.4 → Swift 6.1.2；`xcode-select -p` = `/Applications/Xcode_16.4.app/Contents/Developer`）。**不用 `macos-15`（arm64）**：2026-12-31 实测 arm64 镜像排队 15 分钟拿不到机器（见下「GitHub 上首次真跑」）；不用 `macos-latest`，避免镜像升级悄悄换 Xcode 大版本 |
| 超时 | `test` / `app-build` `timeout-minutes: 25`；`bench-headless` `timeout-minutes: 20` |

三个 job（互不依赖，并行）：

| job | 做什么 | 产物 |
|---|---|---|
| `test` | 1) 打印工具链（`xcode-select -p` / `xcodebuild -version` / `swift --version`）2) `bash scripts/test.sh` 3) `bash scripts/lint.sh` 4) `bash scripts/coverage.sh --out "$RUNNER_TEMP/coverage" --lcov`（`continue-on-error: true`，非阻塞） | artifact `coverage-report`（`coverage.txt` + `summary.txt` + `lcov.info`，保留 7 天） |
| `app-build` | 先 `bash scripts/build-app.sh --variant direct` 打 `build/tRequest.app`（ad-hoc、不开沙盒；校验可执行文件 / 图标 / `codesign --verify` / 版本号 / `TRequestVariant=direct` / 无 `app-sandbox`）；再 `bash scripts/build-app.sh --variant store` 打 `build/tRequest-store.app`（`-DTREQUEST_STORE`；校验 `TRequestVariant=store` / 有 `app-sandbox` + `network.client` / 无 `AppUpdaterSupport` 符号）。**不启动 GUI** | artifact `tRequest-app`（`build/tRequest.app`，保留 7 天；store 只构建校验不上传） |
| `bench-headless` | 无界面基准（`scripts/bench.sh --headless --skip-build --strict`，详见 §1.1）：`bash scripts/build-app.sh --variant direct` 预构建后跑 `--self-test` ×3、Core JSON 200 KB 微基准 ×3、`scripts/test.sh`（耗时 + 测试数）；**不开窗口、不依赖屏幕解锁 / 辅助功能授权、不碰 recentProjects**；`--strict` 下任一场景 `failed` 或 headless 三个场景没跑成全 `ok` → job 红（不设数值硬门槛，先只报告）；不阻塞 `test`（三个 job 并行） | artifact `bench-headless`（`bench-headless.json`，schemaVersion 2，保留 14 天）+ job summary 里的关键数字与 `docs/MEMORY.md` §5.3 基线参照 |

工具链：`scripts/test.sh` 的 `DEVELOPER_DIR` 探测逻辑在 GitHub runner 上直接命中——runner 的 `xcode-select -p` 指向完整 Xcode（macos-15-intel 上是 `/Applications/Xcode_16.4.app/Contents/Developer`，里面有 `XCTest.framework`），所以不需要改 `test.sh`，也不需要 workflow 里设 `DEVELOPER_DIR`。`build-app.sh` 优先用 `/Applications/Xcode.app/Contents/Developer`，在 macos-15-intel 镜像上 `Xcode.app` 就是 16.4（同一套 16.4 工具链）。本机默认 `xcode-select` 是 CommandLineTools 时，脚本照旧回退 `/Applications/Xcode.app/Contents/Developer`（`coverage.sh` / `build-app.sh` 用同一套探测）。

缓存（`actions/cache@v4`）：缓存 `~/Library/Caches/org.swift.swiftpm`（依赖仓库缓存）与 `.build`；key = `<job 前缀>-${{ runner.os }}-hashFiles('Package.resolved','Package.swift')-${{ github.sha }}`，`restore-keys` 按 `<job 前缀>-<os>-<依赖哈希>-` 前缀复用最近一次缓存。`test` 与 `app-build` 用不同前缀（`swift-test-` / `swift-app-`），互不覆盖；`bench-headless` 故意复用 `swift-test-` 前缀，直接拿 `test` job 落下的 `.build`（release 打包与 debug 测试树都放这里），不重复冷缓存；`Package.resolved` 或 `Package.swift` 一变 key 就变，旧缓存只作 restore 来源。

双变体（`docs/DISTRIBUTION.md`）：CI 不发布，两个变体都构建验证——direct（默认，非沙盒）与 store（`--variant store`，沙盒 + `network.client` + 编译期裁掉更新器）。`swift build` 传了不同 `-DTREQUEST_STORE` 会让 SwiftPM 重新编译 App 目标，所以 store 步骤会多花一次增量构建时间；产物校验都在脚本 / 步骤里断言（不跑 GUI）。

### 不做什么（有意）

- **不跑 `make-release.sh` / `release.sh`**：发布要 Apple Development 证书与 appcast Ed25519 签名私钥（`~/.config/trequest/appcast-signing-key`），只在维护者本机存在；`release.sh` 还要 push + 建 GitHub Release（需要写权限 + 凭据）。最小权限 CI 拿不到也不该拿这些，见 §5。
- **不启动任何 GUI**：`test.sh` / `lint.sh` / `coverage.sh` / `build-app.sh` 全部无窗口；`app-build` 只验证打包与签名，不运行 App。本地想额外验证无界面自检可以跑 `build/tRequest.app/Contents/MacOS/tRequest --self-test`（见 `docs/RELEASE.md`），CI 暂不跑。
- **不跑 GUI bench**：`scripts/bench.sh`（v2：每场景四段口径 baseline / peak / steady / released + 回收率，schemaVersion 2，见 `docs/bench/REPORT-20261231-benchv2.md`）的 8 个 GUI 场景依赖真实窗口、屏幕解锁与辅助功能授权，只在维护者本机跑；只把**无界面部分**（`--headless`：`--self-test` / Core JSON 微基准 / `scripts/test.sh` 耗时与测试数）放进 CI 的 `bench-headless` job（§1.1）。
- 除 SwiftPM 拉取 AppUpdater（`Package.swift` 里唯一的 GitHub 依赖）外不联网；测试只连 `127.0.0.1`。

### 1.1 无界面基准 job（`bench-headless`，2026-12-31 `ci/bench-headless`）

`scripts/bench.sh` 的 v2 基准（`docs/bench/REPORT-20261231-benchv2.md`）分为 GUI 场景与无窗口场景。GUI 场景要真实窗口 + 辅助功能授权，不进 CI；**无窗口部分进 CI**：

```bash
# CI 里实际跑的（先 build-app 预构建 release，再 --headless --skip-build --strict）
bash scripts/build-app.sh --variant direct
bash scripts/bench.sh --headless --skip-build --strict --out "$RUNNER_TEMP/bench/bench-headless.json"

# 本地等价复跑（不带 --skip-build 时 bench 自己会先 build-app.sh）
bash scripts/bench.sh --headless --out /tmp/bench-headless.json
```

- `--headless`：只跑无窗口场景 `test_suite`（`scripts/test.sh` 墙钟 + 测试数/失败数）、`self_test`（`build/tRequest.app/Contents/MacOS/tRequest --self-test <临时目录>` ×3：passed/total、peak footprint、RT）、`core_json_200kb`（`bench_micro.swift` 链接 `.build/release/libTRequestCore.a`，200 KB JSON ×15 次中位 ×3 轮：prettyJSON / tokenize / tokenizeRanges / validateJSON / minifyJSON、max RSS）；**不启动 GUI 进程、不需要屏幕解锁 / 辅助功能授权（AX 只做 `AXIsProcessTrusted` 只读查询不弹框）、不读写 `recentProjects`**（JSON 里 `recentProjectsRestored=false` 表示「没碰过」，不是失败）。
- JSON（schemaVersion 2）：`mode: "headless"`；`scenarios` 里 8 个 GUI 场景（`cold_idle` / `open_demo_project` / `send_local_request` / `json_200kb_pretty` / `mode_switch_cycle` / `history_window` / `idle_cpu_10s` / `image_preview_1200x800`）状态 `skipped`、`runs: 0`、note `headless 模式（--headless）：未启动 GUI`；3 个无窗口场景 `ok`（四段口径字段为 `null`，数值在 `tests` / `duration_s` / `passed` / `total` / `footprint_mb` / `rt_ms` / `prettyJSON_ms` … 里）。
- `--strict`（CI 用）：结果写完后检查 JSON —— 任一场景 `status=failed`，或 `--headless` 下 `test_suite` / `self_test` / `core_json_200kb` 不是全 `ok` → 退出码 1。只跑数字、**不设数值硬门槛**（runner 与本机不同尺，先看趋势）；`skipped` 不算失败。不加 `--strict` 时照旧退出 0（保持本机手动跑的口径）。
- job：`runs-on: macos-15-intel`、`timeout-minutes: 20`，与 `test` / `app-build` 并行（互不依赖）；缓存复用 `swift-test-` 前缀 key；步骤 = checkout → 工具链 → 缓存 → `build-app.sh --variant direct` → `bench.sh --headless --skip-build --strict` → 写 `$GITHUB_STEP_SUMMARY`（三个场景的关键数字 + `docs/MEMORY.md` §5.3 第四轮的基线参照，机器不同只看趋势，`if: always()`）→ 上传 artifact `bench-headless`（JSON，保留 14 天，`if: always()`）。job 失败即 workflow 红（`continue-on-error` 不设，作为回归基线；不卡数值阈值，避免 runner 噪声误报）。
- 本地实跑（2026-12-31，worktree `ci/bench-headless` 基于 `6150ef9`，Apple M1 Max / macOS 27.3.1 / Xcode 27；全新 `.build`）：`bench.sh --headless` 总 5 分 16 秒 = `build-app.sh` 170 s + `test.sh` **2073 tests / 132.1 s**（含 debug 全新编译，0 失败，2 个 .xctest 套件）+ `--self-test` 12/12 · footprint **4.56 MB** · RT 48 ms + Core 微基准 `prettyJSON` **31.81 ms** / `tokenize` 20.41 / `tokenizeRanges` 9.84 / `validateJSON` 24.86 / `minifyJSON` 30.18 / max RSS 24.02 MB；`--headless --strict --skip-build`（已构建）约 2 分 20 秒、退出码 0（`严格检查通过：ok=3…skipped=8`）；`recentProjects` 偏好哈希跑前跑后一致。
- 远程实跑（`macos-15-intel` / Xcode 16.4 / Swift 6.1.2，2026-12-31）：
  - run `52916830300`（`ab347bb`，首次带本 job 的 push）：三个 job 并行拿到 runner；本 job 预构建 release 6m37s，进 `bench.sh` 后 `bench_helper` 编译 28s、`test.sh` 跑了 2m49s 时被 `concurrency` 取消（另一线程 push `feat/graphql-tree-del`），不是 job 失败。被取消的这次没来得及写 JSON（`if: always()` 的 summary/upload 步骤仍执行，upload 警告无文件）。
  - run `52918121950`（`7d892e9`，他人 push 的 main 上也带着本 job）：**job 跑完，总 12 分 48 秒**（06:45:41 → 06:58:29）= 预构建 6m44s + `bench.sh --headless --skip-build --strict` 5m37s；artifact `bench-headless`（2,787 B，schemaVersion 2 JSON）上传成功、job summary 步骤成功。**job 结论 failure 来自 `--strict`**：`test_suite` → `scripts/test.sh` exit 1（既有 `ScriptStdlibTests.testCryptoInputAtLimitIsAccepted` 在 x86 runner 上脚本 2,000 ms 超时——同一 run 的 `test` job 也因同一测试红），`--strict` 因此按设计红；`self_test` ok（12/12、footprint **2.32 MB**、peak RSS 7.67 MB、x86_64 / macOS 15.8.3 / 屏幕 1、解锁态）。
  - 远程暴露并修掉的两处 `bench.sh` 兼容问题：（1）Core 微基准原来硬编码 `.build/release/libTRequestCore.a`，在 Xcode 16.4 / Swift 6.1 的 SwiftPM 布局下不存在（`.build/<arch>-apple-macosx/release` 或 `.build/out/Products/Release`）→ 改用 `swift build -c release --show-bin-path` 解析 bin 目录、兼容 `TRequestCore.swiftmodule` 目录/文件与 `Modules/` 子目录，并在 `.build` 下按 `-ipath '*release*'` 兜底找模块 / `libTRequestCore.a`；Swift 6.1 没产出 `.a`（run `52920722329` 实测仍 skipped，`bin_dir=.build/x86_64-apple-macosx/release`）时直接链接 `TRequestCore.build/*.o`（或 `TRequestCore.o`），`-I` 同时给模块容器目录与 bin 目录，失败提示带 `bin_dir` / `module` / link 个数；（2）`test_suite` 的日志解析只认 `Test Suite 'All tests' passed`，测试失败时 `tests/failures` 记为 0 → 同时认 `failed`（失败时也能报出测试数/失败数）。
  - run `52925376794`（`6988295`，含上面的 `bench.sh` 修复；07:42:23 → 07:56:18，job **13 分 55 秒** = 预构建 7m44s + bench 5m28s）：**三个无窗口场景全部跑完**——`test_suite` failed（`tests=2233, failures=2, suites=1, duration_s=277.6`，仍是 `ScriptStdlibTests` 的 2 个失败）、`self_test` **ok**（12/12、footprint 2.35 MB、peak RSS 7.66 MB、RT 74 ms）、`core_json_200kb` **ok**（x86_64 / Swift 6.1：`prettyJSON` 82.12 ms、`tokenize` 52.36、`validateJSON` 67.71、`minifyJSON` 76.61、max RSS 10.8 MB）；8 个 GUI 场景 `skipped`、`recentProjectsRestored=false`、`schemaVersion=2`、`mode=headless`；artifact `bench-headless` 3,664 B 已上传、job summary 正常。`--strict` 输出 `严格检查未通过：test_suite（failed）`（只有这一项）。
  - 注意：主分支并行合入频繁时，`concurrency`（`cancel-in-progress: true`）会把还在跑的 13 分钟 CI 取消——本任务的 run `52916830300` / `52922625636` / `52923829870` 都是被后续 main push 取消的（`cancelled`，不是 job 失败）；要看本 job 的完整结果，选一个 10 分钟内没有别的合入的 main run。
  - 结论：job 本身在 runner 上能完整跑通并产出 JSON/summary/artifact（约 12–14 分钟 < 20 分钟超时，约 2.3 倍余量）；导致 `--strict` 红的 `ScriptStdlibTests.testCryptoInputAtLimitIsAccepted` x86 超时已由 `fix/ci-script-stdlib-timeout` 修掉（见上一条），等 `macos-15-intel` runner 能拿到机时即可确认 `test` 与 `bench-headless` 同时转绿（已确认：后续又修了 §1.2 的 4 个测试，run `52972378449` 三个 job 全绿）。
  - **已修（`fix/ci-script-stdlib-timeout`）**：x86 超时的根因是 4 MiB 摘要字符串输入在 JS 侧逐字节 `utf8Encode` + `hexEncode`（hex 把数据翻倍成 8 MiB）、过桥后原生再 hex 解码，本机 M1 Max 调试构建实测 2.00 s（JS 侧 ~1.45 s + 过桥 / 解码 ~0.55 s，SHA-256 本身 2 ms），x86 runner 上超过默认 2,000 ms 脚本超时。修法：新增 `crypto.digestText` / `crypto.hmacText` 文本直传桥接（utf8 字符串直接过桥，原生 `ScriptStdlib.utf8Input` 转 UTF-8 字节 + 同样的 4 MiB 上限检查），字节 / 其它编码输入仍走 hex 通道；`testCryptoInputAtLimitIsAccepted` / `testCryptoInputLimitRejectsOversizedStrings` 另注入 60 s 脚本超时（`ScriptLimits.default` 2 秒不变）并校验 4 MiB `'a'` 的 SHA-256 值，新 `testCryptoTextPathMatchesCryptoKitForMultibyteText`；详见 CHANGELOG。本机：`testCryptoInputAtLimitIsAccepted` 2.354 s → 0.020 s、`ScriptStdlibTests` 3.43 s → 0.20 s、`bash scripts/test.sh` 2241 项（Core 1582 + App 659，1 项 UploadStreaming phys_footprint 环境相关 skipped）、`bash scripts/bench.sh --headless --skip-build --strict` rc 0（ok=3：`test_suite` 2241 / 106.3 s、`self_test` 12/12、Core 微基准）。
  - 修完后的远端 run：`52931511079`（`54bca07`，2026-12-31 08:28 UTC 触发）**三个 job 排队 15m2s 后 `The job was not acquired by Runner of type hosted even after multiple attempts`**（和上表第 1–5 条同样拿不到机时，不是测试失败）；`gh run rerun` 后再排队仍无 runner。远端 `test` / `bench-headless` 两个 job 的转绿待 runner 恢复后补验（`runs-on` 维持 `macos-15-intel`）。

### 1.2 runner 上 4 个不绿 / 环境相关测试（2026-12-31，`fix/ci-green`，只改测试）

`ScriptStdlibTests` 超时修完（`fix/ci-script-stdlib-timeout`）、runner 机时恢复后，`macos-15-intel` 上的 `test` 与 `bench-headless` 还是红——拿到 runner 的两次 run 逐条查了失败用例，**产品代码没问题，4 个都是测试自己依赖 locale / 真实子进程时序 / hostname / 慢机**：

| run | commit | 结果 | 失败用例（`test job`） |
|---|---|---|---|
| `52949210292` | `c82f3b7` | failure（test + bench-headless） | 2354 tests / 2 failures：`SidebarTreeTests.testRowsAreStableAcrossSections`（locale）、`WatchdogSupportTests.testWatchdogProbeExcludesHelperLikeProcessWithSameExecutablePath`（真实子进程时序） |
| `52965731518` | `4ccd4b7` | failure（test + bench-headless；app-build success） | 2365 tests / 3 断言失败 = 同上 2 个用例（SidebarTree 两条断言 + Watchdog 一条）；`test` 7m17s（`test.sh` 180.0s），bench `--strict` 只挂 `test_suite`（同因） |
| `52968224793` | `be3f70a`（前两条修完） | test failure；bench 被后一次 push 取消 | 2365 tests / 1 failure：`NetworkTLSTests.testMTLSFailsWithoutClientCertificate`（x86 慢机 `TLSServer` 启动超 10s） |
| `52970123733` | `e52c96c`（再修 TLS 超时） | cancelled（#105 的 push 在覆盖率步骤取消） | 单测步骤已 success（6m03s / 2365 项） + lint success + app-build success；bench 在 `bench.sh` 中途被取消 |
| [`52972378449`](https://github.com/gabinlin1990/tRequest/actions/runs/52972378449) | `34d25cb`（含 #105 的 JSON 树改动 + 本修复） | **success（三个 job 全绿）** | — |

修法（4 处都在测试里）：

1. **`SidebarTreeTests.testRowsAreStableAcrossSections`（locale 相关）**：集合名用「甲」「乙」并断言 `甲 < 乙`，但 `ProjectStore.listCollections` 用 `localizedStandardCompare`，顺序随当前 locale 走（本机 zh_CN 甲<乙；runner en_US 实测 `["乙","G","B1","甲","A1"]`，depth 也跟着 `[0,1,2,0,1]`）。改测试名用 ASCII「Alpha」「Beta」（本机用 `-AppleLocale en_US` 跑小样实测 `localizedStandardCompare`：甲/乙 翻转、Alpha<Beta 两种 locale 一致）；这测的是行顺序 / 第二个集合 depth 从 0 起，不是中文排序。同类先例：`ImportExportAppModelTests` 早已只比 Set 不比中文排序。
2. **`WatchdogSupportTests.testWatchdogProbeExcludesHelperLikeProcessWithSameExecutablePath`（真实子进程时序）**：原测复制 `/bin/sh` 到临时目录 + `sh -c 'sleep 30' --settings-helper` 起「同路径的另一个进程」→ 两个坑：`sh` 会立刻 exec 成 `/bin/sleep`（`proc_pidpath` 变 `/bin/sleep`，实测 <15ms），且新版 macOS（27）上复制出来的系统平台二进制一启动就被杀（~20ms SIGKILL）。改成用**当前测试进程自己**当「同路径进程」：读自己的 `proc_pidpath` / `argv`，以 argv 中确实存在的一项为 helper 标志（含 → 不算主进程）、一个不存在的标志（→ 算主进程），另覆盖 hintPid 路径不符走全表扫描 / 无 hintPid / expectedPath 不同 三种情况；不起子进程、不看时钟。标志语义本身仍由 `testWatchdogIgnoresSettingsHelperProcesses`（纯函数）覆盖。
3. **`GitClientTests.testProjectGitignoreExcludesTrequestDirectory`（本机 hostname）**：夹具 `isolatedEnv` 把 `~/.gitconfig` 隔离了（`GIT_CONFIG_GLOBAL=/dev/null`），但 commit 指望 git 按 hostname 自动识别身份 → hostname 是 `bogon` 这类无域名主机时挂「Author identity unknown」（runner 的 hostname 能自动识别，所以远端没红；本机 `scripts/test.sh` 会挂）。给该用例的项目仓库写本地 `user.name` / `user.email`（与 `makeRepo` 一致）。
4. **`NetworkTLSTests` 的 `TLSServer` 启动超时 10s → 30s + 失败重试一次**：x86 runner 首次起 python3 实测 3.7s（本机 <0.3s），那次三 job 并发机器忙（`test.sh` 277.6s，平时 180s），10s 没等到端口 → `testMTLSFailsWithoutClientCertificate` 红（同 run 另 11 个 TLS 用例全过）。改成 `startupTimeout = 30`、失败再试一次；报错文案带「超过 N 秒」。

验证：

- 本机（worktree `fix/ci-green`，macOS 27.3.1 / Xcode 27）：`bash scripts/test.sh` **2365 项 0 失败**（Core 1593 + App 772）；`bash scripts/lint.sh` 严重 0 / 告警 0；`xcodebuild -scheme TRequestApp -destination 'platform=macOS' -derivedDataPath /tmp/... build` **BUILD SUCCEEDED / 0 warning**；NetworkTLSTests 12/12（2.8s）；`SidebarTreeTests` / Watchdog probe 两个用例连续 5 次全过。
- 远端：`52972378449`（`34d25cb`）= **test 12m43s**（`test.sh` **2372 项 0 失败 / 181.7s** + lint + 覆盖率上传 success）、**app-build 9m57s**（direct + store 两变体校验 + artifact）、**bench-headless 14m26s**（预构建 7m11s + `bench.sh --headless --skip-build --strict` 6m50s；输出 `严格检查通过：ok=3（test_suite, self_test, core_json_200kb），skipped=10`；`test_suite` 2372 项 / 0 failures / 362.4s；`self_test` 12/12 · footprint 2.33 MB · peak RSS 7.71 MB；`core_json_200kb` prettyJSON 92.79 ms（min 81.14）/ tokenizeRanges 23.53 ms / max RSS 10.79 MB）。三个 job 全 success = workflow 绿。
- 注意：`concurrency.cancel-in-progress` 期间 #105 连续 push（`4b8a507`、`34d25cb`）把 `52970123733` / `52971622589` 取消过两次——被取消不是失败，看 `test job` 已跑过的 step 结论即可；要拿完整绿 run 需等 main 安静 ~15 分钟。

### GitHub 上首次真跑（2026-12-31，`chore/ci-verify`）

**结论：已真跑绿。** 两个绿 run：① `chore/ci-verify` 的 `workflow_dispatch` run [52839661759](https://github.com/gabinlin1990/tRequest/actions/runs/52839661759)（`a998cb1`）：`test` 10m16s、`app-build` 4m58s；② **合入 `main` 后 push 自动触发的 run [52852425243](https://github.com/gabinlin1990/tRequest/actions/runs/52852425243)（`a1a7196`）**：`test` 12m27s、`app-build` 2m41s，`test.sh` 1799 项 0 失败、`lint.sh` 0 失败 0 告警、覆盖率报告与两个 artifact 均上传——这才是「push 到 main 自动跑」的最终验证。下面是踩过的坑与为 CI 做的兼容改动。

| # | run | 触发 / commit | 结果 | 耗时 | 说明 |
|---|---|---|---|---|---|
| 1 | 52823992922 | push main `41e277b` | ✗ failure（未起跑） | 15m4s | `The job was not acquired by Runner of type hosted even after multiple attempts`（两个 job 都是） |
| 2 | 52828333739 | push main `f2f7bd9` | ✗ failure（未起跑） | 15m2s | 同上 |
| 3 | 52831584741 | push main `c36b639` | ✗ failure（未起跑） | 15m3s | 同上 |
| 4 | 52835199156 | push main `0887299` | ⊘ cancelled（未起跑） | 16m24s | 排队中被下一次 main push（`35f6325`）的 `concurrency` 组取消 |
| 5 | 52837849501 | push main `35f6325`（0.3 文档收尾） | ✗ failure（未起跑） | 15m2s | 同上（这一步尚未带 runner 修复，仍 `macos-15`） |
| — | 52835873851 | 探针（`chore/ci-verify` 临时提交 `ca2c575`，matrix：`macos-15` / `macos-26` / `macos-15-intel` / `xcode-27` 各跑 `sw_vers` + `xcode-select -p`） | 3 个 arm64 标签排队 15 分钟未获得；`macos-15-intel` 1 分钟内拿到 runner、`success` | — | 结论：**arm64 镜像当时容量不足，x86_64 的 `macos-15-intel` 能正常调度** |
| 6 | 52836288652 | 换 `macos-15-intel` 后首次（`85cb411`） | ✗ failure | 8m | 两个 job 都在编译 `RequestEditorView.swift:28` 报 `the compiler is unable to type-check this expression in reasonable time`（Xcode 16.4 / Swift 6.1.2 对 24 个 `.onChange` 串成一条链的 `body` 类型检查超时；本机 Xcode 27 / Swift 6.4 不报错） |
| 7 | 52838274620 | 修 `onChange` 链后（`005e792`） | ✗ failure | 7m | `app-build` ✅（4m58s）；`test` job 的 `test.sh` 编译过了、跑出 1797 项 4 个断言失败（见下） |
| 8 | 52839661759 | 钉死两处断言后（`a998cb1`） | **✓ success** | 10m16s（test）/ 4m58s（app-build） | 全绿，见下 |
| 9 | 52842507712 | 合入 main 后的 push（`ed02a2e`） | ⊘ cancelled（job 超时） | 45m | `app-build` ✅（4m26s）；`test` job 卡在 `NetworkTLSTests`：`Test Suite 'NetworkTLSTests' started`（21:27:47）之后 40 分钟没动静，直到 job 45 分钟 timeout 被取消。根因是既有的 `Process.waitUntilExit()` 偶发不返回（本机 sample 卡住的 xctest：`TLSServer.stop() → terminate → waitUntilExit()`；CI 上卡在 `makeFixture.run()` 的 `waitUntilExit()`）。见下第 4 条修复 |
| 10 | 52852425243 | 修 `NetworkTLSTests` + 超时收紧后再合 main 的 push（`a1a7196`） | **✓ success** | 12m27s（test）/ 2m41s（app-build） | **main 上自动触发的 run 绿**：`test.sh` 1799 项 0 失败（`swift build` 2m15s + `swift test` 2m48s，含 NetworkTLSTests 12 项）、`lint.sh` 2s、`coverage.sh` 5m19s（行 57.77% / 区域 67.45% / 函数 60.16%）；artifact `coverage-report` 259 KB、`tRequest-app` 5.06 MB |

第 4 条的 run 是 `08:37` 左右排队、随后被新 push 取消；第 1–5 条**一次代码都没跑**，纯粹是 arm64 镜像拿不到机器（Annotations 里有 `Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.`）。`gh api repos/gabinlin1990/tRequest/actions/permissions` → `{"enabled":true,"allowed_actions":"all"}`，Actions 权限本身没问题。

#### 为 CI 做的兼容改动（真跑暴露的，都是小改）

1. **`Sources/TRequestApp/RequestEditorView.swift`**：`body` 里 24 个 `.onChange(of:)` 串成一条修饰链，Xcode 16.4 / Swift 6.1.2 类型检查超时。拆成 3 段（`editorLayout` 骨架 → `draftObservedContent`（名称 / 方法 / 模式 / GraphQL 开关）→ `draftGraphQLObservedContent`（GraphQL / URL / 参数 / 头 / 变量），`body` 再挂剩余字段 + `.onAppear`）。行为、顺序完全不变；本机 Xcode 27 编译 + 1797 项测试绿。
2. **`Tests/TRequestAppTests/BodyEditorAppModelTests.swift`**（`testBase64DecodedByteCountMatchesDataDecodingForAssortedInputs`）：原来拿 `Data(base64Encoded:options: [.ignoreUnknownCharacters])?.count` 当参照，但 Foundation 新旧版本对畸形输入结果不同——macOS 27 / Xcode 27：`"YQ==YQ=="`→1、`"YQ==="`→1、`"YQ==YWJj"`→1（补位处停，同本实现）；runner 的 macOS 15.8 / Xcode 16.4：→4 / 0 / 6（补位后还接着吃）。改成固定期望表（按本实现语义钉死：补位处停、有效字符数非 4 倍数算 0）。
3. **`Tests/TRequestAppTests/ImportExportAppModelTests.swift`**（`testOpenAPIImportStagesPreviewThenWritesCollectionsPerTag`）：重开项目后集合顺序断言写死 `["未分组","orders","pets"]`，但 `ProjectStore` 用 `localizedStandardCompare` 排序，中文名位置跟 runner 的 locale 走（本机 zh 在前，runner en 在后）。改成 `Set` 比集合内容。
4. **`Tests/TRequestCoreTests/NetworkTLSTests.swift`：子进程等待改成「轮询 `isRunning` + 超时」，不再调用 `waitUntilExit()`**：
   - 新增 `runSubprocess(executable:arguments:timeout:)`（默认 60 秒）：stdout / stderr 两个管道后台**并发**读完（不会互相等死锁），轮询 `process.isRunning` 等退出，超时 → `terminate()`（SIGTERM → 5 秒后 SIGKILL）→ 抛错。`makeFixture` 的 openssl 调用与 `TLSServer.stop()` 都走它；`TLSServer.init` 超时/失败的路径也走同一个 `terminate`。
   - 为什么要改：老代码 `process.terminate(); process.waitUntilExit()`，偶发在子进程**已经退出**（`ps` 里查不到 python3）之后 `waitUntilExit()` 还永远不返回——本机 2026-12-31 几次 `swift test` 卡死、sample 到的 xctest 就停在 `TLSServer.stop() → waitUntilExit()`，CI 上第 9 条也是卡在同一个调用（夹具建证书时）。
   - 夹具失败时 `requireFixture()` 抛 `XCTSkip` → 整组 TLS 跳过，不会把 CI 挂死；另加 2 个测试：`testRunSubprocessCapturesOutputAndStatus`（正常路径拿 stdout / 退出码）、`testRunSubprocessTimesOutAndTerminatesChild`（`/bin/sleep 30` + 0.5 秒超时 → 终止并抛错，本地实测 0.7 秒返回）。
5. **`.github/workflows/ci.yml`：两个 job 的 `timeout-minutes` 45 → 25**（绿 run 实测 test 10m16s / app-build 4m58s，25 分钟留 2 倍余量；万一再挂住，25 分钟就失败而不是 45 分钟）。

#### runner 上第 8 条（绿）的实测数字

| 项 | runner（macos-15-intel / macOS 15.8.3 / Xcode 16.4 / x86_64） |
|---|---|
| 排队 | 21:04:40 触发 → 21:04:46 起跑（上一次 20:43:44 排队 → 20:46:17 起跑，约 2.5 分钟） |
| `test` job | 10m16s（21:04:46 → 21:15:02）：缓存 1s；`test.sh` 4m56s（`swift build` 1m51s + `swift test` 1m57s，1797 项 0 失败，1 skipped）；`lint.sh` 2s（严重失败 0、告警 0）；`coverage.sh` 4m38s（含重新编译 + 1797 项） |
| `app-build` job | 4m58s（21:04:46 → 21:09:44）：`build-app.sh` 4m24s（release 编译 + 组装 + ad-hoc 签名 + 校验）、产物校验 0s、上传 3s |
| 覆盖率（runner） | 行 **57.77%**（27,370 / 47,375 行，未覆盖 20,005）、区域 67.47%、函数 60.16%；profdata 在 `.build/x86_64-apple-macosx/debug/codecov/default.profdata`；测试二进制 1 个（`tRequestPackageTests`，含 Core + App 两个 target） |
| artifact | `coverage-report` 259 KB（`coverage.txt` / `summary.txt` / `lcov.info`）、`tRequest-app` 5.06 MB（`build/tRequest.app`） |
| 工具链选择 | `test.sh`：`DEVELOPER_DIR=/Applications/Xcode_16.4.app/Contents/Developer`（`xcode-select -p`）；`build-app.sh`：`/Applications/Xcode.app/Contents/Developer`（16.4） |

口径说明：runner 的 47,375 行 / 57.77% 与本机 macOS 27 / Xcode 27 的 45,613 行 / 57.21% **不是同一把尺子**（llvm-cov 版本不同，行统计口径不一样），只看趋势即可，别直接相减比较。

#### 以后怎么查

```bash
gh run list --repo gabinlin1990/tRequest --limit 10                                  # 最近几次 run（queued / in_progress / success / failure）
gh run view <run-id> --repo gabinlin1990/tRequest                                    # job 列表 + annotations（拿不到机时这里会写 not acquired）
gh run view <run-id> --repo gabinlin1990/tRequest --log-failed                       # 失败时只打失败步骤日志
gh api repos/gabinlin1990/tRequest/actions/runs/<run-id>/jobs --jq '.jobs[] | {name,status,conclusion,started_at,completed_at}'
gh run watch <run-id> --repo gabinlin1990/tRequest                                   # 阻塞跟随到结束
```

网页：`https://github.com/gabinlin1990/tRequest/actions`（artifact 在 run 页面底部下载，保留 7 天）。

#### 仍要知道的注意点

- **arm64 镜像可能排队**：`macos-15`（arm64）在 2026-12-31 这次验证里持续 15 分钟拿不到机（GitHub 给的 annotation：`Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.`）。现在用 `macos-15-intel`（x86_64）；如果以后要用 arm64（更接近本机 Apple Silicon），先手动 `workflow_dispatch` 试一次能不能及时拿到机再切，不要直接改回去。
- **runner 的 Xcode 是 16.4（Swift 6.1.2）**，比本机（Xcode 27 / Swift 6.4）旧两代：本地写 SwiftUI 时别把太多 `.onChange` / 修饰符串成一条链（类型检查会超时），测试里也别依赖「当前 Foundation / locale 的具体行为」当参照——这点已踩过（上面 2、3）。
- **`actions/*` 版本**：用 `checkout@v4` / `cache@v4` / `upload-artifact@v4`（Node 20 运行时）；node20 被 runner 弃用后按 GitHub 提示升大版本。
- **`--lcov` 产物大小**：runner 上 `coverage-report` 整包 259 KB（比本机 2.2 MB 小，因 llvm-cov 版本略不同），上传没问题。

## 2. 静态检查 `scripts/lint.sh`

零第三方依赖（bash + 系统 grep / awk / git；有 ruby 或 python3 时顺带校验 workflow YAML）。失败（退出码 1）与告警（不影响退出码）两档；误报可对命中行加 `lint:allow-secret` / `lint:allow-print` / `lint:allow-fatal` 注释豁免。

```bash
bash scripts/lint.sh            # 跑全部检查；退出码 0 = 通过，1 = 有严重项
bash scripts/lint.sh --verbose  # 同义（保留参数）
```

| 检查项 | 档位 | 现状（基线 main `ae9b18b` / 2026-12-31） |
|---|---|---|
| 明文密钥 / 令牌（`git grep` 只扫跟踪文件）：私钥头（`PRIVATE KEY` 块）、GitHub `ghp_`/`gho_`/`ghu_`/`ghs_`/`ghr_`、`github_pat_`、`sk-` 长串、AWS `AKIA…`、Slack `xox…`、Google `AIza…` | ✗ 严重 | 7 类 0 命中 |
| 禁止入库的被跟踪文件：`.env*`（`.env.example`/`.sample`/`.template` 除外）、`secrets.json`、`cookies.json`、`.trequest/`、`*.p8`/`*.p12`/`*.pem`/`*.key`/`*.mobileprovision`、`*.profdata`/`*.profraw`、`appcast-signing-key`、`id_rsa` 等私钥 | ✗ 严重 | 0 个 |
| 工作区里有未跟踪的 `.trequest/` / `secrets.json` / `cookies.json` / `.env` | ! 告警 | 无（有也正常，只提醒别 `git add -f`） |
| 仓库根 `.gitignore` 含 `.trequest/`；`ProjectTemplates.swift` 的默认 `.gitignore` 含 `".trequest/"` | ✗ 严重 | 通过 |
| `Sources/` 里的 `print(`（只豁免：`--self-test` 的 `SelfTestEntry.swift` 里 `print(line)`、`SelfTestRunner.swift` 的默认 `Swift.print($0)` echo、代码生成模板里的字符串字面量） | ✗ 严重 | 0 处未豁免 |
| `Sources/` 里的 `fatalError(`（只允许出现在 `init(coder:)` / `init?(coder:)` 前 3 行内） | ✗ 严重 | 1 处（`CodeTextEditor.swift` `init(coder:)`，已豁免）；其它 0 |
| `TODO` / `FIXME` / `HACK`（`Sources/` + `Tests/`） | ! 告警 | 0 处 |
| `try!` / `as!`（`Sources/`） | ! 告警 | 0 处 |
| `scripts/*.sh` 语法（`bash -n`）与可执行位 | ✗ 严重 | 8 个脚本全部通过、均有可执行位（含 `install.sh` 模板） |
| `.github/workflows/*.yml` YAML 可解析（`ruby -ryaml`，无 ruby 时 python3+yaml）+ 有 `run:` 步骤 + 无硬编码令牌 | ✗ 严重 | `ci.yml` 通过 |

说明：当前基线里 `TODO/FIXME/HACK` 和 `try!`/`as!` 都是 0，所以「风格项只告警」在本轮不会漏报；以后新增会打印位置但不卡 CI，方便渐进清理。

## 3. 覆盖率 `scripts/coverage.sh`

```bash
bash scripts/coverage.sh                 # 跑 swift test --enable-code-coverage → 文本总览 + 最低 15 个文件
bash scripts/coverage.sh --print         # 额外打印逐文件表（138 个源文件）
bash scripts/coverage.sh --min 55        # 总行覆盖率低于 55% → 退出码 1（默认读环境变量 COVERAGE_MIN，未设 = 0 不设门槛）
bash scripts/coverage.sh --lcov          # 额外写 lcov.info（便于给外部覆盖率服务）
bash scripts/coverage.sh --skip-test     # 复用上次 --enable-code-coverage 的 profdata，不重跑测试
bash scripts/coverage.sh --out DIR       # 改输出目录（默认 .build/coverage，在 .build 下已被 .gitignore 忽略）
```

- 流程：`swift test --enable-code-coverage` → 从 `swift test --show-codecov-path`（兼容三种输出：`.profdata` 文件 / `codecov/` 目录 / 目录下的 json，最后兜底 `find .build -name default.profdata`）定位 profdata → 在 `swift build --show-bin-path` 下找 `*.xctest` 测试二进制（`TRequestCoreTests` + `TRequestAppTests`，每个都以 `-object` 传给 `llvm-cov`，少传会漏掉 `TRequestApp` 43 个文件）→ `xcrun llvm-cov report -ignore-filename-regex='(\.build/|/Tests/|checkouts)'`。
- 统计范围：只算 `Sources/TRequestCore`（95 文件）+ `Sources/TRequestApp`（43 文件）；`Tests/`、`AppUpdater`（`.build/checkouts`）不计。
- 产物：`<out>/coverage.txt`（llvm-cov report 全文）、`<out>/summary.txt`（`line_coverage=` / `lines_covered=` / `lines_total=` / `lines_missed=` / `region_coverage=` / `function_coverage=`，机器可读）、可选 `<out>/lcov.info`。**不往仓库目录写报告**（`docs/coverage/` 没有目录）——profdata / 报告都在 `.build/` 下，已被 `.gitignore` 忽略，不会把几十 MB 的 profdata 入库。
- 工具链：与 `test.sh` 相同的 `DEVELOPER_DIR` 探测（CommandLineTools 没有 XCTest 时切 `/Applications/Xcode.app/Contents/Developer`）；用 Xcode 自带的 `llvm-cov`（`xcrun llvm-cov`）。

### 实测基线（本机 main `ae9b18b`，2026-12-31，macOS 27.3.1 arm64 / Xcode 27.3）

| 指标 | 数值 |
|---|---:|
| **行覆盖率** | **57.21%**（26,093–26,094 / 45,613 行；未覆盖 19,519–19,520 行） |
| 区域覆盖率 | 67.24% |
| 函数覆盖率 | 60.02–60.06% |
| 测试 | `swift test --enable-code-coverage` 1717 项全绿（Core 1347 + App 370），耗时约 1 分 41 秒（干净 `.build` 含编译） |
| 统计文件 | 138 个源文件（Core 95 + App 43） |
| 复跑浮动 | 两次完整实跑行覆盖都是 57.21%（26,093 / 26,094 差 1 行）、函数 60.02% vs 60.06%：异步 / 时序相关分支略有浮动，属正常 |
| CI runner（2026-12-31，macos-15-intel / Xcode 16.4） | 行 57.77%（27,370 / 47,375 行）、区域 67.47%、函数 60.16%——llvm-cov 版本不同、行统计口径不同，只跟本机看趋势，别直接相减；详见 §1「GitHub 上首次真跑」 |

为什么只有 57%：`TRequestCore` 逻辑层覆盖不错（多数文件 80–98%），但 `TRequestApp` 的 SwiftUI 视图（`ContentView.swift`、`GitPanelView.swift`、`WebSocketViews.swift`、`Components.swift` 等 15 个文件）没有任何单测实例化，行覆盖为 0%，把总行数拉低了；App 侧可测的逻辑都走 `AppModel` / `*Support.swift`（`AppModel.swift` 79.6%、`AppModel+Git.swift` 95.7%）。所以门槛建议：CI 里默认 `COVERAGE_MIN=0`（只报告）；要卡门槛从实测值下方起步（如 55），并且**只对改动涉及的模块**（Core 逻辑）单独看，别用总行数一刀切。

## 4. 本地复跑（与 CI 等价）

```bash
bash scripts/test.sh                       # 类型检查 + 编译 + 单测（CI test job 第 1 步）
bash scripts/lint.sh                       # 静态检查（CI test job 第 2 步）
bash scripts/coverage.sh                   # 覆盖率（CI test job 第 3 步，非阻塞）
bash scripts/build-app.sh                  # 开发打包（CI app-build job）
bash scripts/bench.sh --headless           # 无界面基准（CI bench-headless job；先 build-app 再跑无窗口三场景，约 5 分钟含全新构建）
bash scripts/bench.sh --headless --skip-build --strict --out /tmp/bench-headless.json   # 已构建时复跑 + 严格退出码
```

本机（锁屏 / 无 GUI 环境，macOS 27.3.1 / Xcode 27.3）验过：`test.sh` 1797 项全绿；`lint.sh` 严重失败 0、告警 0；`coverage.sh --skip-test --lcov` 输出 57.21%（`--min 99` 时退出码 1，门槛生效）；`ruby -ryaml -e 'YAML.load_file(...)' .github/workflows/ci.yml` 可解析。`build-app.sh` 在 GitHub runner 的 `app-build` job 上已实跑成功（本轮本地未重跑）。GitHub 上的首次真跑结果见 §1 末尾「GitHub 上首次真跑」。

一行安装脚本 `scripts/install.sh` 的行为测试也在 `test.sh` 里（`Tests/TRequestAppTests/InstallScriptTests.swift`，21 项）：不联网（下载回退用 PATH 里的假 `curl`）、不写 `/Applications`（`--install-dir` 指向临时目录）、不打开 GUI（`--no-open`），符合 §6 的约定；`make-release.sh` 生成 `build/release/install.sh` 后的断言 / 冒烟安装见 `docs/INSTALL.md`。

## 5. 为什么 release 不在 CI

- `scripts/make-release.sh` 需要 **Apple Development 证书**（Team `47P7D42GZW`，本机钥匙串里的签名身份）和 **appcast Ed25519 私钥**（`~/.config/trequest/appcast-signing-key`，不进仓库）；GH runner 两者都没有，拿不到就会直接失败。
- `scripts/release.sh` 还会 `git push`、打 tag、`gh release create`、可选推 Gitee 镜像——都需要写权限与个人令牌；CI 权限固定 `contents: read`。
- 结论：**发版只在维护者本机跑**（`bash scripts/release.sh --dry-run` 预览 / `bash scripts/release.sh` 真发版，见 `docs/RELEASE.md`）；CI 只保证 `main` 上的提交单测绿、lint 通过、能打出 ad-hoc app 包。等以后要「打 tag 自动出 Release」时再单独设计受保护的发布 workflow（带 secrets、只允许 tag / 手动触发），不在本轮范围。

## 6. 约定（锁屏 / 无 GUI）

- 本仓库的自动化（`test.sh` / `lint.sh` / `coverage.sh` / `build-app.sh` / CI）**一律不启动 GUI、不抢前台、不弹窗**：单测的 HTTP / SSE / WebSocket 测试服务器都只绑 `127.0.0.1`，凭证测试注入内存 key provider（不碰真实 Keychain），`--self-test` 也是无界面模式。
- 任何需要在 CI 里跑的新脚本也要遵守：无窗口、只连回环、退出码 0/1、不写仓库目录（临时产物放 `.build/` 或 `$TMPDIR`）。
