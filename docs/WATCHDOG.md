# 进程守护（主进程异常退出后自动恢复，direct-only）

> 返回 [README](../README.md) · 相关：[分发与双变体](DISTRIBUTION.md) · [架构](ARCHITECTURE.md) · [手动验收](MANUAL-QA.md) · [发版](RELEASE.md)

用户全局规范（2026-12-31）：**常驻 / 桌面类 macOS app 默认开启「主进程异常退出后自动恢复」守护，设置里可关**。
tRequest 的实现照 tShot #135 的调研结论（`~/alma/scratch/resident-watchdog-research/REPORT.md`，方案 B）；
**2026-12-31 起判定 / 状态文件 / LaunchAgent 登记 / 同二进制 watchdog 循环全部改由公共包
[AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) `0.1.0` 提供**（依赖见 `Package.swift`），
tRequest 只留自己的配置值（`TRequestWatchdog`）、进程探测（排除 `--settings-helper`）与主进程薄包装
（`TRequestWatchdogController`）——行为与 #91 内嵌实现等价（配置值见 §1）：

- **只恢复主进程异常退出**：崩溃、`kill -9`、`abort`、任何不走正常退出清理的退出 → 重新冷启动；
- **正常退出不恢复**：⌘Q / 菜单退出 / 更新替换退出 / 关机注销 → 不拉起；
- **只有 direct 变体**（非沙盒、自更新、用户手动安装）：store 变体编译期整块裁掉（无守护代码、无 LaunchAgent plist、无设置项）；
- **默认开**，设置 →「进程守护」里可关；
- **不写常驻轮询 daemon**：用系统 `launchd`（`SMAppService.agent`）管一个**同二进制的 watchdog 模式**进程，应用内登记 / 注销；
- **重启只做普通冷启动**：不恢复未完成的请求、窗口里的草稿、贴图 / 录制等过程状态。

## 1. 组成

| 部分 | 位置 | 作用 |
|---|---|---|
| 公共包（核心） | [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) `0.1.0`（`Package.swift` 依赖 `.package(url: "https://github.com/gabinlin1990/AppWatchdog.git", from: "0.1.0")`，`Package.resolved` 锁 `7cd2c62`） | `WatchdogConfiguration` / `WatchdogPolicy` / `WatchdogStore` / `WatchdogProcessProbe` / `WatchdogAgent` / `WatchdogLoop` / `WatchdogAgentRegistration` / `WatchdogController` / `WatchdogMaintenance`（更新替换前 `launchctl bootout` + 清 running 标记） |
| tRequest 配置值 / 接线 | `Sources/TRequestApp/TRequestWatchdog.swift`、`TRequestWatchdogController.swift`、`TRequestWatchdogProbe.swift`（全部 `#if !TREQUEST_STORE`） | 注入 tRequest 的 `WatchdogConfiguration`（与 #91 等价，见下表）、状态文案（包内不带文案）、排除 `--settings-helper` 的进程探测、主进程薄包装 `TRequestWatchdogController.shared`（包 `WatchdogController` 的唯一入口） |
| 配置值（= #91 常量） | `TRequestWatchdog.configuration` | `bundleIdentifier: io.github.gabinlin1990.trequest`、`executableName: tRequest`、`applicationSupportSubdirectory: tRequest`（沿用旧目录名）、`relaunchGrace: 3.0`、`backoffSequence: []`（= 恒定 3 秒宽限，不启用 2/5/10/30 退避）→ 派生 `label = io.github.gabinlin1990.trequest.watchdog`、`plistName = <label>.plist`、`bundleProgramRelativePath = Contents/MacOS/tRequest`、`agentEnvironmentKey = TREQUEST_WATCHDOG_AGENT`（包按 bundle id 最后一段大写派生）、`enabledDefaultsKey = crashWatchdogEnabled`、`registeredFingerprintDefaultsKey = crashWatchdog.registeredBundleFingerprint`、`tickInterval = 1.0`、`crashWindow = 60`、`maxAbnormalExits = 3` |
| LaunchAgent plist | `Config/io.github.gabinlin1990.trequest.watchdog.plist`（由 AppWatchdog 包的 `Scripts/render-watchdog-plist.sh` 按 `Templates/watchdog.plist.template` 渲染，**不要手改**） → 打包进 `tRequest.app/Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist` | `Label = io.github.gabinlin1990.trequest.watchdog`；`BundleProgram = Contents/MacOS/tRequest`；`EnvironmentVariables = { TREQUEST_WATCHDOG_AGENT = 1 }`（只有这一项）；`RunAtLoad` + `KeepAlive`；`ThrottleInterval = 10`；`LimitLoadToSessionType = Aqua`；`ProcessType = Background`；没有 `ProgramArguments` |
| 守护（watchdog 模式） | 包 `WatchdogAgent` + `WatchdogLoop`；tRequest 入口在 `TRequestLauncher.main()` 最前面（`TRequestWatchdog.agentShouldRun()` → `runAgentAndExit()`） | 同一二进制 + 环境变量 `TREQUEST_WATCHDOG_AGENT=1` 进入，早于 CLI / `--self-test` / `AppDataMigration`；不建 `NSApplication`、不加载 SwiftUI；循环钩子注入 tRequest 的进程探测（排除 `--settings-helper`）与统一日志 `subsystem = io.github.gabinlin1990.trequest, category = Watchdog` |
| 主进程接线 | `TRequestWatchdogController.shared`（薄包装包 `WatchdogController`；状态枚举映射双语文案 + `SettingsWatchdogStatus`） | 启动分两段：`AppDelegate.applicationDidFinishLaunching` 同步**只写 running 标记**（`writeRunningMarkerBeforeFirstFrame()`，~1 ms），首帧之后（主窗口变 key 或 0.5 s 保底，`WatchdogRegistrationDeferral`）再跑 `finishLaunchingRegistration()`（= 包 `WatchdogController.applicationDidFinishLaunching`：清崩溃状态 + 登记 / 刷新 agent）；正常退出删标记 + 注销 agent；设置开关即时生效；`app` 生命周期调用点不变（`applicationDidFinishLaunching` / `applicationWillTerminate`） |
| 设置项 | `Sources/TRequestApp/SettingsView.swift` → 设置「进程守护」分区（跑在 `--settings-helper` 子进程里） | 开关（默认开）+ 说明 + 状态（运行中 / 已关闭 / 需在系统设置允许 / 不支持 / 登记失败）+「上次因连续异常退出已暂停，本次手动启动已清零」提示 |
| 打包 | `scripts/build-app.sh` / `scripts/make-release.sh`（direct 先断言 `Config/<label>.plist` == 包 `render-watchdog-plist.sh` 渲染结果，再拷进 bundle，**在签名之前**；store 断言不存在）、`.github/workflows/ci.yml` | direct 有 plist + 守护入口（`TRequestWatchdog*` 符号 + `Contents/Library/LaunchAgents/` 路径字面量）；store 没有 LaunchAgents 目录、没有 `TRequestWatchdog*` 符号、没有 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字符串 |

