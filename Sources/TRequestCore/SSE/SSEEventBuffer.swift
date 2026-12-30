import Foundation

/// SSE 事件流在界面里保留的「最近 N 条」缓冲（纯逻辑，可单测）。
///
/// 内存约定（`docs/MEMORY.md` §6.4 SSE）：逐事件处理、不累积整段流；界面只留最近 `maxEvents` 条，
/// 且所有保留事件的 `data` 字节数合计不超过 `maxDataBytes`（超出时丢最旧的，至少留最新一条）。
/// 完整事件流不落盘、也不进历史。
public struct SSEEventBuffer: Equatable, Sendable {
    /// 最多保留的事件条数。
    public let maxEvents: Int
    /// 保留事件 data 的总字节上限。
    public let maxDataBytes: Int

    /// 当前保留的事件（按到达顺序，最旧 → 最新）。
    public private(set) var events: [SSEEvent] = []
    /// 累计收到 / 追加过的事件数（包含已经被挤掉的）。
    public private(set) var totalAppended = 0
    /// 因为超出条数 / 字节上限被挤掉的事件数。
    public private(set) var droppedCount = 0

    private var dataBytes = 0

    public static let `default` = SSEEventBuffer()

    public init(maxEvents: Int = 500, maxDataBytes: Int = 2 * 1024 * 1024) {
        self.maxEvents = max(1, maxEvents)
        self.maxDataBytes = max(1, maxDataBytes)
    }

    /// 追加一条事件，超出上限时从最旧的开始挤掉（至少保留刚追加的这条）。
    public mutating func append(_ event: SSEEvent) {
        totalAppended += 1
        events.append(event)
        dataBytes += event.data.utf8.count
        trim()
    }

    /// 清空（用户点「清空」）：已保留事件、计数全部归零。
    public mutating func clear() {
        events.removeAll(keepingCapacity: false)
        dataBytes = 0
        totalAppended = 0
        droppedCount = 0
    }

    private mutating func trim() {
        while events.count > maxEvents || (dataBytes > maxDataBytes && events.count > 1) {
            let removed = events.removeFirst()
            dataBytes -= removed.data.utf8.count
            droppedCount += 1
        }
    }
}
