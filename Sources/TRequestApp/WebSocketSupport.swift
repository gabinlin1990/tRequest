import Foundation
import TRequestCore

// MARK: - 会话抽象（Core 真实实现 + 单测 fake）

/// App 侧的 WebSocket 会话抽象：真实实现是 Core 的 `WebSocketSession`，单测注入 fake（不连网、确定性）。
///
/// 只暴露 App 接线用到的部分：事件流 / 发送文本 / 发送二进制 / ping / 关闭 / 取消 / 握手状态码·响应头 / 协商子协议。
/// `ws://` 握手 / 重定向 / TLS / 代理 / Cookie 全在 Core 里做。
protocol WebSocketSessionProtocol: AnyObject {
    var events: AsyncStream<WebSocketEvent> { get }
    var handshakeStatusCode: Int? { get }
    /// 握手响应头（101 响应的头；给后置脚本 `pm.response.headers` / 响应头断言用）。
    var handshakeHeaders: [String: String] { get }
    var negotiatedProtocolName: String? { get }
    func send(text: String) async throws
    func send(binary: Data) async throws
    func ping(timeout: TimeInterval?) async throws
    func close(code: URLSessionWebSocketTask.CloseCode, reason: String?)
    func cancel()
}

extension WebSocketSession: WebSocketSessionProtocol {}

// MARK: - 界面状态

/// WebSocket 连接在界面上的相位。
enum WSConnectionPhase: Equatable {
    /// 连接中（准备请求 / 等握手 101）。
    case connecting
    /// 在线（握手成功，可收发）。
    case open
    /// 已断开（收到 / 发出 close 帧，或连接正常结束）。
    case closed
    /// 失败（握手非 101 / 超时 / 网络错误 / 打开后意外断开）。
    case failed
    /// 用户点了「停止」（立即取消，不等 close 帧）。
    case stopped

    var title: String {
        switch self {
        case .connecting: return L10n.t("连接中…", "Connecting…")
        case .open: return L10n.t("在线", "Live")
        case .closed: return L10n.t("已断开", "Disconnected")
        case .failed: return L10n.t("失败", "Failed")
        case .stopped: return L10n.t("已停止", "Stopped")
        }
    }

    /// 是否还在进行中（连接中或在线）。
    var isActive: Bool { self == .connecting || self == .open }
}

/// 消息方向：发送 / 接收。
enum WSDirection: String, Equatable {
    case sent
    case received

    /// 时间线里的方向箭头。
    var arrow: String {
        switch self {
        case .sent: return "↑"
        case .received: return "↓"
        }
    }

    var displayName: String {
        switch self {
        case .sent: return L10n.t("发送", "Sent")
        case .received: return L10n.t("接收", "Received")
        }
    }
}

/// 消息类型：文本 / 二进制。
enum WSKind: Equatable {
    case text
    case binary

    var displayName: String {
        switch self {
        case .text: return L10n.t("文本", "Text")
        case .binary: return L10n.t("二进制", "Binary")
        }
    }
}

/// 一条入站消息的后置脚本 / 断言求值状态。
enum WSEvaluationStatus: Equatable {
    /// 已排队 / 还没出结果（正常不会停在 pending：跑完变 `completed`，跳过变 `skipped`）。
    case pending
    /// 不求值（二进制消息 / 队列积压被跳过）。
    case skipped(WSEvaluationSkipReason)
    /// 跑完了（可能 0 条断言：只有后置脚本 / 只有日志）。
    case completed
}

/// 一条入站消息被跳过求值的原因。
enum WSEvaluationSkipReason: Equatable {
    /// 二进制消息：界面只留前 64 字节预览，没有可断言的正文。
    case binary
    /// 等待求值的消息太多（队列上限），这条跳过、连接照常。
    case backlog
}

