import Foundation

/// SSE 连接建立后的响应元信息（收到 2xx 响应头时产出，相当于 SSE 版的 `HTTPResponse` 头部）。
public struct SSEConnectionInfo: Equatable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let finalURL: URL?

    public init(statusCode: Int, headers: [String: String] = [:], finalURL: URL? = nil) {
        self.statusCode = statusCode
        self.headers = headers
        self.finalURL = finalURL
    }

    /// 取某个响应头的值（不区分大小写）。
    public func headerValue(for name: String) -> String? {
        if let exact = headers[name] { return exact }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// SSE 流里依次产出的事件（`SSEClient.stream` 的 `AsyncThrowingStream` 元素）。
public enum SSEStreamEvent: Equatable, Sendable {
    /// 收到 2xx 响应头，连接建立（之后才会开始收到 `.event`）。
    case opened(SSEConnectionInfo)
    /// 一个已派发的 SSE 事件。
    case event(SSEEvent)
    /// 解析器因为超过上限跳过了一个事件块；关联值是累计跳过数（`SSEParser.skippedEventCount`）。
    case skippedEvent(totalSkipped: Int)
}

/// SSE 客户端错误。
public enum SSEClientError: Error, LocalizedError, CustomStringConvertible {
    /// 服务器返回了非 2xx 状态码（附一小段错误体预览，最多读 `SSEClient.errorBodyByteLimit` 字节）。
    case unexpectedStatus(statusCode: Int, contentType: String?, bodyPreview: String)
    /// 第一版不支持落盘的大请求体（`RequestPreparer` 把大 body 写进了 `bodyFile`）。
    case streamingBodyUnsupported
    case nonHTTPResponse

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .unexpectedStatus(let statusCode, let contentType, let bodyPreview):
            var text = "SSE 连接失败：服务器返回 \(statusCode)"
            if let contentType, !contentType.isEmpty {
                text += "（\(contentType)）"
            }
            if !bodyPreview.isEmpty {
                text += "：\(bodyPreview)"
            }
            return text
        case .streamingBodyUnsupported:
            return "SSE 请求不支持落盘的大请求体（第一版只支持内存里的请求体 / 无请求体）"
        case .nonHTTPResponse:
            return "收到的不是 HTTP 响应"
        }
    }
}

/// Server-Sent Events 客户端（基于 `URLSessionDataDelegate` 的流式接收）。
///
/// 用法：
/// ```swift
/// let client = SSEClient(configuration: .ephemeral)
/// let stream = client.stream(preparation, timeout: 60)
/// for try await element in stream {
///     switch element {
///     case .opened(let info): ...        // 2xx 响应头
///     case .event(let event): ...        // 一个 SSE 事件
///     case .skippedEvent(let total): ... // 解析器跳过了超限事件
///     }
/// }
/// ```
///
/// 行为约定：
/// - **准备复用 `RequestPreparer`**：传进来的 `RequestPreparation` 已经做过变量解析 / 认证注入 / 请求头校验；
///   这里只补默认请求头 `Accept: text/event-stream`（用户自己写了 `Accept` 就不动）；
/// - **非 2xx**：读一小段错误体（最多 `errorBodyByteLimit` 字节）后抛 `SSEClientError.unexpectedStatus`；
/// - **不落盘**：事件走流式回调，不写 `ResponseBody` 文件（内存上限靠 `SSEParser.Limits`：单事件 data ≤ 1 MB、
///   单行 ≤ 256 KB，超限跳过）；历史不存事件流全文；
/// - **取消**：消费方任务取消 / 终止流（`break`、`continuation.finish`）→ `AsyncThrowingStream.onTermination`
///   → `URLSessionDataTask.cancel()` + `session.invalidateAndCancel()`，立即断开连接；
/// - **超时**：`timeout` 是空闲超时（`URLRequest.timeoutInterval`：连接阶段等响应头、或连接后多久没收到任何字节）；
/// - **重定向**：与 `HTTPClient` 共用 `HTTPRedirectSecurity`（只跟 http(s)；跨 origin 剥离凭据头；`.none` 不跟）。
public struct SSEClient: @unchecked Sendable {
    /// 默认 `Accept` 头的值。
    public static let acceptHeaderValue = "text/event-stream"
    /// 非 2xx 时最多读多少字节错误体做预览。
    public static let errorBodyByteLimit = 4096

