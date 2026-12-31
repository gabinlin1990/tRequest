import Foundation

/// `--settings-helper` 子进程的入口约定（纯逻辑，可单测；helper 与主进程客户端共用同一份常量）。
///
/// 设置窗口（⌘,）搬进按需拉起的独立进程：主进程不再持有 SwiftUI `Settings` 场景 / 设置窗口，
/// 关窗后 helper 退出，AppKit / SwiftUI 的内存随进程归还。机制见 `docs/SETTINGS-HELPER.md`。
enum SettingsHelperProtocol {
    /// 隐藏子进程入口参数（同一个可执行文件 + 这个参数 + 环境变量）。
    static let flag = "--settings-helper"
    /// 子进程环境标记：只有主进程用 `Process` 拉起时才会带上，防用户手动敲 `tRequest --settings-helper` 误触。
    static let envKey = "TREQUEST_SETTINGS_HELPER"
    static let envValue = "1"
    /// 主进程 → helper 的命令里，主进程期望 helper 在多久内回 `ready`（只用于状态诊断，不阻塞 UI）。
    static let readyTimeout: TimeInterval = 5.0

    /// 是否应作为 settings-helper 子进程启动（`TRequestLauncher.main()` 在 watchdog / CLI / --self-test 之前调用）。
    static func shouldRun(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        arguments.contains(flag) && environment[envKey] == envValue
    }
}

/// 设置窗里「进程守护」状态的线上形态（与编译变体无关；store 变体没有守护 → 状态为 nil）。
///
/// 主进程的守护控制器 `Status`（direct-only）在 App 层映射成它，helper 端用它拼状态文案
/// （helper 自己不能碰主进程的守护控制器：守护是主进程的事，helper 不做守护也不登记 agent）。
enum SettingsWatchdogStatus: String, Codable, Equatable {
    case unsupported
    case disabled
    case enabled
    case requiresApproval
    case notRegistered
    case failed

    /// 状态文案（与主进程守护控制器的 `statusText(for:)` 一致；`detail` = `.failed` 的失败信息）。
    static func text(for rawValue: String?, detail: String?) -> String {
        guard let rawValue, let status = SettingsWatchdogStatus(rawValue: rawValue) else {
            return L10n.t("未知状态", "Unknown")
        }
        switch status {
        case .unsupported:
            return L10n.t("当前构建不支持（需为打包后的 .app）", "Not available in this build (needs a packaged .app)")
        case .disabled:
            return L10n.t("已关闭", "Off")
        case .enabled:
            return L10n.t("运行中（系统后台已登记）", "Active (registered with the system)")
        case .requiresApproval:
            return L10n.t(
                "需在「系统设置 → 通用 → 登录项与扩展」允许 tRequest 在后台运行",
                "Allow tRequest to run in the background in System Settings → General → Login Items & Extensions"
            )
        case .notRegistered:
            return L10n.t("未登记", "Not registered")
        case .failed:
            return L10n.t("登记失败：\(detail ?? "")", "Registration failed: \(detail ?? "")")
        }
    }
}

/// 主进程推给 helper 的设置页运行时状态（helper 自己读不到的东西：当前项目 Cookie 数、进程守护状态）。
///
/// 由主进程拥有、按需推送（`ready` 时一次；之后每次守护开关 / 清空 Cookie 之后再推一次）。
struct SettingsHelperState: Codable, Equatable {
    /// 当前项目 jar 的 Cookie 条数。
    var cookieCount: Int = 0
    /// 是否打开了项目（false → Cookie 只在内存里）。
    var hasProject: Bool = false
    /// 进程守护开关（nil = 该变体没有守护，store）。
    var watchdogEnabled: Bool? = nil
    /// `SettingsWatchdogStatus` 的 rawValue（nil = 没有守护状态可显示）。
    var watchdogStatus: String? = nil
    /// `.failed` 时的失败详情。
    var watchdogDetail: String? = nil
    /// 上次会话因连续异常退出被暂停恢复，本次手动启动已清零重新启用。
    var watchdogPausedRecovered: Bool = false