/// 一条入站消息的后置脚本 + 断言结果（挂在 `WSMessageItem.evaluation` 上，显示在详情里）。
///
/// 存储上限（`WSEvaluationLimits`）：每条消息最多留 `maxAssertionsPerMessage` 条断言 / `maxLogsPerMessage`
/// 条日志（超出的记在 `omittedAssertionCount` / `omittedLogCount`）；整条时间线只保留最近
/// `maxRetainedEvaluations` 条消息的求值结果（更早的置 nil，但消息本身还在时间线里）。
struct WSMessageEvaluation: Equatable {
    var status: WSEvaluationStatus
    /// 断言结果：声明式断言在前，后置脚本 `pm.test` / `assert.*` 在后（已按上限截断）。
    var assertions: [AssertionOutcome] = []
    /// 因超出每条消息断言上限未保留的断言条数。
    var omittedAssertionCount: Int = 0
    /// 后置脚本日志（已按上限截断）。
    var logs: [String] = []
    /// 因超出每条消息日志上限未保留的日志条数。
    var omittedLogCount: Int = 0
    /// 后置脚本错误（脚本异常 / 超时；非 nil 不影响连接）。
    var error: ScriptErrorInfo?
    /// 后置脚本耗时（毫秒；没写后置脚本时 0）。
    var durationMs: Double = 0

    var passedCount: Int { assertions.filter(\.passed).count }
    var failedCount: Int { assertions.filter { !$0.passed }.count }
    var hasFailedAssertions: Bool { assertions.contains { !$0.passed } }

    /// 「断言 2/3 通过」；没有断言时 nil。
    var assertionSummary: String? {
        guard !assertions.isEmpty else { return nil }
        return L10n.t("断言 \(passedCount)/\(assertions.count) 通过", "Assertions: \(passedCount)/\(assertions.count) passed")
    }
}

/// WebSocket 求值结果的存储上限（内存约定：脚本结果只留最近 N 条消息、每条消息断言 / 日志封顶）。
struct WSEvaluationLimits: Equatable {
    /// 时间线上最多保留最近多少条消息的求值结果（更早的结果清掉，消息本身保留）。
    var maxRetainedEvaluations: Int = 50
    /// 单条消息最多保留多少条断言结果。
    var maxAssertionsPerMessage: Int = 50
    /// 单条消息最多保留多少条脚本日志。
    var maxLogsPerMessage: Int = 50
    /// 最多允许多少条消息同时在等后置脚本求值（高频消息洪水时超出部分跳过求值）。
    var maxPendingEvaluations: Int = 32

    static let `default` = WSEvaluationLimits()
}

extension WSMessageEvaluation {
    /// 把 Core 的求值结果按上限裁剪成界面存的结果（超出条数记 omitted，不保留全量）。
    static func make(
        from result: WebSocketMessageEvaluationResult,
        limits: WSEvaluationLimits = .default
    ) -> WSMessageEvaluation {
        let assertionLimit = max(0, limits.maxAssertionsPerMessage)
        let logLimit = max(0, limits.maxLogsPerMessage)
        return WSMessageEvaluation(
            status: .completed,
            assertions: Array(result.assertions.prefix(assertionLimit)),
            omittedAssertionCount: max(0, result.assertions.count - assertionLimit),
            logs: Array(result.logs.prefix(logLimit)),
            omittedLogCount: max(0, result.logs.count - logLimit),
            error: result.error,
            durationMs: result.durationMs
        )
    }
}

/// 时间线上的一条消息（**不落盘、不进历史**）。
///
/// 文本存原文（界面保留上限由 `WebSocketMessageBuffer` 按总字节裁剪）；
/// 二进制只留 Core 给的前 64 字节预览 + 总字节数，不整块留存（内存约定，见 `docs/MEMORY.md`）。
struct WSMessageItem: Identifiable, Equatable {
    /// 单调递增序号（在当前时间线内唯一；「清空」后从 1 重新开始）。
    let id: Int
    let direction: WSDirection
    let kind: WSKind
    let time: Date
    /// 文本消息原文（二进制为 nil）。
    let text: String?
    /// 二进制消息预览（前 `WebSocketLimits.binaryPreviewBytes` 字节；文本为空）。
    let preview: Data
    /// 字节数：文本按 UTF-8，二进制为总字节数。
    let byteCount: Int
    /// 后置脚本 / 断言求值结果（只有**收到的**消息可能有；nil = 没有配置脚本与断言 / 结果已被最新上限清掉）。
    var evaluation: WSMessageEvaluation?
}

