# 进程守护（主进程异常退出后自动恢复，direct-only）

> 返回 [README](../README.md) · 相关：[分发与双变体](DISTRIBUTION.md) · [架构](ARCHITECTURE.md) · [手动验收](MANUAL-QA.md) · [发版](RELEASE.md)

用户全局规范（2026-12-31）：**常驻 / 桌面类 macOS app 默认开启「主进程异常退出后自动恢复」守护，设置里可关**。
tRequest 的实现照 tShot #135 的调研结论（`~/alma/scratch/resident-watchdog-research/REPORT.md`，方案 B）：

- **只恢复主进程异常退出**：崩溃、`kill -9`、`abort`、任何不走正常退出清理的退出 → 重新冷启动；
- **正常退出不恢复**：⌘Q / 菜单退出 / 更新替换退出 / 关机注销 → 不拉起；
- **只有 direct 变体**（非沙盒、自更新、用户手动安装）：store 变体编译期整块裁掉（无守护代码、无 LaunchAgent plist、无设置项）；
- **默认开**，设置 →「进程守护」里可关；
- **不写常驻轮询 daemon**：用系统 `launchd`（`SMAppService.agent`）管一个**同二进制的 watchdog 模式**进程，应用内登记 / 注销；
- **重启只做普通冷启动**：不恢复未完成的请求、窗口里的草稿、贴图 / 录制等过程状态。

## 1. 组成

| 部分 | 位置 | 作用 |
|---|---|---|
| LaunchAgent plist | `Config/io.github.gabinlin1990.trequest.watchdog.plist` → 打包进 `tRequest.app/Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist` | `Label = io.github.gabinlin1990.trequest.watchdog`；`BundleProgram = Contents/MacOS/tRequest`（同一个二进制）；`EnvironmentVariables = { TREQUEST_WATCHDOG_AGENT = 1 }`；`RunAtLoad` + `KeepAlive`（守护本身常驻）；`ThrottleInterval = 10`（守护自身崩溃时 launchd 的重启限速）；`LimitLoadToSessionType = Aqua`（只在图形登录会话里跑）；`ProcessType = Background` |
| 守护（watchdog 模式） | `Sources/TRequestApp/WatchdogAgent.swift`（`WatchdogAgent` / `WatchdogLoop` / `WatchdogProcessProbe`） | 同一二进制 + 环境变量 `TREQUEST_WATCHDOG_AGENT=1` 进入，**在 `TRequestLauncher.main()` 最前面拦截**（早于 CLI / `--self-test` / `AppDataMigration`），不建 `NSApplication`、不加载 SwiftUI，只跑 1 秒一跳的判定循环 |
| 主进程接线 | `Sources/TRequestApp/WatchdogController.swift`（`WatchdogController` / `WatchdogAgentRegistration`） | 启动写 running 标记 + 登记 agent；正常退出删标记 + 注销 agent；设置开关即时生效 |
| 判定 / 文件纯逻辑 | `Sources/TRequestCore/App/ProcessWatchdog.swift`（`WatchdogPolicy` / `WatchdogStore` / `WatchdogPreferences` / `WatchdogPaths` / `WatchdogConstants`） | 异常退出判定、宽限期、崩溃窗口计数、状态 / 标记文件容错读写（可注入时间与目录单测） |
| 设置项 | `Sources/TRequestApp/AppWindows.swift` → 设置「进程守护」分区 | 开关（默认开）+ 说明 + 状态（运行中 / 已关闭 / 需在系统设置允许 / 不支持 / 登记失败）+「上次因连续异常退出已暂停，本次手动启动已清零」提示 |
| 打包 | `scripts/build-app.sh` / `scripts/make-release.sh`（direct 拷 plist 进 bundle，**在签名之前**；store 断言不存在）、`.github/workflows/ci.yml` | direct 有 plist + 守护入口；store 没有 LaunchAgents 目录、没有守护符号 / 字符串 |

## 2. 正常退出 vs 异常退出（怎么区分）

**running 标记**（`running.json`，见 §3）：

