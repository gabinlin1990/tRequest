import Foundation

/// WebSocket 模式下的准备错误（`RequestPreparer.prepare` 抛出的 URL / 协议类校验错误）。
public enum WebSocketPreparationError: Error, LocalizedError, Equatable, CustomStringConvertible {
    /// URL 协议不在 WebSocket 模式的白名单里（只允许 `ws` / `wss`，以及会映射成它们的 `http` / `https`）。
    case unsupportedScheme(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .unsupportedScheme(let scheme):
            let shown = scheme.isEmpty ? "（空）" : scheme
            return "不支持的 URL 协议「\(shown)」：WebSocket 模式只允许 ws / wss（http / https 会按 ws / wss 处理）"
        }
    }
}

/// 待发送消息的类型（`WebSocketClientError.outgoingMessageTooLarge` 用）。
public enum WebSocketPayloadKind: String, Equatable, Sendable {
    case text
    case binary

    public var displayName: String {
        switch self {
        case .text: return "文本"
        case .binary: return "二进制"
        }
    }
}

/// 本地调用 `send` / `ping` 时抛出的错误（连接建立 / 断开类问题走 `.failed` 事件，不抛到这里）。
public enum WebSocketClientError: Error, LocalizedError, Equatable, CustomStringConvertible {
    /// 要发送的文本 / 二进制消息超过上限：**不发送**，直接抛错。
    case outgoingMessageTooLarge(kind: WebSocketPayloadKind, byteCount: Int, limit: Int)
    /// `ping()` 在超时时间内没收到 pong。
    case pingTimeout(seconds: Double)
    /// 连接已关闭 / 已取消（或还没连上就发）。
    case closed

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .outgoingMessageTooLarge(let kind, let byteCount, let limit):
            return "\(kind.displayName)消息过大（\(byteCount) 字节，上限 \(limit) 字节）：未发送"
        case .pingTimeout(let seconds):
            return "ping 超时：\(Self.format(seconds)) 秒内没有收到 pong"
        case .closed:
            return "WebSocket 连接已关闭"
        }
    }

    private static func format(_ seconds: Double) -> String {
        if seconds == seconds.rounded() { return String(Int(seconds)) }
        return String(seconds)
    }
}

/// WebSocket 连接上限（按内存规则：单条消息上限 1 MB 超限丢弃；发送文本 / 二进制上限 256 KB 超限拒绝）。
public struct WebSocketLimits: Equatable, Sendable {
    /// 单条**接收**消息的字节上限（文本按 UTF-8 字节数、二进制按 Data 字节数）：超限丢弃、不产出 `.text` / `.binary`，
    /// 并计入 `WebSocketSession.droppedMessageCount`。
    ///
    /// 两层限制（实测 macOS 27 / Foundation）：
    /// - Foundation `URLSessionWebSocketTask` 自己就拒绝 > 1 MB（1,048,576 字节）的入站消息——`receive` 抛
    ///   `NSPOSIXErrorDomain code 40 "Message too long"`、连接随即断开；这类消息 Core 记为丢弃并产出
    ///   `.failed(.messageTooLarge)`；
    /// - 这个 `maxIncomingMessageBytes` 是 Core 自己的上限（默认与 Foundation 的 1 MB 对齐）：调小后，超限消息
    ///   Foundation 照常交来、由 Core 丢弃并计数，**连接不断**（多条超限也只是一条条丢）。
    ///
    /// 注意：`URLSessionWebSocketTask.receive` 交给我们之前已经由 Foundation 把整帧收进内存（≤ 1 MB），
    /// 这个上限限制的是 Core 交给界面 / 留在事件流里的数据量，挡不住 Foundation 内部的瞬时峰值。
    public var maxIncomingMessageBytes: Int
    /// 单条**发送**文本的 UTF-8 字节上限（超限抛 `outgoingMessageTooLarge`，不发送）。
    public var maxOutgoingTextBytes: Int
    /// 单条**发送**二进制的字节上限（超限抛 `outgoingMessageTooLarge`，不发送）。
    public var maxOutgoingBinaryBytes: Int
    /// 二进制消息预览保留的前 N 字节（`WebSocketEvent.binary(byteCount:preview:)` 的 `preview`；不整块留存）。
    public var binaryPreviewBytes: Int
    /// 事件流给消费者留的缓冲条数（`AsyncStream` `.bufferingNewest`）：Core 不为没有消费的事件无限攒内存，
    /// 消费者太慢时挤掉最旧的未消费事件，挤掉数记在 `WebSocketSession.bufferOverflowDropCount`。
    public var queuedEventLimit: Int