/// WebSocket 连接在界面上的状态快照（`AppModel.wsStream`）。
struct WebSocketStreamState: Equatable {
    var phase: WSConnectionPhase
    /// 连接地址（准备后是解析过变量的最终 URL）。
    var url: String
    var startedAt: Date
    var endedAt: Date?
    /// 保留的消息（最旧 → 最新，最多 `WSModelLimits.maxRetainedMessages` 条 / 文本总量上限内）。
    var messages: [WSMessageItem] = []
    /// 本次连接累计发送的文本消息数（含已被挤掉的）。
    var sentCount: Int = 0
    /// 本次连接累计接收的消息数（含已被挤掉的）。
    var receivedCount: Int = 0
    /// 因为超出保留上限被挤掉的最旧消息数。
    var droppedCount: Int = 0
    /// 握手响应状态码（101 = 成功；失败时如 401）。
    var handshakeStatusCode: Int?
    /// 服务端协商的子协议（`Sec-WebSocket-Protocol`）。
    var protocolName: String?
    /// 连接失败文案（握手非 101 / 超时 / 网络错误 / 前置脚本中止 / 准备失败）。
    var errorMessage: String?
    /// 关闭码（`URLSessionWebSocketTask.CloseCode.rawValue`，如 1000）。
    var closeCode: Int?
    /// 关闭原因（close 帧里的文本）。
    var closeReason: String?
    /// 是否干净关闭。
    var closeWasClean: Bool?
    /// 上一次 ping 的往返延迟（毫秒）。
    var lastPingMs: Double?
    /// 正在等 ping 的 pong。
    var isPinging: Bool = false
    /// Ping 失败文案（超时 / 连接已关）。
    var pingError: String?
    /// 最近一次发送失败的内联文案（连接未打开 / 消息过大 / 底层错误）；发送成功后清空。
    var sendError: String?
    /// 正在发送二进制文件（读盘 + 发送期间为 true，发送按钮禁用）。
    var isSendingBinary: Bool = false
    /// 本次连接（自「清空」以来）累计通过的断言数（含已被存储上限清掉求值结果的旧消息）。
    var assertionPassedCount: Int = 0
    /// 本次连接（自「清空」以来）累计失败的断言数——顶栏失败徽标的来源。
    var assertionFailedCount: Int = 0
    /// 本次连接（自「清空」以来）后置脚本出错 / 超时的消息数。
    var scriptErrorCount: Int = 0

    var isActive: Bool { phase.isActive }

    /// 已结束时的总耗时（毫秒）；还在进行中时为 nil。
    var durationMs: Double? {
        guard let endedAt else { return nil }
        return max(0, endedAt.timeIntervalSince(startedAt) * 1000)
    }
}

/// WebSocket 界面侧的保留上限（内存约定：时间线只留最近 N 条 / 文本总量 2 MB，二进制只留预览）。
enum WSModelLimits {
    /// 时间线最多保留多少条消息（再多就挤掉最旧的）。
    static let maxRetainedMessages = 500
    /// 保留的**文本**消息总字节上限（2 MB；二进制只算预览大小、几乎不占）。
    static let maxRetainedTextBytes = 2 * 1024 * 1024
    /// 时间线一行预览的最大字符数。
    static let previewCharacterLimit = 120
    /// 详情里文本最多显示多少个字符（超出截断并提示）。
    static let detailCharacterLimit = 8192
    /// 二进制预览在详情里最多显示多少个字节。
    static let binaryPreviewDisplayBytes = 64
}

/// 时间线缓冲：按条数 + 文本总字节两个上限裁剪最旧的消息，并计丢弃数（纯逻辑，单测覆盖）。
struct WebSocketMessageBuffer {
    /// 当前保留的消息（最旧 → 最新）。
    private(set) var items: [WSMessageItem] = []
    /// 因为超出上限被挤掉的消息总数（含被挤掉的文本 / 二进制）。
    private(set) var droppedCount: Int = 0
    /// 累计追加过的消息数（含被挤掉的；也用作消息 id 序号）。
    private(set) var totalAppended: Int = 0
    /// 当前保留的文本消息总字节数。
    private(set) var retainedTextBytes: Int = 0
    let maxMessages: Int
    let maxTextBytes: Int