## 2. 正常退出 vs 异常退出（怎么区分）

**running 标记**（`running.json`，见 §3）：

- 主进程 `applicationDidFinishLaunching` **同步**写标记（`pid` / `startedAt` / `version`；`writeRunningMarkerBeforeFirstFrame()`，不碰 `SMAppService`）——窗口还没出现进程就被 `kill -9` / 崩溃也照样有标记、能被守护恢复。崩溃计数清零与 LaunchAgent 登记在首帧之后的第二段（见 §5）。
- 正常退出走两条清理路径，**都会删标记**：
  1. `AppDelegate.applicationWillTerminate`（⌘Q / 菜单退出 / 更新替换的 `NSApp.terminate`）→ `WatchdogStore.removeMarkerIfOwned(by: getpid())`；
  2. `atexit` 兜底（`WatchdogController` 里 `atexit(watchdogAtexitCleanup)`）→ 覆盖**不走 `willTerminate` 的裸 `exit(0)`**（例如更新器在 AppTranslocation 只读副本里 `scheduleDetachedOpen` 后直接 `exit(0)`）。
- 删标记按 pid 只删自己的：更新替换时新版已经把自己的 pid 写进同一个标记文件，旧版退出不会删掉新版的标记。
- 异常退出（崩溃 / `kill -9` / 任何不走清理的退出）→ 标记**残留**。

**守护循环**（每 1 秒一跳，包 `WatchdogLoop.tick` → 包 `WatchdogPolicy.evaluate(…, configuration:)`；tRequest 传 `TRequestWatchdog.configuration`）：

| 输入 | 判定 |
|---|---|
| 主进程在跑（`pids` 里有别的进程可执行路径 == 自己的可执行路径；守护自己、以及带 `--settings-helper` 的同路径 helper 排除在外 —— tRequest 注入的 `TRequestWatchdog.probe`） | `.idle`，宽限期起点清零 |
| 没有 running 标记 | `.idle`：上次是正常退出（或从没启动 / 标记被删）→ **不拉起** |
| 标记在 + 主进程不在，宽限期内（首次发现起 `relaunchGrace = 3s`） | `.wait`：观察（覆盖启动竞速 / 更新交接） |
| 标记在 + 主进程不在 + 宽限期满 | 看崩溃窗口（见 §4）：没到上限 → `.relaunch`；到上限 → `.pause` |
| 状态 `paused = true` | `.idle`：等用户手动启动（启动时清零状态） |

**拉起方式**：`/usr/bin/open -g <bundle 路径> --args --watchdog-relaunch`（`Process` 直接传参数数组，不拼 shell）：

- `-g` 不抢焦点（用户可能正在别处打字）；
- `open <app 路径>` 走 LaunchServices 冷启动，跟用户自己点图标一样；
- `--watchdog-relaunch` 让新实例知道「我是守护拉起的」→ **不清零崩溃计数**（否则崩溃循环保护会失效）；手动启动（Finder / `open` / 终端，无此参数）才清零。

**判定主进程是否存在**（包 `WatchdogProcessProbe` + tRequest 的 `TRequestWatchdogProbe`，libproc）：多数跳先用标记里的 pid 做一次 `proc_pidpath` 快速确认（1 次系统调用）；标记 pid 不可用（崩溃后 / 刚启动没写标记）时再 `proc_listallpids` 全量按可执行路径比对。守护与主进程是同一个二进制、同一路径 → 排除自己；helper 子进程与主进程同二进制同路径 → 用 `KERN_PROCARGS2` 读 argv，命令行含 `--settings-helper` 的不算主进程（读不到参数时按主进程算，保守不重复拉起）。

## 3. 文件位置（direct 非沙盒，真实用户目录）