- 主进程 `applicationDidFinishLaunching` 写标记（`pid` / `startedAt` / `version`）。
- 正常退出走两条清理路径，**都会删标记**：
  1. `AppDelegate.applicationWillTerminate`（⌘Q / 菜单退出 / 更新替换的 `NSApp.terminate`）→ `WatchdogStore.removeMarkerIfOwned(by: getpid())`；
  2. `atexit` 兜底（`WatchdogController` 里 `atexit(watchdogAtexitCleanup)`）→ 覆盖**不走 `willTerminate` 的裸 `exit(0)`**（例如更新器在 AppTranslocation 只读副本里 `scheduleDetachedOpen` 后直接 `exit(0)`）。
- 删标记按 pid 只删自己的：更新替换时新版已经把自己的 pid 写进同一个标记文件，旧版退出不会删掉新版的标记。
- 异常退出（崩溃 / `kill -9` / 任何不走清理的退出）→ 标记**残留**。

**守护循环**（每 1 秒一跳，`WatchdogLoop.tick` → `WatchdogPolicy.evaluate`）：

| 输入 | 判定 |
|---|---|
| 主进程在跑（`pids` 里有别的进程可执行路径 == 自己的可执行路径；守护自己排除在外） | `.idle`，宽限期起点清零 |
| 没有 running 标记 | `.idle`：上次是正常退出（或从没启动 / 标记被删）→ **不拉起** |
| 标记在 + 主进程不在，宽限期内（首次发现起 `relaunchGrace = 3s`） | `.wait`：观察（覆盖启动竞速 / 更新交接） |
| 标记在 + 主进程不在 + 宽限期满 | 看崩溃窗口（见 §4）：没到上限 → `.relaunch`；到上限 → `.pause` |
| 状态 `paused = true` | `.idle`：等用户手动启动（启动时清零状态） |

**拉起方式**：`/usr/bin/open -g <bundle 路径> --args --watchdog-relaunch`（`Process` 直接传参数数组，不拼 shell）：

- `-g` 不抢焦点（用户可能正在别处打字）；
- `open <app 路径>` 走 LaunchServices 冷启动，跟用户自己点图标一样；
- `--watchdog-relaunch` 让新实例知道「我是守护拉起的」→ **不清零崩溃计数**（否则崩溃循环保护会失效）；手动启动（Finder / `open` / 终端，无此参数）才清零。

**判定主进程是否存在**（`WatchdogProcessProbe`，libproc）：多数跳先用标记里的 pid 做一次 `proc_pidpath` 快速确认（1 次系统调用）；标记 pid 不可用（崩溃后 / 刚启动没写标记）时再 `proc_listallpids` 全量按可执行路径比对。守护与主进程是同一个二进制、同一路径 → 排除自己。

## 3. 文件位置（direct 非沙盒，真实用户目录）

| 文件 | 路径 | 内容 / 谁写 |
|---|---|---|
| running 标记 | `~/Library/Application Support/tRequest/watchdog/running.json` | `{ schemaVersion: 1, pid, startedAt, version }`；主进程启动写、正常退出删（0600） |
| 状态文件 | `~/Library/Application Support/tRequest/watchdog/state.json` | `{ schemaVersion, abnormalExits: [unix 秒…], paused, pausedAt, lastRelaunchAt, relaunchCount }`；守护写，**手动启动主进程 / 关闭守护时删除（清零）**（0600） |
| LaunchAgent | `~/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist`（由 `SMAppService.agent` 按 bundle 内的 plist 维护登记项，不在 bundle 外手写） | `launchctl print gui/$UID/io.github.gabinlin1990.trequest.watchdog` 可查 |
| 日志 | 统一日志 `subsystem = io.github.gabinlin1990.trequest`，`category = Watchdog` | 守护启动 / 每次拉起 / 暂停 / 失败（`log stream --predicate 'category == "Watchdog"'` 或 `log show --predicate 'category == "Watchdog"'`） |

坏文件 / 缺字段 / 未知字段一律容错：标记读不出当没有标记（不拉起）；状态读不出当默认状态（零计数、未暂停），不崩。

## 4. 退避 / 崩溃循环上限 / 清零

