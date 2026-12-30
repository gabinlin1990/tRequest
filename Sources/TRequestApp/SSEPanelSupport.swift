import Foundation
import TRequestCore

/// SSE 流在界面上的连接相位。
enum SSEConnectionPhase: Equatable {
    /// 连接中（准备请求 / 等响应头）。
    case connecting
    /// 在线（收到 2xx 响应头，事件流进行中）。
    case open
    /// 已结束（服务器关闭了流）。
    case closed
    /// 出错（连接失败 / 非 2xx / 网络错误 / 超时）。
    case failed
    /// 用户点了「停止」。
    case stopped

    /// 状态标签文案。
    var title: String {
        switch self {
        case .connecting: return L10n.t("连接中…", "Connecting…")
        case .open: return L10n.t("在线", "Live")
        case .closed: return L10n.t("已结束", "Ended")
        case .failed: return L10n.t("出错", "Error")
        case .stopped: return L10n.t("已停止", "Stopped")
        }
    }

    /// 是否还在进行中（连接中或在线）。
    var isActive: Bool { self == .connecting || self == .open }
}

/// SSE 事件流在界面上的状态快照（`AppModel.sseStream`）。
///
/// 完整事件流不落盘、不进历史；界面只保留 `SSEEventBuffer` 里的最近 N 条（见 `SSEModelLimits`）。
struct SSEStreamState: Equatable {
    var phase: SSEConnectionPhase
    var statusCode: Int?
    var headers: [String: String] = [:]
    var finalURL: String?
    /// 当前保留的事件（最旧 → 最新，最多 `SSEModelLimits.maxRetainedEvents` 条）。
    var events: [SSEEvent] = []
    /// 累计收到的事件数（含已被挤掉的）。
    var totalEventCount: Int = 0
    /// 因为超出保留上限被挤掉的事件数。
    var droppedEventCount: Int = 0
    /// 解析器因超限跳过的事件块数（单事件 data > 1 MB / 单行 > 256 KB）。
    var skippedEventCount: Int = 0
    var errorMessage: String?
    var startedAt: Date
    var endedAt: Date?

    var isActive: Bool { phase.isActive }

    /// 已结束时的总耗时（毫秒）；还在进行中时为 nil。
    var durationMs: Double? {
        guard let endedAt else { return nil }
        return max(0, endedAt.timeIntervalSince(startedAt) * 1000)
    }
}

/// SSE 界面侧的保留上限（内存约定：只留最近 N 条事件，单条详情显示也截断）。
enum SSEModelLimits {
    /// 界面最多保留多少条事件（再多就挤掉最旧的）。
    static let maxRetainedEvents = 500
    /// 保留事件的 data 总字节上限（2 MB）。
    static let maxRetainedDataBytes = 2 * 1024 * 1024
    /// 单个事件详情里最多显示多少个字符的 data（超出只提示截断）。
    static let detailCharacterLimit = 8192
    /// 事件列表里一行预览的最大字符数。
    static let previewCharacterLimit = 120
}

/// SSE 视图的纯逻辑小工具（预览 / 详情截断 / 时间与耗时文案；单测覆盖）。
enum SSEDisplaySupport {
    /// 事件列表里的一行预览：空白压成单个空格；空 data 显示「（空 data）」；超长截断加「…」。
    static func listPreview(of event: SSEEvent, limit: Int = SSEModelLimits.previewCharacterLimit) -> String {
        let collapsed = event.data.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if collapsed.isEmpty {
            return event.data.isEmpty ? L10n.t("（空 data）", "(empty data)") : L10n.t("（空白 data）", "(whitespace only)")
        }
        guard limit > 0 else { return "" }
        if collapsed.count <= limit { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    /// 事件详情里的 data 显示文本（最多 `limit` 个字符，超出截断并标记）。
    static func detail(
        of event: SSEEvent,
        limit: Int = SSEModelLimits.detailCharacterLimit
    ) -> (text: String, isTruncated: Bool, totalCharacters: Int) {
        let total = event.data.count
        guard limit > 0, total > limit else {
            return (event.data, false, total)
        }
        return (String(event.data.prefix(limit)), true, total)
    }

    /// 「HH:mm:ss.SSS」时间文案。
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

    /// 事件计数文案：`事件 12`；有被挤掉的旧事件时补 `（保留最近 500 个）`。
    static func eventCountText(total: Int, retained: Int, dropped: Int) -> String {
        if dropped > 0 {
            return L10n.t("事件 \(total)（界面保留最近 \(retained) 个）", "Events \(total) (latest \(retained) kept)")
        }
        return L10n.t("事件 \(total)", "Events \(total)")
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}
