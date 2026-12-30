import SwiftUI
import AppKit
import AppUpdaterUI

/// 设置窗口（⌘,）。只放界面层偏好，不动项目数据。
@MainActor
struct SettingsView: View {
    @AppStorage("requestTimeoutSeconds") private var timeoutSeconds: Double = 60
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @AppStorage("showLineNumbers") private var showLineNumbers: Bool = true
    /// 更新区状态：自动检查开关读写 AppUpdater 的偏好（`tRequest.update.preferences.v1` 的
    /// `autoRemindersDisabled` 反向）、版本号、手动检查入口。
    @StateObject private var updater: UpdaterSettingsModel

    init() {
        _updater = StateObject(wrappedValue: UpdaterSettingsModel(controller: AppUpdaterSupport.shared))
    }

    var body: some View {
        Form {
            Section("请求") {
                LabeledContent("超时（秒）") {
                    TextField("超时", value: $timeoutSeconds, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                }
                Text("单个请求超过这个时间就取消，默认 60 秒。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("编辑器") {
                Stepper("正文字号：\(Int(editorFontSize)) pt", value: $editorFontSize, in: 10...20, step: 1)
                Toggle("响应体默认显示行号", isOn: $showLineNumbers)
            }
            Section("更新") {
                Toggle(updater.autoCheckLabel, isOn: $updater.automaticallyChecksForUpdates)
                Text(updater.hintText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text(updater.versionText)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(updater.checkNowTitle) {
                        updater.checkForUpdates()
                    }
                }
            }
            Section("关于") {
                LabeledContent("Bundle ID", value: Bundle.main.bundleIdentifier ?? "—")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 440)
    }
}

/// 帮助 → 键盘快捷键（菜单里打开的小窗口）。
@MainActor
enum HelpWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: HelpView())
            let candidate = NSWindow(contentViewController: hosting)
            candidate.title = "键盘快捷键"
            candidate.styleMask = [.titled, .closable]
            candidate.isReleasedWhenClosed = false
            candidate.center()
            window = candidate
        }
        window?.makeKeyAndOrderFront(nil)
    }
}

struct HelpView: View {
    private let items: [(String, String)] = [
        ("新建项目", "⇧⌘N"),
        ("打开项目", "⌘O"),
        ("新建请求", "⌘N"),
        ("导入 cURL…", "⇧⌘I"),
        ("复制为 cURL", "⇧⌘C"),
        ("显示历史…", "⇧⌘H"),
        ("凭证管理…", "⇧⌘K"),
        ("复制请求", "⌘D"),
        ("删除请求", "⌘⌫"),
        ("保存请求", "⌘S"),
        ("发送请求", "⌘↩"),
        ("取消请求", "⌘."),
        ("设置", "⌘,"),
        ("搜索请求", "侧栏顶部搜索框")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("键盘快捷键")
                .font(.title3.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 6) {
                ForEach(items, id: \.0) { item in
                    GridRow {
                        Text(item.0)
                        Text(item.1)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Text("请求改动会自动保存到项目目录（Git 仓库）；凭证只记引用，不写明文。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 400, height: 340, alignment: .topLeading)
    }
}
