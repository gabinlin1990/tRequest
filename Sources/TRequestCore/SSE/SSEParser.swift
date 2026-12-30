import Foundation

/// 一个已派发的 Server-Sent Event（WHATWG HTML「server-sent events」解析结果）。
public struct SSEEvent: Equatable, Sendable {
    /// 事件类型（`event:` 字段；没写 / 空串按规范缺省 `"message"`）。
    public var event: String
    /// 事件数据（一个事件块里多行 `data:` 用 `\n` 连接，末尾不带换行）。
    public var data: String
    /// 最近一次 `id:` 设置的 last event ID（没设置过 / 被空串重置时为 nil）。
    public var id: String?
    /// 本事件块里出现的 `retry:`（毫秒；只认纯 ASCII 数字，否则忽略）。
    /// 注意：`retry` 不改事件内容，只提示重连间隔；块里没写就是 nil。
    public var retryMilliseconds: Int?
    /// 解析器派发这个事件的时间（可注入时钟，单测固定）。
    public var receivedAt: Date

    public init(
        event: String = "message",
        data: String,
        id: String? = nil,
        retryMilliseconds: Int? = nil,
        receivedAt: Date = Date()
    ) {
        self.event = event
        self.data = data
        self.id = id
        self.retryMilliseconds = retryMilliseconds
        self.receivedAt = receivedAt
    }
}

/// Server-Sent Events 增量解析器（纯逻辑，按 WHATWG HTML 规范）。
///
/// 用法：把网络收到的字节块按顺序 `feed(_:)`，返回本次新派发的事件（可能 0 个或多个）。
/// - 行尾支持 `\r\n`、`\n`、`\r`；`\r` 落在块尾、`\n` 在下一块开头也能正确当成一个换行；
/// - `:` 开头的注释行忽略；字段 `event` / `data` / `id` / `retry`，其它字段忽略；
/// - 一行里第一个 `:` 分隔字段名与值，值以一个空格开头时去掉那个空格；没有 `:` 的整行按字段名、值为空串；
/// - `data:` 多行用 `\n` 连接；空行派发事件；data 缓冲为空（没写过 `data` 字段）不派发；
/// - 事件类型缺省 `"message"`；`id` 里含 NUL 时整条忽略；`id:` 空值把 last event ID 重置为空；
/// - `retry:` 只接受纯 ASCII 数字，解析成毫秒；
/// - 流结束调用 `finish()`：按规范丢弃还没被空行终结的未完成事件（不派发）。
///
/// UTF-8：按字节缓存整行、行尾再解码，多字节字符被 chunk 边界劈开也安全（不完整的行留在缓冲里）。
///
/// 防 DoS 上限（`SSEParser.Limits`）：
/// - `maxEventDataBytes`（默认 1 MB）：单个事件块的 data 累计超过上限 → 跳过这个事件（不派发），
///   清空缓冲，`skippedEventCount` +1；
/// - `maxLineBytes`（默认 256 KB）：某一行超过上限 → 丢弃该行并跳过整个事件块（同上）；
/// - 被跳过的事件块一直忽略到下一个空行为止，内存不会随恶意输入无限涨。
public struct SSEParser: Sendable {
    /// 解析上限。
    public struct Limits: Equatable, Sendable {
        /// 单个事件的 data 上限（字节，默认 1 MB）。
        public var maxEventDataBytes: Int
        /// 单行字节上限（默认 256 KB）。
        public var maxLineBytes: Int

        public static let `default` = Limits()

        public init(maxEventDataBytes: Int = 1_048_576, maxLineBytes: Int = 262_144) {
            self.maxEventDataBytes = max(1, maxEventDataBytes)
            self.maxLineBytes = max(1, maxLineBytes)
        }
    }

    public let limits: Limits
    private let now: @Sendable () -> Date

    // 当前行（还没遇到行尾的字节）
    private var lineBytes: [UInt8] = []
    private var lineOverflow = false
    /// 上一个字节是 `\r`：紧跟的 `\n` 属于同一个换行，要吞掉。
    private var pendingCarriageReturn = false

    // 当前事件块
    private var dataBytes: [UInt8] = []
    private var eventType = ""
    private var blockRetry: Int?
    private var eventOverflowed = false

    /// 最近一次 `id:` 设置的 last event ID（空串重置后为 nil）。
    public private(set) var lastEventID: String?
    /// 最近一次合法的 `retry:`（毫秒；跨事件块保留，直到被新的合法值覆盖）。
    public private(set) var retryMilliseconds: Int?
    /// 因为超过上限被跳过的事件块数量（诊断 / 界面提示用）。
    public private(set) var skippedEventCount = 0

    public init(limits: Limits = .default, now: @escaping @Sendable () -> Date = { Date() }) {
        self.limits = limits
        self.now = now
    }

    /// 还有没派发完的事件块内容（诊断 / 单测用）。
    public var hasPendingEventBlock: Bool {
        !dataBytes.isEmpty || !eventType.isEmpty || blockRetry != nil || !lineBytes.isEmpty
    }

    // MARK: - 喂字节

