import SwiftUI
import AppKit

@main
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
        .commands {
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