- **宽限期**：发现「主进程不在 + 标记残留」后等 **3 秒**（`WatchdogConstants.relaunchGrace`）才拉起 → 实际 `kill -9` 后约 4–5 秒看到新进程。
- **崩溃循环上限**：**60 秒窗口内异常退出达到 3 次**（`maxAbnormalExits = 3`，`crashWindow = 60s`）→ 这次**不再拉起**，状态写 `paused = true`（`pausedAt`），日志记一条。即：第 1 次、第 2 次异常退出后自动拉起；第 3 次起暂停（第 4 次当然也不会拉起）。
- **窗口滑出**：稳定运行超过 60 秒后再崩，旧记录滑出窗口 → 重新从第 1 次算，照常拉起（`relaunchCount` 累计不清零，仅诊断）。
- **清零**：**下次手动启动**主进程（Finder / `open` / 终端，不带 `--watchdog-relaunch`）→ 状态文件删除（计数与暂停清零）、设置页「进程守护」区提示「上次因多次异常退出已暂停自动恢复；本次手动启动已清零并重新启用」，之后照常守护。
- 拉起命令失败（`open` 非 0）→ 标记写回去，下一个宽限期后重试；每次重试同样计入异常退出次数（到上限同样暂停）。

## 5. 登记 / 注销（`SMAppService.agent`）

- 常量：`WatchdogConstants.plistName = io.github.gabinlin1990.trequest.watchdog.plist`（`SMAppService.agent(plistName:)` 认 bundle 里的 `Contents/Library/LaunchAgents/<name>`）。
- **启动**（`WatchdogController.applicationDidFinishLaunching`，仅 `#if !TREQUEST_STORE`）：
  - 开关开 → 写标记、手动启动清零状态、`WatchdogAgentRegistration.ensureRegistered(fingerprint:)`：
    - `.notRegistered` → `register()`；
    - `.enabled` 且记录的登记指纹（`UserDefaults` 键 `crashWatchdog.registeredBundleFingerprint`，= bundle 版本 + 主可执行文件大小 + 修改时间）== 当前指纹 → 跳过；
    - `.enabled` 但指纹变了（**更新替换**版本变了，或本地重新构建同版本二进制）→ 先 `unregister()` 再 `register()`（Apple 要求：app 更新了 plist 或可执行文件后必须重新登记；实测 ad-hoc 包换了二进制后旧登记会让 launchd 以 `EX_CONFIG 78` 拒绝拉起，重新登记即可恢复）；
    - `.requiresApproval`（用户在「系统设置 → 通用 → 登录项与扩展」把 tRequest 后台运行关了）→ 不重复 register，设置页提示；
    - 失败 → 状态显示「登记失败：<原因>」（例如 ad-hoc 签名被拒），不影响 App 正常使用。
  - 开关关 → 注销 agent、删自己的标记（若恰好有）。
- **正常退出**（`applicationWillTerminate`）：删自己的标记；若**没有别的同可执行路径主进程在跑**（即不是更新替换交接）→ `unregister()`（正在跑的守护被系统停掉，不留后台进程）；更新替换时新版已经在跑 → **跳过注销**（新版接管）。
- **设置开关**：关 → 写偏好 `crashWatchdogEnabled = false`、注销 agent、删标记、清状态；开 → 写偏好、写标记、确保登记。
- `isSupported`：只有「打包成 `.app` 且 bundle 内有 LaunchAgents plist」才可能登记；测试 runner / 裸可执行文件 / store 变体 → `false`（所有 `SMAppService` 调用跳过，不抛错）。

## 6. 更新替换的坑与处理