    public let configuration: URLSessionConfiguration
    public let redirectPolicy: HTTPRedirectPolicy
    public let limits: SSEParser.Limits
    /// 网络设置（代理 / 客户端证书 / TLS 选项），与 `HTTPClient` 用同一套；默认行为不变。
    public let networkSettings: NetworkSettings

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        redirectPolicy: HTTPRedirectPolicy = .follow,
        limits: SSEParser.Limits = .default,
        networkSettings: NetworkSettings = NetworkSettings()
    ) {
        // 规则 N1：不使用 URL 缓存。
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.configuration = configuration
        self.redirectPolicy = redirectPolicy
        self.limits = limits
        self.networkSettings = networkSettings
    }

    /// 给 SSE 请求补默认 `Accept: text/event-stream`（用户显式写了非空 `Accept` 就原样保留）。
    public static func addingDefaultAccept(to preparation: RequestPreparation) -> RequestPreparation {
        if let existing = preparation.headerValue(for: "Accept"),
           !existing.trimmingCharacters(in: .whitespaces).isEmpty {
            return preparation
        }
        var copy = preparation
        copy.headers.removeAll { $0.name.caseInsensitiveCompare("Accept") == .orderedSame }
        copy.headers.append(HeaderField(name: "Accept", value: acceptHeaderValue))
        return copy
    }

    /// 发起 SSE 请求，返回事件流（`.opened` → `.event`…；结束时流正常 finish，出错时 throw）。
    ///
    /// - Parameter cookieJar: Cookie Jar（nil = 不自动带 / 不自动存，行为与之前一致）。传了时：请求没手写
    ///   `Cookie` 头 → 按 `jar.cookieHeader(for:)` 加上；响应（含重定向中间响应）的 `Set-Cookie` 存进 jar；
    ///   `URLSession` 自己的 cookie 处理关闭（cookie 全由手动 jar 管）。
    public func stream(
        _ preparation: RequestPreparation,
        timeout: TimeInterval = 60,
        redirectPolicy: HTTPRedirectPolicy? = nil,
        cookieJar: CookieJar? = nil
    ) -> AsyncThrowingStream<SSEStreamEvent, Error> {
        if preparation.bodyFile != nil {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: SSEClientError.streamingBodyUnsupported)
            }
        }
        let prepared = Self.addingDefaultAccept(to: preparation)
        var urlRequest = prepared.makeURLRequest(timeout: timeout)
        let policy = redirectPolicy ?? self.redirectPolicy
        let limits = self.limits
        let configuration = self.configuration
        let networkSettings = self.networkSettings
        // 明文 HTTP 经手动 HTTP 代理：URLSession 不把 407 当认证挑战，预置 Proxy-Authorization（已手写的不覆盖）。
        if urlRequest.value(forHTTPHeaderField: "Proxy-Authorization") == nil,
           let requestURL = urlRequest.url,
           let proxyAuth = networkSettings.preemptiveProxyAuthorizationHeader(for: requestURL) {
            urlRequest.setValue(proxyAuth, forHTTPHeaderField: "Proxy-Authorization")
        }
        // Cookie Jar：手写了 Cookie 头就不覆盖；否则按 jar 匹配结果补上。
        let existingCookieHeader = urlRequest.value(forHTTPHeaderField: "Cookie") ?? ""
        let hasManualCookieHeader = !existingCookieHeader.isEmpty
        if let cookieJar, !hasManualCookieHeader,
           let requestURL = urlRequest.url,
           let header = cookieJar.cookieHeader(for: requestURL) {
            urlRequest.setValue(header, forHTTPHeaderField: "Cookie")
        }

        return AsyncThrowingStream { continuation in
            let delegate = SSEDelegate(
                policy: policy,
                initialOrigin: HTTPRedirectSecurity.Origin(url: urlRequest.url),
                initialCredentialHeaders: HTTPRedirectSecurity.credentialHeaders(of: urlRequest),
                limits: limits,
                continuation: continuation,
                networkSettings: networkSettings,
                cookieJar: cookieJar,
                usesManualCookieHeader: hasManualCookieHeader,
                initialRequestURL: urlRequest.url
            )
            var sessionConfiguration = networkSettings.makeSessionConfiguration(from: configuration)
            if cookieJar != nil {
                sessionConfiguration = HTTPClient.disablingAutomaticCookies(in: sessionConfiguration)
            }
            let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
            let task = session.dataTask(with: urlRequest)
            continuation.onTermination = { @Sendable _ in
                delegate.cancel()
            }
            delegate.attach(task: task, session: session)
            task.resume()
        }
    }
}