    /// 喂一块字节，返回本次新派发的事件（按到达顺序）。
    public mutating func feed(_ data: Data) -> [SSEEvent] {
        guard !data.isEmpty else { return [] }
        var events: [SSEEvent] = []
        for byte in data {
            process(byte: byte, into: &events)
        }
        return events
    }

    /// 便利重载：喂一段文本（按 UTF-8 编码后走同一条字节路径）。
    public mutating func feed(_ text: String) -> [SSEEvent] {
        feed(Data(text.utf8))
    }

    /// 流结束（EOF）：丢弃还没被空行终结的未完成事件（规范：不派发）；保留 lastEventID / retry。
    public mutating func finish() {
        lineBytes.removeAll(keepingCapacity: false)
        lineOverflow = false
        pendingCarriageReturn = false
        resetEventBlock()
    }

    // MARK: - 内部

    private mutating func process(byte: UInt8, into events: inout [SSEEvent]) {
        switch byte {
        case 0x0A: // \n
            if pendingCarriageReturn {
                // 上一个字节是 \r，已经结过行了；这个 \n 是 CRLF 的第二半，吞掉。
                pendingCarriageReturn = false
                return
            }
            endLine(into: &events)
        case 0x0D: // \r
            pendingCarriageReturn = true
            endLine(into: &events)
        default:
            pendingCarriageReturn = false
            guard !lineOverflow else { return }
            if lineBytes.count >= limits.maxLineBytes {
                // 单行超长：丢掉这一行，并跳过整个事件块（防 DoS）。
                lineOverflow = true
                lineBytes.removeAll(keepingCapacity: false)
                markEventOverflow()
                return
            }
            lineBytes.append(byte)
        }
    }

    private mutating func endLine(into events: inout [SSEEvent]) {
        if lineOverflow {
            // 前面那条超长行：已经标记过事件跳过，这里只是收尾这个行尾。
            lineOverflow = false
            lineBytes.removeAll(keepingCapacity: false)
            return
        }
        let line = lineBytes
        lineBytes.removeAll(keepingCapacity: false)

        if line.isEmpty {
            // 空行：派发当前事件块（data 缓冲为空时什么都不派发）。
            if let event = dispatchEventBlock() {
                events.append(event)
            }
            return
        }
        guard !eventOverflowed else { return }
        parseLine(line)
    }

    private mutating func parseLine(_ bytes: [UInt8]) {
        // 注释行（以 `:` 开头）忽略。
        if bytes.first == 0x3A { return }
        let text = String(decoding: bytes, as: UTF8.self)
        let field: String
        var value: String
        if let colon = text.firstIndex(of: ":") {
            field = String(text[text.startIndex..<colon])
            var rest = text[text.index(after: colon)...]
            if rest.first == " " { rest = rest.dropFirst() }
            value = String(rest)
        } else {
            field = text
            value = ""
        }

        switch field {
        case "event":
            eventType = value
        case "data":
            appendData(value)
        case "id":
            // 规范：id 里含 NUL 时整条忽略。
            if !value.unicodeScalars.contains("\u{0}") {
                lastEventID = value.isEmpty ? nil : value
            }
        case "retry":
            if !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let milliseconds = Int(value) {
                retryMilliseconds = milliseconds
                blockRetry = milliseconds
            }
        default:
            break
        }
    }

    private mutating func appendData(_ value: String) {
        guard !eventOverflowed else { return }
        let valueBytes = Array(value.utf8)
        // 每个 data 字段在缓冲里追加「值 + 换行」（派发时去掉最后一个换行）——与规范一致。
        let needed = dataBytes.count + valueBytes.count + 1
        guard needed <= limits.maxEventDataBytes else {
            markEventOverflow()
            return
        }
        dataBytes.append(contentsOf: valueBytes)
        dataBytes.append(0x0A)
    }

    /// 标记当前事件块超限：清掉缓冲，一直忽略到这个块被空行终结。
    private mutating func markEventOverflow() {
        guard !eventOverflowed else { return }
        eventOverflowed = true
        skippedEventCount += 1
        dataBytes.removeAll(keepingCapacity: false)
        eventType = ""
        blockRetry = nil
    }

    private mutating func resetEventBlock() {
        dataBytes.removeAll(keepingCapacity: false)
        eventType = ""
        blockRetry = nil
        eventOverflowed = false
    }

    private mutating func dispatchEventBlock() -> SSEEvent? {
        defer { resetEventBlock() }
        guard !eventOverflowed else { return nil }
        // 规范：data 缓冲为空串 → 重置事件类型、不派发。
        guard !dataBytes.isEmpty else { return nil }
        let body: [UInt8]
        if dataBytes.last == 0x0A {
            body = Array(dataBytes.dropLast())
        } else {
            body = dataBytes
        }
        let data = String(decoding: body, as: UTF8.self)
        let type = eventType.isEmpty ? "message" : eventType
        return SSEEvent(
            event: type,
            data: data,
            id: lastEventID,
            retryMilliseconds: blockRetry,
            receivedAt: now()
        )
    }
}