| 文件 | 路径 | 内容 / 谁写 |
|---|---|---|
| running 标记 | `~/Library/Application Support/tRequest/watchdog/running.json` | `{ schemaVersion: 1, pid, startedAt, version }`；主进程启动写、正常退出删（0600） |
| 状态文件 | `~/Library/Application Support/tRequest/watchdog/state.json` | `{ schemaVersion, abnormalExits: [unix 秒…], paused, pausedAt, lastRelaunchAt, relaunchCount }`；守护写，**手动启动主进程 / 关闭守护时删除（清零）**（0600） |
| LaunchAgent | `~/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist`（由 `SMAppService.agent` 按 bundle 内的 plist 维护登记项，不在 bundle 外手写） | `launchctl print gui/$UID/io.github.gabinlin1990.trequest.watchdog` 可查 |
| 日志 | 统一日志 `subsystem = io.github.gabinlin1990.trequest`，`category = Watchdog` | 守护启动 / 每次拉起 / 暂停 / 失败（`log stream --predicate 'category == "Watchdog"'` 或 `log show --predicate 'category == "Watchdog"'`） |

坏文件 / 缺字段 / 未知字段一律容错：标记读不出当没有标记（不拉起）；状态读不出当默认状态（零计数、未暂停），不崩。

## 4. 退避 / 崩溃循环上限 / 清零

- **宽限期**：发现「主进程不在 + 标记残留」后等 **3 秒**（`TRequestWatchdog.configuration.relaunchGrace = 3.0`，`backoffSequence = []` → 包 `effectiveBackoffSequence = [3.0]`、每次 `relaunchWait == 3.0`，与 #91 恒定宽限等价）才拉起 → 实际 `kill -9` 后约 3–4 秒看到新进程。
- **崩溃循环上限**：**60 秒窗口内异常退出达到 3 次**（包 `WatchdogConfiguration.crashWindow = 60` / `maxAbnormalExits = 3`）→ 这次**不再拉起**，状态写 `paused = true`（`pausedAt`），日志记一条。即：第 1 次、第 2 次异常退出后自动拉起；第 3 次起暂停（第 4 次当然也不会拉起）。
- **窗口滑出**：稳定运行超过 60 秒后再崩，旧记录滑出窗口 → 重新从第 1 次算，照常拉起（`relaunchCount` 累计不清零，仅诊断）。
- **清零**：**下次手动启动**主进程（Finder / `open` / 终端，不带 `--watchdog-relaunch`）→ 状态文件删除（计数与暂停清零）、设置页「进程守护」区提示「上次因多次异常退出已暂停自动恢复；本次手动启动已清零并重新启用」，之后照常守护。
- 拉起命令失败（`open` 非 0）→ 标记写回去，下一个宽限期后重试；每次重试同样计入异常退出次数（到上限同样暂停）。

## 5. 登记 / 注销（`SMAppService.agent`）

- 常量：`TRequestWatchdog.plistName = io.github.gabinlin1990.trequest.watchdog.plist`（= 包 `configuration.plistName`；`SMAppService.agent(plistName:)` 认 bundle 里的 `Contents/Library/LaunchAgents/<name>`）。
- **启动**（仅 `#if !TREQUEST_STORE`，分两段——2026-12-31 r5 把同步 XPC 挪出启动关键路径；冷启打点实测 `applicationDidFinishLaunching` 里的 watchdog 段 21–45 ms（`.alreadyRegistered` 21–33 ms、重建后首次登记 43 ms））：
  1. **关键路径第一段**（`AppDelegate.applicationDidFinishLaunching` 同步）：`TRequestWatchdogController.writeRunningMarkerBeforeFirstFrame()` —— 开关开 + 打包 `.app` 时只写 running 标记（一次原子文件写）；不登记、不清崩溃状态、不改 `status`。
  2. **首帧之后第二段**（`WatchdogRegistrationDeferral`：主窗口 `NSWindow.didBecomeKeyNotification` 或 0.5 s 保底计时器谁先到谁触发、只触发一次）→ `finishLaunchingRegistration()` = 包 `WatchdogController.applicationDidFinishLaunching()`：
  - 开关开 → 写标记（幂等）、手动启动清零状态、包 `WatchdogAgentRegistration.ensureRegistered(fingerprint:)`：
    - `.notRegistered` → `register()`；
    - `.enabled` 且记录的登记指纹（`UserDefaults` 键 `crashWatchdog.registeredBundleFingerprint`，= bundle 版本 + 主可执行文件大小 + 修改时间）== 当前指纹 → 跳过；
    - `.enabled` 但指纹变了（**更新替换**版本变了，或本地重新构建同版本二进制）→ 先 `unregister()` 再 `register()`（Apple 要求：app 更新了 plist 或可执行文件后必须重新登记；实测 ad-hoc 包换了二进制后旧登记会让 launchd 以 `EX_CONFIG 78` 拒绝拉起，重新登记即可恢复）；
    - `.requiresApproval`（用户在「系统设置 → 通用 → 登录项与扩展」把 tRequest 后台运行关了）→ 不重复 register，设置页提示；
    - 失败 → 状态显示「登记失败：<原因>」（例如 ad-hoc 签名被拒），不影响 App 正常使用。
  - 开关关 → 注销 agent、删自己的标记（若恰好有）。
