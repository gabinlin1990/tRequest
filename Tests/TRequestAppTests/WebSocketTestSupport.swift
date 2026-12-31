import Foundation
import TRequestCore
@testable import TRequestApp

/// App 侧 WebSocket 单测用的 fake 会话：不连网，事件由测试 `emit`，发送 / ping / close / cancel 记录调用。
///
/// 行为镜像 Core `WebSocketSession` 的对外契约：发送超限抛 `WebSocketClientError.outgoingMessageTooLarge`；
/// `ping()` 成功时往事件流追加 `.pong`；`close(code:reason:)` 默认追加 `.closed(wasClean: true)` 并结束流；
/// `cancel()` 直接结束流、不追加终止事件。
final class FakeWebSocketSession: WebSocketSessionProtocol, @unchecked Sendable {
    let events: AsyncStream<WebSocketEvent>
    private let continuation: AsyncStream<WebSocketEvent>.Continuation
    private let lock = NSLock()
    private var _sentTexts: [String] = []
    private var _sentBinaries: [Data] = []
    private var _cancelCount = 0
    private var _pingCount = 0
    private var _closeCalls: [(code: URLSessionWebSocketTask.CloseCode, reason: String?)] = []

    var handshakeStatusCode: Int? = 101
    var handshakeHeaders: [String: String] = [:]
    var negotiatedProtocolName: String?
    /// 发送文本的字节上限（默认 256 KB，与 `WebSocketLimits.default` 一致）；超限抛 `outgoingMessageTooLarge`。
    var sendLimitBytes: Int? = WebSocketLimits.default.maxOutgoingTextBytes
    /// 发送二进制的字节上限（默认 256 KB）；超限抛 `outgoingMessageTooLarge(kind: .binary, …)`。
    var binarySendLimitBytes: Int? = WebSocketLimits.default.maxOutgoingBinaryBytes
    /// `send(binary:)` 时抛的错（覆盖上限检查）。
    var binarySendError: Error?
    /// `send(text:)` 时抛的错（覆盖上限检查）。
    var sendError: Error?
    /// `ping()` 抛的错（nil = 成功）。
    var pingError: Error?
    /// `ping()` 成功前先等这么久（测延迟 > 0）。
    var pingDelayNanoseconds: UInt64 = 0
    /// `close` 被调用时是否自动发 `.closed`（默认 true，模拟 Core 的 `didCloseWith` 回调）。
    var emitsClosedOnClose = true

    init() {
        var captured: AsyncStream<WebSocketEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .unbounded) { continuation in
            captured = continuation
        }
        self.continuation = captured
    }

    var sentTexts: [String] { lock.withLock { _sentTexts } }
    var sentBinaries: [Data] { lock.withLock { _sentBinaries } }
    var cancelCount: Int { lock.withLock { _cancelCount } }
    var pingCount: Int { lock.withLock { _pingCount } }
    var closeCalls: [(code: URLSessionWebSocketTask.CloseCode, reason: String?)] { lock.withLock { _closeCalls } }

    /// 往事件流里发一条事件（`.connected` / `.text` / `.binary` / `.pong` / `.closed` / `.failed`）。
    func emit(_ event: WebSocketEvent) {
        continuation.yield(event)
    }

    /// 结束事件流（不发终止事件）。
    func finish() {
        continuation.finish()
    }

    func send(text: String) async throws {
        if let sendError { throw sendError }
        if let sendLimitBytes, text.utf8.count > sendLimitBytes {
            throw WebSocketClientError.outgoingMessageTooLarge(
                kind: .text,
                byteCount: text.utf8.count,
                limit: sendLimitBytes
            )
        }
        lock.withLock { _sentTexts.append(text) }
    }

    func send(binary: Data) async throws {
        if let binarySendError { throw binarySendError }
        if let binarySendLimitBytes, binary.count > binarySendLimitBytes {
            throw WebSocketClientError.outgoingMessageTooLarge(
                kind: .binary,
                byteCount: binary.count,
                limit: binarySendLimitBytes
            )
        }
        lock.withLock { _sentBinaries.append(binary) }
    }

    func ping(timeout: TimeInterval?) async throws {
        lock.withLock { _pingCount += 1 }
        if pingDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: pingDelayNanoseconds)
        }
        if let pingError { throw pingError }
        emit(.pong)
    }

    func close(code: URLSessionWebSocketTask.CloseCode, reason: String?) {
        lock.withLock { _closeCalls.append((code, reason)) }
        if emitsClosedOnClose {
            emit(.closed(WebSocketCloseInfo(code: code, reason: reason, wasClean: true)))
            continuation.finish()
        }
    }

    func cancel() {
        lock.withLock { _cancelCount += 1 }
        continuation.finish()
    }
}

/// 连接器被调用时留下的快照（断言传给 `connect` 的参数）。
@MainActor
final class WebSocketConnectRecord {
    var calls = 0
    var preparation: RequestPreparation?
    var timeout: TimeInterval?
    var cookieJar: CookieJar?
    var error: Error?
}
