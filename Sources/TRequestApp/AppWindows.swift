import SwiftUI
import AppKit
import TRequestCore
// store 变体（-D TREQUEST_STORE）：不带更新器 UI（设置「更新」区整段不编译，见下）。
#if !TREQUEST_STORE
import AppUpdaterUI
#endif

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
    /// 更新区状态：版本号、标签、手动检查入口（自动检查开关读写 AppUpdater 的偏好
    /// `tRequest.update.preferences.v1` 的 `autoRemindersDisabled` 反向；默认关，见 `AppUpdaterSupport`）。
    /// store 变体（-D TREQUEST_STORE）整块不编译。
    #if !TREQUEST_STORE
    @StateObject private var updater: UpdaterSettingsModel
    /// 「自动检查更新」开关当前值（默认关：启动不联网检查，见 `AppUpdaterSupport.prepareAutoCheckPreference`）。
    @State private var autoCheckEnabled = AppUpdaterSupport.isAutoCheckEnabled()

    init() {
        _updater = StateObject(wrappedValue: UpdaterSettingsModel(controller: AppUpdaterSupport.shared))
    }
    #endif
    /// 进程守护（direct 变体）：设置开关 + 状态（默认开；只恢复异常退出。见 `WatchdogController.swift`、`docs/WATCHDOG.md`）。
    #if !TREQUEST_STORE
    @ObservedObject private var watchdog = WatchdogController.shared
    #endif

    var body: some View {
        Form {
            languageSection
            Section(L10n.t("请求", "Requests")) {
                LabeledContent(L10n.t("超时（秒）", "Timeout (seconds)")) {
                    TextField(L10n.t("超时", "Timeout"), value: $timeoutSeconds, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                }
                Text(L10n.t("单个请求超过这个时间就取消，默认 60 秒。", "A request is cancelled once it runs longer than this. Defaults to 60 seconds."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section(L10n.t("编辑器", "Editor")) {
                Stepper(L10n.t("正文字号：\(Int(editorFontSize)) pt", "Body font size: \(Int(editorFontSize)) pt"), value: $editorFontSize, in: 10...20, step: 1)
                Toggle(L10n.t("响应体默认显示行号", "Show line numbers in response bodies"), isOn: $showLineNumbers)
            }
            cookieSection
            NetworkSettingsSection(model: networkModel)
            #if !TREQUEST_STORE
            watchdogSection
            #endif
            #if !TREQUEST_STORE
            Section(L10n.t("更新", "Updates")) {
                Toggle(updater.autoCheckLabel, isOn: Binding(
                    get: { autoCheckEnabled },
                    set: { newValue in
                        autoCheckEnabled = newValue
                        AppUpdaterSupport.setAutoCheckEnabled(newValue)
                    }
                ))
                Text(L10n.t(
                    "默认关闭：启动时不联网检查。打开后启动 1.5 秒后自动检查（24 小时内最多一次）；也可以随时用下面的「检查更新…」手动检查。",
                    "Off by default, so launch makes no network calls. When on, checks shortly after launch (at most once every 24 hours). Use Check for Updates… below at any time."
                ))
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
            #endif
            Section(L10n.t("关于", "About")) {
                LabeledContent("Bundle ID", value: Bundle.main.bundleIdentifier ?? "—")
                LabeledContent(L10n.t("分发变体", "Distribution"), value: AppVariant.current.rawValue)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 720)
        .alert(L10n.t("清空当前项目的全部 Cookie？", "Clear all cookies for the current project?"), isPresented: $showClearCookiesConfirm) {
            Button(L10n.t("清空", "Clear"), role: .destructive) { model.clearCookies() }
            Button(L10n.t("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.t(
                "会清掉内存和 \(cookieLocationText) 里的 \(model.cookieCount) 条 Cookie，不能撤销。",
                "This clears the cookies in memory and in \(cookieLocationText) — \(model.cookieCount) in total. It cannot be undone."
            ))
        }
    }

    /// 语言区：界面语言（跟随系统 / 简体中文 / English）→ `AppModel.setAppLanguage`（写 UserDefaults + 广播刷新）。
    private var languageSection: some View {
        Section(L10n.t("语言", "Language")) {
            Picker(L10n.t("界面语言", "Interface Language"), selection: Binding(
                get: { model.appLanguage },
                set: { model.setAppLanguage($0) }
            )) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.displayName).tag(language)
                }
            }
            .pickerStyle(.menu)
            Text(L10n.t(
                "切换后主界面与设置立即刷新；已经打开的快捷键说明窗重开一次生效。",
                "The main window and settings refresh right away; the keyboard shortcuts window picks up the change when reopened."
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// Cookie 区：自动管理开关 + 当前项目 jar 的条数 + 清空按钮（带确认）。
    private var cookieSection: some View {
        Section("Cookie") {
            Toggle(L10n.t("自动管理 Cookie", "Manage Cookies Automatically"), isOn: $cookieJarEnabled)
            Text(L10n.t(
                "开启后：响应的 Set-Cookie 存进当前项目的 \(cookieLocationText)（不进 Git），之后对同域名的请求自动带上 Cookie；请求里手写的 Cookie 头仍然优先。关掉后不做 Cookie 管理（回到系统会话内 cookie 的旧行为）。",
                "When on, Set-Cookie response headers are stored in this project's \(cookieLocationText) (not committed to Git), and later requests to the same domain send those cookies automatically. A Cookie header you type yourself still wins. When off, cookies are left to the system session, as before."
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Text(cookieScopeText)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("清空 Cookie（\(model.cookieCount)）", "Clear Cookies (\(model.cookieCount))")) {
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
            ? L10n.t("未打开项目：Cookie 只记在内存里", "No project: cookies are kept in memory only")
            : L10n.t("当前项目有 \(model.cookieCount) 条 Cookie", "\(model.cookieCount) cookie(s) in this project")
    }

    #if !TREQUEST_STORE
    /// 进程守护区（direct 变体）：开关 + 说明 + 当前状态（默认开；只恢复异常退出）。
    private var watchdogSection: some View {
        Section(L10n.t("进程守护", "Process Watchdog")) {
            Toggle(
                L10n.t("异常退出后自动重新打开", "Reopen automatically after an unexpected exit"),
                isOn: Binding(
                    get: { watchdog.enabled },
                    set: { watchdog.setEnabled($0) }
                )
            )
            Text(L10n.t(
                "开启后由系统后台（launchd）看守：应用崩溃或被强制退出时自动重新打开；正常退出（⌘Q）、更新替换与关机 / 注销不会触发。重新打开只做普通冷启动，不恢复未完成的请求。",
                "When on, a system background agent (launchd) watches the app and reopens it after a crash or force-quit. A normal quit (⌘Q), an update hand-off, and shutdown/logout do not trigger it. Reopening is a plain cold start: unfinished requests are not restored."
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent(L10n.t("状态", "Status")) {
                Text(watchdog.statusText)
                    .foregroundStyle(.secondary)
            }
            if watchdog.pausedRecoveredAtLaunch {
                Text(L10n.t(
                    "上次因多次异常退出已暂停自动恢复；本次手动启动已清零并重新启用。",
                    "Auto-recovery was paused after repeated unexpected exits. This manual launch reset the counter and re-enabled it."
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
    #endif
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
        candidate.title = L10n.t("键盘快捷键", "Keyboard Shortcuts")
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
        (L10n.t("新建项目", "New Project"), "⇧⌘N"),
        (L10n.t("打开项目", "Open Project"), "⌘O"),
        (L10n.t("新建请求", "New Request"), "⌘N"),
        (L10n.t("新建分组", "New Group"), "⌥⌘N"),
        (L10n.t("新建集合", "New Collection"), L10n.t("仅菜单 / 侧栏项目区 ⋯", "Menu only / sidebar project ⋯")),
        (L10n.t("重命名（选中的请求）", "Rename (selected request)"), L10n.t("Return / 仅菜单", "Return / menu only")),
        (L10n.t("侧栏新建 / 更多操作", "Sidebar new / more actions"), L10n.t("集合 · 分组标题的 + 与 ⋯，请求行的 ⋯", "+ and ⋯ on collection / group headers, ⋯ on request rows")),
        (L10n.t("导入 cURL…", "Import cURL…"), "⇧⌘I"),
        (L10n.t("导入 OpenAPI…", "Import OpenAPI…"), "⇧⌘O"),
        (L10n.t("导入 Postman…", "Import Postman…"), "⇧⌘P"),
        (L10n.t("导入 Insomnia…", "Import Insomnia…"), L10n.t("仅菜单", "Menu only")),
        (L10n.t("导出 OpenAPI…", "Export OpenAPI…"), "⇧⌘E"),
        (L10n.t("版本历史…", "Version History…"), "⇧⌘G"),
        (L10n.t("复制为 cURL", "Copy as cURL"), "⇧⌘C"),
        (L10n.t("复制为代码（cURL / Swift / Python / JS）", "Copy as Code (cURL / Swift / Python / JS)"), L10n.t("编辑器按钮 ▾ / 编辑菜单", "Editor button ▾ / Edit menu")),
        (L10n.t("运行集合…", "Run Collection…"), "⇧⌘R"),
        (L10n.t("显示历史…", "Show History…"), "⇧⌘H"),
        (L10n.t("凭证管理…", "Credentials…"), "⇧⌘K"),
        (L10n.t("复制请求", "Duplicate Request"), "⌘D"),
        (L10n.t("删除请求", "Delete Request"), "⌘⌫"),
        (L10n.t("保存请求", "Save Request"), "⌘S"),
        (L10n.t("发送请求", "Send Request"), "⌘↩"),
        (L10n.t("取消请求", "Cancel Request"), "⌘."),
        (L10n.t("设置", "Settings"), "⌘,"),
        (L10n.t("搜索请求", "Search Requests"), L10n.t("侧栏顶部搜索框", "Search field at the top of the sidebar"))
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("键盘快捷键", "Keyboard Shortcuts"))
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
            Text(L10n.t("请求改动会自动保存到项目目录并记入本地版本历史（.trequest/versions）；凭证只记引用，不写明文。", "Changes are saved automatically to the project folder and recorded in local version history (.trequest/versions). Credentials are stored as references only, never in plain text."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 470, height: 608, alignment: .topLeading)
    }
}