- **正常退出**（`applicationWillTerminate`）：删自己的标记；若**没有别的同可执行路径主进程在跑**（即不是更新替换交接）→ `unregister()`（正在跑的守护被系统停掉，不留后台进程）；更新替换时新版已经在跑 → **跳过注销**（新版接管）。
- **设置开关**：关 → 写偏好 `crashWatchdogEnabled = false`、注销 agent、删标记、清状态；开 → 写偏好、写标记、确保登记。
- `isSupported`（包 `WatchdogAgentRegistration.isSupported`）：只有「打包成 `.app` 且 bundle 内有 LaunchAgents plist」才可能登记；测试 runner / 裸可执行文件 / store 变体 → `false`（所有 `SMAppService` 调用跳过，不抛错；包 `WatchdogController` 的启动 / 开关路径在 unsupported 时**不写标记、不清状态、不登记**，而 #91 内嵌版在裸可执行文件里仍会写标记——打包后的 direct `.app` 行为不变）。

## 6. 更新替换的坑与处理

| 场景 | 旧版退出方式 | 处理 |
|---|---|---|
| 正常自更新（新版先起、确认后旧版 `NSApp.terminate`） | `applicationWillTerminate` | 新版启动时已写自己的标记（pid 新）；旧版按 pid 删不到新版的标记；旧版看到同路径主进程在跑 → 不注销 agent；新版启动时发现登记指纹变了 → `unregister → register` 换到新二进制 |
| 更新器在 AppTranslocation 只读副本里退出 | 0.3 秒后**直接 `exit(0)`**，不走 `willTerminate` | `atexit` 兜底删标记 → 守护不误判；新版 2 秒后由 `open` 拉起，宽限期 3 秒内没人拉起旧版 |
| 新版启动中（旧版刚退） | — | 守护看到同路径主进程在跑 → `.idle`；宽限期兜底 |
| 更新失败回滚旧版 | 旧版继续跑 / 被重新打开 | 照常守护（登记版本可能又被换回旧版 → 再 `unregister → register`） |
| 重跑一行安装脚本 `install.sh` 覆盖安装（`docs/INSTALL.md`） | 只对从目标路径启动的进程发 `SIGTERM`（不走 `willTerminate`，标记会残留） | **顺序固定**：① `launchctl bootout gui/$(id -u)/io.github.gabinlin1990.trequest.watchdog >/dev/null 2>&1 \|\| true`（把 agent 从当前登录会话卸载；未登记 / 失败不中断）→ ② `SIGTERM` 旧进程 → ③ 兜底清残留 `running.json`（只删 pid 属于旧进程或 pid 已死的；别的活 pid / `state.json` 不碰；文件不存在 = 正常退出已删 → 静默）→ ④ 同卷暂存新版本 → ⑤ 旧版 `mv` 同卷备份 → ⑥ `mv` 暂存的新版到 `tRequest.app`（同卷 rename 原子；失败 → 回滚）→ ⑦ 清 quarantine → `open`。新 app 启动后自己重新 `register()` 并加载守护。`--install-dir` 指到没有 `tRequest.app` 的新目录时不 bootout / 不结束任何进程（按可执行路径匹配） |

### 6.1 应用内自更新替换前停守护（由 AppUpdater 0.2.0 负责，tRequest 已接上）

- 替换前先停守护 agent（`launchctl bootout`）+ 清旧主进程 `running.json` 是自更新路径的标准做法：旧版被移走、新版还没起来的那段窗口里 agent 不应再把 app 拉起 / 记异常退出。
- **分工**：这段逻辑**不散在各 app 自己的更新代码里**。公共包 **AppWatchdog** 提供 `WatchdogMaintenance.prepareForReplacement`；**AppUpdater `0.2.0` 依赖 AppWatchdog `0.1.0`**，在 `UpdateSession.install` / `rollback` 里自动调用（`AppWatchdogReplacementHandler`：`launchctl bootout gui/<uid>/<label>` + 只删 owner pid == `runningPID` 或 owner 已死的 `running.json`，`state.json` 不碰；目标 bundle 没有 `Contents/Library/LaunchAgents/*.watchdog.plist` 时纯 no-op）。
- **tRequest 现状**：`Package.swift` 锁定 `AppUpdater` **`0.2.0`**（`exact: "0.2.0"`，`Package.resolved` 锁 `8e89002`）；`Sources/TRequestApp/UpdateSupport.swift` 的 `makeConfiguration()` 显式设置
  `preparesWatchdogForReplacement = true`（默认也是 true，这里写明意图）与
  `restoreWatchdogAfterFailedReplacement = { Task { @MainActor in TRequestWatchdogController.shared.refreshRegistrationStatus() } }`
  （安装 / 回滚失败后旧版继续运行 → 重新登记守护 + 刷新状态）。`UpdateSession.install` 的 `runningPID` 用默认 `getpid()`（`UpdaterController` 内部走它）。
- 替换成功后由新 app 自己启动时 `applicationDidFinishLaunching` 按新指纹 `ensureRegistered`（指纹变了 → `unregister → register` 换到新二进制）；旧版 `willTerminate` 看到标记是另一个主进程的 pid → 不注销 agent；`atexit` 兜底覆盖裸 `exit(0)`。
- `install.sh` 覆盖安装（上面的 shell 路径）**不依赖 AppUpdater**，脚本自己先 `launchctl bootout` 再动文件，已在本仓库实现 + 测试覆盖（`WATCHDOG_LABEL` / `running.json` 路径与包派生值一致由测试校验）。

## 7. 明确不做 / 局限