    static let empty = SettingsHelperState()
}

/// settings-helper 的 IPC 消息（主进程 ↔ 子进程共用，纯 Codable，JSON Lines，一条一行）。
///
/// 主进程是状态 owner：
/// - 主进程 → 子进程 `command`：`show`（开窗 / 把已开的窗口带到前面）、`state`（推送 `SettingsHelperState`）、
///   `quit`（关窗退出）、`response`（对带 `requestID` 的 event 的回应）
/// - 子进程 → 主进程 `event`：`ready`（helper 起来了，带 pid）、`closed`（窗口关了，helper 马上退出）、
///   `settingsChanged`（helper 写了偏好：`keys` 列出改动的 UserDefaults 键，主进程据此应用）、
///   `setWatchdog`（`enabled` 目标值；带 `requestID`）、`clearCookies`（带 `requestID`）、
///   `checkForUpdates`（direct：主进程走自己的更新器）、`requestQuit`（helper 窗口里按 ⌘Q → 主进程正常退出）
struct SettingsHelperMessage: Codable, Equatable {
    enum Command: String, Codable {
        case show
        case state
        case quit
        case response
    }

    enum Event: String, Codable {
        case ready
        case closed
        case settingsChanged
        case setWatchdog
        case clearCookies
        case checkForUpdates
        case requestQuit
    }

    var command: Command? = nil
    var event: Event? = nil

    /// 带 `requestID` 的 event 与 `response` 配对。
    var requestID: Int? = nil
    /// response：是否成功。
    var ok: Bool? = nil
    /// response：失败文案 / 附加信息。
    var message: String? = nil

    /// settingsChanged：改动了的 UserDefaults 键（`SettingsHelperKeys`）。
    var keys: [String]? = nil
    /// setWatchdog：目标开关值。
    var enabled: Bool? = nil
    /// clearCookies 的回应：清掉多少条。
    var removedCookies: Int? = nil
    /// ready：helper 进程 pid。
    var pid: Int32? = nil
    /// state：运行时状态。
    var state: SettingsHelperState? = nil

    init(
        command: Command? = nil,
        event: Event? = nil,
        requestID: Int? = nil,
        ok: Bool? = nil,
        message: String? = nil,
        keys: [String]? = nil,
        enabled: Bool? = nil,
        removedCookies: Int? = nil,
        pid: Int32? = nil,
        state: SettingsHelperState? = nil
    ) {
        self.command = command
        self.event = event
        self.requestID = requestID
        self.ok = ok
        self.message = message
        self.keys = keys
        self.enabled = enabled
        self.removedCookies = removedCookies
        self.pid = pid
        self.state = state
    }

    /// 把主进程对一条 event 的回应装成 `response` 消息（请求没带 requestID → nil）。
    static func response(to request: SettingsHelperMessage, ok: Bool = true,
                         message: String? = nil, removedCookies: Int? = nil) -> SettingsHelperMessage? {
        guard let requestID = request.requestID else { return nil }
        return SettingsHelperMessage(command: .response, requestID: requestID, ok: ok,
                                     message: message, removedCookies: removedCookies)
    }
}

