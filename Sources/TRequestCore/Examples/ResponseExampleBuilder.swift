import Foundation

/// 响应示例的体积 / 条数上限（`ResponseExampleBuilder` / `ResponseExampleManager` 共用，阈值写死在这一处）。
///
/// - `maxBodyBytes`（16 KB）：示例正文最多保存的 UTF-8 字节数（不劈多字节字符）；超了截断并标 `bodyTruncated`。
/// - `maxExamplesPerRequest`（20 条）：单条请求最多保留的示例条数；新增超出时**淘汰最旧的**（按 `savedAt`）。
/// - `maxTotalBytesPerRequest`（100 KB）：单条请求全部示例按项目 JSON（`JSONCoding.encode`）算的总字节上限；
///   新增超出时同样**淘汰最旧的**，但永远保留刚新增的那条。
public struct ResponseExampleLimits: Equatable, Sendable {
    public var maxBodyBytes: Int
    public var maxExamplesPerRequest: Int
    public var maxTotalBytesPerRequest: Int

    public init(
        maxBodyBytes: Int = 16 * 1024,
        maxExamplesPerRequest: Int = 20,
        maxTotalBytesPerRequest: Int = 100 * 1024
    ) {
        self.maxBodyBytes = max(0, maxBodyBytes)
        self.maxExamplesPerRequest = max(1, maxExamplesPerRequest)
        self.maxTotalBytesPerRequest = max(1, maxTotalBytesPerRequest)
    }

    public static let `default` = ResponseExampleLimits()
}

/// 从一次真实 `HTTPResponse` 构造 `ResponseExample`（纯逻辑，不联网、不写盘）。
///
/// 规则：
/// - **响应体**：按 `ResponseBodyDisplay.classify` 分类（`display` 传入时直接用 App 已算好的）。
///   - 文本类（text / json / html / xml）：只读前 `limits.maxBodyBytes` 字节（`ResponseBody.readPrefix`，不整份进内存），
///     去掉末尾不完整的 UTF-8 序列后解码；`bodyByteCount` 记完整响应体大小，存的前缀比原始小 → `bodyTruncated = true`。
///   - 图片 / 二进制：**不存字节**，`bodyText` 为空、`bodyKind` 保留 `.image` / `.binary`、`bodyByteCount` 记原始大小。
///   - 前缀解不出 UTF-8（非法字节）也按二进制占位处理（`bodyKind = .binary`）。
/// - **响应头**：头名命中 `HistoryRedaction.isSensitiveName`（`Set-Cookie` / `Authorization` / `X-Api-Key` / `X-Auth-Token`…）
///   整条丢弃，只记 `omittedSensitiveHeaderCount`；其余按名字（不区分大小写）排序保存原值。
/// - **请求快照**：`requestURL` 用 `HistoryRedaction.maskURL` 脱敏（敏感 query 参数值、userinfo 密码 → `••••`）。
/// - **状态短语**：常见状态码给英文原因短语（`200 OK`）；不认识的码 `statusText = nil`。
public enum ResponseExampleBuilder {

    public static func make(
        from response: HTTPResponse,
        name: String,
        requestMethod: String? = nil,
        requestURL: String? = nil,
        savedAt: Date = Date(),
        id: UUID = UUID(),
        display: ResponseBodyDisplay? = nil,
        limits: ResponseExampleLimits = .default
    ) -> ResponseExample {
        let resolvedDisplay = display ?? ResponseBodyDisplay.classify(contentType: response.contentType, body: response.body)
        let headerResult = filterHeaders(response.headers)

        var bodyKind = resolvedDisplay.kind
        var bodyText = ""
        var bodyTruncated = false
        let totalBytes = max(response.body.byteCount, 0)

        switch bodyKind {
        case .image, .binary:
            // 只存元信息 + 占位，不存二进制内容。
            break
        case .text, .json, .html, .xml:
            if totalBytes > 0, limits.maxBodyBytes > 0 {
                let prefix = (try? response.body.readPrefix(maxBytes: limits.maxBodyBytes)) ?? Data()
                if let decoded = ResponseBodyDisplay.decodeUTF8Prefix(prefix) {
                    bodyText = decoded
                    bodyTruncated = decoded.utf8.count < totalBytes
                } else {
                    // 前缀不是合法 UTF-8：按二进制占位处理（不存乱码，也不把非法字节存进项目 JSON）。
                    bodyKind = .binary
                    bodyText = ""
                    bodyTruncated = false
                }
            } else if limits.maxBodyBytes <= 0, totalBytes > 0 {
                bodyTruncated = true
            }
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return ResponseExample(
            id: id,
            name: trimmedName.isEmpty ? "示例" : trimmedName,
            savedAt: savedAt,
            statusCode: response.statusCode,
            statusText: statusText(for: response.statusCode),
            headers: headerResult.headers,
            omittedSensitiveHeaderCount: headerResult.omittedCount,
            contentType: response.contentType,
            bodyKind: bodyKind,
            bodyText: bodyText,
            bodyTruncated: bodyTruncated,
            bodyByteCount: totalBytes,
            durationMs: response.durationMs,
            requestMethod: requestMethod,
            requestURL: requestURL.map { HistoryRedaction.maskURL($0) }
        )
    }

    /// 过滤响应头：敏感名整条丢弃 + 其余按名字不区分大小写排序。
    public static func filterHeaders(_ headers: [String: String]) -> (headers: [ResponseExampleHeader], omittedCount: Int) {
        var kept: [ResponseExampleHeader] = []
        var omitted = 0
        for (name, value) in headers {
            if HistoryRedaction.isSensitiveName(name) {
                omitted += 1
            } else {
                kept.append(ResponseExampleHeader(name: name, value: value))
            }
        }
        kept.sort { lhs, rhs in
            let l = lhs.name.lowercased(), r = rhs.name.lowercased()
            if l != r { return l < r }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.value < rhs.value
        }
        return (kept, omitted)
    }

    /// 常见状态码的英文原因短语（与 HTTP 规范一致）；不认识的返回 nil。
    public static func statusText(for code: Int) -> String? {
        switch code {
        case 100: return "Continue"
        case 101: return "Switching Protocols"
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 203: return "Non-Authoritative Information"
        case 204: return "No Content"
        case 205: return "Reset Content"
        case 206: return "Partial Content"
        case 300: return "Multiple Choices"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 402: return "Payment Required"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 406: return "Not Acceptable"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 410: return "Gone"
        case 412: return "Precondition Failed"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 418: return "I'm a teapot"
        case 422: return "Unprocessable Entity"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return nil
        }
    }
}
