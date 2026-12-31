import Foundation
import TRequestCore
#if !TREQUEST_STORE
import AppUpdaterCore
#endif

/// 设置窗（⌘,，跑在 `--settings-helper` 子进程里）的数据模型：**不依赖主窗口模型**。
///
/// 数据来源分三类：
/// 1. **本机偏好**（UserDefaults，单一事实源）：界面语言 / 超时 / 正文字号 / 行号 / Cookie 开关 / 更新器自动检查 ——
///    helper 直接读写 `UserDefaults.standard`（与主进程同一个 bundle id → 同一个偏好域）；每次写后回
///    `settingsChanged(keys:)` 告诉主进程（语言要重算，其余主进程本来就用时现读）。
/// 2. **网络设置**：`NetworkSettingsModel`（`NetworkSettingsStore`：UserDefaults + Keychain），helper 自己读写；
///    主进程发请求时 `NetworkSettingsStore().load()` 现读，无需通知。
/// 3. **主进程运行时状态**（helper 读不到的）：当前项目 Cookie 数 / 是否打开项目 / 进程守护开关与状态 ——
///    由主进程通过 `state` 消息推送（`apply(state:)`）；清空 Cookie、切守护开关则是发 `event` 请主进程做。
///
/// 单测注入 `defaults`（独立 suite）+ `send` 闭包，不碰真实偏好 / 不拉真 helper。
@MainActor
final class SettingsWindowModel: ObservableObject {
    let defaults: UserDefaults
    /// 发消息给主进程（JSON Lines；helper 服务端注入成 stdout 写通道；测试注入成记录数组）。
    var send: ((SettingsHelperMessage) -> Void)?

    // MARK: - 本机偏好（UserDefaults）

    @Published private(set) var language: AppLanguage
    @Published private(set) var timeoutSeconds: Double
    /// 超时输入框被拒绝后的提示（双语；nil = 没错误）。合法输入 / 写入成功会清掉。
    @Published private(set) var timeoutValidationMessage: String? = nil
    /// 超时输入框被拒绝的次数：每次拒绝 +1，设置页拿它当 TextField 的 `.id`，
    /// 让输入框弹回已保存的旧值（被拒绝的值不写盘，也不该留在框里）。
    @Published private(set) var timeoutRejectedEditCount = 0
    @Published private(set) var editorFontSize: Double
    @Published private(set) var showLineNumbers: Bool
    @Published private(set) var cookieJarEnabled: Bool

    // MARK: - 主进程推送的运行时状态

    @Published private(set) var state = SettingsHelperState.empty

    // MARK: - 更新区（direct；store 整块不编译）

    #if !TREQUEST_STORE
    @Published private(set) var autoCheckEnabled: Bool
    #endif

    /// 网络设置区模型（代理 / 客户端证书 / TLS 选项）。
    let networkModel: NetworkSettingsModel

    init(
        defaults: UserDefaults = .standard,
        send: ((SettingsHelperMessage) -> Void)? = nil,
        networkModel: NetworkSettingsModel? = nil
    ) {
        self.defaults = defaults
        self.send = send
        self.language = AppLanguage(rawValue: defaults.string(forKey: L10n.defaultsKey) ?? "") ?? .system
        self.timeoutSeconds = SettingsWindowModel.storedTimeout(defaults: defaults)
        self.editorFontSize = SettingsWindowModel.storedEditorFontSize(defaults: defaults)
        self.showLineNumbers = SettingsWindowModel.storedShowLineNumbers(defaults: defaults)
        self.cookieJarEnabled = SettingsWindowModel.storedCookieJarEnabled(defaults: defaults)
        #if !TREQUEST_STORE
        self.autoCheckEnabled = AppUpdaterSupport.isAutoCheckEnabled(defaults: defaults)
        #endif
        self.networkModel = networkModel ?? NetworkSettingsModel(store: NetworkSettingsStore(defaults: defaults))
    }

    // MARK: - 默认值（与设置界面展示一致）

    static let defaultTimeoutSeconds: Double = RequestTimeoutLimit.defaultSeconds
    /// 超时秒数允许范围（与 Core `RequestTimeoutLimit.range` 同一份：1…3600 秒）。
    static let timeoutSecondsRange: ClosedRange<Double> = RequestTimeoutLimit.range
    static let defaultEditorFontSize: Double = 12
    static let editorFontSizeRange: ClosedRange<Double> = 10...20
    static let defaultShowLineNumbers = true
    static let defaultCookieJarEnabled = true

    /// 读出来的超时（旧版本没上限校验，偏好里可能有 `30303030` 这类值）：走 Core 的 `effective` 兜底
    /// （非有限 / ≤ 0 → 60；超范围夹到 1…3600）。
    static func storedTimeout(defaults: UserDefaults) -> Double {
        RequestTimeoutLimit.effective(defaults.double(forKey: SettingsHelperKeys.timeoutSeconds))
    }

