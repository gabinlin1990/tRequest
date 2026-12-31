import SwiftUI
import AppKit
import TRequestCore

/// 设置窗口内容（⌘,）：只放界面层 / 本机偏好，不动项目数据。
///
/// 跑在按需拉起的 `--settings-helper` 子进程里（见 `SettingsHelperWindow.swift`、`docs/SETTINGS-HELPER.md`）；
/// 数据来自 `SettingsWindowModel`（本机偏好 + 主进程推送的运行时状态），**不依赖主窗口模型**。
@MainActor
struct SettingsView: View {
    @ObservedObject var settings: SettingsWindowModel
    /// 清空 Cookie 的确认弹窗。
    @State private var showClearCookiesConfirm = false
    /// 超时（秒）输入框里的文本。**不用 `TextField(value:format:)`**：数字格式在键入过程中就会插千分位
    /// 逗号，光标被挤乱、多打的位被吃掉（实测 `30303030` 变成 `3,030` → 当成 3030 直接存下去，等于绕过校验）。
    /// 所以这里自己拿字符串：提交（回车）时解析 + 交给 `SettingsWindowModel` 校验，失败就把文本弹回已保存的值。
    @State private var timeoutText: String = ""

    init(settings: SettingsWindowModel) {
        self.settings = settings
        _timeoutText = State(initialValue: SettingsWindowModel.timeoutEditText(settings.timeoutSeconds))
    }

    /// 提交超时输入框：合法 → 写盘并把文本规范成新值；不合法 → 模型给红字提示，文本弹回旧值（焦点不动）。
    private func commitTimeoutText() {
        timeoutText = settings.commitTimeoutText(timeoutText)
    }

