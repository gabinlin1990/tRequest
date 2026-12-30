import Foundation

/// 响应结果：只持元信息 + 落盘响应体引用（`ResponseBody`），不常驻完整 `Data`。
///
/// 按需读取走 `body.readPrefix / readRange`，或 `HTTPResponse.readBody(range:)`；
/// 大响应另存为直接拷贝 `body.fileURL`。`body` 是引用类型，最后一个引用释放时删除临时文件。
public struct HTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    /// 全部 `Set-Cookie` 响应头的原始值（按出现顺序；`headers` 是字典只能留一条同名头，多条在这里）。
    /// 默认空数组（旧构造点不用改）。
    public let setCookieHeaders: [String]
    /// 响应体（落盘文件 + 字节数）。
    public let body: ResponseBody
    public let durationMs: Double
    public let byteCount: Int
    public let finalURL: URL?

    public init(
        statusCode: Int,
        headers: [String: String],
        body: ResponseBody,
        durationMs: Double,
        byteCount: Int? = nil,
        finalURL: URL?,
        setCookieHeaders: [String] = []
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.setCookieHeaders = setCookieHeaders
        self.body = body
        self.durationMs = durationMs
        self.byteCount = byteCount ?? body.byteCount
        self.finalURL = finalURL
    }

    /// 响应体落盘文件的 URL（等同 `body.fileURL`）。
    public var bodyFileURL: URL { body.fileURL }

    /// 读响应体前 `maxBytes` 字节。
    public func readBody(maxBytes: Int) throws -> Data {
        try body.readPrefix(maxBytes: maxBytes)
    }

    /// 按字节范围读响应体。
    public func readBody(range: Range<Int64>) throws -> Data {
        try body.read(range: range)
    }

    /// 响应体**前缀**文本（按 UTF-8 解码，最多读 `maxBytes` 字节，默认 64 KB）。
    ///
    /// 给自检 / 测试 / 诊断用的小工具；不会再整份 `readAll()` 把几十 MB 的响应拽进内存
    /// （`docs/MEMORY.md` §3.1 R1/R2：响应体流式落盘，只按需读片段）。界面展示请走
    /// `ResponseTextSlice`（按显示上限读前缀）；要整份内容一律用「另存为…」搬文件。
    public func bodyText(maxBytes: Int = 64 * 1024) -> String {
        guard let data = try? body.readPrefix(maxBytes: max(0, maxBytes)) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

extension HTTPResponse: Equatable {
    /// 响应体按对象身份比较（同一份落盘文件才算同）。
    public static func == (lhs: HTTPResponse, rhs: HTTPResponse) -> Bool {
        lhs.statusCode == rhs.statusCode
            && lhs.headers == rhs.headers
            && lhs.setCookieHeaders == rhs.setCookieHeaders
            && lhs.durationMs == rhs.durationMs
            && lhs.byteCount == rhs.byteCount
            && lhs.finalURL == rhs.finalURL
            && lhs.body === rhs.body
    }
}

/// 下载进度快照（`HTTPClient.send` 的进度回调 → `AppModel.downloadProgress`）。
public struct HTTPDownloadProgress: Equatable, Sendable {
    public let bytesReceived: Int64
    /// 预期总字节数（`Content-Length` / `expectedContentLength`；未知时为 nil）。
    public let expectedBytes: Int64?

    public init(bytesReceived: Int64, expectedBytes: Int64?) {
        self.bytesReceived = bytesReceived
        self.expectedBytes = expectedBytes
    }

    /// 0...1 的进度；总长度未知时为 nil（界面显示已下载字节数）。
    public var fraction: Double? {
        guard let expectedBytes, expectedBytes > 0 else { return nil }
        return min(1, max(0, Double(bytesReceived) / Double(expectedBytes)))
    }
}

/// 进度回调：已下载字节数 + 预期总字节数（未知为 nil）。
public typealias HTTPProgressHandler = @Sendable (_ bytesReceived: Int64, _ expectedBytes: Int64?) -> Void

/// 上传进度回调：已发送请求体字节数 + 预期总字节数（未知为 nil）。
/// 由 `URLSession` 的 `didSendBodyData` 驱动（`dataTask` 与 `uploadTask(fromFile:)` 都会回调），按 `progressInterval` 节流。
public typealias HTTPUploadProgressHandler = @Sendable (_ bytesSent: Int64, _ totalBytes: Int64?) -> Void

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
    /// URL 协议不在白名单里（只允许 `http` / `https`，见 `HTTPURLPolicy`）。
    case unsupportedScheme(String)
    case nonHTTPResponse
    case emptyResponse

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidURL(let raw):
            return "无效的 URL：\(raw)"
        case .unsupportedScheme(let scheme):
            let shown = scheme.isEmpty ? "（空）" : scheme
            return "不支持的 URL 协议「\(shown)」：只允许 \(HTTPURLPolicy.allowedSchemesText)"
        case .nonHTTPResponse:
            return "收到的不是 HTTP 响应"
        case .emptyResponse:
            return "没有收到任何响应"
        }
    }
}