- **不恢复进行中的操作**：重启就是普通冷启动（主窗口、已持久化的偏好 / 项目 / 最近项目 / 打开过的项目状态是磁盘上的，跟手动重开一样）；未保存的草稿、正在发送的请求、SSE / WebSocket 连接、Runner 运行等**不恢复、不重放**。
- **不做 helper / 子进程级守护**：tRequest 没有常驻 helper；CLI / `--self-test` 在入口直接退出（不写标记、不登记、不走守护）。设置窗的 `--settings-helper` 子进程也**不守护**：它不写 running 标记、不登记 LaunchAgent，主进程一死它就读到 stdin EOF 退出；反过来 `WatchdogProcessProbe.isRunning` 用 argv（`KERN_PROCARGS2`）排除带 `--settings-helper` 的进程（同二进制同可执行路径，不算「主进程在跑」），所以「主进程崩了但设置窗还开着」不会被误判成主进程在跑。详见 `docs/SETTINGS-HELPER.md` §7。
- **`kill -9` / 活动监视器「强制退出」会被当成异常退出**并拉起（这是设计定义内）；不想被拉起：菜单退出（⌘Q），或设置里关掉「异常退出后自动重新打开」。
- **只 direct 变体**：store 变体没有守护、没有 LaunchAgent、没有设置项（`#if !TREQUEST_STORE` 编译期裁剪；打包脚本断言 store 包无 `Library/LaunchAgents`、无 tRequest 自己的 `TRequestWatchdog*` 符号、无 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字符串）。
  注：SwiftPM 会把依赖包（AppWatchdog / AppUpdaterCore）的模块元数据静态链进 store 二进制（未引用的包类型也留元数据符号，与 AppUpdaterCore 同等待遇）；包内不含 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字面量（由宿主配置在运行时派生），所以字符串断言仍能守住 store 裁剪。
- **会话级**：登记只在「本次运行」期间有效（正常退出会注销）；不开机自启也不会跨登录残留。主进程在启动极早期就崩（`applicationDidFinishLaunching` 写标记之前）不会触发拉起（没有标记 = 视为干净状态），这是留白。
- **开发机 / ad-hoc 副本**：`build-app.sh` 的 ad-hoc 包与同一 bundle id 的其它副本（release / store / 另一个 worktree 的 build）并存时，macOS BTM 可能拒绝再次登记（`Register rejected by BTM`，cdhash 约束对不上）；重建后的 ad-hoc 包首次登记也可能被 launchd 以 `OS_REASON_CODESIGNING` 拒掉首跳，正常退出再打开一次恢复。Apple Development 签名的发布包 requirement 是证书 CN + `anchor apple generic`（与版本无关），正常单副本安装不受影响。详见 §12。
- **卸载残留**：直接把 app 拖进废纸篓而未先正常退出，系统「登录项与扩展」里可能留一条失效的 tRequest 后台项，可在系统设置里手动移除；重装后正常退出一次也会注销。

## 8. 设置项

设置（⌘,）→ **进程守护**（direct 变体才有；设置窗跑在 `--settings-helper` 子进程里，开关注的是 `setWatchdog` 事件 → 主进程 `WatchdogController.setEnabled` 登记 / 注销 → 推回状态，见 `docs/SETTINGS-HELPER.md` §4）：

- Toggle：**异常退出后自动重新打开**（`Reopen automatically after an unexpected exit`），默认开（`UserDefaults` 键 `crashWatchdogEnabled`，缺键 / 脏值按开）。
- 说明：开启后由系统后台（launchd）看守：应用崩溃或被强制退出时自动重新打开；正常退出（⌘Q）、更新替换与关机 / 注销不会触发。重新打开只做普通冷启动，不恢复未完成的请求。
- 状态：`运行中（系统后台已登记）` / `已关闭` / `需在「系统设置 → 通用 → 登录项与扩展」允许 tRequest 在后台运行` / `当前构建不支持（需为打包后的 .app）` / `登记失败：<原因>`。
- 若上次是被暂停的（多次异常退出）且这次是手动启动：多一行「上次因多次异常退出已暂停自动恢复；本次手动启动已清零并重新启用。」

## 9. 怎么关闭 / 彻底停掉

- 只想这次不被拉起：⌘Q 正常退出（不会拉回），或活动监视器里「退出」正常退出；`kill -9` 会被拉起。
- 长期关闭：设置 → 进程守护 → 关掉开关（即时注销 LaunchAgent，`launchctl print gui/$UID/io.github.gabinlin1990.trequest.watchdog` 查不到）。
- 手动清理（异常残留时）：`launchctl bootout gui/$UID/io.github.gabinlin1990.trequest.watchdog`（或删除
  `~/Library/Application Support/tRequest/watchdog/` 下的 `running.json` / `state.json`）。

## 10. 内存 / 常驻影响

- 开启时多一个**轻量守护进程**（同二进制跑 watchdog 模式，不初始化 AppKit / SwiftUI，只 Foundation + libproc）：1 秒一跳，正常跳只做 1 次 `proc_pidpath`（标记里的 pid 命中即返回）；主进程不在 / 没标记时每跳做 `usleep(1s)`。实测驻留见 CHANGELOG（约 15–25 MB 量级，CPU 接近 0）；**不随主进程常驻内存增加**（主进程里只是写 / 删一个小 JSON 文件）。
- 正常退出（⌘Q）后守护被注销，不占任何常驻内存。
- 标了 `ProcessType = Background`（系统按后台任务调度，不抢前台资源）。

## 11. 测试