    public static let `default` = WebSocketLimits()

    public init(
        maxIncomingMessageBytes: Int = 1_048_576,
        maxOutgoingTextBytes: Int = 262_144,
        maxOutgoingBinaryBytes: Int = 262_144,
        binaryPreviewBytes: Int = 64,
        queuedEventLimit: Int = 256
    ) {
        self.maxIncomingMessageBytes = max(0, maxIncomingMessageBytes)
        self.maxOutgoingTextBytes = max(0, maxOutgoingTextBytes)
        self.maxOutgoingBinaryBytes = max(0, maxOutgoingBinaryBytes)
        self.binaryPreviewBytes = max(0, binaryPreviewBytes)
        self.queuedEventLimit = max(1, queuedEventLimit)
    }
}

/// 连接关闭信息（`WebSocketEvent.closed` 的载荷）。
public struct WebSocketCloseInfo: Equatable, Sendable {
    /// 关闭码（`URLSessionWebSocketTask.CloseCode`：1000 normalClosure、1001 goingAway、1006 abnormalClosure …）。
    public let code: URLSessionWebSocketTask.CloseCode
    /// 关闭原因（close 帧里的 UTF-8 文本；没给 / 空 / 解不出 UTF-8 时为 nil）。
    public let reason: String?
    /// 是否干净关闭（走 close 帧且关闭码不是 `abnormalClosure` / `invalid`）。
    public let wasClean: Bool

    public init(code: URLSessionWebSocketTask.CloseCode, reason: String? = nil, wasClean: Bool) {
        self.code = code
        self.reason = reason
        self.wasClean = wasClean
    }
}

/// 连接失败信息（`WebSocketEvent.failed` 的载荷）。
public struct WebSocketFailure: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// 握手响应不是 101（如 401 / 403 / 404 / 500）——`statusCode` 有值。
        case handshakeStatus(Int)
        /// 连接超时（`connect(timeout:)` 秒内没完成握手）。
        case timeout
        /// 收到的消息超过 Foundation `URLSessionWebSocketTask` 的 1 MB 单帧上限（EMSGSIZE「Message too long」）：
        /// 这条消息被丢弃（计入 `droppedMessageCount`），连接随之断开。
        case messageTooLarge
        /// 连接被拒 / 网络错误 / 打开后意外断开。
        case transport
    }

    public let kind: Kind
    /// 给界面看的一句话说明。
    public let message: String
    /// 握手失败时的 HTTP 状态码（其它失败为 nil）。
    public let statusCode: Int?

    public init(kind: Kind, message: String, statusCode: Int? = nil) {
        self.kind = kind
        self.message = message
        self.statusCode = statusCode
    }

    /// 是否连接超时。
    public var isTimeout: Bool { kind == .timeout }
}

/// `WebSocketSession.events` 依次产出的事件（`AsyncStream<WebSocketEvent>`）。
///
/// 顺序约定：`.connected` 一定在第一条 `.text` / `.binary` 之前；`.closed` / `.failed` 是**最后一个**事件，
/// 之后流结束（`finish`）。消费方主动 `cancel()` 时流直接结束、不追加 `.closed` / `.failed`。
public enum WebSocketEvent: Equatable, Sendable {
    /// 握手成功（101 Switching Protocols）。`protocolName` = 服务端协商的子协议（没协商为 nil）。
    case connected(protocolName: String?)
    /// 收到文本消息（UTF-8 字节数 ≤ `limits.maxIncomingMessageBytes`）。
    case text(String)
    /// 收到二进制消息：不整块留存——`preview` 是前 `limits.binaryPreviewBytes` 字节，`byteCount` 是总字节数。
    case binary(byteCount: Int, preview: Data)
    /// 自己调 `ping()` 收到了对应的 pong。
    case pong
    /// 连接以 close 帧关闭（服务端主动关 / 自己 `close(code:reason:)`）。
    case closed(WebSocketCloseInfo)
    /// 连接失败（握手非 101 / 超时 / 连接被拒 / 打开后意外断开）。
    case failed(WebSocketFailure)
}