| 场景 | 旧版退出方式 | 处理 |
|---|---|---|
| 正常自更新（新版先起、确认后旧版 `NSApp.terminate`） | `applicationWillTerminate` | 新版启动时已写自己的标记（pid 新）；旧版按 pid 删不到新版的标记；旧版看到同路径主进程在跑 → 不注销 agent；新版启动时发现登记指纹变了 → `unregister → register` 换到新二进制 |
| 更新器在 AppTranslocation 只读副本里退出 | 0.3 秒后**直接 `exit(0)`**，不走 `willTerminate` | `atexit` 兜底删标记 → 守护不误判；新版 2 秒后由 `open` 拉起，宽限期 3 秒内没人拉起旧版 |
| 新版启动中（旧版刚退） | — | 守护看到同路径主进程在跑 → `.idle`；宽限期兜底 |
| 更新失败回滚旧版 | 旧版继续跑 / 被重新打开 | 照常守护（登记版本可能又被换回旧版 → 再 `unregister → register`） |
| 重跑一行安装脚本 `install.sh` 覆盖安装（`docs/INSTALL.md`） | 只对从目标路径启动的进程发 `SIGTERM`（不走 `willTerminate`，标记会残留） | **顺序固定**：① `launchctl bootout gui/$(id -u)/io.github.gabinlin1990.trequest.watchdog >/dev/null 2>&1 \|\| true`（把 agent 从当前登录会话卸载；未登记 / 失败不中断）→ ② `SIGTERM` 旧进程 → ③ 兜底清残留 `running.json`（只删 pid 属于旧进程或 pid 已死的；别的活 pid / `state.json` 不碰；文件不存在 = 正常退出已删 → 静默）→ ④ 同卷暂存新版本 → ⑤ 旧版 `mv` 同卷备份 → ⑥ `mv` 暂存的新版到 `tRequest.app`（同卷 rename 原子；失败 → 回滚）→ ⑦ 清 quarantine → `open`。新 app 启动后自己重新 `register()` 并加载守护。`--install-dir` 指到没有 `tRequest.app` 的新目录时不 bootout / 不结束任何进程（按可执行路径匹配） |

### 6.1 应用内自更新替换前停守护（架构约定：由 AppUpdater 负责，不在各 app 更新代码里写）

- 替换前先停守护 agent（等价 `launchctl bootout` / `SMAppService.agent.unregister()`）是自更新路径的标准做法：旧版被移走、新版还没起来的那段窗口里 agent 不应再把 app 拉起 / 记异常退出。
- **分工（2026-12-31 用户指正的架构）**：这段逻辑**不散在各 app 自己的更新代码里**。由 tShot 抽出独立包 **`AppWatchdog`**（提供 `prepareForReplacement` / `stopAgent` / `clearRunningMarker` 等），**`AppUpdater` 依赖 `AppWatchdog`** 并在 `installAndRelaunch` / `UpdateInstaller` 替换前调用它。各 app 只需保持依赖到新版 AppUpdater。
- **tRequest 现状**：`Package.swift` 仍锁定 `AppUpdater` **0.1.0**（没有 before-install 钩子、也不依赖 AppWatchdog）→ **自更新路径暂按上表「正常自更新」的既有机制记录，不在 tRequest 的 App 源码里另造补丁**（不监听 `onStateChange`、不在 `UpdateSupport.swift` / `WatchdogController.swift` 里加安装前卸载）。等 AppUpdater 新版本发布后，tRequest 升级 `Package.swift` 的依赖版本即可（另行跟进）。
- 已具备的兜底 / 交接（#91 既有，不变）：新版先起时 `applicationDidFinishLaunching` 会写自己的标记并按新指纹 `ensureRegistered`（指纹变了 → `unregister → register` 换到新二进制）；旧版 `willTerminate` 看到标记是另一个主进程的 pid → 不注销 agent；`atexit` 兜底覆盖裸 `exit(0)`。
- `install.sh` 覆盖安装（上面的 shell 路径）**不依赖 AppUpdater**，脚本自己先 `launchctl bootout` 再动文件，已在本仓库实现 + 测试覆盖。

## 7. 明确不做 / 局限

- **不恢复进行中的操作**：重启就是普通冷启动（主窗口、已持久化的偏好 / 项目 / 最近项目 / 打开过的项目状态是磁盘上的，跟手动重开一样）；未保存的草稿、正在发送的请求、SSE / WebSocket 连接、Runner 运行等**不恢复、不重放**。
- **不做 helper / 子进程级守护**：tRequest 没有常驻 helper；CLI / `--self-test` 在入口直接退出（不写标记、不登记、不走守护）。设置窗的 `--settings-helper` 子进程也**不守护**：它不写 running 标记、不登记 LaunchAgent，主进程一死它就读到 stdin EOF 退出；反过来 `WatchdogProcessProbe.isRunning` 用 argv（`KERN_PROCARGS2`）排除带 `--settings-helper` 的进程（同二进制同可执行路径，不算「主进程在跑」），所以「主进程崩了但设置窗还开着」不会被误判成主进程在跑。详见 `docs/SETTINGS-HELPER.md` §7。
- **`kill -9` / 活动监视器「强制退出」会被当成异常退出**并拉起（这是设计定义内）；不想被拉起：菜单退出（⌘Q），或设置里关掉「异常退出后自动重新打开」。
- **只 direct 变体**：store 变体没有守护、没有 LaunchAgent、没有设置项（`#if !TREQUEST_STORE` 编译期裁剪；打包脚本断言 store 包无 `Library/LaunchAgents`、无 `WatchdogAgent` / `WatchdogController` / `WatchdogLoop` 符号、无 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字符串）。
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

