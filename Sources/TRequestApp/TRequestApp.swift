import SwiftUI
import AppKit
import TRequestCore

/// 进程入口：先拦截命令行子命令（`run` / `--version` / `--help`）与 `--self-test`
/// （无窗口、不激活 App、不建 NSApplication），否则走正常 SwiftUI App。
@main
enum TRequestLauncher {
    static func main() {
        // 命令行：`trequest run …` / `trequest --version` / `--help`（见 CLIEntry.swift）。
        if let code = CLIEntry.runIfRequested(arguments: CommandLine.arguments) {
            exit(code)
        }
        if let code = SelfTestEntry.runIfRequested(arguments: CommandLine.arguments) {
            exit(code)
        }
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
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1100, height: 720)
        .windowToolbarStyle(.unified)
        .commands { commands }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }

    @MainActor
    @CommandsBuilder
    private var commands: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("关于 tRequest") {
                AboutPanel.show()
            }
        }

        // 应用菜单 → 关于下面：检查更新（AppUpdater 的检查 / 进度 / 说明面板都由它接管）
        CommandGroup(after: .appInfo) {
            Button("检查更新…") {
                AppUpdaterSupport.shared.checkForUpdates()
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("新建项目…") {
                model.createProject()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("打开项目…") {
                model.openProject()
            }
            .keyboardShortcut("o", modifiers: .command)

            Divider()

            Button("新建请求") {
                model.newRequest()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(model.projectURL == nil)

            Button("导入 cURL…") {
                CurlImportWindow.show(model: model)
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Button("导入 OpenAPI…") {
                model.chooseOpenAPIImportFile()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Button("导入 Postman…") {
                model.choosePostmanImportFile()
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Button("导出 OpenAPI…") {
                model.beginOpenAPIExport()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Divider()

            Button("Git…") {
                GitWindow.show(model: model)
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)

            Button(model.selectedCount > 1 ? "制作 \(model.selectedCount) 项副本" : "制作副本") {
                model.duplicateRequests(ids: model.selectedRequestIDs)
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(model.selectedRequestIDs.isEmpty)

            Button(model.selectedCount > 1 ? "删除 \(model.selectedCount) 项" : "删除请求") {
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
            Button("保存请求") {
                model.saveDraft()
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(model.projectURL == nil)
        }

        CommandGroup(after: .pasteboard) {
            Divider()

            Button(model.draftRequestMode == .sse ? "连接 SSE" : "发送请求") {
                model.send()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(model.projectURL == nil || model.isSending)

            Button(model.draftRequestMode == .sse ? "停止 SSE" : "取消请求") {
                model.cancel()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!model.isSending)

            Divider()

            Button("复制为 cURL") {
                model.copyDraftAsCurl()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil || !model.draftIsPersisted)

            Menu("复制为代码") {
                ForEach(CodeSnippetLanguage.allCases, id: \.self) { language in
                    Button(language.displayName) {
                        model.copyDraftAsCode(language: language)
                    }
                }
            }
            .disabled(model.projectURL == nil || !model.draftIsPersisted)
        }

        // 环境菜单：动态列出当前项目的环境（打勾 = 当前环境）+ 管理入口。
        CommandMenu("环境") {
            Toggle("无环境", isOn: Binding(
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

            Button("管理环境…") {
                EnvironmentManagerWindow.show(model: model)
            }
            .disabled(model.projectURL == nil)

            Button(model.contextVariables.isEmpty ? "清空变量上下文" : "清空变量上下文（\(model.contextVariables.count)）") {
                model.clearContextVariables()
            }
            .disabled(model.contextVariables.isEmpty)

            Divider()

            // 凭证仓库是用户级的（跨项目共享），不依赖打开项目。
            Button("凭证管理…") {
                CredentialManagerWindow.show(model: model)
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
        }

        // 运行 → 批量运行窗口（Collection Runner：选集合 / 请求子集 → 并发集成测试 → 表格报告 + 导出）
        CommandMenu("运行") {
            Button("运行集合…") {
                RunnerWindow.show(model: model)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)
        }

        // 显示 → 显示历史…（独立窗口：列表 / 搜索 / 详情 / 重新发送 / 载入到编辑器 / 清空）
        CommandGroup(after: .toolbar) {
            Divider()
            Button("显示历史…") {
                HistoryWindow.show(model: model)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(model.projectURL == nil)
        }

        CommandGroup(replacing: .help) {
            Button("键盘快捷键…") {
                HelpWindow.show()
            }
        }
    }
}

/// 让 SwiftPM 构建出来的可执行文件也能正常成为前台 App（有 .app 包时同样适用）。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // 启动后延迟 1.5 秒自动检查更新（24h 内最多一次；设置里可关；失败静默）——见 UpdateSupport.swift
        AppUpdaterSupport.scheduleAutoCheckAfterLaunch()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// 标准「关于 tRequest」面板（系统自带样式，版本号读 Info.plist）。
@MainActor
enum AboutPanel {
    static func show() {
        let credits = NSAttributedString(
            string: "本地优先的 macOS API 测试客户端\n请求在本机执行，凭证只记引用不落明文。",
            attributes: [.font: NSFont.systemFont(ofSize: 11)]
        )
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}
