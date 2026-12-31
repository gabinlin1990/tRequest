import SwiftUI
import AppKit
import TRequestCore

/// 进程入口：先拦截 `--settings-helper` 子进程、watchdog 守护模式、命令行子命令
/// （`run` / `--version` / `--help`）与 `--self-test`（无窗口、不激活 App、不建 NSApplication / 不建主窗口），
/// 否则走正常 SwiftUI App。
@main
enum TRequestLauncher {
    static func main() {
        // 设置窗口 helper 子进程（`--settings-helper` + 环境变量 `TREQUEST_SETTINGS_HELPER=1`）：
        // 自己起一个 accessory NSApplication 只跑设置窗，不建主窗口 / 不跑 CLI / 自检 / 迁移 / watchdog。
        // 放在最前面：helper 继承环境时即使带上了 watchdog 标记也不会误进守护模式。
        if SettingsHelper.shouldRun() {
            MainActor.assumeIsolated {
                SettingsHelper.runAsHelperAndExit()
            }
        }
        #if !TREQUEST_STORE
        // 进程守护（direct 变体）：launchd 的 LaunchAgent（`SMAppService.agent`）用同一二进制 +
        // 环境变量 `TREQUEST_WATCHDOG_AGENT=1` 拉起 → 进守护（watchdog）循环，不建 NSApplication、
        // 不跑 CLI / 自检 / 迁移。必须放在最前面（见 TRequestWatchdog.swift、docs/WATCHDOG.md）。
        if TRequestWatchdog.agentShouldRun() {
            TRequestWatchdog.runAgentAndExit()
        }
        #endif
        // 命令行：`trequest run …` / `trequest --version` / `--help`（见 CLIEntry.swift）。
        if let code = CLIEntry.runIfRequested(arguments: CommandLine.arguments) {
            exit(code)
        }
        if let code = SelfTestEntry.runIfRequested(arguments: CommandLine.arguments) {
            exit(code)
        }
        #if !TREQUEST_STORE
        // direct（非沙盒）变体首次启动：把旧沙盒容器里的偏好 / 凭证仓库搬到非沙盒位置（幂等，失败只记日志；
        // 必须在 AppModel / L10n 读偏好之前跑）。store 变体本身就在容器里，不迁。
        AppDataMigration.runIfNeeded()
        #endif
        TRequestApp.main()
    }
}

