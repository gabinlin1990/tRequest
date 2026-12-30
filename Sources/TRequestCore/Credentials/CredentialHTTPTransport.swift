import Foundation

/// 凭证端点（OAuth2 token 端点 / 自定义 HTTP 本地提供者）的 HTTP 响应（只保留状态码 / 头 / 体，不带响应对象）。
public struct CredentialEndpointResponse: Equatable, Sendable {
    public var statusCode: Int
    public var body: Data
    /// 小写头名 → 值。
    public var headers: [String: String]

    public init(statusCode: Int, body: Data = Data(), headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.body = body
        self.headers = headers
    }
}

/// 凭证端点的 HTTP 传输闭包：默认走 `CredentialHTTP.urlSessionTransport()`，单测注入假响应（不联网）。
public typealias CredentialHTTPTransport = @Sendable (URLRequest) async throws -> CredentialEndpointResponse

/// 默认传输层的错误（文案不包含请求头 / 响应体，避免把客户端密钥或 token 漏进日志 / 界面）。
public enum CredentialTransportError: Error, LocalizedError, Equatable, Sendable {
    case invalidResponse
    case responseTooLarge(limit: Int)
    case transportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "凭证端点返回了无法识别的响应"
        case .responseTooLarge(let limit):
            return "凭证端点响应体超过上限（\(limit) 字节）"
        case .transportFailed(let detail):
            return "请求凭证端点失败：\(detail)"
        }
    }
}

/// 凭证端点请求的默认 URLSession 传输（ephemeral、无缓存、无 cookie 持久，符合 `docs/MEMORY.md` §3.2 N1）。
public enum CredentialHTTP {
    /// 默认响应体上限（1 MB）。
    public static let defaultResponseLimit = 1_048_576

    public static func urlSessionTransport(
        timeout: TimeInterval = 15,
        maxResponseBytes: Int = defaultResponseLimit
    ) -> CredentialHTTPTransport {
        return { request in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpShouldSetCookies = false
            configuration.httpCookieAcceptPolicy = .never
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            var mutableRequest = request
            if mutableRequest.timeoutInterval <= 0 || mutableRequest.timeoutInterval > timeout {
                mutableRequest.timeoutInterval = timeout
            }
            do {
                let (data, response) = try await session.data(for: mutableRequest)
                guard let http = response as? HTTPURLResponse else {
                    throw CredentialTransportError.invalidResponse
                }
                if data.count > maxResponseBytes {
                    throw CredentialTransportError.responseTooLarge(limit: maxResponseBytes)
                }
                var headers: [String: String] = [:]
                for (key, value) in http.allHeaderFields {
                    if let name = key as? String, let text = value as? String {
                        headers[name.lowercased()] = text
                    }
                }
                return CredentialEndpointResponse(statusCode: http.statusCode, body: data, headers: headers)
            } catch let error as CredentialTransportError {
                throw error
            } catch {
                if error is CancellationError { throw error }
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    throw CancellationError()
                }
                throw CredentialTransportError.transportFailed(error.localizedDescription)
            }
        }
    }
}