- Core 纯逻辑：`Tests/TRequestCoreTests/ProcessWatchdogTests.swift`（19 项）——常量 / plist 契约（Label / BundleProgram / 环境变量 / RunAtLoad / KeepAlive / ThrottleInterval / Aqua / Background）、`.app` 路径推导、主进程在跑 idle、无标记 idle（正常退出不恢复）、宽限期等待→拉起、标记 startedAt、60 秒窗口 3 次暂停、暂停后 idle、窗口滑出重新计数、窗口边界、标记 / 状态文件往返 + 权限 0600 + 坏文件容错、只删自己的标记、`clearState`、偏好默认开 + 持久化、direct-only 门控。
- App 接线 / 脚本一致性：`Tests/TRequestAppTests/WatchdogSupportTests.swift`（20 项）——守护入口在 CLI / self-test 之前且 store 裁剪、两份溯源 + Core 溯源 store 守卫、所有引用守护的 App 源码都带 `#if !TREQUEST_STORE`、`build-app.sh` / `make-release.sh` / `ci.yml` 的 plist 拷贝顺序与断言、`shouldRun` 环境变量判定（含 `--watchdog-relaunch` 不得再进守护）、拉起前去掉守护环境变量、测试 runner 里登记不支持、启动写标记、手动启动清零 + 暂停提示、守护拉起保留计数、关掉开关不写标记 / 清残留、开关切换、正常退出删标记并清崩溃状态、更新交接不删新版标记（`isHandoffToAnotherInstance`）、登记指纹（版本 + 可执行文件大小 / mtime）、状态文案双语。
- 打包断言：`scripts/build-app.sh` / `scripts/make-release.sh`（direct 必须有 LaunchAgent plist 且 Label / BundleProgram 正确 + 二进制含 `TREQUEST_WATCHDOG_AGENT`；store 必须没有 `Library/LaunchAgents`、无守护符号、无守护字符串）。
- 真机验收条目见 `docs/MANUAL-QA.md` 的「AA. 进程守护」一节。
- 设置窗（helper）相关的守护用例在 `Tests/TRequestAppTests/SettingsHelperTests.swift`：`WatchdogProcessProbe.isMainProcessCandidate` / `arguments(of:)` / 真进程（临时复制 `/bin/sh` 带 `--settings-helper` 起进程）验证 `isRunning(…, ignoringArgumentsContaining:)` 忽略 helper、不传标志时行为不变；`SettingsWatchdogStatus.text` 与 `WatchdogController.statusText` 文案一致；helper 源码不引用 `WatchdogController` / `SMAppService`。

## 12. 实测记录（2026-12-31，Asia/Shanghai，屏幕解锁期间）

环境：macOS 27.3.1；`bash scripts/build-app.sh --variant direct` 的 ad-hoc 包（worktree `feat/resident-watchdog`）与 `make-release.sh --variant direct` 的 Apple Development 签名包。

