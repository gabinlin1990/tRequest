import SwiftUI
import AppKit
import TRequestCore
import AppUpdaterUI

/// 设置窗口（⌘,）。只放界面层 / 本机偏好，不动项目数据。
@MainActor
struct SettingsView: View {
    /// 主窗口的 AppModel（设置窗口读 `cookieCount` / 调 `clearCookies()`；由 `TRequestApp` 的 Settings 场景注入）。
    @EnvironmentObject private var model: AppModel
    @AppStorage("requestTimeoutSeconds") private var timeoutSeconds: Double = 60
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @AppStorage("showLineNumbers") private var showLineNumbers: Bool = true
    /// 「自动管理 Cookie」开关：与 `AppModel.cookieJarEnabledKey` 是同一个 UserDefaults 键（默认 true）。
    @AppStorage("cookieJarEnabled") private var cookieJarEnabled: Bool = true
    /// 清空 Cookie 的确认弹窗。
    @State private var showClearCookiesConfirm = false
    /// 网络区状态（代理 / 客户端证书 / TLS 选项；密码存 Keychain）。
    @StateObject private var networkModel = NetworkSettingsModel()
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
            cookieSection
            NetworkSettingsSection(model: networkModel)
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
        .frame(width: 480, height: 720)
        .alert("清空当前项目的全部 Cookie？", isPresented: $showClearCookiesConfirm) {
            Button("清空", role: .destructive) { model.clearCookies() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会清掉内存和 \(cookieLocationText) 里的 \(model.cookieCount) 条 Cookie，不能撤销。")
        }
    }

    /// Cookie 区：自动管理开关 + 当前项目 jar 的条数 + 清空按钮（带确认）。
    private var cookieSection: some View {
        Section("Cookie") {
            Toggle("自动管理 Cookie", isOn: $cookieJarEnabled)
            Text("开启后：响应的 Set-Cookie 存进当前项目的 \(cookieLocationText)（不进 Git），之后对同域名的请求自动带上 Cookie；请求里手写的 Cookie 头仍然优先。关掉后不做 Cookie 管理（回到系统会话内 cookie 的旧行为）。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Text(cookieScopeText)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("清空 Cookie（\(model.cookieCount)）") {
                    showClearCookiesConfirm = true
                }
                .disabled(model.cookieCount == 0)
            }
        }
    }

    private var cookieLocationText: String {
        "\(ProjectTemplates.Directory.local)/\(ProjectTemplates.cookieJarFileName)"
    }

    /// 当前 jar 的归属说明（没打开项目 → jar 只在内存里，不落盘）。
    private var cookieScopeText: String {
        model.projectURL == nil
            ? "未打开项目：Cookie 只记在内存里"
            : "当前项目有 \(model.cookieCount) 条 Cookie"
    }
}

/// 辅助窗口宿主（历史 / 凭证 / 环境 / 导入 cURL / 帮助）：**关窗即释放**。
///
/// 以前每个窗口都是 `private static var window` + `isReleasedWhenClosed = false`：第一个次打开后，窗口 /
/// hosting controller / SwiftUI 视图 / NSTextView 就常驻内存再也放不掉（`docs/MEMORY.md` §3.4 W1、§6.2 H5）。
/// 现在每个窗口只静态持有这个 host：它当自己的 `NSWindowDelegate`，`windowWillClose` 里清空静态引用 →
/// 窗口连同里面的视图 / 文本存储一起释放，下次 `show()` 重新创建。
///
/// `isReleasedWhenClosed` 仍设 false：窗口由 ARC 在引用清空后释放，别让 AppKit 在 `close()` 里再放一次。
@MainActor
final class AuxiliaryWindowHost: NSObject, NSWindowDelegate {
    let window: NSWindow
    /// 关窗回调（清空持有者的静态引用）。只调一次。
    var onClose: (() -> Void)?

    init(window: NSWindow, onClose: (() -> Void)? = nil) {
        self.window = window
        self.onClose = onClose
        super.init()
        window.delegate = self
    }

    /// 给 `NSWindowDelegate` 用；也可以在没有窗口的测试里直接调来验证「回调只触发一次」。
    func windowWillClose(_ notification: Notification) {
        let action = onClose
        onClose = nil
        action?()
    }
}

/// 帮助 → 键盘快捷键（菜单里打开的小窗口）。
@MainActor
enum HelpWindow {
    static let windowIdentifier = "tRequest.help"
    private static var host: AuxiliaryWindowHost?

    static func show() {
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: HelpView())
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = "键盘快捷键"
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable]
        candidate.isReleasedWhenClosed = false
        candidate.center()
        host = AuxiliaryWindowHost(window: candidate, onClose: { host = nil })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 测试 / 关停用：关掉帮助窗口（关窗即释放）。
    static func close() {
        host?.window.close()
    }
}

struct HelpView: View {
    private let items: [(String, String)] = [
        ("新建项目", "⇧⌘N"),
        ("打开项目", "⌘O"),
        ("新建请求", "⌘N"),
        ("导入 cURL…", "⇧⌘I"),
        ("导入 OpenAPI…", "⇧⌘O"),
        ("导入 Postman…", "⇧⌘P"),
        ("导出 OpenAPI…", "⇧⌘E"),
        ("Git 面板…", "⇧⌘G"),
        ("复制为 cURL", "⇧⌘C"),
        ("复制为代码（cURL / Swift / Python / JS）", "编辑器按钮 ▾ / 编辑菜单"),
        ("运行集合…", "⇧⌘R"),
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
        .frame(width: 440, height: 474, alignment: .topLeading)
    }
}
