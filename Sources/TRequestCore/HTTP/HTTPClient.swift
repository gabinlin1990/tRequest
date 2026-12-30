import Foundation

/// 响应结果（M0 只要元信息 + 全量字节，大响应落盘策略留给后续里程碑）。
public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data
    public let durationMs: Double
    public let byteCount: Int
    public let finalURL: URL?

    public init(
        statusCode: Int,
        headers: [String: String],
        body: Data,
        durationMs: Double,
        byteCount: Int,
        finalURL: URL?
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.durationMs = durationMs
        self.byteCount = byteCount
        self.finalURL = finalURL
    }

    /// 响应体按 UTF-8 解出的文本（界面展示用；解不出给空串）。
    public var bodyText: String {
        String(data: body, encoding: .utf8) ?? ""
    }

    /// 按 Content-Type 猜的解码文本，解不出时回退 UTF-8 替换非法字节。
    public var displayText: String {
        if let text = String(data: body, encoding: .utf8) { return text }
        return String(decoding: body, as: UTF8.self)
    }
}

/// 重定向策略。
public enum HTTPRedirectPolicy: Sendable, Equatable {
    /// 跟随重定向（URLSession 默认）。
    case follow
    /// 不跟随，直接把 3xx 响应交回调用方。
    case none
}

/// HTTP 客户端错误。
public enum HTTPClientError: Error, LocalizedError, CustomStringConvertible {
    case invalidURL(String)
    case nonHTTPResponse
    case emptyResponse

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidURL(let raw):
            return "无效的 URL：\(raw)"
        case .nonHTTPResponse:
            return "收到的不是 HTTP 响应"
        case .emptyResponse:
            return "没有收到任何响应"
        }
    }
}

/// `URLSession` 封装：注入变量、编码请求体、发送、把响应变成 `HTTPResponse`。
///
/// 配置可注入，便于单测用 `URLProtocol` stub 拦截（不绑真实 socket）。
/// 取消：调用方取消承载 `send` 的 Task 即可（内部会在取消时 `task.cancel()`）。
public struct HTTPClient: @unchecked Sendable {
    public let configuration: URLSessionConfiguration
    public let redirectPolicy: HTTPRedirectPolicy

    public init(configuration: URLSessionConfiguration = .ephemeral, redirectPolicy: HTTPRedirectPolicy = .follow) {
        self.configuration = configuration
        self.redirectPolicy = redirectPolicy
    }

    /// 发送请求。
    ///
    /// 内部走 `RequestPreparer.prepare`（URL / 头 / query / body 都会做 `{{变量}}` 插值；
    /// 未定义变量原样保留，这里不拦发送——要提示用户请先自己 `prepare` 再发 `send(_:timeout:)`）。
    ///
    /// - Parameters:
    ///   - request: 请求定义。
    ///   - variables: 变量上下文（环境变量）。
    ///   - timeout: 单请求超时秒数。
    ///   - redirectPolicy: 覆盖实例默认重定向策略。
    ///   - credentials: 凭证来源（`{{cred:<id>}}` 占位符 + `request.auth` 认证注入）。
    public func send(
        _ request: APIRequest,
        variables: [String: String] = [:],
        timeout: TimeInterval = 60,
        redirectPolicy: HTTPRedirectPolicy? = nil,
        credentials: CredentialProviding? = nil
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let preparation = try RequestPreparer.prepare(request, variables: variables, credentials: credentials)
        return try await send(preparation, timeout: timeout, redirectPolicy: redirectPolicy)
    }

    /// 直接发送已经准备好的请求（变量已解析，见 `RequestPreparer.prepare`）。
    public func send(
        _ preparation: RequestPreparation,
        timeout: TimeInterval = 60,
        redirectPolicy: HTTPRedirectPolicy? = nil
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()

        let urlRequest = preparation.makeURLRequest(timeout: timeout)
        let policy = redirectPolicy ?? self.redirectPolicy
        let delegate = RedirectPolicyDelegate(policy: policy)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let startedAt = DispatchTime.now().uptimeNanoseconds
        let (data, urlResponse) = try await perform(session: session, request: urlRequest)
        let finishedAt = DispatchTime.now().uptimeNanoseconds
        let durationMs = Double(finishedAt - startedAt) / 1_000_000.0

        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw HTTPClientError.nonHTTPResponse
        }

        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let key = key as? String {
                headers[key] = "\(value)"
            } else {
                headers["\(key)"] = "\(value)"
            }
        }

        return HTTPResponse(
            statusCode: httpResponse.statusCode,
            headers: headers,
            body: data,
            durationMs: durationMs,
            byteCount: data.count,
            finalURL: httpResponse.url ?? urlRequest.url
        )
    }

    // MARK: - 构造请求

    /// 组装 `URLRequest`（变量插值 + 头 + 请求体）。也可单独调用做测试。
    /// 逻辑都在 `RequestPreparer` 里，这里只是把准备好的请求变成 `URLRequest`。
    public func buildURLRequest(
        _ request: APIRequest,
        resolver: VariableResolver,
        timeout: TimeInterval = 60
    ) throws -> URLRequest {
        try RequestPreparer.prepare(request, resolver: resolver).makeURLRequest(timeout: timeout)
    }

    // MARK: - 发送（支持取消）

    private func perform(session: URLSession, request: URLRequest) async throws -> (Data, URLResponse) {
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        if let urlError = error as? URLError, urlError.code == .cancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                        return
                    }
                    guard let response else {
                        continuation.resume(throwing: HTTPClientError.emptyResponse)
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), response))
                }
                box.set(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// 线程安全地持有 dataTask，保证「取消」与「启动」的先后顺序不影响结果。
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func set(_ task: URLSessionDataTask) {
        lock.lock()
        let alreadyCancelled = cancelled
        self.task = task
        lock.unlock()
        if alreadyCancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}

/// 重定向策略代理：`.none` 时不跟随（把 3xx 原样返回）。
private final class RedirectPolicyDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let policy: HTTPRedirectPolicy

    init(policy: HTTPRedirectPolicy) {
        self.policy = policy
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        switch policy {
        case .follow:
            completionHandler(request)
        case .none:
            completionHandler(nil)
        }
    }
}