- tRequest 侧（迁到 AppWatchdog 包后）：`Tests/TRequestAppTests/WatchdogSupportTests.swift`（37 项）——
  配置值与 #91 一致（label / plist 名 / 环境变量 / 偏好键 / 恒定 3 秒宽限 = `backoffSequence: []` / 崩溃窗口与上限 / 默认目录路径）；
  `Config/<label>.plist` 字段断言 + **与包 `Scripts/render-watchdog-plist.sh` 渲染结果逐字节一致**（检出目录不存在时跳过）；
  包策略在 tRequest 配置下的语义（idle / 3 秒 wait→relaunch / 60 秒 3 次 pause / 窗口滑出重新计数 / 交接判断）；
  主进程生命周期（启动写标记、手动启动清零 + 暂停提示、守护拉起保留计数、关着不写标记、开关切换、正常退出删标记清状态、更新交接不删新版标记）；
  注入假 LaunchAgent 服务测登记与状态映射（登记 / 已登记跳过 / 指纹变化先注销再登记 / 失败 `failed` + detail / `requiresApproval` → 设置 helper 的 `SettingsWatchdogStatus` 与双语文案）；
  非 `.app`（不支持登记）不写标记、状态 `unsupported`；
  进程探测排除 `--settings-helper`（纯函数 + 真进程：临时复制 `/bin/sh` 起带 `--settings-helper` 的同路径进程）；
  守护入口在 CLI / self-test / helper 之后且 store 裁剪、守护源码 store 守卫、旧内嵌文件已删除、
  `build-app.sh` / `make-release.sh` / `ci.yml` / `install.sh` 的 plist 渲染校验、字段断言与 label / 路径一致性；
  更新器 `UpdateSupport` 接上 `preparesWatchdogForReplacement` / `restoreWatchdogAfterFailedReplacement`。
- 包的自身单测在 https://github.com/gabinlin1990/AppWatchdog（90 项：Policy / Store / AgentLoop / Registration / Controller / PlistTemplate / Maintenance），
  tRequest 不再重复内嵌一份；原 `Tests/TRequestCoreTests/ProcessWatchdogTests.swift`（19 项）已随内嵌实现删除。
- 打包断言：`scripts/build-app.sh` / `scripts/make-release.sh`（direct：Config plist 与包渲染结果一致、bundle 内有 LaunchAgent plist、Label / BundleProgram / EnvironmentVariables 只有 `TREQUEST_WATCHDOG_AGENT=1` / RunAtLoad / KeepAlive / ThrottleInterval 10 / LimitLoadToSessionType Aqua / ProcessType Background / 无 ProgramArguments、二进制含 `TRequestWatchdog*` 符号与 `Contents/Library/LaunchAgents/` 路径；store：无 `Library/LaunchAgents`、无 `TRequestWatchdog*` 符号、无 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字符串）。
- 真机验收条目见 `docs/MANUAL-QA.md` 的「AA. 进程守护」一节；2026-12-31 迁移轮实测记录见 §12.1。

## 12. 实测记录（2026-12-31，Asia/Shanghai，屏幕解锁期间）

环境：macOS 27.3.1；`bash scripts/build-app.sh --variant direct` 的 ad-hoc 包（worktree `feat/resident-watchdog`）与 `make-release.sh --variant direct` 的 Apple Development 签名包。

- **首次启动**：写 `running.json`（pid / startedAt / version）；`SMAppService.agent` 登记成功（`launchctl print gui/$UID/io.github.gabinlin1990.trequest.watchdog` → `state = running`、`runs = 1`、`pid = …`）；守护进程跑同一二进制（`Contents/MacOS/tRequest`，启动带 `TREQUEST_WATCHDOG_AGENT=1`），**RSS ≈ 12.3–12.9 MB、CPU 0–0.5%**（`ps` 10 秒采样，1 秒一跳）；`launchctl list | grep -i trequest` 只有 1 条 `io.github.gabinlin1990.trequest.watchdog`。
- **`kill -9 <主进程>`**：**+4~5 秒** 出现新主进程（pid 变、带 `--watchdog-relaunch` 参数、正常出窗口 RSS ~100 MB）；`running.json` 更新为新 pid；`state.json` `abnormalExits` +1、`relaunchCount` +1；守护还是同一个进程（不重启、不叠加）；`pgrep` 只有一个主进程。
- **崩溃循环**：60 秒内第 2 次 `kill -9` → 仍 +4~5 秒拉起；第 3 次 `kill -9` → `state.json` `paused = true`、`pausedAt` 记时、`abnormalExits` 3 条、`relaunchCount` 2，等 10 秒**不再拉起**（守护进程仍在、`.idle`）。
- **手动启动清零**：`open <app>`（不带 `--watchdog-relaunch`）→ `state.json` 被删（清零）；再 `kill -9` → 又能拉起（`state.json` 重新从 1 条记起）。
- **关开关**：`crashWatchdogEnabled = false` 后启动 → 不写标记、不登记（`launchctl list` 无 job、无守护进程），`kill -9` 等 9 秒无拉起。
- **正常退出**：⌘Q / `osascript -e 'tell application id "io.github.gabinlin1990.trequest" to quit'` → 进程消失后 10 秒不再出现；`launchctl list` 无 `watchdog` job、守护进程消失（注销生效）、`running.json` / `state.json` 删除、`crashWatchdog.registeredBundleFingerprint` 记录清掉。
- **踩到并修掉的坑**（#91 内嵌实现时在 `WatchdogAgent.swift` / `WatchdogController.swift` 里；迁到 AppWatchdog 包后等价逻辑与包内单测仍在：`WatchdogLoop.relaunchRequest` 去环境变量 / 每跳重读 state / `isHandoffToAnotherInstance` / 指纹重登记 / 退出清 state）：
  1. 守护用 `open -g <app> --args --watchdog-relaunch` 拉起主进程时继承了守护自己的环境变量 `TREQUEST_WATCHDOG_AGENT=1` → 新实例又进守护模式（无窗口、不写标记、不注册）→ 拉起前从 `Process.environment` 去掉该变量，且 `shouldRun` 对带 `--watchdog-relaunch` 的进程返回 false。
  2. 守护循环把 `paused` 缓存在内存里 → 手动启动清零磁盘状态后仍不拉起 → 改成每跳从磁盘重读 `state.json`。
  3. 正常退出时用「同可执行路径的别的进程在跑」判更新交接 → 守护自己与主进程同路径，永远误判成交接而跳过注销 → 改成看 running 标记 pid 是不是另一个主进程（`isHandoffToAnotherInstance`，并 `hintPid` 校验那个 pid 真在跑）。
  4. 登记只记版本号：本地重新构建同版本二进制后，旧 LaunchAgent 登记的代码签名约束（ad-hoc 包按 cdhash）对不上 → launchd 拒拉起（`OS_REASON_CODESIGNING` / 退出码 `78 EX_CONFIG`）→ 改记「登记指纹 = 版本 + 可执行文件大小 + 修改时间」，变了就 `unregister → register`。
  5. 正常退出时清掉 `state.json`（崩溃计数 / 暂停）。
