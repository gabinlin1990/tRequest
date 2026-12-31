# 设置窗口独立进程（`--settings-helper`）

> 全局规范（2026-12-31，用户）：**设置页面由独立进程维护、关闭后释放内存**。
> tShot 用 `--ui-helper`（设置 / 历史 / 引导 / OCR 面板）承载；tRequest 照同一套思路，把**主设置窗口（⌘,）**
> 搬进按需拉起的 `--settings-helper` 子进程（同一个可执行文件 + 隐藏参数 + 环境令牌 + JSON Lines IPC）。
> **2026-12-31 起 IPC / 生命周期骨架改由公共包 [AppHelper](https://github.com/gabinlin1990/AppHelper) `0.1.0` 提供**
>（`Package.swift`：`.package(url: "https://github.com/gabinlin1990/AppHelper.git", from: "0.1.0")`，`Package.resolved` 锁 `11ab680`）：
> `HelperEndpoint`（隐藏参数 + 环境令牌）、`JSONLineCodec` / `JSONLineBuffer` / `LineSplitter`（JSON Lines，单行上限 8 MiB）、
> `HelperHost`（helper 侧 stdin/stdout）、`HelperProcessClient`（主进程侧拉起 / 收发 / 退出监测）、`HelperExitStatus`；
> #99 自写的 `SettingsHelperWire` / `SettingsHelperLineBuffer` / `SettingsHelperWriteChannel` / `SettingsHelperStdinChannel` /
> `SettingsHelperLineReader` / 自写 `Process` 拉起 / 自写 stdin 读源全部删除。
>
> tRequest 只留自己的业务：`SettingsHelperProtocol.swift`（`HelperEndpoint` 常量 + `SettingsHelperMessage` / 状态 / 键 / 效果）、
> `SettingsHelperController.swift`（`SettingsHelperCoordinator` + 薄客户端 `SettingsHelperController`）、
> `SettingsHelperWindow.swift`（入口 `SettingsHelper` + 窗口服务端 `SettingsHelperServer`，用 `HelperHost`）、
> `SettingsWindowModel.swift` / `SettingsView.swift` / `SettingsHelperBridge.swift`；
> 测试：`Tests/TRequestAppTests/SettingsHelperTests.swift`；实测记录见本文件 §11。

## 1. 前后对比

| | 之前 | 现在 |
|---|---|---|
| 入口 | SwiftUI `Settings { SettingsView().environmentObject(model) }` 场景（系统 ⌘,） | 菜单「tRequest → 设置… ⌘,」→ `SettingsHelperBridge.shared.show(model:)`（`CommandGroup(replacing: .appInfo)` 里，和「关于」同一组；**SwiftUI `Settings` 场景已删**） |
| 窗口所在进程 | 主进程（`NSApp` 的 SwiftUI 设置场景） | 子进程 `tRequest --settings-helper`（`TREQUEST_SETTINGS_HELPER=1`），accessory `NSApplication` + `NSWindow` + `NSHostingController(SettingsView)` |
| 数据来源 | `SettingsView` 用 `@EnvironmentObject AppModel` 读语言 / Cookie / 项目 | `SettingsWindowModel`（本机 UserDefaults + 主进程推送的运行时状态）；**不再依赖 `AppModel`** |
| 关窗后 | 设置窗 / SwiftUI 视图 / 控件缓存留在主进程内存 | 窗口关闭 → helper 发 `closed` → 退出（exit 0），整块内存随进程归还；主进程 footprint 不因开过设置上涨 |
| 生命周期 | 随主进程 | 按需拉起；关窗即退；主进程退出 → stdin EOF → helper 立即退出；不做 watchdog 守护 |

主进程**不创建、不持有**任何设置窗口 / 设置 SwiftUI 视图。`AppWindows.swift` 里原来的 `SettingsView` 已删除，
`HelpWindow` / `HistoryWindow` / `CredentialManagerWindow` / `EnvironmentManagerWindow` 等辅助窗不变（仍在主进程）。

## 2. 子进程入口与窗口

- `TRequestLauncher.main()` **最前面**（早于 watchdog / CLI / `--self-test` / 数据迁移）：
  `if SettingsHelper.shouldRun() { MainActor.assumeIsolated { SettingsHelper.runAsHelperAndExit() } }`。
  `shouldRun` = 参数含 `--settings-helper` **且** 环境 `TREQUEST_SETTINGS_HELPER=1`（照 tShot：只有主进程用 `Process` 拉起时才带令牌，手敲命令行不会误进）。
- helper 自己起 `NSApplication.shared` + `setActivationPolicy(.accessory)`（不留 Dock 图标 / 菜单栏），不建 `AppDelegate`、
  不跑 CLI / 自检 / 迁移 / watchdog，不加 atexit 清理（它不写 running 标记）。
- 收到主进程 `show` → 建窗口：`NSWindow(contentViewController: NSHostingController(rootView: SettingsView(settings: model)))`，
  标题「设置」/ Settings、标识 `tRequest.settings`、样式 `[.titled, .closable]`、`isReleasedWhenClosed = false`、居中；
  内容 `480×720`（与原设置窗一致，窗口外框 480×748）。窗口建好发 `ready`（带 pid）→ 主进程推 `state`。
- 已开窗再收到 `show` → `makeKeyAndOrderFront` + `NSApp.activate(ignoringOtherApps: true)`（不重复建窗 / 不重复起进程）。
- 最小主菜单（accessory App 没有菜单栏，但窗口激活时 ⌘Q / ⌘W / 编辑快捷键靠 `NSApp.mainMenu` 生效）：
  App 菜单「退出 tRequest ⌘Q」→ 发 `requestQuit` 给主进程（主进程走正常退出，helper 随 stdin EOF 退出）；
  编辑菜单 剪切/复制/粘贴/全选（设置窗里的文本框 / 密码框可用）；窗口菜单「关闭 ⌘W」。
- 切语言时（helper 自己写 `L10n.language` → 本地通知）窗口标题 / 菜单文案跟着刷新。

## 3. IPC（JSON Lines，NDJSON）

主进程 ↔ helper 各一条管道：helper 的 stdin = 主进程 → helper 的命令；helper 的 stdout = helper → 主进程的事件。
一条消息一行 UTF-8 JSON（包 `JSONLineCodec<SettingsHelperMessage>`；编码失败丢弃、坏行跳过不中断）；
包 `JSONLineBuffer<SettingsHelperMessage>` / `LineSplitter` 增量切行（任意切分 / 半行 / 一次多行 / 空行 / 坏 JSON /
未知 command-event 都丢行继续；单行上限 **8 MiB**，超长行整行丢弃直到下一个换行，不会吃爆内存）。
未知字段容忍（`JSONDecoder` 默认忽略），`schemaVersion` 不入协议（内部同二进制两进程，版本永远一致）；
解出的「command / event 都为空」的消息（如对端发 `{}`）由收发两端忽略（`dispatch` / `handle` 只认 event / command）。

`SettingsHelperMessage`（一个扁平 Codable 结构，可选字段）：

| 方向 | 字段 | 含义 |
|---|---|---|
| 主 → helper | `command: show` | 开窗 / 把已开窗口带到前面 |
| 主 → helper | `command: state` + `state` | 推送 `SettingsHelperState`：`cookieCount` / `hasProject` / `watchdogEnabled` / `watchdogStatus` / `watchdogDetail` / `watchdogPausedRecovered` |
| 主 → helper | `command: quit` | helper 发 `closed` 并退出 |
| 主 → helper | `command: response` + `requestID` + `ok` + `message?` + `removedCookies?` | 对带 `requestID` 的 event 的回应 |
| helper → 主 | `event: ready` + `pid` | 窗口已建好（主进程据此推一份 `state`） |
| helper → 主 | `event: closed` | 窗口已关（helper 马上 exit 0；主进程等 `terminationHandler` 清进程引用） |
| helper → 主 | `event: settingsChanged` + `keys: [String]` | helper 写了偏好；`keys` = 改动的 UserDefaults 键（`SettingsHelperKeys`） |
| helper → 主 | `event: setWatchdog` + `requestID` + `enabled` | 切进程守护开关（主进程 `WatchdogController.setEnabled` 登记/注销 agent）→ `response` + 新 `state` |
| helper → 主 | `event: clearCookies` + `requestID` | 清空当前项目 Cookie（主进程 `AppModel.clearCookies()`）→ `response(removedCookies:)` + 新 `state` |
| helper → 主 | `event: checkForUpdates` | direct：主进程 `AppUpdaterSupport.shared.checkForUpdates()`（helper 不建更新器） |
| helper → 主 | `event: requestQuit` | helper 窗口里按 ⌘Q → 主进程 `NSApp.terminate(nil)`（正常退出：清 watchdog 标记 / 注销 agent） |

主进程侧事件处理在 `SettingsHelperCoordinator`（依赖全是闭包，可单测，不碰 AppKit / `Process`）；
主进程通信在 `SettingsHelperController`（薄封装包 `HelperProcessClient<SettingsHelperMessage>`：`HelperLauncher.defaultConfiguration(endpoint:)` 拉起、
`start()` / `send(_:)` / `stop()` / `onMessage` / `onExit(HelperExitStatus)`，`deliveryQueue = .main`）；
`SettingsHelperBridge` 是 App 层唯一单例接线（真实 `AppModel` / `TRequestWatchdogController` / `AppUpdaterSupport` / `NSApp`）。

## 4. 持久化：单一事实源

所有设置仍存 `UserDefaults.standard`（两变体共用 bundle id → 同一个偏好域；helper 与主进程读写同一份）。

| 设置 | 键 | helper 怎么做 | 主进程怎么生效 |
|---|---|---|---|
| 界面语言 | `appLanguage` | 直接 `L10n.language = new`（写偏好 + 本地刷新 + 本地通知） | `settingsChanged(["appLanguage"])` → `AppModel.applyExternalSettingsChange` → `L10n.externalChangeNotification()`（清缓存 + 发 `didChangeNotification`）→ `AppModel.syncLanguageState()`：`appLanguage` / 未打开项目占位标题 / 撤销重做菜单标题 / 所有观察视图刷新 |
| 请求超时 | `requestTimeoutSeconds` | 写偏好，**只接受 1…3600 秒**（`SettingsWindowModel.timeoutSecondsRange` = Core `RequestTimeoutLimit.range`）：超范围 / 非有限值拒绝写入（偏好不动），红字提示「超时需为 1–3600 秒之间的数值，未保存。」/ 英文 "Timeout must be a number between 1 and 3600 seconds. Not saved."，输入框弹回已保存的旧值；读到超范围的旧值（如 `30303030`）夹到 1…3600 | 主进程发送时现读（`AppModel` 里 `UserDefaults.standard.double(forKey:)` → Core `RequestTimeoutLimit.effective(...)` 兜底：非有限 / ≤0 → 60，超上限 → 3600；单发 / SSE / WebSocket 握手 / Runner 四处同规则）；`settingsChanged` 只 bump `externalSettingsRevision` 让 `@AppStorage` 视图重算 |
| 正文字号 | `editorFontSize` | 写偏好（夹 10...20） | `@AppStorage`（`RequestEditorView` / `ResponsePanelView`）现读；revision 触发重算 |
| 响应体行号 | `showLineNumbers` | 写偏好 | 同上 |
| 自动管理 Cookie | `cookieJarEnabled` | 写偏好 | `AppModel.cookieJarEnabled` 是 computed（每次现读） |
| 网络设置（代理 / 客户端证书 / TLS） | `networkSettings.v1`（+ Keychain 密码） | helper 自己走 `NetworkSettingsModel` / `NetworkSettingsStore.save`（与原先同一份） | 主进程 `networkSettingsProvider = { NetworkSettingsStore().load() }` 每次发送现读；`settingsChanged(["networkSettings.v1"])` 只作观测 |
| 自动检查更新（direct） | `tRequest.update.preferences.v1` | `AppUpdaterSupport.setAutoCheckEnabled(_:defaults:)`（纯偏好写入，不创建 `UpdaterController`） | 主进程 `AppUpdaterSupport.isAutoCheckEnabled()` 现读（下次启动 / 定时器触发时生效，与原先一致） |
| 进程守护（direct） | `crashWatchdogEnabled` | **不直接写**：发 `setWatchdog` 事件，等主进程 `TRequestWatchdogController.setEnabled`（包 `WatchdogController`）+ 新 `state`（乐观翻转开关） | 主进程 `setEnabled`：写偏好、写 / 删 running 标记、登记 / 注销 LaunchAgent、刷新状态；随后把新 `state` 推回 helper |
| 清空 Cookie | —（项目 `.trequest/cookies.json` + 内存 jar） | 发 `clearCookies` 事件 | 主进程 `AppModel.clearCookies()` → 回 `removedCookies` + 新 `state`（条数变 0） |
| 检查更新（direct） | — | 发 `checkForUpdates` 事件 | 主进程 `AppUpdaterSupport.shared.checkForUpdates()`（更新面板在它那儿弹） |
| 版本号 / 文案（direct） | — | `AppUpdaterSupport.settingsVersionText()` / `settingsAutoCheckLabel` / `settingsCheckNowTitle`（纯文案，`UpdaterStrings()` 与原先一致） | — |
| 关于区（Bundle ID / 分发变体） | — | `Bundle.main` / `AppVariant.current`（同一 bundle，helper 自己读） | — |

`SettingsHelperKeys.reported(keys:)` 保证 `crashWatchdogEnabled` 永不出现在 `settingsChanged` 里（守护只能走 `setWatchdog`）。

## 5. 数据源盘点（`SettingsView` 去掉 `AppModel` 依赖）

`SettingsView.swift` 只依赖 `@ObservedObject SettingsWindowModel`（`SettingsWindowModel.swift`）：

- 语言 / 超时 / 字号 / 行号 / Cookie 开关 / 自动检查：模型持有值 + `setXxx(_:)` 写 `UserDefaults` 并 `reportChange(keys:)`。
- 网络区：`NetworkSettingsModel`（原本就是独立的 store 模型，没依赖 `AppModel`）；`NetworkSettingsSection` 新增可选
  `onSaved` 回调（保存按钮 / `onDisappear` 落盘成功后报 `networkSettings.v1`）；关窗时 `windowWillClose` 里补一次
  `networkModel.save(announce: false)`（与原先 `onDisappear` 的「关窗顺手落盘」语义一致）。
- Cookie 区：`state.cookieCount` / `state.hasProject` → `cookieScopeText` / `cookieButtonTitle`；清空走 `requestClearCookies()`。
- 守护区（direct）：`state.watchdogEnabled` / `watchdogStatus` / `watchdogDetail` / `watchdogPausedRecovered` → 开关 + 状态文案
  （`SettingsWatchdogStatus.text(for:detail:)`，与 `TRequestWatchdog.statusText(for:)` 文案一致，单测对照）。
- 更新区（direct）：`autoCheckEnabled` / `updaterVersionText` / 文案；「检查更新…」发 `checkForUpdates`。
- 关于区：读 `Bundle.main` / `AppVariant.current`。

`SettingsWindowModel` 初始化可注入 `defaults`（独立 suite）+ `send` 闭包 + `NetworkSettingsModel`（内存 secret store），
单测不碰真实偏好 / Keychain / 进程。`NetworkSettingsStore` 默认 `KeychainNetworkSecretStore` 在 helper 里访问的是同一 app
（同 bundle / 同签名）的钥匙串条目，不弹授权窗。

## 6. 生命周期 / 退出 / 孤儿防护

```
主进程（HelperProcessClient<SettingsHelperMessage>）       helper（HelperHost<SettingsHelperMessage>）
  show() ──(没跑) HelperProcessClient.start()
             HelperLauncher.defaultConfiguration(endpoint) → 自身可执行文件, --settings-helper, TREQUEST_SETTINGS_HELPER=1
             stdin = HelperStdinChannel（dup 写端 CLOEXEC + HelperWriteChannel F_SETNOSIGPIPE）
             send {"command":"show"} ──────────────────────────＞  HelperHost 读 stdin → LineSplitter → 主队列 handle
                                                                   showWindow() → ready{pid}
             ＜────────────────────────── {"event":"ready"} ───  HelperHost.send（HelperWriteChannel 串行写 stdout）
             send {"command":"state", state} ──────────────────＞  model.apply(state)
  show()（已在跑）── client.isRunning → send {"command":"show"} ＞  makeKeyAndOrderFront + activate
  用户关窗（红点 / ⌘W / ⌘Q 走 requestQuit）                     windowWillClose → 落盘网络设置 → host.send(closed); host.flush()
             ＜────────────────────────── {"event":"closed"} ──  DispatchQueue.main.async { exit(0) }
  onExit(HelperExitStatus) → 清 lastExitStatus / 客户端 session 已清 → isRunning=false；下次 show() 重新拉起
  主进程正常退出 applicationWillTerminate → shutdown() → client.stop() 关 stdin 写端 → helper 读 EOF
             helper：HelperHost 默认 onInputClosed = nil → 在读队列直接 exit(0)
  helper 崩了 / 被杀 / 启动失败 → onExit(HelperExitStatus)（reason .uncaughtSignal / .exited / .launchFailed；主进程不受影响，下次 show() 重新拉起）
```

- 进程管理 / 管道 / 读队列 / 行缓冲 / 退出归类全在包 `HelperProcessClient` 与 `HelperHost`；`HelperProcessClient` 在进程终止时先把 stdout
  剩余字节读完、投递完消息再投递 `onExit` ——「写完最后一条就退」不丢尾。`onMessage` / `onExit` 在 `deliveryQueue = .main` 上回调。
- 主进程侧 `SettingsHelperController` 只做：`show()`（没跑 `start()` 后发 `show`；已在跑只发 `show`）、`shutdown()`（`stop()`）、
  `dispatch(_:)`（事件 → coordinator → 必要时回 `response` / 推 `state`）。单实例 / 不重拉就是 `client.isRunning` 判断。
- **孤儿防护**：helper 读 stdin 读到 EOF（主进程退出 / 关了管道）→ 包 `HelperHost` 默认 `onInputClosed = nil` 时在读队列直接 `exit(0)`
  （哪怕主线程卡在模态面板里）。
- 关窗 / `quit` 命令：`host.send(closed)` 后 `host.flush()`（等排在前面的写全部写完）再 `exit(0)`。
- helper 不做空闲超时退出：窗口生命周期 = 这次 helper 生命周期（关窗即退，没有「开着窗口空转」的常驻）。
- helper 不做 watchdog：不写 running 标记、不登记 LaunchAgent、不碰 `TRequestWatchdogController` / 包 `WatchdogController` / `SMAppService`（源码断言 + 二进制断言都查）。
- 拉起 helper 的环境会剔掉 `TREQUEST_WATCHDOG_AGENT`（`SettingsHelperController.sanitizedEnvironment` → `WatchdogEnvironment.agentKeyName`，
  store 变体为空串）：即便主进程被守护拉起，helper 也不会误进守护模式。且 `TRequestLauncher.main()` 把 settings-helper 判定放在 watchdog 判定**之前**，双保险。
- helper 崩溃循环不设上限：它不是被守护拉起的（`Process` 直起，非 LaunchServices），主进程只在用户按 ⌘, 时才拉起。

## 7. 与进程守护 / 安装脚本的交互

- **watchdog 不守护 helper**：LaunchAgent（`SMAppService.agent`）只看主进程 running 标记与「同可执行路径的主进程在不在跑」。
  helper 与主进程是同一个二进制、同一个可执行路径 → tRequest 注入给包的进程探测（`TRequestWatchdog.probe` →
  `TRequestWatchdogProbe.isMainProcessRunning(…, helperFlag: SettingsHelperProtocol.flag)`）用 `sysctl KERN_PROCARGS2` 读 argv，
  **命令行参数含 `--settings-helper` 的进程不算主进程在跑**（读不到参数时保守按主进程算）。这样「主进程崩了但设置窗还开着」不会被误判成主进程还在而永不拉起。
  实际场景里主进程一死 helper 的 stdin 就 EOF 退出（毫秒级），这是双保险。
- `TRequestWatchdogController.applicationWillTerminate`（包 `WatchdogController`）的更新交接判断不变（看 running 标记里的另一个主进程 pid）。
- **`scripts/install.sh`**：`target_pids` 用 `pgrep -x tRequest` + `ps -comm` 按目标路径匹配结束旧进程 —— helper 可执行路径与主进程相同，
  **会连 helper 一起 SIGTERM**。无害：helper 没有状态（偏好已实时写入）、被杀不影响主进程、主进程被 SIGTERM 后它的 stdin 写端
  关闭 helper 也自然退出；等待循环（最多 10 秒）照样等两者都退出后再替换。install.sh 不用改。

## 8. store 变体

- helper 编进同一二进制：`--settings-helper` 在 `#if !TREQUEST_STORE` 之外，store 同样可用；沙盒下 `Process` 拉自己允许（子进程继承
  沙盒），偏好写容器内同一域，`networksettings` / Keychain 同 app 身份。
- 设置窗的「进程守护」「更新」两区在 `SettingsView.swift` / `SettingsWindowModel.swift` 里都包在 `#if !TREQUEST_STORE`：store 没有
  这两个区、不发 `setWatchdog` / `checkForUpdates`；`SettingsHelperCoordinator.Dependencies.setWatchdogEnabled = nil` /
  `checkForUpdates = nil`；`SettingsHelperBridge.setWatchdogEnabled` 返回 false；`WatchdogEnvironment.agentKeyName` 在 store 是空串
  （环境变量名字面量不进 store 二进制，`build-app.sh` 的 store 断言照旧通过）。
- `build-app.sh --variant store` 的断言（无 `Contents/Library/LaunchAgents`、无 `TRequestWatchdog*` 符号 / 无 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字符串 / 无 `AppUpdaterSupport`）全部保留并通过。

## 9. 保留在主进程的窗口（评估结论）

- `ScopeSettingsWindow` / `ScopeSettingsView`（集合设置 / 分组设置）：**故意留在主进程**。它编辑的是项目集合数据
  （变量 / 默认请求头 / 默认认证草稿 → `AppModel.saveCollectionSettings` / `saveGroupSettings` → `applyCollectionChange`，
  进撤销栈、写盘、版本快照），依赖主窗口 `AppModel` 的实时状态与撤销栈；不是「偏好设置窗口」（全局规范指的是 ⌘, 设置窗 /
  设置面板）。而且它是 `AuxiliaryWindowHost` 关窗即释放的辅助窗口，不常驻。若以后要迁，需要先给集合设置做 IPC 写回协议，另开。
- `HelpWindow`（键盘快捷键）、`HistoryWindow`、`CredentialManagerWindow`、`EnvironmentManagerWindow`、`RunnerWindow`、
  `VersionHistoryWindow`、`CurlImportWindow` 等：都是项目数据编辑 / 辅助窗口，留在主进程（`AuxiliaryWindowHost` 关窗即释放）。
- `AboutPanel`：系统标准「关于」面板，留在主进程（菜单触发）。

## 10. 测试

`Tests/TRequestAppTests/SettingsHelperTests.swift`（不依赖真实 GUI；真进程部分用 `/bin/sh` 假 helper 脚本 + 包 `HelperProcessClient`）：

- `SettingsHelperProtocolTests`：入口判定（`HelperEndpoint` 的 flag + 环境令牌双条件）、全部消息编解码往返（包 `JSONLineCodec`）、
  容错（空行 / 坏 JSON / 未知 command / 全空消息 / 未知字段）、`response` 需 requestID、行缓冲（包 `JSONLineBuffer`：半行 / 多行 / 逐字节 /
  丢弃坏行 / 超长行整行丢弃 / CRLF 空白）、键集合（守护键不进 `settingsChanged`、键与真实 defaults key 一致）、`ChangeEffects`、
  状态文案双语 + 与 `TRequestWatchdog.statusText` 一致。
- `SettingsWindowModelTests`：默认值加载 / 已存值加载 / 字号加载夹取、每个 setter 的持久化 + `settingsChanged` + 去重 + 非法忽略、
  语言（suite 与标准偏好两条路：L10n 缓存失效 + 通知）、网络保存键、状态 → Cookie 文案、清空请求 requestID 递增、
  守护文案、守护开关乐观翻转 / 无状态不发、更新器开关写偏好 + 键、检查更新发事件。
- `SettingsHelperCoordinatorTests`：ready 推 state、closed 无操作、settingsChanged 转发、setWatchdog（成功 / 失败 / store 无 handler）、
  clearCookies（removed + 新 state）、checkForUpdates（有 / 无 handler）、requestQuit、无 event 消息忽略。
- `SettingsHelperControllerTests`（真进程，`HelperProcessClient`）：`show()` 拉起 + `ready` → state、已在跑再 show 不重复拉起（脚本启动计数 1）、
  helper 退出清状态 + 下次重新拉起（启动计数 2）、事件全部派发到 coordinator、坏行跳过不打断后续消息（空行 / 非 JSON / 未知 command / 非对象 / 未知字段）、
  启动失败不崩 + `lastExitStatus.reason == .launchFailed`、信号退出 `uncaughtSignal`（signal 9）+ 可重拉、shutdown 后不再拉起、
  默认启动配置（`HelperEndpoint.launchArguments` / `launchingEnvironment` / `HelperLauncher` 当前可执行文件 / 环境净化）。
- `SettingsHelperAppIntegrationTests`：`AppModel.applyExternalSettingsChange` 语言生效 / 非语言只 bump revision、
  `L10n.externalChangeNotification`、`SettingsHelperBridge` 状态快照 + 应用变更；源码接线（入口在 watchdog / CLI / 自检 / 迁移之前、
  主进程无 `Settings` 场景与 `SettingsView()`、⌘, 转发、willTerminate 关 helper、`SettingsView` 不依赖 `AppModel`、
  helper 不碰 `TRequestWatchdogController` / `SMAppService` / 不发 `NSApp.terminate`、激活策略 accessory、windowWillClose、
  IPC 骨架确实走 AppHelper：`HelperEndpoint` / `HelperProcessClient` / `HelperHost` / `HelperLauncher`，自写 Wire / LineBuffer /
  WriteChannel / StdinChannel / LineReader / `Process()` / `DispatchSource.makeReadSource` 均已删除）。

守护探针（排除 `--settings-helper`）用例在 `WatchdogSupportTests`（见 `docs/WATCHDOG.md` §11）。
既有测试更新：`WatchdogSupportTests`（迁到 AppWatchdog 包）、`InstallScriptTests`（label / 路径对照 `TRequestWatchdog.configuration`）、
`UpdaterConfigTests`（0.2.0 的 `preparesWatchdogForReplacement` / `restoreWatchdogAfterFailedReplacement` + `Package.resolved` 0.2.0）。

## 11. 实测（2026-12-31 16:34–16:50，Asia/Shanghai，屏幕解锁，Apple M1 Max / macOS 27.3.1，worktree `feat/settings-helper` 的 `build-app.sh` 产物）

**direct（`build/tRequest.app`，worktree 本地 release 构建）**

| 步骤 | 观察 |
|---|---|
| 打开 app | 主进程 pid 46105，footprint 77 MB；菜单「关于 tRequest / 设置… / 检查更新…」 |
| 点「设置…」 | 新进程 `…/tRequest --settings-helper`（pid 46546，ppid 46105）；`CGWindowList`：pid 46546 有窗口 `设置` 480×748，pid 46105 只有 `tRequest` 主窗（**主进程无设置窗**）；helper footprint 40 MB，主进程仍 77 MB |
| 窗口内容（AX） | 语言 / 请求 / 编辑器 / Cookie / 网络 / 进程守护 / 更新 / 关于 全部区都在；`版本 0.1.0（1）`、`Bundle ID io.github.gabinlin1990.trequest`、`分发变体 direct` |
| 语言切 English | helper 窗口标题 → `Settings`、各区文案英文；`defaults appLanguage = en`；主进程菜单 `Environment` / `Run` 变英文、欢迎页 `A local-first, native macOS API client` / `New Project…` / `Recent Projects` 全部英文（**主进程立即生效**） |
| 正文字号 / 行号开关 | AX 按「响应体默认显示行号」→ `defaults showLineNumbers = 0`（helper UI 同步） |
| 超时 | AX 聚焦 + 键入 `30` 回车 → `defaults requestTimeoutSeconds = 30` |
| 进程守护开关切关 | helper 显示 `Off`，主进程 `defaults crashWatchdogEnabled = 0`、`watchdog/running.json` 被删（主进程 `setEnabled(false)` 生效） |
| 再切开 | `defaults crashWatchdogEnabled = 1`、`running.json` 重新写出（worktree 路径下 `SMAppService` 登记失败 → 状态显示「登记失败：Operation not permitted」，属该构建位置的环境现象，与 helper 无关） |
| 关窗（红点，AX 按 close button） | helper 46546 立即消失；只剩主窗；主进程 footprint 45 MB（读数回落，非上涨） |
| 3 次「点设置… → 关窗」循环 | 每次新 helper（52208 / 52395 / 52563），每次关窗后 helper 进程消失；主进程 footprint 46 MB / 46 MB / 46 MB（**不涨**）；窗口数始终 1 |
| 已在跑再点「设置…」 | 仍只有 1 个 helper、1 个窗口（激活已有窗口，不重复拉起） |
| 设置窗开着时主进程菜单退出 | 主进程 + helper 都退出；`watchdog/running.json` 清掉（正常退出） |
| helper 窗口里按 ⌘Q | 主进程一起正常退出（`requestQuit`），无残留进程 / 无 running 标记 |
| helper 窗口里按 ⌘W | helper 退出、主进程留着继续跑 |

说明：`footprint` 读数在 77 → 45/46 MB 间波动（首次绘制缓存被回收），关键是没有「开过设置后主进程常驻变高」——每次循环前后同值 46 MB。

**store（`build/tRequest-store.app`，`-D TREQUEST_STORE` + 沙盒 entitlements）**

- 点「设置…」→ helper `…/tRequest-store.app/Contents/MacOS/tRequest --settings-helper`（pid 65870）窗口 `Settings`；
  AX 分区 = Language / Requests / Editor / Cookie / Network / About（**无 Process Watchdog、无 Updates**，store 裁剪正常）。
- 语言切「简体中文」→ helper 标题/分区中文、主进程菜单 `环境` / `运行` 中文（store 跨进程也生效）。
- 关窗 → helper 消失，主进程继续跑；菜单退出正常退出。
- 注：store 沙盒运行在 `~/Library/Containers/io.github.gabinlin1990.trequest/` 写了自己的偏好（44 KB），测试后没删（可能有并行线程共用）。

**清理**：测试期间改过的偏好键（`appLanguage` / `requestTimeoutSeconds` / `showLineNumbers` / `crashWatchdogEnabled`）已删回原样；
e2e 用的 worktree 构建、`/tmp/tr-sh-*` 临时工具已删；测试完重新从 main 构建并打开最新 direct app。

## 12. 刻意简化 / 限制

- 首次按 ⌘, 要等 helper 冷启动（实测 < 1 s 窗口出现，含 AppKit/SwiftUI 首次加载）；之后每次关窗都退出，所以每次都是冷启动。
- 设置窗不记住位置 / 尺寸（每次居中、固定 480×720，与原设置窗一致）。
- 跨进程偏好同步：helper 改完一律发 `settingsChanged` 显式应用（语言立即；其它键主进程本来就是现读）；
  不依赖「另一个进程改 `UserDefaults` 时 `UserDefaults.didChangeNotification` 会不会来」。
- Cookie 条数 / 守护状态是主进程推的快照：设置窗开着期间主进程里 Cookie 变了（比如后台请求）不会实时刷新 —— 关窗重开即最新。
  （设置窗是 modal 感的前台窗口，主窗口期间基本不会发请求。）
- helper 不跑「检查更新」：只发事件让主进程弹更新面板（更新器单例只在主进程）。
- 守护登记失败（如未被系统允许 / 非 /Applications 构建）时状态为「登记失败：…」—— 与之前主进程内显示一致（`WatchdogController` 行为未改）。
- `osascript tell application id … to quit` 若命中的是 helper（同 bundle id、当时是它在前台）只会关掉 helper 的设置窗；主进程继续跑。
  正常路径是主进程菜单 ⌘Q / helper 里按 ⌘Q（`requestQuit` → 主进程正常退出）。
- **2026-12-31 已换成公共包 AppHelper 0.1.0**（见开头说明）：`HelperEndpoint` / JSON Lines / `HelperHost` / `HelperProcessClient`；
  消息 Codable / 设置 UI / L10n / 数据源仍留 app。迁移后真机复验（直连 AppHelper 版 helper）：⌘, 拉起 `--settings-helper`（ppid 主进程）、
  语言 English ↔ 简体中文 helper 与主窗口即时切换且 `appLanguage` 落盘、关窗 helper 消失、3 轮开关循环无残留 / 主进程 RSS 不涨
  （123.3–123.5 MB）、已开再点不重拉；store 变体同样拉起 helper 且无「进程守护 / 更新」区（记录见 `docs/WATCHDOG.md` §12.1）。