struct TRequestApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("tRequest") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: MainWindowLayout.minWidth, minHeight: MainWindowLayout.minHeight)
        }
        .defaultSize(width: MainWindowLayout.defaultWidth, height: MainWindowLayout.defaultHeight)
        .windowToolbarStyle(.unified)
        .commands { commands }
        // 注意：这里**没有** SwiftUI `Settings { … }` 场景 —— 设置窗口（⌘,）跑在按需拉起的
        // `--settings-helper` 子进程里（菜单「设置…」见下面 .appSettings），主进程不创建 / 不持有设置窗
        //（关窗后 helper 退出，AppKit / SwiftUI 的内存随进程归还）。见 docs/SETTINGS-HELPER.md。
    }

    @MainActor
    @CommandsBuilder
    private var commands: some Commands {
        // 应用菜单顶部：关于 tRequest + 设置…（⌘,）。
        // 设置不再用 SwiftUI `Settings` 场景（已删）：菜单项放进同一组里，调 `SettingsHelperBridge.show` →
        // 按需拉起 `--settings-helper` 子进程 / 已在跑则激活窗口；关窗 helper 退出释放内存（docs/SETTINGS-HELPER.md）。
        // 注：SwiftUI `CommandsBuilder` 顶层最多 10 个元素，所以和「关于」并进同一个 CommandGroup。
        CommandGroup(replacing: .appInfo) {
            Button(L10n.t("关于 tRequest", "About tRequest")) {
                AboutPanel.show()
            }
            Button(L10n.t("设置…", "Settings…")) {
                SettingsHelperBridge.shared.show(model: model)
            }
            .keyboardShortcut(",", modifiers: .command)
        }


        // 应用菜单 → 关于下面：检查更新（AppUpdater 的检查 / 进度 / 说明面板都由它接管）
        // store 变体（-D TREQUEST_STORE）没有更新器：整组菜单不编译（见 UpdateSupport.swift）。
        #if !TREQUEST_STORE
        CommandGroup(after: .appInfo) {
            Button(L10n.t("检查更新…", "Check for Updates…")) {
                AppUpdaterSupport.shared.checkForUpdates()
            }
        }
        #endif

        CommandGroup(replacing: .newItem) {
            Button(L10n.t("新建项目…", "New Project…")) {
                model.createProject()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button(L10n.t("打开项目…", "Open Project…")) {
                model.openProject()
            }
            .keyboardShortcut("o", modifiers: .command)

            Divider()

            Button(L10n.t("新建请求", "New Request")) {
                model.newRequest()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(model.projectURL == nil)

            // 和侧栏的 + / ⋯ 按钮同一套动作（不再只能靠快捷键或右键）。
            Button(L10n.t("新建分组", "New Group")) {
                model.newGroupFromSelectionOrFirstCollection()
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
            .disabled(model.projectURL == nil)

            Button(L10n.t("新建集合", "New Collection")) {
                model.newCollection()
            }
            .disabled(model.projectURL == nil)

            Button(L10n.t("重命名", "Rename")) {
                model.renameSelectedItem()
            }
            .disabled(model.projectURL == nil || model.primaryRequestID == nil)

            Button(L10n.t("导入 cURL…", "Import cURL…")) {
                CurlImportWindow.show(model: model)
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Button(L10n.t("导入 OpenAPI…", "Import OpenAPI…")) {
                model.chooseOpenAPIImportFile()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Button(L10n.t("导入 Postman…", "Import Postman…")) {
                model.choosePostmanImportFile()
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            // 没有快捷键：⇧⌘I 已给「导入 cURL…」、⇧⌘O / ⇧⌘P / ⇧⌘E 也都占用。
            Button(L10n.t("导入 Insomnia…", "Import Insomnia…")) {
                model.chooseInsomniaImportFile()
            }
            .disabled(model.projectURL == nil)

            Button(L10n.t("导出 OpenAPI…", "Export OpenAPI…")) {
                model.beginOpenAPIExport()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Divider()

            Button(L10n.t("版本历史…", "Version History…")) {
                VersionHistoryWindow.show(model: model)
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Button(model.selectedCount > 1
                ? L10n.t("制作 \(model.selectedCount) 项副本", "Duplicate \(model.selectedCount) Items")
                : L10n.t("制作副本", "Duplicate")) {
                model.duplicateRequests(ids: model.selectedRequestIDs)
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(model.selectedRequestIDs.isEmpty)

            Button(model.selectedCount > 1
                ? L10n.t("删除 \(model.selectedCount) 项", "Delete \(model.selectedCount) Items")
                : L10n.t("删除请求", "Delete Request")) {
                model.deleteRequests(ids: model.selectedRequestIDs)
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(model.selectedRequestIDs.isEmpty)
        }

        // 编辑 → 撤销 / 重做：接到 AppModel 的集合级撤销栈（文本编辑时让文本框自己撤销）。
        // 有意不置灰：焦点在文本框里时文本框的撤销栈可用，而集合栈可能是空的。
        CommandGroup(replacing: .undoRedo) {
            Button(model.undoMenuTitle) {
                model.performUndo()
            }
            .keyboardShortcut("z", modifiers: .command)

            Button(model.redoMenuTitle) {
                model.performRedo()
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .saveItem) {
            Button(L10n.t("保存请求", "Save Request")) {
                model.saveDraft()
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(model.projectURL == nil)
        }

        CommandGroup(after: .pasteboard) {
            Divider()

            Button(model.draftRequestMode == .sse
                ? L10n.t("连接 SSE", "Connect SSE")
                : L10n.t("发送请求", "Send Request")) {
                model.send()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(model.projectURL == nil || model.isSending)

            Button(model.draftRequestMode == .sse
                ? L10n.t("停止 SSE", "Stop SSE")
                : L10n.t("取消请求", "Cancel Request")) {
                model.cancel()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!model.isSending)

            Divider()

            Button(L10n.t("复制为 cURL", "Copy as cURL")) {
                model.copyDraftAsCurl()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil || !model.draftIsPersisted)

            Menu(L10n.t("复制为代码", "Copy as Code")) {
                ForEach(CodeSnippetLanguage.allCases, id: \.self) { language in
                    Button(language.displayName) {
                        model.copyDraftAsCode(language: language)
                    }
                }
            }
            .disabled(model.projectURL == nil || !model.draftIsPersisted)
        }

        // 环境菜单：动态列出当前项目的环境（打勾 = 当前环境）+ 管理入口。
        CommandMenu(LocalizedStringKey(L10n.t("环境", "Environment"))) {
            Toggle(L10n.t("无环境", "No Environment"), isOn: Binding(
                get: { model.selectedEnvironmentID == nil },
                set: { isOn in
                    if isOn { model.selectEnvironment(nil) }
                }
            ))
            .disabled(model.projectURL == nil)

            if !model.environments.isEmpty {
                Divider()
                ForEach(model.environments) { environment in
                    Toggle(environment.name, isOn: Binding(
                        get: { model.selectedEnvironmentID == environment.id },
                        set: { isOn in
                            if isOn { model.selectEnvironment(environment.id) }
                        }
                    ))
                }
            }

            Divider()

            Button(L10n.t("管理环境…", "Manage Environments…")) {
                EnvironmentManagerWindow.show(model: model)
            }
            .disabled(model.projectURL == nil)

            Button(model.contextVariables.isEmpty
                ? L10n.t("清空变量上下文", "Clear Variable Context")
                : L10n.t("清空变量上下文（\(model.contextVariables.count)）", "Clear Variable Context (\(model.contextVariables.count))")) {
                model.clearContextVariables()
            }
            .disabled(model.contextVariables.isEmpty)

            Divider()

            // 凭证仓库是用户级的（跨项目共享），不依赖打开项目。
            Button(L10n.t("凭证管理…", "Credentials…")) {
                CredentialManagerWindow.show(model: model)
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
        }

        // 运行 → 批量运行窗口（Collection Runner：选集合 / 请求子集 → 并发集成测试 → 表格报告 + 导出）
        CommandMenu(LocalizedStringKey(L10n.t("运行", "Run"))) {
            Button(L10n.t("运行集合…", "Run Collection…")) {
                RunnerWindow.show(model: model)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)
        }

        // 显示 → 显示历史…（独立窗口：列表 / 搜索 / 详情 / 重新发送 / 载入到编辑器 / 清空）
        CommandGroup(after: .toolbar) {
            Divider()
            Button(L10n.t("显示历史…", "Show History…")) {
                HistoryWindow.show(model: model)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)
        }

        CommandGroup(replacing: .help) {
            Button(L10n.t("入门引导", "Getting Started")) {
                model.showOnboarding()
            }
            if !model.recentProjects.isEmpty {
                Menu(L10n.t("最近项目", "Recent Projects")) {
                    ForEach(model.recentProjects) { project in
                        Button(project.name) {
                            model.openRecentProject(project)
                        }
                    }
                    Divider()
                    Button(L10n.t("清除最近项目", "Clear Recent Projects")) {
                        model.clearRecentProjects()
                    }
                }
            }
            Divider()
            Button(L10n.t("键盘快捷键…", "Keyboard Shortcuts…")) {
                HelpWindow.show()
            }
        }
    }
}

/// 让 SwiftPM 构建出来的可执行文件也能正常成为前台 App（有 .app 包时同样适用）。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    #if !TREQUEST_STORE
    /// 守护登记延后（写标记在启动关键路径，SMAppService 登记延后到首帧之后）。
    private var watchdogRegistrationDeferral: WatchdogRegistrationDeferral?
    private var watchdogWindowObserver: NSObjectProtocol?
    /// 保底延时（秒）：首帧之后主窗口没发「变成 key」通知（后台启动 / 无窗口）时也照常登记。
    static let watchdogRegistrationFallbackDelay: TimeInterval = 0.5
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // 进程守护（direct 变体）：**启动关键路径只写 running 标记**（便宜；崩溃 / kill -9 后守护凭它恢复）。
        // 手动启动清零崩溃计数 + 按版本登记 / 刷新 LaunchAgent（同步 XPC，实测 20–45 ms）延后到首帧之后
        //（主窗口变成 key 或 0.5 s 兜底），不再算进「冷启 → 窗口出现」的 RT。
        // 必须在这里（CLI / `--self-test` 已在入口退出，不会走到这）；见 TRequestWatchdogController.swift、docs/WATCHDOG.md。
        #if !TREQUEST_STORE
        TRequestWatchdogController.shared.writeRunningMarkerBeforeFirstFrame()
        scheduleWatchdogRegistrationAfterFirstFrame()
        #endif
        // 更新：默认**不**在启动时自动检查（冷启不联网）；用户打开「自动检查更新」后才延迟 1.5 秒检查
        //（24h 内最多一次；失败静默）。手动「检查更新…」随时可用——见 UpdateSupport.swift
        // store 变体没有更新器（不编译、不排自动检查）。
        #if !TREQUEST_STORE
        AppUpdaterSupport.scheduleAutoCheckAfterLaunch()
        #endif
    }

    /// 正常退出（⌘Q / 菜单退出 / 更新替换的 terminate）：
    /// 1. 关掉 settings-helper 的 stdin（helper 读到 EOF 立即退出，不留孤儿）；helper 只随主进程活，不写 running 标记。
    /// 2. 删 running 标记 + 注销 LaunchAgent → 守护看到「没有标记」不拉起。崩溃 / `kill -9` 走不到这里，标记残留 → 被守护拉起（见 docs/WATCHDOG.md）。
    func applicationWillTerminate(_ notification: Notification) {
        SettingsHelperBridge.shared.shutdown()
        #if !TREQUEST_STORE
        if let watchdogWindowObserver {
            NotificationCenter.default.removeObserver(watchdogWindowObserver)
            self.watchdogWindowObserver = nil
        }
        watchdogRegistrationDeferral = nil
        TRequestWatchdogController.shared.applicationWillTerminate()
        #endif
    }

    #if !TREQUEST_STORE
    /// 守护登记延后：主窗口变成 key（首帧已在屏幕上）→ 跑包控制器的完整启动（清崩溃状态 + 登记 / 刷新 agent）；
    /// 保底 0.5 s 后没等到 key 通知也跑。只跑一次（`WatchdogRegistrationDeferral` 保证）。
    private func scheduleWatchdogRegistrationAfterFirstFrame() {
        let deferral = WatchdogRegistrationDeferral {
            TRequestWatchdogController.shared.finishLaunchingRegistration()
        }
        watchdogRegistrationDeferral = deferral
        watchdogWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil
        ) { [weak deferral] _ in
            guard let deferral else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { deferral.windowDidBecomeKey() }
            } else {
                Task { @MainActor in deferral.windowDidBecomeKey() }
            }
        }
        let delay = Self.watchdogRegistrationFallbackDelay
        Task { @MainActor [weak deferral] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            deferral?.fallbackTimerFired()
        }
    }
    #endif

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// 标准「关于 tRequest」面板（系统自带样式，版本号读 Info.plist）。
@MainActor
enum AboutPanel {
    static func show() {
        let credits = NSAttributedString(
            string: L10n.t(
                "本地优先的 macOS API 测试客户端\n请求在本机执行，凭证只记引用不落明文。",
                "A local-first macOS API client.\nRequests run on your Mac; credentials are stored as references only, never in plain text."
            ),
            attributes: [.font: NSFont.systemFont(ofSize: 11)]
        )
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}