- **开发机限制（ad-hoc 包 / 多副本）**：`build-app.sh` 的 ad-hoc 开发包第一次登记后，如果**同一个 bundle id 有多份拷贝**（main/worktree 的 `build/tRequest.app`、`build/release/tRequest.app`、`build/store-release/tRequest.app` 等）或重建后二进制换了，BTM（BackgroundTaskManagement）可能拒绝再次登记（日志 `Register of <private> rejected by BTM` / `validateRequirement: requirement=cdhash H"…" status=-67050`）；重新构建的 ad-hoc 包首次注册也可能被 launchd 以 `OS_REASON_CODESIGNING` 拒掉首跳，**正常退出再打开一次**即恢复（BTM 记录按 URL 绑定）。Apple Development 签名的发布包 designated requirement 是证书 CN + `anchor apple generic`（与版本 / 构建无关），正常单副本安装不受影响；换 bundle id 的签名副本首次注册一次成功、`kill -9` 正常拉起。要清掉本机被 ad-hoc 注册占住的 BTM 记录只能 `sfltool resetbtm`（重置所有后台项）——**本轮决定不跑**（系统级副作用）；真机 e2e 已用换 bundle id 的 Apple Development 签名副本证明「签名版首次登记 → 守护运行 → `kill -9` 拉起」机制，**完整真机复验留待干净机器或签名版单副本安装后补**（`docs/ROADMAP.md` 遗留）。

### 12.1 迁移到 AppWatchdog 包后的真机复验（2026-12-31 #101，Asia/Shanghai，屏幕解锁）

环境：macOS 27.3.1；本页测试用的 app = `bash scripts/make-release.sh --variant direct` 产物（Apple Development 签名、Hardened Runtime、bundle 内 plist 由包脚本渲染）；
由于同一 bundle id 已有 BTM 登记项且是 worktree 副本，`SMAppService.agent.register()` 返回 **`Operation not permitted`**（设置页显示「登记失败：未能完成该操作。Operation not permitted」——本机 BTM 多副本限制，与 #91 / #99 记录一致，不跑 `sfltool resetbtm`）。
因此用**手动起守护模式进程**（`TREQUEST_WATCHDOG_AGENT=1 <app>/Contents/MacOS/tRequest &`，等价 launchd 拉起的同一二进制 watchdog 模式，走包 `WatchdogAgent.runAndExit()` + 注入的 `TRequestWatchdog.probe`）验证机制：