    static func storedEditorFontSize(defaults: UserDefaults) -> Double {
        guard let value = defaults.object(forKey: SettingsHelperKeys.editorFontSize) as? Double else {
            return defaultEditorFontSize
        }
        return min(max(value, editorFontSizeRange.lowerBound), editorFontSizeRange.upperBound)
    }

    static func storedShowLineNumbers(defaults: UserDefaults) -> Bool {
        guard let value = defaults.object(forKey: SettingsHelperKeys.showLineNumbers) as? Bool else {
            return defaultShowLineNumbers
        }
        return value
    }

    static func storedCookieJarEnabled(defaults: UserDefaults) -> Bool {
        guard let value = defaults.object(forKey: SettingsHelperKeys.cookieJarEnabled) as? Bool else {
            return defaultCookieJarEnabled
        }
        return value
    }

    // MARK: - 本机偏好写入（写 UserDefaults + 更新本地值 + 报给主进程）

    /// 界面语言：写 UserDefaults；标准偏好走 `L10n.language` setter（写偏好 + 清缓存 + 自己这边发通知，
    /// helper 的界面立刻按新语言刷新），然后报 `settingsChanged(["appLanguage"])` 让主进程应用。
    func setLanguage(_ newValue: AppLanguage) {
        guard newValue != language else { return }
        if defaults === UserDefaults.standard {
            L10n.language = newValue
        } else {
            defaults.set(newValue.rawValue, forKey: L10n.defaultsKey)
        }
        language = newValue
        reportChange(keys: [SettingsHelperKeys.appLanguage])
    }

    /// 超时秒数：只接受 `SettingsWindowModel.timeoutSecondsRange`（1…3600 秒）内的有限值。
    /// 超范围 / 非有限 → **拒绝写入**（偏好和 `timeoutSeconds` 都不动），给 `timeoutValidationMessage` 提示，
    /// 并 `timeoutRejectedEditCount + 1` 让设置页把输入框弹回已保存的旧值。合法值写盘并清掉提示。
    func setTimeoutSeconds(_ newValue: Double) {
        guard RequestTimeoutLimit.isAllowed(newValue) else {
            timeoutValidationMessage = timeoutRangeMessage
            timeoutRejectedEditCount += 1
            return
        }
        timeoutValidationMessage = nil
        guard newValue != timeoutSeconds else { return }
        defaults.set(newValue, forKey: SettingsHelperKeys.timeoutSeconds)
        timeoutSeconds = newValue
        reportChange(keys: [SettingsHelperKeys.timeoutSeconds])
    }

    /// 超时输入框里显示的文本（**不带千分位**：`String(3600)` = `"3600"`，`Double` 是整数时不带小数）。
    /// 用 `TextField(value:format: .number)` 时格式会在键入过程中插逗号、把多打的位吃掉
    /// （实测 `30303030` → `3,030` 被当成 3030 存下去），所以输入框自己拿字符串、用这里的文本。
    static func timeoutEditText(_ seconds: Double) -> String {
        let value = RequestTimeoutLimit.effective(seconds)
        if value == value.rounded() { return String(Int(value)) }
        return String(value)
    }

    /// 解析超时输入框的文本 → 秒数：只认十进制数字（可带一个小数点），首尾空白忽略；
    /// 空串 / 别的字符 → nil。范围校验不在这里做（交给 `setTimeoutSeconds`）。
    static func parseTimeoutInput(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "0123456789.")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        guard let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    /// 提交超时输入框的文本（设置页回车时调用）：
    /// - 解析得出数值 → 走 `setTimeoutSeconds`（合法写盘 + 清提示；超范围拒绝 + 红字提示 + 计数 +1）
    /// - 解析不出（空 / 非数字）→ 同样按拒绝处理（提示 + 计数 +1，偏好不动）
    /// 返回输入框应当显示的文本：已保存的值（被拒绝时 = 弹回旧值；接受时 = 规范后的新值）。
    @discardableResult
    func commitTimeoutText(_ text: String) -> String {
        if let value = Self.parseTimeoutInput(text) {
            setTimeoutSeconds(value)
        } else {
            timeoutValidationMessage = timeoutRangeMessage
            timeoutRejectedEditCount += 1
        }
        return Self.timeoutEditText(timeoutSeconds)
    }

    /// 超时输入超范围时的提示文案（双语）。
    var timeoutRangeMessage: String {
        L10n.t(
            "超时需为 1–3600 秒之间的数值，未保存。",
            "Timeout must be a number between 1 and 3600 seconds. Not saved."
        )
    }

    /// 正文字号（夹到 10...20）。
    func setEditorFontSize(_ newValue: Double) {
        let clamped = min(max(newValue, Self.editorFontSizeRange.lowerBound), Self.editorFontSizeRange.upperBound)
        guard clamped != editorFontSize else { return }
        defaults.set(clamped, forKey: SettingsHelperKeys.editorFontSize)
        editorFontSize = clamped
        reportChange(keys: [SettingsHelperKeys.editorFontSize])
    }