    init(
        maxMessages: Int = WSModelLimits.maxRetainedMessages,
        maxTextBytes: Int = WSModelLimits.maxRetainedTextBytes
    ) {
        self.maxMessages = max(1, maxMessages)
        self.maxTextBytes = max(0, maxTextBytes)
    }

    /// 追加一条消息（自动分配 id = 累计序号）；超出条数或文本字节上限时丢最旧的并计 `droppedCount`。
    @discardableResult
    mutating func append(
        direction: WSDirection,
        kind: WSKind,
        text: String? = nil,
        preview: Data = Data(),
        byteCount: Int,
        time: Date = Date()
    ) -> WSMessageItem {
        totalAppended += 1
        let item = WSMessageItem(
            id: totalAppended,
            direction: direction,
            kind: kind,
            time: time,
            text: text,
            preview: preview,
            byteCount: max(0, byteCount)
        )
        items.append(item)
        if kind == .text { retainedTextBytes += item.byteCount }
        while (items.count > maxMessages || retainedTextBytes > maxTextBytes), !items.isEmpty {
            let removed = items.removeFirst()
            if removed.kind == .text { retainedTextBytes -= removed.byteCount }
            droppedCount += 1
        }
        return item
    }

    /// 把一条消息的求值结果挂上去，并按 `maxRetainedEvaluations` 清掉更早消息的求值结果
    /// （消息本身留在时间线里；只留最近 N 条有结果的消息）。
    ///
    /// - Returns: 找到这条消息并挂上返回 true；消息已被挤出时间线返回 false。
    @discardableResult
    mutating func setEvaluation(
        _ evaluation: WSMessageEvaluation?,
        forMessageID id: Int,
        keepingLast maxRetainedEvaluations: Int = WSEvaluationLimits.default.maxRetainedEvaluations
    ) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        items[index].evaluation = evaluation
        trimEvaluations(keepingLast: maxRetainedEvaluations)
        return true
    }

    /// 只保留最近 `maxRetainedEvaluations` 条**有求值结果**的消息的结果（更早的置 nil）。
    mutating func trimEvaluations(keepingLast maxRetainedEvaluations: Int) {
        let keep = max(0, maxRetainedEvaluations)
        var seen = 0
        for index in items.indices.reversed() {
            guard items[index].evaluation != nil else { continue }
            seen += 1
            if seen > keep {
                items[index].evaluation = nil
            }
        }
    }

    /// 清空时间线并复位计数（「清空」按钮：连接不断，从 0 重新计）。
    mutating func clear() {
        items.removeAll()
        droppedCount = 0
        totalAppended = 0
        retainedTextBytes = 0
    }
}

/// WebSocket 视图的纯逻辑小工具（预览 / 格式化 / 关闭码 / 计数文案；单测覆盖）。
enum WSDisplaySupport {
    // MARK: 字节 / 文本

    /// 字节数文案：`512 B` / `1.2 KB` / `2.50 MB`。
    static func formatByteCount(_ count: Int) -> String {
        let bytes = max(0, count)
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.2f MB", Double(bytes) / (1024 * 1024))
    }