/// `URLSession` 封装：注入变量、编码请求体、发送、把响应**流式落盘**成 `HTTPResponse`。
///
/// 配置可注入，便于单测用 `URLProtocol` stub 拦截（不绑真实 socket）。
///
/// 响应体不整块进内存：`URLSessionDataDelegate` 每收到一块数据就写进落盘文件
/// （`storageDirectory` 下的 `response-<uuid>.body`；没传时用系统临时目录的 `tRequest-response-cache/`）。
/// 取消 / 超时 / 网络错误 / 写盘失败都会删掉写了一半的临时文件。
///
/// 取消：调用方取消承载 `send` 的 Task 即可（内部会在取消时 `task.cancel()`）。
public struct HTTPClient: @unchecked Sendable {
    public let configuration: URLSessionConfiguration
    public let redirectPolicy: HTTPRedirectPolicy
    /// 响应体落盘目录（nil = 系统临时目录下的默认缓存目录）。
    public let storageDirectory: URL?
    /// 进度回调的最小间隔（秒）；0 = 每次收到数据都回调。
    public let progressInterval: TimeInterval
    /// 网络设置（代理 / 客户端证书 / TLS 选项）。默认 = 与没有这项功能之前完全一致
    /// （跟随系统代理、不跳过 TLS 校验、无客户端证书）。
    public let networkSettings: NetworkSettings

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        redirectPolicy: HTTPRedirectPolicy = .follow,
        storageDirectory: URL? = nil,
        progressInterval: TimeInterval = 0.1,
        networkSettings: NetworkSettings = NetworkSettings()
    ) {
        // 规则 N1：不使用 URL 缓存（ephemeral 默认仍带 500 KB 内存缓存）。
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.configuration = configuration
        self.redirectPolicy = redirectPolicy
        self.storageDirectory = storageDirectory
        self.progressInterval = progressInterval
        self.networkSettings = networkSettings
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
    ///   - uploadProgress: 上传进度回调（已发送请求体字节数 / 预期总字节数；按 `progressInterval` 节流）。
    ///   - progress: 下载进度回调（已收到字节数 / 预期总字节数；按 `progressInterval` 节流）。
    ///   - cookieJar: Cookie Jar（nil = 不自动带 / 不自动存 cookie，行为与之前一致）。传了时：请求**没有手写**
    ///     `Cookie` 头 → 从 jar 取匹配的 cookie 加上；响应里的 `Set-Cookie` 存进 jar（手写 `Cookie` 不覆盖，仍然存新 cookie）。
    public func send(
        _ request: APIRequest,
        variables: [String: String] = [:],
        timeout: TimeInterval = 60,
        redirectPolicy: HTTPRedirectPolicy? = nil,
        credentials: CredentialProviding? = nil,
        uploadProgress: HTTPUploadProgressHandler? = nil,
        progress: HTTPProgressHandler? = nil,
        cookieJar: CookieJar? = nil
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let preparation = try RequestPreparer.prepare(
            request,
            variables: variables,
            credentials: credentials,
            bodyStorageDirectory: storageDirectory
        )
        // 请求级覆盖：`timeoutOverride`（>0 有效）优先于传入的全局超时；
        // `redirectPolicyOverride` 在没显式传 `redirectPolicy` 时生效。
        let effectiveTimeout = request.effectiveTimeout(default: timeout)
        let effectiveRedirectPolicy = redirectPolicy ?? request.effectiveRedirectPolicy
        return try await send(
            preparation,
            timeout: effectiveTimeout,
            redirectPolicy: effectiveRedirectPolicy,
            uploadProgress: uploadProgress,
            progress: progress,
            cookieJar: cookieJar
        )
    }

    /// 直接发送已经准备好的请求（变量已解析，见 `RequestPreparer.prepare`）。
    ///
    /// 请求体落盘（`preparation.bodyFile != nil`）时用 `uploadTask(with:fromFile:)` 从文件上传，不经过内存；
    /// 上传结束（成功 / 失败 / 取消）后删掉请求体临时文件。`bodyFile` 是单次消费的：别拿同一份 preparation 发第二次。
    ///
    /// - Parameter cookieJar: 见 `send(_ request:...)` 的 `cookieJar`。传了时关闭 `URLSession` 自己的 cookie 处理
    ///   （`httpShouldSetCookies = false`、`httpCookieStorage = nil`），cookie 全由手动 jar 管：
    ///   - 发送前：请求没手写 `Cookie` 头 → 按 `jar.cookieHeader(for: url)` 加上；
    ///   - 重定向：`willPerformHTTPRedirection` 里的中间响应（3xx）`Set-Cookie` 也存进 jar（按该响应的 URL）；
    ///     跟随重定向时若没手写 `Cookie` 头，按新 URL 从 jar 重新算 `Cookie` 头（同源 / 跨源都按 jar 规则来，
    ///     跨源不会把旧头的 cookie 带过去）；
    ///   - 最终响应：`Set-Cookie` 存进 jar（`httpResponse.url ?? urlRequest.url`），并从 `HTTPResponse.setCookieHeaders` 返回。
    public func send(
        _ preparation: RequestPreparation,
        timeout: TimeInterval = 60,
        redirectPolicy: HTTPRedirectPolicy? = nil,
        uploadProgress: HTTPUploadProgressHandler? = nil,
        progress: HTTPProgressHandler? = nil,
        cookieJar: CookieJar? = nil
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()
        // L2：发送前再校验一次协议（`RequestPreparer.prepare` 已经拦过；手工拼的 RequestPreparation 也挡住）。
        guard HTTPURLPolicy.isAllowed(preparation.url) else {
            throw HTTPClientError.unsupportedScheme(preparation.url.scheme ?? "")
        }
        // 上传完 / 失败 / 取消都删掉请求体临时文件（幂等；最后一个引用释放时 RequestBodyFile.deinit 也会删）。
        let requestBodyFile = preparation.bodyFile
        defer { requestBodyFile?.deleteFile() }

        var urlRequest = preparation.makeURLRequest(timeout: timeout)
        let policy = redirectPolicy ?? self.redirectPolicy
        // 明文 HTTP 经手动 HTTP 代理：URLSession 不把 407 当认证挑战，预置 Proxy-Authorization（已手写的不覆盖）。
        if urlRequest.value(forHTTPHeaderField: "Proxy-Authorization") == nil,
           let requestURL = urlRequest.url,
           let proxyAuth = networkSettings.preemptiveProxyAuthorizationHeader(for: requestURL) {
            urlRequest.setValue(proxyAuth, forHTTPHeaderField: "Proxy-Authorization")
        }

        // Cookie Jar：请求自己手写了 Cookie 头就不覆盖（手写优先）；否则按 jar 匹配结果补上。
        let existingCookieHeader = urlRequest.value(forHTTPHeaderField: "Cookie") ?? ""
        let hasManualCookieHeader = !existingCookieHeader.isEmpty
        if let cookieJar, !hasManualCookieHeader,
           let requestURL = urlRequest.url,
           let header = cookieJar.cookieHeader(for: requestURL) {
            urlRequest.setValue(header, forHTTPHeaderField: "Cookie")
        }

        let directory = storageDirectory ?? ResponseBody.defaultDirectory()
        ResponseBody.prepareCacheDirectory(directory)
        let destination = ResponseBody.makeTemporaryFileURL(in: directory)

        let gate = ProgressGate(interval: progressInterval, handler: progress)
        let uploadGate = ProgressGate(interval: progressInterval, handler: uploadProgress)
        let delegate = StreamingResponseDelegate(
            policy: policy,
            destinationURL: destination,
            initialOrigin: HTTPRedirectSecurity.Origin(url: urlRequest.url),
            initialCredentialHeaders: HTTPRedirectSecurity.credentialHeaders(of: urlRequest),
            progressGate: gate,
            uploadProgressGate: uploadGate,
            networkSettings: networkSettings,
            cookieJar: cookieJar,
            usesManualCookieHeader: hasManualCookieHeader,
            initialRequestURL: urlRequest.url
        )
        // 代理配置：system 时原样用 configuration（行为不变）；其它模式复制一份再写 connectionProxyDictionary。
        // 每次发送都新建 ephemeral session、用完即 invalidate（不跨请求复用 session）。
        var sessionConfiguration = networkSettings.makeSessionConfiguration(from: configuration)
        if cookieJar != nil {
            // cookie 全由手动 jar 管：关掉 URLSession 自己的 cookie 存取（不然会话内的自动 cookie 会混进来）。
            sessionConfiguration = Self.disablingAutomaticCookies(in: sessionConfiguration)
        }
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let startedAt = DispatchTime.now().uptimeNanoseconds
        let outcome = try await performStreaming(
            session: session,
            request: urlRequest,
            requestBodyFile: requestBodyFile,
            delegate: delegate
        )
        let finishedAt = DispatchTime.now().uptimeNanoseconds
        let durationMs = Double(finishedAt - startedAt) / 1_000_000.0

        let httpResponse = outcome.response
        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let key = key as? String {
                headers[key] = "\(value)"
            } else {
                headers["\(key)"] = "\(value)"
            }
        }
        let setCookieHeaders = SetCookieHeaders.collect(from: httpResponse.allHeaderFields)
        let finalURL = httpResponse.url ?? urlRequest.url
        if let cookieJar, let storeURL = finalURL ?? urlRequest.url {
            cookieJar.store(setCookieHeaders: setCookieHeaders, for: storeURL)
        }

        let body = ResponseBody(fileURL: outcome.fileURL, byteCount: outcome.byteCount, ownsFile: true)
        return HTTPResponse(
            statusCode: httpResponse.statusCode,
            headers: headers,
            body: body,
            durationMs: durationMs,
            byteCount: outcome.byteCount,
            finalURL: finalURL,
            setCookieHeaders: setCookieHeaders
        )
    }

    /// 复制一份配置并关掉 `URLSession` 自己的 cookie 处理（不动调用方传进来的 `configuration`）。
    static func disablingAutomaticCookies(in configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        let copy = (configuration.copy() as? URLSessionConfiguration) ?? configuration
        copy.httpShouldSetCookies = false
        copy.httpCookieAcceptPolicy = .never
        copy.httpCookieStorage = nil
        return copy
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

    // MARK: - 发送（流式落盘 + 可取消 + 文件上传）

    private func performStreaming(
        session: URLSession,
        request: URLRequest,
        requestBodyFile: RequestBodyFile?,
        delegate: StreamingResponseDelegate
    ) async throws -> StreamedResponse {
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<StreamedResponse, Error>) in
                delegate.attach(continuation: continuation)
                let task: URLSessionTask
                if let requestBodyFile {
                    // 大请求体 / 来自文件：URLSession 直接从磁盘读文件上传，不把请求体塞进内存。
                    task = session.uploadTask(with: request, fromFile: requestBodyFile.fileURL)
                } else {
                    task = session.dataTask(with: request)
                }
                box.set(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// 流式下载完成后的结果（文件已经写完并关闭）。
private struct StreamedResponse: Sendable {
    let response: HTTPURLResponse
    let fileURL: URL
    let byteCount: Int
}

/// 线程安全地持有 dataTask，保证「取消」与「启动」的先后顺序不影响结果。
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func set(_ task: URLSessionTask) {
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

/// 进度节流：首次立即回调，之后间隔至少 `interval` 秒（0 = 不节流）。
private final class ProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: TimeInterval
    private let handler: HTTPProgressHandler?
    private var lastEmitUptime: UInt64?

    init(interval: TimeInterval, handler: HTTPProgressHandler?) {
        self.interval = interval
        self.handler = handler
    }

    func emit(received: Int64, expected: Int64?) {
        guard let handler else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if let last = lastEmitUptime, interval > 0 {
            let elapsed = Double(now - last) / 1_000_000_000
            if elapsed < interval {
                lock.unlock()
                return
            }
        }
        lastEmitUptime = now
        lock.unlock()
        handler(received, expected)
    }
}

/// 重定向安全判定（L2，纯逻辑、可单测）：
/// - 目标协议不是 `http` / `https` → 不跟随（返回 nil，由调用方把 3xx 响应原样交回）；
/// - 目标 origin 与初始请求不同 → 剥离 `Authorization` / `Proxy-Authorization` / `Cookie`；
/// - 同源（scheme + host + 端口都相同）→ 原样跟随。
enum HTTPRedirectSecurity {
    /// 请求的 origin（scheme + host + port；缺端口按协议默认端口归一，大小写不敏感）。
    struct Origin: Equatable, Sendable {
        let scheme: String
        let host: String
        let port: Int?

        init?(url: URL?) {
            guard let url,
                  let scheme = url.scheme?.lowercased(),
                  let host = url.host?.lowercased() else { return nil }
            self.scheme = scheme
            self.host = host
            if let port = url.port {
                self.port = port
            } else {
                switch scheme {
                case "http": self.port = 80
                case "https": self.port = 443
                default: self.port = nil
                }
            }
        }
    }

    /// 需要从重定向请求里剥离的凭据头。
    static let credentialHeaderNames = ["Authorization", "Proxy-Authorization", "Cookie"]

    /// 给重定向后的请求做安全处理：
    /// - 目标协议不是 http / https → 返回 nil（不跟随，把 3xx 响应原样交回调用方）；
    /// - 目标 origin 与初始请求不同（跨 host / 跨端口 / 降级 https→http）→ 剥离 Authorization / Proxy-Authorization / Cookie；
    /// - 同源 → 保留凭据：`URLSession` 构造重定向请求时会把 Authorization 等凭据头拿掉，
    ///   这里用初始请求的凭据头在「缺失时」补回去（同源重定向按 RFC 应继续带凭据）。
    ///
    /// - Parameter originalCredentialHeaders: 初始请求上的凭据头（名字 → 值）；只用于同源补回。
    static func sanitizedRedirect(
        _ request: URLRequest,
        from initialOrigin: Origin?,
        originalCredentialHeaders: [String: String] = [:]
    ) -> URLRequest? {
        guard HTTPURLPolicy.isAllowed(request.url) else { return nil }
        guard let initialOrigin, let target = Origin(url: request.url), target == initialOrigin else {
            // 换 host / 换端口 / 改协议（含 https → http 降级）一律剥凭据；没有初始 origin 时也保守剥离。
            return strippingCredentials(request)
        }
        guard !originalCredentialHeaders.isEmpty else { return request }
        var copy = request
        for (name, value) in originalCredentialHeaders where copy.value(forHTTPHeaderField: name) == nil {
            copy.setValue(value, forHTTPHeaderField: name)
        }
        return copy
    }

    /// 从请求上取出凭据头（`credentialHeaderNames` 里的、有值的那些）。
    static func credentialHeaders(of request: URLRequest) -> [String: String] {
        var result: [String: String] = [:]
        for name in credentialHeaderNames {
            if let value = request.value(forHTTPHeaderField: name), !value.isEmpty {
                result[name] = value
            }
        }
        return result
    }

    /// 返回去掉 `Authorization` / `Proxy-Authorization` / `Cookie` 的请求副本。
    static func strippingCredentials(_ request: URLRequest) -> URLRequest {
        var copy = request
        for name in credentialHeaderNames {
            copy.setValue(nil, forHTTPHeaderField: name)
        }
        return copy
    }
}

/// `URLSessionDataDelegate`：收到 response 时建落盘文件，收到数据块就写盘，完成 / 失败 / 取消时恢复 continuation。
/// 同时处理重定向策略（`.none` 时不跟随，把 3xx 原样返回）。
private final class StreamingResponseDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let policy: HTTPRedirectPolicy
    private let destinationURL: URL
    /// 初始请求的 origin（scheme + host + port）；重定向到别的 origin 时据此剥离凭据头。
    private let initialOrigin: HTTPRedirectSecurity.Origin?
    /// 初始请求上的凭据头（Authorization / Proxy-Authorization / Cookie），同源重定向时补回（URLSession 会清掉它们）。
    private let initialCredentialHeaders: [String: String]
    private let progressGate: ProgressGate
    private let uploadProgressGate: ProgressGate
    /// 网络设置（代理认证 / 客户端证书 / TLS 校验选项）。
    private let networkSettings: NetworkSettings
    /// Cookie Jar（nil = 不存 / 不补 cookie）；重定向时把中间响应的 `Set-Cookie` 存进去、按新 URL 补 `Cookie` 头。
    private let cookieJar: CookieJar?
    /// 初始请求是不是手写了 `Cookie` 头（是 → 重定向时不按 jar 重算 `Cookie` 头）。
    private let usesManualCookieHeader: Bool
    /// 初始请求 URL（中间响应没有 `url` 时的兜底）。
    private let initialRequestURL: URL?

    private let lock = NSLock()
    private var continuation: CheckedContinuation<StreamedResponse, Error>?
    private var httpResponse: HTTPURLResponse?
    private var fileHandle: FileHandle?
    private var bytesWritten: Int = 0
    private var expectedBytes: Int64?
    private var writeError: Error?
    private var finished = false

    init(
        policy: HTTPRedirectPolicy,
        destinationURL: URL,
        initialOrigin: HTTPRedirectSecurity.Origin?,
        initialCredentialHeaders: [String: String],
        progressGate: ProgressGate,
        uploadProgressGate: ProgressGate,
        networkSettings: NetworkSettings,
        cookieJar: CookieJar? = nil,
        usesManualCookieHeader: Bool = false,
        initialRequestURL: URL? = nil
    ) {
        self.policy = policy
        self.destinationURL = destinationURL
        self.initialOrigin = initialOrigin
        self.initialCredentialHeaders = initialCredentialHeaders
        self.progressGate = progressGate
        self.uploadProgressGate = uploadProgressGate
        self.networkSettings = networkSettings
        self.cookieJar = cookieJar
        self.usesManualCookieHeader = usesManualCookieHeader
        self.initialRequestURL = initialRequestURL
    }

    // MARK: - 认证挑战（TLS 服务端证书 / 客户端证书 / 代理认证）

    /// 会话级挑战（没有绑定到某个 task 的挑战走这里）。
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        NetworkChallengeHandler.handle(challenge, settings: networkSettings, completionHandler: completionHandler)
    }

    /// 任务级挑战（serverTrust / clientCertificate / 代理 407 都在这里）。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        NetworkChallengeHandler.handle(challenge, settings: networkSettings, completionHandler: completionHandler)
    }

    /// 上传进度（`didSendBodyData`）：`dataTask` 带 `httpBody` 与 `uploadTask(fromFile:)` 都会回调。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        uploadProgressGate.emit(
            received: totalBytesSent,
            expected: totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : nil
        )
    }

    func attach(continuation: CheckedContinuation<StreamedResponse, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: HTTPClientError.nonHTTPResponse)
            return
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: destinationURL) else {
            completionHandler(.cancel)
            finish(with: CocoaError(.fileWriteUnknown))
            return
        }
        // L3：响应体可能含敏感数据，落盘即收紧到 0600（只给当前用户读）。
        SecureFilePermissions.hardenFile(destinationURL)
        lock.lock()
        httpResponse = http
        fileHandle = handle
        let expected = http.expectedContentLength
        expectedBytes = expected > 0 ? expected : nil
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished, let handle = fileHandle else {
            lock.unlock()
            return
        }
        do {
            try handle.write(contentsOf: data)
            bytesWritten += data.count
        } catch {
            writeError = error
            lock.unlock()
            dataTask.cancel()
            return
        }
        let total = Int64(bytesWritten)
        let expected = expectedBytes
        lock.unlock()
        progressGate.emit(received: total, expected: expected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: error)
        } else {
            finishSuccessfully()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Cookie Jar：先把中间响应（3xx）的 Set-Cookie 存进 jar（按这个响应的 URL）；
        // 不管跟不跟随都存——浏览器收到 302 的 Set-Cookie 同样会存。
        if let cookieJar, let cookieURL = response.url ?? initialRequestURL {
            cookieJar.store(
                setCookieHeaders: SetCookieHeaders.collect(from: response.allHeaderFields),
                for: cookieURL
            )
        }
        switch policy {
        case .follow:
            // L2：重定向只允许跟到 http / https；跨 origin（host / 端口变了，或 https 降级成 http）时
            // 剥离 Authorization / Proxy-Authorization / Cookie，避免把凭据带到第三方。
            guard let safeRequest = HTTPRedirectSecurity.sanitizedRedirect(
                request,
                from: initialOrigin,
                originalCredentialHeaders: initialCredentialHeaders
            ) else {
                completionHandler(nil)
                return
            }
            var redirected = safeRequest
            // 没手写 Cookie 头：按新 URL 从 jar 重算 Cookie 头（同源拿到刚存的新 cookie；跨源只带目标能用的）。
            // 手写 Cookie 头的：保持 sanitizedRedirect 的结果（同源保留、跨源剥离），不动。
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

    // MARK: - 结束

    private func finishSuccessfully() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let handle = fileHandle
        fileHandle = nil
        let response = httpResponse
        let written = bytesWritten
        let error = writeError
        lock.unlock()

        try? handle?.close()

        if let error {
            failAndCleanup(error: error, continuation: continuation)
            return
        }
        guard let response else {
            failAndCleanup(error: HTTPClientError.emptyResponse, continuation: continuation)
            return
        }
        continuation?.resume(returning: StreamedResponse(response: response, fileURL: destinationURL, byteCount: written))
    }

    private func finish(with error: Error) {
        let mapped: Error
        if let urlError = error as? URLError, urlError.code == .cancelled {
            mapped = CancellationError()
        } else {
            mapped = error
        }
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let handle = fileHandle
        fileHandle = nil
        let writeError = self.writeError
        lock.unlock()

        try? handle?.close()
        failAndCleanup(error: writeError ?? mapped, continuation: continuation)
    }

    /// 失败 / 取消 / 超时：删掉写了一半的临时文件。
    private func failAndCleanup(error: Error, continuation: CheckedContinuation<StreamedResponse, Error>?) {
        try? FileManager.default.removeItem(at: destinationURL)
        continuation?.resume(throwing: error)
    }
}