    func setShowLineNumbers(_ newValue: Bool) {
        guard newValue != showLineNumbers else { return }
        defaults.set(newValue, forKey: SettingsHelperKeys.showLineNumbers)
        showLineNumbers = newValue
        reportChange(keys: [SettingsHelperKeys.showLineNumbers])
    }

    /// 「自动管理 Cookie」开关：键 = `SettingsHelperKeys.cookieJarEnabled`（与主进程同一个 UserDefaults 键）。
    func setCookieJarEnabled(_ newValue: Bool) {
        guard newValue != cookieJarEnabled else { return }
        defaults.set(newValue, forKey: SettingsHelperKeys.cookieJarEnabled)
        cookieJarEnabled = newValue
        reportChange(keys: [SettingsHelperKeys.cookieJarEnabled])
    }

    /// 网络设置保存后（`NetworkSettingsSection` 的 `save()`）报一声（主进程现读，不需要额外动作）。
    func networkSettingsDidSave() {
        reportChange(keys: [SettingsHelperKeys.networkSettings])
    }

    #if !TREQUEST_STORE
    /// 「自动检查更新」开关：写 AppUpdater 的偏好（与主进程 `AppUpdaterSupport` 同一个键），不需要主进程额外动作。
    func setAutoCheckEnabled(_ newValue: Bool) {
        guard newValue != autoCheckEnabled else { return }
        AppUpdaterSupport.setAutoCheckEnabled(newValue, defaults: defaults)
        autoCheckEnabled = newValue
        reportChange(keys: [AppUpdaterSupport.autoCheckPreferencesKey(defaults: defaults)])
    }

    /// 更新区版本文案（「版本 x.y.z（构建号）」；与原先 AppUpdaterUI `UpdaterSettingsModel.versionText` 一致）。
    var updaterVersionText: String { AppUpdaterSupport.settingsVersionText() }
    var autoCheckLabel: String { AppUpdaterSupport.settingsAutoCheckLabel }
    var checkNowTitle: String { AppUpdaterSupport.settingsCheckNowTitle }

    /// 手动检查更新：**不能在 helper 里跑更新器**（更新面板属于主进程）→ 发 `checkForUpdates` 事件。
    func checkForUpdates() {
        send?(SettingsHelperMessage(event: .checkForUpdates))
    }

    /// 进程守护开关：helper 不直接写偏好（主进程要登记 / 注销 LaunchAgent）→ 发 `setWatchdog` 事件（带 requestID）。
    func setWatchdogEnabled(_ newValue: Bool) {
        guard state.watchdogEnabled != nil else { return }
        guard state.watchdogEnabled != newValue else { return }
        // 乐观更新：先翻转开关，主进程的回应 / 新 state 随后覆盖成权威值。
        var optimistic = state
        optimistic.watchdogEnabled = newValue
        state = optimistic
        send?(SettingsHelperMessage(event: .setWatchdog, requestID: nextRequestID(), enabled: newValue))
    }
    #endif

    // MARK: - 主进程状态

    /// 主进程推来新的运行时状态（`state` 命令）。
    func apply(state newState: SettingsHelperState) {
        guard newState != state else { return }
        state = newState
    }

    /// 清空当前项目的 Cookie（先弹确认；确认后发 `clearCookies` 事件请主进程清，主进程随后推新 state）。
    func requestClearCookies() {
        send?(SettingsHelperMessage(event: .clearCookies, requestID: nextRequestID()))
    }

    // MARK: - 展示文案

    /// 当前 jar 的归属说明（没打开项目 → jar 只在内存里，不落盘）。
    var cookieScopeText: String {
        state.hasProject
            ? L10n.t("当前项目有 \(state.cookieCount) 条 Cookie", "\(state.cookieCount) cookie(s) in this project")
            : L10n.t("未打开项目：Cookie 只记在内存里", "No project: cookies are kept in memory only")
    }

    var cookieLocationText: String {
        "\(ProjectTemplates.Directory.local)/\(ProjectTemplates.cookieJarFileName)"
    }

    var cookieButtonTitle: String {
        L10n.t("清空 Cookie（\(state.cookieCount)）", "Clear Cookies (\(state.cookieCount))")
    }

    /// 进程守护状态文案（`state.watchdogStatus` → 双语文案）。
    var watchdogStatusText: String {
        SettingsWatchdogStatus.text(for: state.watchdogStatus, detail: state.watchdogDetail)
    }

    // MARK: - 私有

    private var nextRequestIDValue = 1

    private func nextRequestID() -> Int {
        defer { nextRequestIDValue += 1 }
        return nextRequestIDValue
    }

    private func reportChange(keys: [String]) {
        let reported = SettingsHelperKeys.reported(keys: keys)
        guard !reported.isEmpty else { return }
        send?(SettingsHelperMessage(event: .settingsChanged, keys: reported))
    }
}