/// `URLSessionDataDelegate`：收 2xx 响应头 → 产 `.opened`；每块数据喂 `SSEParser` → 产 `.event`；
/// 非 2xx → 读一小段错误体后抛 `unexpectedStatus`；取消 / 结束 → 收尾并释放 session。
private final class SSEDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let policy: HTTPRedirectPolicy
    private let initialOrigin: HTTPRedirectSecurity.Origin?
    private let initialCredentialHeaders: [String: String]
    private let continuation: AsyncThrowingStream<SSEStreamEvent, Error>.Continuation
    private let networkSettings: NetworkSettings
    /// Cookie Jar（nil = 不存 / 不补）；中间响应与打开时的响应 `Set-Cookie` 存进来，重定向按新 URL 重算 `Cookie` 头。
    private let cookieJar: CookieJar?
    /// 初始请求是不是手写了 `Cookie` 头。
    private let usesManualCookieHeader: Bool
    /// 初始请求 URL（响应没有 `url` 时的兜底）。
    private let initialRequestURL: URL?

    private let lock = NSLock()
    private var parser: SSEParser
    private var session: URLSession?
    private var task: URLSessionTask?
    private var finished = false
    private var cancelled = false

    private var response: HTTPURLResponse?
    private var rejected = false
    private var errorBody = Data()
    private var lastSkippedCount = 0

    init(
        policy: HTTPRedirectPolicy,
        initialOrigin: HTTPRedirectSecurity.Origin?,
        initialCredentialHeaders: [String: String],
        limits: SSEParser.Limits,
        continuation: AsyncThrowingStream<SSEStreamEvent, Error>.Continuation,
        networkSettings: NetworkSettings,
        cookieJar: CookieJar? = nil,
        usesManualCookieHeader: Bool = false,
        initialRequestURL: URL? = nil
    ) {
        self.policy = policy
        self.initialOrigin = initialOrigin
        self.initialCredentialHeaders = initialCredentialHeaders
        self.parser = SSEParser(limits: limits)
        self.continuation = continuation
        self.networkSettings = networkSettings
        self.cookieJar = cookieJar
        self.usesManualCookieHeader = usesManualCookieHeader
        self.initialRequestURL = initialRequestURL
    }

    // MARK: - 认证挑战（TLS 服务端证书 / 客户端证书 / 代理认证）

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        NetworkChallengeHandler.handle(challenge, settings: networkSettings, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        NetworkChallengeHandler.handle(challenge, settings: networkSettings, completionHandler: completionHandler)
    }

    func attach(task: URLSessionTask, session: URLSession) {
        lock.lock()
        self.task = task
        self.session = session
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled {
            task.cancel()
            session.invalidateAndCancel()
        }
    }

    /// 消费方取消 / 终止了流：取消 task 并让 session 立即释放。
    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        let session = self.session
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(throwing: SSEClientError.nonHTTPResponse, session: session, task: dataTask)
            return
        }
        lock.lock()
        if finished {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        self.response = http
        let success = (200..<300).contains(http.statusCode)
        rejected = !success
        lock.unlock()

        // 打开时的响应（成功的 2xx 或非 2xx 错误响应）里的 Set-Cookie 同样存进 jar。
        if let cookieJar, let cookieURL = http.url ?? dataTask.originalRequest?.url ?? initialRequestURL {
            cookieJar.store(
                setCookieHeaders: SetCookieHeaders.collect(from: http.allHeaderFields),
                for: cookieURL
            )
        }

        completionHandler(.allow)
        if success {
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String {
                    headers[key] = "\(value)"
                } else {
                    headers["\(key)"] = "\(value)"
                }
            }
            continuation.yield(.opened(SSEConnectionInfo(
                statusCode: http.statusCode,
                headers: headers,
                finalURL: http.url
            )))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        if rejected {
            let remaining = max(0, SSEClient.errorBodyByteLimit - errorBody.count)
            if remaining > 0 {
                errorBody.append(data.prefix(remaining))
            }
            let full = errorBody.count >= SSEClient.errorBodyByteLimit
            let status = response?.statusCode ?? 0
            let contentType = response?.value(forHTTPHeaderField: "Content-Type")
            let preview = Self.preview(from: errorBody)
            lock.unlock()
            if full {
                finish(throwing: SSEClientError.unexpectedStatus(statusCode: status, contentType: contentType, bodyPreview: preview), session: session, task: dataTask)
                dataTask.cancel()
            }
            return
        }
        let events = parser.feed(data)
        let skipped = parser.skippedEventCount
        let skippedIncrement = skipped > lastSkippedCount
        if skippedIncrement { lastSkippedCount = skipped }
        lock.unlock()

        for event in events {
            continuation.yield(.event(event))
        }
        if skippedIncrement {
            continuation.yield(.skippedEvent(totalSkipped: skipped))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let wasRejected = rejected
        let status = response?.statusCode ?? 0
        let contentType = response?.value(forHTTPHeaderField: "Content-Type")
        let preview = Self.preview(from: errorBody)
        // 流结束：丢弃还没被空行终结的未完成事件（规范）。
        parser.finish()
        lock.unlock()

        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                finish(throwing: CancellationError(), session: session, task: task)
            } else {
                finish(throwing: error, session: session, task: task)
            }
            return
        }
        if wasRejected {
            finish(
                throwing: SSEClientError.unexpectedStatus(statusCode: status, contentType: contentType, bodyPreview: preview),
                session: session,
                task: task
            )
            return
        }
        finish(throwing: nil, session: session, task: task)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Cookie Jar：中间响应（3xx）的 Set-Cookie 先存（按该响应的 URL）；跟不跟随都存。
        if let cookieJar, let cookieURL = response.url ?? initialRequestURL {
            cookieJar.store(
                setCookieHeaders: SetCookieHeaders.collect(from: response.allHeaderFields),
                for: cookieURL
            )
        }
        switch policy {
        case .follow:
            guard let safe = HTTPRedirectSecurity.sanitizedRedirect(
                request,
                from: initialOrigin,
                originalCredentialHeaders: initialCredentialHeaders
            ) else {
                completionHandler(nil)
                return
            }
            var redirected = safe
            if let cookieJar, !usesManualCookieHeader {
                redirected.setValue(nil, forHTTPHeaderField: "Cookie")
                if let targetURL = redirected.url, let header = cookieJar.cookieHeader(for: targetURL) {
                    redirected.setValue(header, forHTTPHeaderField: "Cookie")
                }
            }
            completionHandler(redirected)
        case .none:
            completionHandler(nil)
        }
    }

    // MARK: - 收尾

    /// 只让第一个调用生效：结束流（`error == nil` = 正常结束）并释放 session。
    private func finish(throwing error: Error?, session: URLSession, task: URLSessionTask?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        self.session = nil
        self.task = nil
        lock.unlock()
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
        // 已经结束：取消剩余任务并让 URLSession 释放 delegate（避免 session 一直持有 delegate）。
        task?.cancel()
        session.invalidateAndCancel()
    }

    /// 错误体预览：UTF-8 解码（宽松）、空白压成单个空格、截到 300 个字符。
    static func preview(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= 300 { return collapsed }
        return String(collapsed.prefix(300)) + "…"
    }
}