    var body: some View {
        Form {
            languageSection
            Section(L10n.t("请求", "Requests")) {
                LabeledContent(L10n.t("超时（秒）", "Timeout (seconds)")) {
                    TextField(L10n.t("超时", "Timeout"), text: $timeoutText)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                        .onSubmit { commitTimeoutText() }
                }
                if let timeoutError = settings.timeoutValidationMessage {
                    Text(timeoutError)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    Text(L10n.t(
                        "单个请求超过这个时间就取消，可填 1–3600 秒，默认 60 秒。",
                        "A request is cancelled once it runs longer than this. 1–3600 seconds; defaults to 60."
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section(L10n.t("编辑器", "Editor")) {
                Stepper(L10n.t("正文字号：\(Int(settings.editorFontSize)) pt", "Body font size: \(Int(settings.editorFontSize)) pt"),
                        value: Binding(
                            get: { settings.editorFontSize },
                            set: { settings.setEditorFontSize($0) }
                        ),
                        in: SettingsWindowModel.editorFontSizeRange,
                        step: 1)
                Toggle(L10n.t("响应体默认显示行号", "Show line numbers in response bodies"), isOn: Binding(
                    get: { settings.showLineNumbers },
                    set: { settings.setShowLineNumbers($0) }
                ))
            }
            cookieSection
            NetworkSettingsSection(model: settings.networkModel, onSaved: { settings.networkSettingsDidSave() })
            #if !TREQUEST_STORE
            watchdogSection
            updaterSection
            #endif
            Section(L10n.t("关于", "About")) {
                LabeledContent("Bundle ID", value: Bundle.main.bundleIdentifier ?? "—")
                LabeledContent(L10n.t("分发变体", "Distribution"), value: AppVariant.current.rawValue)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 720)
        .alert(L10n.t("清空当前项目的全部 Cookie？", "Clear all cookies for the current project?"), isPresented: $showClearCookiesConfirm) {
            Button(L10n.t("清空", "Clear"), role: .destructive) { settings.requestClearCookies() }
            Button(L10n.t("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.t(
                "会清掉内存和 \(settings.cookieLocationText) 里的 \(settings.state.cookieCount) 条 Cookie，不能撤销。",
                "This clears the cookies in memory and in \(settings.cookieLocationText) — \(settings.state.cookieCount) in total. It cannot be undone."
            ))
        }
    }

    /// 语言区：界面语言（跟随系统 / 简体中文 / English）→ 写 UserDefaults + 通知主进程。
    private var languageSection: some View {
        Section(L10n.t("语言", "Language")) {
            Picker(L10n.t("界面语言", "Interface Language"), selection: Binding(
                get: { settings.language },
                set: { settings.setLanguage($0) }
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
            Toggle(L10n.t("自动管理 Cookie", "Manage Cookies Automatically"), isOn: Binding(
                get: { settings.cookieJarEnabled },
                set: { settings.setCookieJarEnabled($0) }
            ))
            Text(L10n.t(
                "开启后：响应的 Set-Cookie 存进当前项目的 \(settings.cookieLocationText)（不进 Git），之后对同域名的请求自动带上 Cookie；请求里手写的 Cookie 头仍然优先。关掉后不做 Cookie 管理（回到系统会话内 cookie 的旧行为）。",
                "When on, Set-Cookie response headers are stored in this project's \(settings.cookieLocationText) (not committed to Git), and later requests to the same domain send those cookies automatically. A Cookie header you type yourself still wins. When off, cookies are left to the system session, as before."
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Text(settings.cookieScopeText)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(settings.cookieButtonTitle) {
                    showClearCookiesConfirm = true
                }
                .disabled(settings.state.cookieCount == 0)
            }
        }
    }

    #if !TREQUEST_STORE
    /// 进程守护区（direct 变体）：开关 + 说明 + 当前状态（默认开；只恢复异常退出）。
    /// 开关不直接写偏好：发 `setWatchdog` 事件让主进程 `WatchdogController.setEnabled` 登记 / 注销 agent。
    private var watchdogSection: some View {
        Section(L10n.t("进程守护", "Process Watchdog")) {
            Toggle(
                L10n.t("异常退出后自动重新打开", "Reopen automatically after an unexpected exit"),
                isOn: Binding(
                    get: { settings.state.watchdogEnabled ?? true },
                    set: { settings.setWatchdogEnabled($0) }
                )
            )
            .disabled(settings.state.watchdogEnabled == nil)
            Text(L10n.t(
                "开启后由系统后台（launchd）看守：应用崩溃或被强制退出时自动重新打开；正常退出（⌘Q）、更新替换与关机 / 注销不会触发。重新打开只做普通冷启动，不恢复未完成的请求。",
                "When on, a system background agent (launchd) watches the app and reopens it after a crash or force-quit. A normal quit (⌘Q), an update hand-off, and shutdown/logout do not trigger it. Reopening is a plain cold start: unfinished requests are not restored."
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent(L10n.t("状态", "Status")) {
                Text(settings.watchdogStatusText)
                    .foregroundStyle(.secondary)
            }
            if settings.state.watchdogPausedRecovered {
                Text(L10n.t(
                    "上次因多次异常退出已暂停自动恢复；本次手动启动已清零并重新启用。",
                    "Auto-recovery was paused after repeated unexpected exits. This manual launch reset the counter and re-enabled it."
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 更新区（direct 变体）：自动检查开关 + 说明 + 版本号 + 「检查更新…」（检查更新回主进程执行）。
    private var updaterSection: some View {
        Section(L10n.t("更新", "Updates")) {
            Toggle(settings.autoCheckLabel, isOn: Binding(
                get: { settings.autoCheckEnabled },
                set: { settings.setAutoCheckEnabled($0) }
            ))
            Text(L10n.t(
                "默认关闭：启动时不联网检查。打开后启动 1.5 秒后自动检查（24 小时内最多一次）；也可以随时用下面的「检查更新…」手动检查。",
                "Off by default, so launch makes no network calls. When on, checks shortly after launch (at most once every 24 hours). Use Check for Updates… below at any time."
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Text(settings.updaterVersionText)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(settings.checkNowTitle) {
                    settings.checkForUpdates()
                }
            }
        }
    }
    #endif
}