    /// 时间线一行里的文本预览：空白压成单个空格；空 / 纯空白给占位文案；超长截断加「…」。
    static func textPreview(_ text: String, limit: Int = WSModelLimits.previewCharacterLimit) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if collapsed.isEmpty {
            return text.isEmpty ? L10n.t("（空文本）", "(empty text)") : L10n.t("（空白文本）", "(whitespace only)")
        }
        guard limit > 0 else { return "" }
        if collapsed.count <= limit { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    /// 十六进制小写、空格分隔；`limit` = 最多显示多少字节（默认 64）。
    static func hexString(_ data: Data, limit: Int = WSModelLimits.binaryPreviewDisplayBytes) -> String {
        guard limit > 0 else { return "" }
        return data.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// 二进制消息摘要：`[binary 1.2 KB] 61 62 …`（预览不足总长时末尾加 `…`）。
    static func binarySummary(byteCount: Int, preview: Data) -> String {
        let head = "[binary \(formatByteCount(byteCount))]"
        let hex = hexString(preview)
        if hex.isEmpty { return head }
        return preview.count < byteCount ? "\(head) \(hex) …" : "\(head) \(hex)"
    }

    /// 时间线一行的内容：文本走 `textPreview`，二进制走 `binarySummary`。
    static func linePreview(of item: WSMessageItem) -> String {
        switch item.kind {
        case .text: return textPreview(item.text ?? "")
        case .binary: return binarySummary(byteCount: item.byteCount, preview: item.preview)
        }
    }

    /// 详情面板的显示文本：文本截断到 `limit` 个字符；二进制显示预览十六进制 + 总大小说明。
    static func detail(
        of item: WSMessageItem,
        limit: Int = WSModelLimits.detailCharacterLimit
    ) -> (text: String, isTruncated: Bool, totalCharacters: Int) {
        switch item.kind {
        case .text:
            let full = item.text ?? ""
            let total = full.count
            guard limit > 0, total > limit else { return (full, false, total) }
            return (String(full.prefix(limit)), true, total)
        case .binary:
            let hex = hexString(item.preview)
            let note = L10n.t("（二进制消息：共 \(formatByteCount(item.byteCount))（\(item.byteCount) 字节），仅保留前 \(item.preview.count) 字节预览）", "(Binary message: \(formatByteCount(item.byteCount)) (\(item.byteCount) bytes) in total, with only the first \(item.preview.count) bytes kept as a preview)")
            return (hex.isEmpty ? L10n.t("（空二进制消息）", "(empty binary message)") + "\n\n\(note)" : "\(hex)\n\n\(note)", false, item.byteCount)
        }
    }

    // MARK: 时间 / 耗时

    /// 「HH:mm:ss」时间文案。
    static func timestampText(_ date: Date) -> String {
        timestampFormatter.string(from: date)
    }

    /// 耗时文案：< 1 秒显示毫秒，否则显示秒（两位小数）。
    static func durationText(_ milliseconds: Double) -> String {
        let ms = max(0, milliseconds)
        if ms < 1000 {
            return String(format: "%.0f ms", ms)
        }
        return String(format: "%.2f s", ms / 1000)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    // MARK: 状态 / 计数文案

    /// 关闭码说明：`1000 正常关闭`；不认识的码只给数字。
    static func closeCodeText(_ code: Int) -> String {
        guard let name = closeCodeNames[code] else { return "\(code)" }
        return "\(code) \(name)"
    }

    private static var closeCodeNames: [Int: String] {
        [
            1000: L10n.t("正常关闭", "Normal Closure"),
            1001: L10n.t("离开", "Going Away"),
            1002: L10n.t("协议错误", "Protocol Error"),
            1003: L10n.t("不支持的数据类型", "Unsupported Data"),
            1005: L10n.t("未提供关闭码", "No Status Received"),
            1006: L10n.t("异常断开", "Abnormal Closure"),
            1007: L10n.t("数据格式错误", "Invalid Frame Payload"),
            1008: L10n.t("策略违规", "Policy Violation"),
            1009: L10n.t("消息过大", "Message Too Big"),
            1010: L10n.t("扩展协商失败", "Mandatory Extension"),
            1011: L10n.t("内部错误", "Internal Error"),
            1012: L10n.t("服务重启", "Service Restart"),
            1013: L10n.t("稍后再试", "Try Again Later"),
            1015: L10n.t("TLS 握手失败", "TLS Handshake Failure")
        ]
    }

    /// 顶栏状态说明：已断开带关闭码 / 原因，失败带错误文案。
    static func statusDetail(for state: WebSocketStreamState) -> String {
        switch state.phase {
        case .connecting:
            return L10n.t("正在连接…", "Connecting…")
        case .open:
            if let proto = state.protocolName, !proto.isEmpty {
                return L10n.t("在线 · 子协议 \(proto)", "Live · subprotocol \(proto)")
            }
            return L10n.t("在线", "Live")
        case .closed:
            var parts: [String] = []
            if let code = state.closeCode { parts.append(closeCodeText(code)) }
            if let reason = state.closeReason, !reason.isEmpty { parts.append(L10n.t("原因：\(reason)", "reason: \(reason)")) }
            return parts.isEmpty ? L10n.t("已断开", "Disconnected") : L10n.t("已断开 · ", "Disconnected · ") + parts.joined(separator: " · ")
        case .failed:
            return state.errorMessage ?? L10n.t("连接失败", "Connection failed")
        case .stopped:
            return L10n.t("已停止", "Stopped")
        }
    }

    /// 收发 / 丢弃计数文案：`发送 2 · 接收 3`（有丢弃时补 `· 丢弃 1`）。
    static func countsText(sent: Int, received: Int, dropped: Int) -> String {
        var text = L10n.t("发送 \(sent) · 接收 \(received)", "Sent \(sent) · Received \(received)")
        if dropped > 0 { text += L10n.t(" · 丢弃 \(dropped)", " · Dropped \(dropped)") }
        return text
    }

    /// Ping 延迟文案：`12 ms` / `Ping…` / `失败` / `—`。
    static func pingText(lastPingMs: Double?, isPinging: Bool, failed: Bool) -> String {
        if isPinging { return "Ping…" }
        if failed { return L10n.t("失败", "Failed") }
        if let lastPingMs { return String(format: "%.0f ms", max(0, lastPingMs)) }
        return "—"
    }

    // MARK: 后置脚本 / 断言（每条入站文本消息）

    /// 顶栏断言徽标：有失败 → 红色 `✗ N`；全通过 → 绿色 `✓ N`；还没有结果 → nil。
    static func evaluationBadge(passed: Int, failed: Int) -> WSEvaluationBadge? {
        guard passed > 0 || failed > 0 else { return nil }
        let total = passed + failed
        if failed > 0 {
            return WSEvaluationBadge(
                text: "✗ \(failed)",
                isFailure: true,
                help: L10n.t(
                    "断言 \(passed)/\(total) 通过，\(failed) 条失败；选中消息看详情",
                    "Assertions: \(passed)/\(total) passed, \(failed) failed — select a message for details"
                )
            )
        }
        return WSEvaluationBadge(
            text: "✓ \(passed)",
            isFailure: false,
            help: L10n.t("断言 \(passed)/\(total) 通过", "Assertions: \(passed)/\(total) passed")
        )
    }

    /// 时间线一行的求值标记：失败 → 红 ✗；脚本出错 → 橙 !；有断言通过 → 绿 ✓；没结果 / 跳过 / 没断言 → nil。
    static func rowMarker(for evaluation: WSMessageEvaluation?) -> WSRowEvaluationMarker? {
        guard let evaluation else { return nil }
        switch evaluation.status {
        case .pending, .skipped:
            return nil
        case .completed:
            if evaluation.hasFailedAssertions { return .failed }
            if evaluation.error != nil { return .scriptError }
            if evaluation.passedCount > 0 { return .passed }
            return nil
        }
    }

    /// 跳过求值的原因文案（二进制消息 / 队列积压）。
    static func skippedReasonText(_ reason: WSEvaluationSkipReason) -> String {
        switch reason {
        case .binary:
            return L10n.t("二进制消息不跑后置脚本与断言", "Binary messages skip post-request scripts and assertions")
        case .backlog:
            return L10n.t("求值队列积压，这条消息跳过了后置脚本与断言", "The evaluation queue was backed up, so this message skipped post-request scripts and assertions")
        }
    }
}

/// 顶栏断言徽标（文字 + 是否失败 + 悬停说明）。
struct WSEvaluationBadge: Equatable {
    let text: String
    let isFailure: Bool
    let help: String
}

/// 时间线一行的求值标记。
enum WSRowEvaluationMarker: Equatable {
    case passed
    case failed
    case scriptError

    var symbol: String {
        switch self {
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .scriptError: return "exclamationmark.triangle.fill"
        }
    }

    var help: String {
        switch self {
        case .passed: return L10n.t("这条消息的断言全部通过", "All assertions passed for this message")
        case .failed: return L10n.t("这条消息有断言失败", "This message has failed assertions")
        case .scriptError: return L10n.t("这条消息的后置脚本出错", "The post-request script failed for this message")
        }
    }
}