- **首次启动**：写 `running.json`（pid / startedAt / version）；`SMAppService.agent` 登记成功（`launchctl print gui/$UID/io.github.gabinlin1990.trequest.watchdog` → `state = running`、`runs = 1`、`pid = …`）；守护进程跑同一二进制（`Contents/MacOS/tRequest`，启动带 `TREQUEST_WATCHDOG_AGENT=1`），**RSS ≈ 12.3–12.9 MB、CPU 0–0.5%**（`ps` 10 秒采样，1 秒一跳）；`launchctl list | grep -i trequest` 只有 1 条 `io.github.gabinlin1990.trequest.watchdog`。
- **`kill -9 <主进程>`**：**+4~5 秒** 出现新主进程（pid 变、带 `--watchdog-relaunch` 参数、正常出窗口 RSS ~100 MB）；`running.json` 更新为新 pid；`state.json` `abnormalExits` +1、`relaunchCount` +1；守护还是同一个进程（不重启、不叠加）；`pgrep` 只有一个主进程。
- **崩溃循环**：60 秒内第 2 次 `kill -9` → 仍 +4~5 秒拉起；第 3 次 `kill -9` → `state.json` `paused = true`、`pausedAt` 记时、`abnormalExits` 3 条、`relaunchCount` 2，等 10 秒**不再拉起**（守护进程仍在、`.idle`）。
- **手动启动清零**：`open <app>`（不带 `--watchdog-relaunch`）→ `state.json` 被删（清零）；再 `kill -9` → 又能拉起（`state.json` 重新从 1 条记起）。
- **关开关**：`crashWatchdogEnabled = false` 后启动 → 不写标记、不登记（`launchctl list` 无 job、无守护进程），`kill -9` 等 9 秒无拉起。
- **正常退出**：⌘Q / `osascript -e 'tell application id "io.github.gabinlin1990.trequest" to quit'` → 进程消失后 10 秒不再出现；`launchctl list` 无 `watchdog` job、守护进程消失（注销生效）、`running.json` / `state.json` 删除、`crashWatchdog.registeredBundleFingerprint` 记录清掉。
- **踩到并修掉的坑**（都在 `WatchdogAgent.swift` / `WatchdogController.swift` 里，单测覆盖）：
  1. 守护用 `open -g <app> --args --watchdog-relaunch` 拉起主进程时继承了守护自己的环境变量 `TREQUEST_WATCHDOG_AGENT=1` → 新实例又进守护模式（无窗口、不写标记、不注册）→ 拉起前从 `Process.environment` 去掉该变量，且 `shouldRun` 对带 `--watchdog-relaunch` 的进程返回 false。
  2. 守护循环把 `paused` 缓存在内存里 → 手动启动清零磁盘状态后仍不拉起 → 改成每跳从磁盘重读 `state.json`。
  3. 正常退出时用「同可执行路径的别的进程在跑」判更新交接 → 守护自己与主进程同路径，永远误判成交接而跳过注销 → 改成看 running 标记 pid 是不是另一个主进程（`isHandoffToAnotherInstance`，并 `hintPid` 校验那个 pid 真在跑）。
  4. 登记只记版本号：本地重新构建同版本二进制后，旧 LaunchAgent 登记的代码签名约束（ad-hoc 包按 cdhash）对不上 → launchd 拒拉起（`OS_REASON_CODESIGNING` / 退出码 `78 EX_CONFIG`）→ 改记「登记指纹 = 版本 + 可执行文件大小 + 修改时间」，变了就 `unregister → register`。
  5. 正常退出时清掉 `state.json`（崩溃计数 / 暂停）。
- **开发机限制（ad-hoc 包 / 多副本）**：`build-app.sh` 的 ad-hoc 开发包第一次登记后，如果**同一个 bundle id 有多份拷贝**（main/worktree 的 `build/tRequest.app`、`build/release/tRequest.app`、`build/store-release/tRequest.app` 等）或重建后二进制换了，BTM（BackgroundTaskManagement）可能拒绝再次登记（日志 `Register of <private> rejected by BTM` / `validateRequirement: requirement=cdhash H"…" status=-67050`）；重新构建的 ad-hoc 包首次注册也可能被 launchd 以 `OS_REASON_CODESIGNING` 拒掉首跳，**正常退出再打开一次**即恢复（BTM 记录按 URL 绑定）。Apple Development 签名的发布包 designated requirement 是证书 CN + `anchor apple generic`（与版本 / 构建无关），正常单副本安装不受影响；换 bundle id 的签名副本首次注册一次成功、`kill -9` 正常拉起。要清掉本机被 ad-hoc 注册占住的 BTM 记录只能 `sfltool resetbtm`（重置所有后台项）——**本轮决定不跑**（系统级副作用）；真机 e2e 已用换 bundle id 的 Apple Development 签名副本证明「签名版首次登记 → 守护运行 → `kill -9` 拉起」机制，**完整真机复验留待干净机器或签名版单副本安装后补**（`docs/ROADMAP.md` 遗留）。
