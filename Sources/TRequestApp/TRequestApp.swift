import SwiftUI
import AppKit

/// 进程入口：先拦截 `--self-test`（无窗口、不激活 App），否则走正常 SwiftUI App。
@main
enum TRequestLauncher {
    static func main() {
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

            Button("复制请求") {
                if let id = model.selectedRequestID { model.duplicateRequest(id: id) }
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(model.selectedRequestID == nil)

            Button("删除请求") {
                if let id = model.selectedRequestID { model.deleteRequest(id: id) }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(model.selectedRequestID == nil)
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

            Button("发送请求") {
                model.send()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(model.projectURL == nil || model.isSending)

            Button("取消请求") {
                model.cancel()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!model.isSending)
        }

        CommandMenu("环境") {
            Button("无环境") {
                model.selectedEnvironmentID = nil
            }
            Divider()
            ForEach(model.environments) { environment in
                Button(environment.name) {
                    model.selectedEnvironmentID = environment.id
                }
            }
        }

        CommandGroup(replacing: .help) {
            Button("键盘快捷键…") {
                HelpWindow.show()
            }
        }
    }
}

/// 让 SwiftPM 构建出来的可执行文件也能正常成为前台 App（有 .app 包时同样适用）。
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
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