/// helper 可能改动的 UserDefaults 键（`settingsChanged` 事件里列出的 key）。
///
/// 主进程收到后按 `SettingsHelperChangeEffects` 决定要做什么：
/// - `appLanguage` → 清 `L10n` 生效语言缓存 + 发语言变化通知（`AppModel.appLanguage` / SwiftUI 跟着刷新）；
/// - 其它键（超时 / 字号 / 行号 / Cookie 开关 / 更新器偏好）主进程都是**每次用的时候现读 UserDefaults**
///   （`@AppStorage` / `NetworkSettingsStore().load()` / 更新器的自动检查偏好，见 `UpdateSupport.swift`），
///   不需要额外应用动作 —— 列出来只为可观测 / 可测试。
enum SettingsHelperKeys {
    static let appLanguage = "appLanguage"
    static let timeoutSeconds = "requestTimeoutSeconds"
    static let editorFontSize = "editorFontSize"
    static let showLineNumbers = "showLineNumbers"
    static let cookieJarEnabled = "cookieJarEnabled"
    /// 网络设置（`NetworkSettingsStore.defaultsKey`）；helper 保存网络设置后也报这个键。
    static let networkSettings = "networkSettings.v1"
    /// 守护开关的键：helper **不直接写**（主进程的守护控制器要登记 / 注销 agent），
    /// 只用于文档 / 测试对照（`WatchdogConstants.enabledDefaultsKey`）。
    static let watchdogEnabled = "crashWatchdogEnabled"

    /// helper 写偏好后该报给主进程的键：排除守护键（守护只能经 `setWatchdog` 事件由主进程改）。
    static func reported(keys: [String]) -> [String] {
        keys.filter { $0 != watchdogEnabled }
    }
}

/// `settingsChanged` 的键 → 主进程要执行的动作（纯函数）。
struct SettingsHelperChangeEffects: Equatable {
    /// 需要重新解析界面语言（清缓存 + 发 `L10n.didChangeNotification`）。
    var reloadLanguage: Bool = false

    /// 计算给定改动键对应的效果。
    static func effects(for keys: [String]) -> SettingsHelperChangeEffects {
        SettingsHelperChangeEffects(reloadLanguage: keys.contains(SettingsHelperKeys.appLanguage))
    }
}

/// JSON Lines 线协议：一条消息一行（UTF-8 JSON + `\n`），两边共用同一套编解码。
enum SettingsHelperWire {
    /// 编码成一行（JSON + `\n`）；编码失败时退化成空行（对端解码得到 nil，直接丢掉）。
    static func encode(_ message: SettingsHelperMessage) -> Data {
        var out = (try? JSONEncoder().encode(message)) ?? Data()
        out.append(0x0A)
        return out
    }

    /// 解码一行（空行 / 坏 JSON / 未知字段容忍 → 缺 command/event 的消息也照样解码，由调用方按 nil 处理）。
    static func decode(line: Data) -> SettingsHelperMessage? {
        guard !line.isEmpty else { return nil }
        return try? JSONDecoder().decode(SettingsHelperMessage.self, from: line)
    }
}

/// 按字节流切行的增量解析器：管道读到的数据任意切分（半行、多行、一行拆两次），
/// `append` 喂进去，`nextMessage` 每次吐出一条完整消息。
///
/// 容错：空行 / 坏 JSON / 未知 command/event 的那一行直接丢掉，继续找下一行；
/// 一行没有换行符就超过 `maxLineBytes`（坏对端 / 垃圾数据）时把缓冲区清掉，防止内存无限涨。
struct SettingsHelperLineBuffer {
    /// 单行上限（字节）：协议消息都很小，超过这个数一定是坏数据。
    static let maxLineBytes = 1 << 20

    private var buffer = Data()

    /// 喂进一段新读到的字节。
    mutating func append(_ data: Data) {
        buffer.append(data)
        if buffer.count > Self.maxLineBytes, buffer.firstIndex(of: 0x0A) == nil {
            buffer.removeAll(keepingCapacity: false)
        }
    }

    /// 取出下一条完整消息；还没凑够一行 / 这一行解不出来（直接丢掉继续找）→ nil。
    mutating func nextMessage() -> SettingsHelperMessage? {
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[..<newline])
            buffer = Data(buffer[buffer.index(after: newline)...])
            if let message = SettingsHelperWire.decode(line: line), message.command != nil || message.event != nil {
                return message
            }
        }
        return nil
    }

    /// 还没凑够一行的剩余字节数（测试用）。
    var pendingByteCount: Int { buffer.count }
}