- 启动写 `running.json`（pid / version `0.1.0 (1)` / startedAt），开关默认开；状态显示「登记失败：…」（非 `.app` 或 BTM 拒登记时不影响其它功能）。
- `kill -9` 主进程 → **~4 秒**（3 秒宽限 + 1 秒 tick + open）出现新主进程，带 `--watchdog-relaunch`；`state.json` `abnormalExits` 1 条、`relaunchCount` 1；`running.json` 换新 pid；守护进程不重启。
- 第 2 次 `kill -9` → ~4 秒拉起；第 3 次 `kill -9` → `paused = true`、`abnormalExits` 3 条、`relaunchCount` 2，等 10 秒**不拉起**（守护仍 `.idle`）。
- 手动 `open <app>`（不带 `--watchdog-relaunch`）→ `state.json` 被删（清零）；再 `kill -9` → 又能拉起（`relaunchCount` 重新从 1 记）。
- 正常退出（菜单「退出tRequest」）→ 进程消失、6 秒后不拉起、守护目录被清空（`running.json` / `state.json` 都没了）、守护进程仍在（手动 agent）但 `.idle`。
- 设置开关（helper 窗口里点「异常退出后自动重新打开」）→ 关：主进程立刻删 `running.json`、清 `state.json`、状态变「已关闭」，`kill -9` 等 7 秒**不拉起**；再开：立刻写回 `running.json`（pid = 当前主进程），`kill -9` → ~4 秒拉起。偏好 `crashWatchdogEnabled` 落盘（关 false / 开 true）。
- helper 排除：设置窗开着（helper 与主进程同二进制同路径）时 `kill -9` 主进程 → helper 读到 stdin EOF 立刻退出（无孤儿），守护仍 ~3 秒拉起新主进程（没有被「同路径 helper 还活着」误判）。
- 设置 helper（AppHelper 版）实测：⌘, → 子进程 `--settings-helper`（ppid = 主进程）出现；切语言（跟随系统 → English → 简体中文）helper 界面与主窗口/菜单立即跟着变、偏好 `appLanguage` 落盘；关窗 helper 消失；3 轮开/关循环每次新 pid、无残留、主进程 RSS 123.3–123.5 MB 不涨（helper 进程自身 RSS ~92–94 MB，关窗即归还）；已开再点菜单不重拉（同 pid、数量 1）。
- store 变体（`build-app.sh --variant store` 产物）实测：⌘, 同样拉起 `--settings-helper`（ppid = 主进程）；设置窗只有 语言 / 请求 / 编辑器 / Cookie / 网络 / 关于（**无进程守护、无更新**，关于里 `TRequestVariant = store`）；关窗 helper 消失；无 LaunchAgent job。
- **真实 `SMAppService.agent` 登记 → launchd 拉起**（main 构建路径 `~/Projects/mac/tRequest/build/tRequest.app`，ad-hoc，合并 d3dbcc9 后重建）：
  - 该路径已有旧版登记记录 → 重建后的首次启动 `register()` 成功（`launchctl list` 出现 `io.github.gabinlin1990.trequest.watchdog`）、登记指纹更新为 `0.1.0 (1)|<size>|<mtime>`，但 ad-hoc 新二进制**首跳 launchd 以 `EX_CONFIG 78` 拒拉起**（#91 已知：`runs=2, last exit code=78`） → 正常退出再打开一次 → **`state = running`、`pid = …`、`runs = 1`**，设置页状态「运行中（系统后台已登记）」。
  - `kill -9 <主进程>` → **~4 秒**出现新主进程（`--watchdog-relaunch`，pid 变、parent launchd）；`state.json` `abnormalExits` +1、`relaunchCount` +1；守护仍是同一个 launchd job（不重启）；守护进程 **RSS 12.5–12.9 MB**（同二进制 watchdog 模式，无 AppKit）。
  - 正常退出（菜单「退出tRequest」）→ 6 秒内不再拉起，`launchctl list` 无 `watchdog` job，`~/Library/Application Support/tRequest/watchdog/` 清空（`running.json` / `state.json` 都没了），登记指纹清掉；随后 `open build/tRequest.app` 重新登记 → `state = running` 立即恢复。
  - worktree / `build/release` 副本（同一 bundle id 的另一份拷贝）登记仍会被 BTM 以 `Operation not permitted` 拒绝（多副本限制，见上）；main 路径这次验证说明：**干净单副本（或已有 BTM 记录的发布路径）上 `SMAppService.agent` → launchd 拉起整条链路正常**。

### 12.2 BTM 残留用 resetbtm 清除后，发布包守护登记复验通过（2027-01-01，Asia/Shanghai）

- 现象：`/Applications/tRequest.app`（0.1.1 build 2，Apple Development 签名 direct 发布包）的 `SMAppService.agent.register()` 被 BTM 拒（`Register error: 1`，BTM 日志 `validateRequirement … cdhash … status=-67050`）；`sfltool dumpbtm` 里 tRequest 有 2 条旧登记，URL 都指向早先 ad-hoc 开发包 `build/tRequest.app`（`2.io.github.gabinlin1990.trequest` + agent `8.io.github.gabinlin1990.trequest.watchdog`）。
- 处理：管理员授权跑 `sfltool resetbtm`（重置本机**全部**后台项——同机 tShot 等其它 app 的登记也被清掉，它们下次启动会自己重新登记）；重置**立即生效，无需注销**。`sfltool dumpbtm` 里 tRequest 条目从 2 → 0。注：`osascript … with administrator privileges` 里直接跑 `sfltool resetbtm` 会报 `errAuthorizationInteractionNotAllowed`，要在 Terminal 里跑让它弹自己的授权框。
- 复验（干净 BTM 上重开 `/Applications/tRequest.app`）：app 日志 `[com.apple.libxpc.SMAppService:all] Register (<private>) error: 0`；`launchctl print gui/$UID/io.github.gabinlin1990.trequest.watchdog` → `state = running`、`runs = 1`、`pid = <agent pid>`；agent 进程在（`Contents/MacOS/tRequest`，环境 `TREQUEST_WATCHDOG_AGENT=1`）；`dumpbtm` 新条目 `2.io.github.gabinlin1990.trequest`（`/Applications/tRequest.app`，Developer Name 嘉斌 林，Team 47P7D42GZW）+ agent `8.io.github.gabinlin1990.trequest.watchdog`（`Disposition: [enabled, allowed, not notified]`）；`running.json` pid = 主进程。
- `kill -9 <主进程>` → **4.6 秒**拉起新主进程（`--watchdog-relaunch`，pid 变），窗口出现（1280×800），`running.json` 换新 pid。
- 正常退出（`osascript -e 'tell application "tRequest" to quit'`）→ 9 秒内无新进程；`launchctl list` 无 job、agent 进程消失、`watchdog/` 目录清空（`running.json` 删除）。
