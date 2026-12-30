import Foundation

/// WebSocket 客户端（基于 Foundation `URLSessionWebSocketTask` 的第一版）。
///
/// 用法：
/// ```swift
/// let preparation = try RequestExecution.prepare(websocketRequest, ...)   // 或 RequestPreparer.prepare
/// let client = WebSocketClient()                                           // 默认 ephemeral 会话
/// let session = try client.connect(preparation, timeout: 10)
/// Task { for await event in session.events { ... } }
/// try await session.send(text: "hello")
/// let pong = await session.ping()       // 成功后流里也会有一条 .pong
/// session.close(code: .normalClosure, reason: "bye")
/// ```
///
/// 行为约定：
/// - **握手**：`URLSessionWebSocketTask` 做（不自己拼 HTTP Upgrade）。`ws` / `wss` / `http` / `https` 都接受，
///   后两个映射成 `ws` / `wss`；握手固定 `GET`、无请求体（`RequestPreparer` 在 `.websocket` 模式下已忽略 body）。
///   变量解析 / 请求头 / 凭证注入 / 继承 / Cookie 都已在 `RequestPreparation` 里完成，`Authorization` 等自定义头
///   原样进握手请求（集成测试里由 `WebSocketTestServer` 记录握手头验证）。
/// - **轮询 / 事件**：`session.events` 是 `AsyncStream<WebSocketEvent>`（`.bufferingNewest(limits.queuedEventLimit)`，
///   Core 不无限攒消息）；消息逐条吐出、不落盘、不进历史。
/// - **关闭码 / 关闭原因**：实际用的是 `URLSessionWebSocketDelegate` 的
///   `urlSession(_:webSocketTask:didCloseWith:reason:)`（服务端 close 帧与自己 `close(code:reason:)` 都会回调它）；
///   `task.closeCode` 只在 delegate 没给 didClose 时做兜底。握手响应（101 头 / 非 101 状态码）用
///   `URLSessionWebSocketTask.response`（`HTTPURLResponse`）读取——实测 401 时 `didCompleteWithError` 的 error 里
///   没有状态码，但 `task.response.statusCode` 是 401。
/// - **实测行为（macOS 27 / Foundation）**：`task.cancel(with: code, reason:)` 会触发本地 didClose（带 code / reason）
///   并关掉 TCP，但**服务器只收到 TCP FIN、收不到 close 帧**——这是 Foundation 的实现，第一版沿用并在文档写明；
///   客户端一侧仍以 `.closed(code:reason:wasClean: true)` 收尾。
/// - **取消 / 停止**：`session.cancel()` 立即 `task.cancel()`（不发 close 帧），流直接结束、不追加 `.closed` / `.failed`。
/// - **超时**：`connect(timeout:)` 是握手超时（自带的定时器，到点 → `.failed(.timeout, "连接超时…")`）。
/// - **上限**：收消息 > `limits.maxIncomingMessageBytes`（默认 1 MB）丢弃并计 `droppedMessageCount`；
///   发文本 / 二进制 > 256 KB 抛 `WebSocketClientError.outgoingMessageTooLarge`、不发送。
/// - **Cookie Jar**：传了 `cookieJar` 时握手前按 jar 补 `Cookie` 头（手写 `Cookie` 头优先），`URLSession` 自己的
///   cookie 处理关掉（与 `HTTPClient` / `SSEClient` 一致）；握手 101 响应里的 `Set-Cookie` 存进 jar
///   （`task.response` 的响应头）。
public struct WebSocketClient: @unchecked Sendable {
    public let configuration: URLSessionConfiguration
    public let limits: WebSocketLimits
    /// 网络设置（代理 / 客户端证书 / TLS 选项），与 `HTTPClient` / `SSEClient` 共用同一套。
    public let networkSettings: NetworkSettings
    /// `ping()` 的默认超时（秒）。
    public let pingTimeout: TimeInterval

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        limits: WebSocketLimits = .default,
        networkSettings: NetworkSettings = NetworkSettings(),
        pingTimeout: TimeInterval = 5
    ) {
        // 规则 N1：不使用 URL 缓存。
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.configuration = configuration
        self.limits = limits
        self.networkSettings = networkSettings
        self.pingTimeout = pingTimeout
    }

    /// 把 URL 映射成 WebSocket 握手用的 URL：`ws` / `wss` 原样返回，`http` → `ws`、`https` → `wss`；
    /// 其它协议返回 nil（`connect` 抛 `WebSocketPreparationError.unsupportedScheme`）。
    public static func webSocketURL(from url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        switch components.scheme?.lowercased() {
        case "ws", "wss":
            return url
        case "http":
            components.scheme = "ws"
        case "https":
            components.scheme = "wss"
        default:
            return nil
        }
        return components.url
    }

    /// 建立 WebSocket 连接，返回会话（事件流 + 发送 / ping / 关闭）。
    ///
    /// 不抛连接类错误：握手失败 / 超时 / 连接被拒都通过 `session.events` 的 `.failed` 事件报告。
    /// 只有准备阶段就能发现的问题才抛错（URL 协议不是 ws/wss/http/https）。
    ///
    /// - Parameters:
    ///   - preparation: `RequestPreparer` / `RequestExecution.prepare` 产出的最终请求（变量 / 头 / 凭证 / 继承都已解析）。
    ///   - timeout: 握手超时（秒）；到点没完成握手 → `.failed(.timeout)` 并关闭连接。
    ///   - cookieJar: Cookie Jar（nil = 不按 jar 补 / 不存，行为与之前一致）。
    public func connect(
        preparation: RequestPreparation,
        timeout: TimeInterval = 60,
        cookieJar: CookieJar? = nil
    ) throws -> WebSocketSession {
        guard let wsURL = Self.webSocketURL(from: preparation.url) else {
            throw WebSocketPreparationError.unsupportedScheme(preparation.url.scheme ?? "")
        }
        var urlRequest = preparation.makeURLRequest(timeout: timeout)
        urlRequest.url = wsURL
        // 握手固定 GET、无请求体（URLSessionWebSocketTask 本来也做 Upgrade 握手；这里写死避免方法 / body 干扰）。
        urlRequest.httpMethod = "GET"
        urlRequest.httpBody = nil
        // `timeout` 是握手超时，由 WebSocketSession 自己的定时器控制（到点统一报「连接超时」）；
        // URLRequest.timeoutInterval 只是底层兜底，放大一点避免 URLSession 自己的超时文案抢先，
        // 也避免长连接建立后被 URLRequest 的默认 60 秒空闲超时掐断。
        urlRequest.timeoutInterval = max(timeout + 30, 3600)

        // 明文 ws:// 经手动 HTTP 代理：URLSession 不把 407 当认证挑战，预置 Proxy-Authorization（已手写不覆盖）。
        if urlRequest.value(forHTTPHeaderField: "Proxy-Authorization") == nil,
           let proxyAuth = networkSettings.preemptiveProxyAuthorizationHeader(for: wsURL) {
            urlRequest.setValue(proxyAuth, forHTTPHeaderField: "Proxy-Authorization")
        }

        // Cookie Jar：请求自己写了 Cookie 头就不覆盖（手写优先）；否则按 jar 匹配结果补上。
        let existingCookieHeader = urlRequest.value(forHTTPHeaderField: "Cookie") ?? ""
        let hasManualCookieHeader = !existingCookieHeader.isEmpty
        if let cookieJar, !hasManualCookieHeader,
           let header = cookieJar.cookieHeader(for: wsURL) {
            urlRequest.setValue(header, forHTTPHeaderField: "Cookie")
        }

        var sessionConfiguration = networkSettings.makeSessionConfiguration(from: configuration)
        if cookieJar != nil {
            // cookie 全由手动 jar 管：关掉 URLSession 自己的 cookie 存取（与 HTTPClient / SSEClient 一致）。
            sessionConfiguration = HTTPClient.disablingAutomaticCookies(in: sessionConfiguration)
        }

        let session = WebSocketSession(
            urlRequest: urlRequest,
            configuration: sessionConfiguration,
            limits: limits,
            networkSettings: networkSettings,
            cookieJar: cookieJar,
            connectTimeout: timeout,
            pingTimeout: pingTimeout
        )
        session.start()
        return session
    }
}

/// 一次 WebSocket 连接（会话）：持有底层 `URLSessionWebSocketTask`，对外给事件流 + 发送 / ping / 关闭。
///
/// 线程安全：状态用 `NSLock` 保护，可以从任意线程 / Task 调用。生命周期：`connect` 返回后开始连接；
/// 流以 `.closed` / `.failed` 结束（或 `cancel()` 后直接结束）；会话释放时自动关连接。
public final class WebSocketSession: @unchecked Sendable {
    /// 事件流（`.connected` → 若干 `.text` / `.binary` / `.pong` → `.closed` 或 `.failed`）。
    public let events: AsyncStream<WebSocketEvent>
    public let limits: WebSocketLimits
    /// 握手超时（秒）。
    public let connectTimeout: TimeInterval
    /// `ping()` 的默认超时（秒）。
    public let pingTimeout: TimeInterval

    private let urlRequest: URLRequest
    private let configuration: URLSessionConfiguration
    /// 认证挑战处理（TLS / 客户端证书 / 代理）用；delegate 读。
    let networkSettings: NetworkSettings
    private let cookieJar: CookieJar?

    private let lock = NSLock()
    private let continuation: AsyncStream<WebSocketEvent>.Continuation
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var delegate: WebSocketSessionDelegate?
    private var receiveTask: Task<Void, Never>?
    private var timeoutWorkItem: DispatchWorkItem?

    // 连接状态（都在 lock 下读写）
    private var opened = false
    private var finished = false
    private var cancelledLocally = false
    private var pendingClose: (code: URLSessionWebSocketTask.CloseCode, reason: String?)?
    private var recordedClose: WebSocketCloseInfo?
    private var terminalReady = false
    private var terminalEvent: WebSocketEvent?
    private var terminalWaiter: CheckedContinuation<Void, Never>?
    private var openWaiters: [CheckedContinuation<Bool, Never>] = []
    private var droppedMessages = 0
    private var deliveredMessages = 0
    private var bufferDrops = 0
    private var handshakeStatus: Int?
    private var handshakeHeadersStore: [String: String] = [:]
    private var protocolNameStore: String?

    init(
        urlRequest: URLRequest,
        configuration: URLSessionConfiguration,
        limits: WebSocketLimits,
        networkSettings: NetworkSettings,
        cookieJar: CookieJar?,
        connectTimeout: TimeInterval,
        pingTimeout: TimeInterval
    ) {
        self.urlRequest = urlRequest
        self.configuration = configuration
        self.limits = limits
        self.networkSettings = networkSettings
        self.cookieJar = cookieJar
        self.connectTimeout = connectTimeout
        self.pingTimeout = pingTimeout
        var captured: AsyncStream<WebSocketEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .bufferingNewest(limits.queuedEventLimit)) { continuation in
            captured = continuation
        }
        self.continuation = captured
    }

    deinit {
        lock.lock()
        finished = true
        let task = self.task
        let session = self.session
        self.task = nil
        self.session = nil
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        continuation.finish()
    }

    // MARK: - 对外属性

    /// 超 `limits.maxIncomingMessageBytes` 被丢弃的接收消息数（文本 + 二进制）。
    public var droppedMessageCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedMessages
    }

    /// 已交给事件流的消息数（`.text` + `.binary`，不含被丢弃的）。
    public var deliveredMessageCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deliveredMessages
    }

    /// 消费者太慢、事件流缓冲（`queuedEventLimit`）挤掉的旧事件数。
    public var bufferOverflowDropCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return bufferDrops
    }

    /// 握手响应状态码（101 = 成功；失败时如 401；还没收到响应为 nil）。
    public var handshakeStatusCode: Int? {
        lock.lock()
        defer { lock.unlock() }
        return handshakeStatus
    }

    /// 握手响应头（101 响应头或失败响应头，名字按原样）。
    public var handshakeHeaders: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return handshakeHeadersStore
    }

    /// 握手协商出的子协议（`Sec-WebSocket-Protocol`；没协商为 nil）。
    public var negotiatedProtocolName: String? {
        lock.lock()
        defer { lock.unlock() }
        return protocolNameStore
    }

    /// 连接是否已经打开（收到 101）。
    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return opened && !finished && !cancelledLocally
    }

    // MARK: - 启动

    func start() {
        continuation.onTermination = { [weak self] _ in
            self?.consumerTerminated()
        }
        let delegate = WebSocketSessionDelegate(owner: self)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: urlRequest)
        lock.lock()
        self.delegate = delegate
        self.session = session
        self.task = task
        lock.unlock()

        let timeout = connectTimeout
        if timeout > 0, timeout.isFinite {
            let item = DispatchWorkItem { [weak self] in
                self?.handleConnectTimeout()
            }
            lock.lock()
            timeoutWorkItem = item
            lock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: item)
        }
        task.resume()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
    }

    // MARK: - 发送 / ping / 关闭

    /// 发送文本消息。超过 `limits.maxOutgoingTextBytes`（默认 256 KB）抛 `outgoingMessageTooLarge`、不发送；
    /// 连接已关 / 已取消抛 `closed`；底层发送失败抛底层错误。
    public func send(text: String) async throws {
        let byteCount = text.utf8.count
        guard byteCount <= limits.maxOutgoingTextBytes else {
            throw WebSocketClientError.outgoingMessageTooLarge(
                kind: .text,
                byteCount: byteCount,
                limit: limits.maxOutgoingTextBytes
            )
        }
        let task = try taskForSending()
        try await task.send(.string(text))
    }

    /// 发送二进制消息。超过 `limits.maxOutgoingBinaryBytes`（默认 256 KB）抛 `outgoingMessageTooLarge`、不发送。
    public func send(binary: Data) async throws {
        guard binary.count <= limits.maxOutgoingBinaryBytes else {
            throw WebSocketClientError.outgoingMessageTooLarge(
                kind: .binary,
                byteCount: binary.count,
                limit: limits.maxOutgoingBinaryBytes
            )
        }
        let task = try taskForSending()
        try await task.send(.data(binary))
    }

    /// 发一个 ping 并等对应的 pong（成功时流里也会追加一条 `.pong`）。
    ///
    /// - Parameter timeout: 等 pong 的超时（秒；nil = 用客户端配置的 `pingTimeout`）。
    /// - Throws: `WebSocketClientError.pingTimeout`（超时）/ `.closed`（连接已关）/ 底层错误。
    public func ping(timeout: TimeInterval? = nil) async throws {
        let limit = timeout ?? pingTimeout
        let task = try taskForSending()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = PingGate()
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                guard gate.finish() else { return }
                continuation.resume(throwing: WebSocketClientError.pingTimeout(seconds: limit))
            }
            task.sendPing { [weak self] error in
                timeoutTask.cancel()
                guard gate.finish() else { return }
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    self?.emit(.pong)
                    continuation.resume()
                }
            }
        }
    }

    /// 优雅关闭：`task.cancel(with: code, reason:)`，流以 `.closed(code:reason:wasClean: true)` 收尾。
    ///
    /// 幂等：已经结束 / 已经在关 / 已经取消时忽略。注意（实测 macOS 27 Foundation）：本地会收到 didClose(code, reason)
    /// 并关掉 TCP，但服务器侧只看到 TCP FIN、收不到 close 帧。
    public func close(
        code: URLSessionWebSocketTask.CloseCode = .normalClosure,
        reason: String? = nil
    ) {
        lock.lock()
        if finished || cancelledLocally || pendingClose != nil {
            lock.unlock()
            return
        }
        pendingClose = (code, reason)
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        let task = self.task
        lock.unlock()
        task?.cancel(with: code, reason: reason.map { Data($0.utf8) })
    }

    /// 立即取消（停止）：`task.cancel()` 直接关连接（不发 close 帧），事件流直接结束、不追加 `.closed` / `.failed`。
    public func cancel() {
        lock.lock()
        if finished || cancelledLocally {
            lock.unlock()
            return
        }
        cancelledLocally = true
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    // MARK: - 内部：delegate 回调

    fileprivate func handleOpened(protocolName: String?, response: HTTPURLResponse?) {
        lock.lock()
        if finished || opened || cancelledLocally {
            lock.unlock()
            return
        }
        opened = true
        protocolNameStore = protocolName
        if let response {
            handshakeStatus = response.statusCode
            var headers: [String: String] = [:]
            for (key, value) in response.allHeaderFields {
                headers["\(key)"] = "\(value)"
            }
            handshakeHeadersStore = headers
        }
        let waiters = openWaiters
        openWaiters = []
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        lock.unlock()

        // 握手 101 响应里的 Set-Cookie 存进 jar（与 HTTPClient / SSEClient 一致）。
        if let cookieJar, let response {
            let url = response.url ?? urlRequest.url
            if let url {
                cookieJar.store(
                    setCookieHeaders: SetCookieHeaders.collect(from: response.allHeaderFields),
                    for: url
                )
            }
        }
        for waiter in waiters { waiter.resume(returning: true) }
        emit(.connected(protocolName: protocolName))
    }

    fileprivate func handleDidClose(code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        var reasonText: String?
        if let reason, !reason.isEmpty {
            reasonText = String(data: reason, encoding: .utf8)
        }
        lock.lock()
        if recordedClose == nil {
            let clean = code != .abnormalClosure && code != .invalid
            recordedClose = WebSocketCloseInfo(code: code, reason: reasonText, wasClean: clean)
        }
        lock.unlock()
    }

    fileprivate func handleDidComplete(error: Error?, response: HTTPURLResponse?) {
        lock.lock()
        if terminalReady || finished {
            lock.unlock()
            return
        }
        let terminal: WebSocketEvent?
        if cancelledLocally {
            // 用户 cancel() / 消费方停止：只结束流。
            terminal = nil
        } else if let recorded = recordedClose {
            terminal = .closed(recorded)
        } else if let pending = pendingClose {
            // 自己 close() 但 delegate 没回调 didClose 时的兜底。
            let clean = pending.code != .abnormalClosure && pending.code != .invalid
            terminal = .closed(WebSocketCloseInfo(code: pending.code, reason: pending.reason, wasClean: clean))
        } else if let response, response.statusCode != 101 {
            // 握手失败（401 / 403 / 404 / 500 …）：状态码在 task.response 里（error 里没有）。
            let status = response.statusCode
            terminal = .failed(WebSocketFailure(
                kind: .handshakeStatus(status),
                message: "WebSocket 握手失败：服务器返回 \(status)（未升级为 WebSocket）",
                statusCode: status
            ))
        } else if let error, Self.isMessageTooLong(error) {
            // 收到的消息超过 Foundation 的 1 MB 入站上限（NSPOSIXErrorDomain 40 "Message too long"）：
            // 那条消息被丢弃、计数；Foundation 已把连接断掉。
            droppedMessages += 1
            terminal = .failed(WebSocketFailure(
                kind: .messageTooLarge,
                message: "收到的消息超过 \(limits.maxIncomingMessageBytes) 字节上限：已丢弃，连接已断开（Foundation 单帧上限 1 MB / Message too long）",
                statusCode: nil
            ))
        } else if let error {
            let description = Self.describe(error)
            let message = opened
                ? "WebSocket 连接断开：\(description)"
                : "WebSocket 连接失败：\(description)"
            terminal = .failed(WebSocketFailure(kind: .transport, message: message, statusCode: nil))
        } else if let closeCode = self.task?.closeCode, closeCode != .invalid, closeCode.rawValue != 0 {
            // delegate 没回调 didClose 时的兜底：从 task.closeCode 读关闭码（没有原因）。
            let clean = closeCode != .abnormalClosure && closeCode != .invalid
            terminal = .closed(WebSocketCloseInfo(code: closeCode, reason: nil, wasClean: clean))
        } else {
            terminal = .failed(WebSocketFailure(kind: .transport, message: "WebSocket 连接已断开", statusCode: nil))
        }
        terminalReady = true
        terminalEvent = terminal
        let waiter = terminalWaiter
        terminalWaiter = nil
        let waiters = openWaiters
        openWaiters = []
        if let response, handshakeStatus == nil {
            handshakeStatus = response.statusCode
        }
        lock.unlock()

        for w in waiters { w.resume(returning: false) }
        waiter?.resume()
    }

    /// 握手超时：`.failed(.timeout, "连接超时…")`、取消 task、收尾。
    private func handleConnectTimeout() {
        lock.lock()
        if opened || finished || terminalReady {
            lock.unlock()
            return
        }
        terminalReady = true
        let seconds = connectTimeout
        let text = seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
        terminalEvent = .failed(WebSocketFailure(
            kind: .timeout,
            message: "连接超时（\(text) 秒内未完成 WebSocket 握手）",
            statusCode: nil
        ))
        let waiter = terminalWaiter
        terminalWaiter = nil
        let task = self.task
        let session = self.session
        lock.unlock()

        waiter?.resume()
        task?.cancel()
        session?.invalidateAndCancel()
        // receive 循环也会因 task.cancel() 退出并调 finalize；这里直接触发一次（幂等）保证超时后尽快收尾。
        Task { [weak self] in
            await self?.finalize()
        }
    }

    /// 消费方停止迭代（break / Task 取消 / 流被释放）→ 立刻关连接。
    private func consumerTerminated() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        cancelledLocally = true
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        let task = self.task
        let session = self.session
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
    }

    // MARK: - 内部：接收循环

    private func currentTask() -> URLSessionWebSocketTask? {
        lock.lock()
        defer { lock.unlock() }
        return task
    }

    private func receiveLoop() async {
        while true {
            guard let task = currentTask() else { break }
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                break
            }
            // 保证 `.connected` 先于第一条消息产出。
            let open = await waitUntilOpened()
            if !open { break }
            handle(message)
        }
        await finalize()
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text):
            let bytes = text.utf8.count
            let limit = limits.maxIncomingMessageBytes
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            if bytes > limit {
                droppedMessages += 1
                lock.unlock()
                return
            }
            deliveredMessages += 1
            lock.unlock()
            emit(.text(text))
        case .data(let data):
            let limit = limits.maxIncomingMessageBytes
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            if data.count > limit {
                droppedMessages += 1
                lock.unlock()
                return
            }
            deliveredMessages += 1
            let preview = Data(data.prefix(limits.binaryPreviewBytes))
            lock.unlock()
            emit(.binary(byteCount: data.count, preview: preview))
        @unknown default:
            break
        }
    }

    private func waitUntilOpened() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            appendOpenWaiter(continuation)
        }
    }

    /// 同步辅助（锁只在同步函数里用）：已打开立刻 true；已失败 / 已收尾 false；否则排队等 didOpen。
    private func appendOpenWaiter(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if opened {
            lock.unlock()
            continuation.resume(returning: true)
            return
        }
        if terminalReady || finished {
            lock.unlock()
            continuation.resume(returning: false)
            return
        }
        openWaiters.append(continuation)
        lock.unlock()
    }

    /// 收尾（幂等）：等 delegate / 超时定时器给出结论（最多 2 秒兜底），产出最后一个事件并结束流、释放 session。
    private func finalize() async {
        await waitForTerminal()
        guard let pending = takeFinalization() else { return }
        for waiter in pending.waiters { waiter.resume(returning: false) }
        if let terminal = pending.terminal {
            continuation.yield(terminal)
        }
        continuation.finish()
        pending.task?.cancel()
        pending.session?.invalidateAndCancel()
    }

    private struct Finalization {
        let terminal: WebSocketEvent?
        let task: URLSessionWebSocketTask?
        let session: URLSession?
        let waiters: [CheckedContinuation<Bool, Never>]
    }

    /// 同步辅助：只让第一个调用把 `finished` 置真并取走收尾要用的东西。
    private func takeFinalization() -> Finalization? {
        lock.lock()
        if finished {
            lock.unlock()
            return nil
        }
        finished = true
        let pending = Finalization(
            terminal: terminalEvent,
            task: task,
            session: session,
            waiters: openWaiters
        )
        task = nil
        session = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        openWaiters = []
        lock.unlock()
        return pending
    }

    private func waitForTerminal() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            installTerminalWaiter(continuation)
        }
    }

    /// 同步辅助：terminal 已定立刻返回；否则排队，并挂一个 2 秒兜底（delegate 的 didComplete 理论上一定会来）。
    private func installTerminalWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if terminalReady {
            lock.unlock()
            continuation.resume()
            return
        }
        terminalWaiter = continuation
        lock.unlock()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let waiter = self.terminalWaiter
            self.terminalWaiter = nil
            self.lock.unlock()
            waiter?.resume()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    // MARK: - 内部：事件产出

    @discardableResult
    private func emit(_ event: WebSocketEvent) -> Bool {
        lock.lock()
        if finished {
            lock.unlock()
            return false
        }
        lock.unlock()
        switch continuation.yield(event) {
        case .enqueued:
            return true
        case .dropped:
            lock.lock()
            bufferDrops += 1
            lock.unlock()
            return false
        case .terminated:
            return false
        @unknown default:
            return true
        }
    }

    private func taskForSending() throws -> URLSessionWebSocketTask {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, !cancelledLocally, let task, !terminalReady else {
            throw WebSocketClientError.closed
        }
        return task
    }

    /// 是否 Foundation 的「入站消息太大」错误（`NSPOSIXErrorDomain` code 40 = EMSGSIZE，文案 "Message too long"）。
    private static func isMessageTooLong(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == 40 { return true }
        if nsError.domain == NSURLErrorDomain && nsError.code == Int(EMSGSIZE) { return true }
        return nsError.localizedDescription.lowercased().contains("message too long")
    }

    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost:
                return "无法连接到服务器（\(nsError.localizedDescription)）"
            case NSURLErrorTimedOut:
                return "请求超时"
            case NSURLErrorNotConnectedToInternet:
                return "没有网络连接"
            case NSURLErrorCancelled:
                return "已取消"
            default:
                break
            }
        }
        return nsError.localizedDescription
    }
}

/// 一次 `ping()` 的结果门：只让超时 / pong 回调里先到的那个生效（避免 continuation 二次 resume）。
private final class PingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func finish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// `URLSessionWebSocketDelegate`：收 didOpen（协议 + 101 响应）/ didClose（关闭码 / 原因）/ didComplete（错误 + 响应状态）。
private final class WebSocketSessionDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    weak var owner: WebSocketSession?

    init(owner: WebSocketSession) {
        self.owner = owner
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        owner?.handleOpened(
            protocolName: `protocol`,
            response: webSocketTask.response as? HTTPURLResponse
        )
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        owner?.handleDidClose(code: closeCode, reason: reason)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner?.handleDidComplete(error: error, response: task.response as? HTTPURLResponse)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let owner else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        NetworkChallengeHandler.handle(challenge, settings: owner.networkSettings, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let owner else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        NetworkChallengeHandler.handle(challenge, settings: owner.networkSettings, completionHandler: completionHandler)
    }
}
