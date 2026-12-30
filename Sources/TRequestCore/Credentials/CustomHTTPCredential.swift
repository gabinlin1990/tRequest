import Foundation

/// 自定义 HTTP 凭证提供者的请求方法（只支持 GET / POST）。
public enum CustomHTTPMethod: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case get = "GET"
    case post = "POST"

    public var displayName: String { rawValue }
}

/// 配置里的一个键值对（请求头 / 模板变量）。
public struct CustomHTTPKeyValue: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String = "", value: String = "") {
        self.name = name
        self.value = value
    }
}

/// 把响应 JSON 的某个字段（JSONPath）映射成注入请求的额外请求头。
public struct CustomHTTPHeaderMapping: Codable, Equatable, Hashable, Sendable {
    public var headerName: String
    public var jsonPath: String

    public init(headerName: String, jsonPath: String) {
        self.headerName = headerName
        self.jsonPath = jsonPath
    }
}

/// 自定义 HTTP 凭证提供者配置（存在 vault 密文里；可能含密码 / 私钥 / token）。
///
/// 用于对接用户自研的本地 RPA / SSO 服务：请求本机端点（**只允许 127.0.0.1 / localhost / [::1]**），
/// 用 JSONPath 从响应里提取 token 和过期时间。
///
/// 过期时间规则（明确约定）：
/// - `expiresAtJSONPath` 非空：取该字段，数值按 Unix 时间戳（`> 1e11` 视为毫秒，否则秒），
///   字符串按 ISO8601（`yyyy-MM-dd'T'HH:mm:ss[.SSS]Z` 或带时区偏移）或数字字符串解析；
/// - 否则 `expiresInJSONPath` 非空：取秒数（数值或数字字符串），`expiresAt = 抓取时刻 + 秒数`；
/// - 都为空：不过期（一直用缓存，直到手动重新获取 / 清空）。
public struct CustomHTTPCredentialConfig: Codable, Equatable, Hashable, Sendable {
    public var endpoint: String
    public var method: CustomHTTPMethod
    public var headers: [CustomHTTPKeyValue]
    public var body: String?
    /// 模板变量：请求头值 / 请求体里的 `{{name}}` 会替换成这里的值（值存在 vault 密文里）。
    public var variables: [CustomHTTPKeyValue]
    public var tokenJSONPath: String
    public var expiresAtJSONPath: String?
    public var expiresInJSONPath: String?
    /// token 前缀（默认 `Bearer`；空串 = 直接放裸 token）。
    public var tokenType: String
    /// token 注入到哪个请求头（空 / nil = `Authorization`）。
    public var headerName: String?
    /// 可选：把响应 JSON 的其它字段映射成额外请求头（比如租户 ID / 会话 ID）。
    public var extraHeaderMappings: [CustomHTTPHeaderMapping]

    public init(
        endpoint: String = "",
        method: CustomHTTPMethod = .get,
        headers: [CustomHTTPKeyValue] = [],
        body: String? = nil,
        variables: [CustomHTTPKeyValue] = [],
        tokenJSONPath: String = "$.token",
        expiresAtJSONPath: String? = nil,
        expiresInJSONPath: String? = nil,
        tokenType: String = "Bearer",
        headerName: String? = nil,
        extraHeaderMappings: [CustomHTTPHeaderMapping] = []
    ) {
        self.endpoint = endpoint
        self.method = method
        self.headers = headers
        self.body = body
        self.variables = variables
        self.tokenJSONPath = tokenJSONPath
        self.expiresAtJSONPath = expiresAtJSONPath
        self.expiresInJSONPath = expiresInJSONPath
        self.tokenType = tokenType
        self.headerName = headerName
        self.extraHeaderMappings = extraHeaderMappings
    }

    enum CodingKeys: String, CodingKey {
        case endpoint, method, headers, body, variables, tokenJSONPath
        case expiresAtJSONPath, expiresInJSONPath, tokenType, headerName, extraHeaderMappings
    }

    /// 容忍解码：缺字段给默认值。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.endpoint = (try? container.decodeIfPresent(String.self, forKey: .endpoint)) ?? ""
        self.method = (try? container.decodeIfPresent(CustomHTTPMethod.self, forKey: .method)) ?? .get
        self.headers = (try? container.decodeIfPresent([CustomHTTPKeyValue].self, forKey: .headers)) ?? []
        self.body = try? container.decodeIfPresent(String.self, forKey: .body)
        self.variables = (try? container.decodeIfPresent([CustomHTTPKeyValue].self, forKey: .variables)) ?? []
        self.tokenJSONPath = (try? container.decodeIfPresent(String.self, forKey: .tokenJSONPath)) ?? "$.token"
        self.expiresAtJSONPath = try? container.decodeIfPresent(String.self, forKey: .expiresAtJSONPath)
        self.expiresInJSONPath = try? container.decodeIfPresent(String.self, forKey: .expiresInJSONPath)
        self.tokenType = (try? container.decodeIfPresent(String.self, forKey: .tokenType)) ?? "Bearer"
        self.headerName = try? container.decodeIfPresent(String.self, forKey: .headerName)
        self.extraHeaderMappings = (try? container.decodeIfPresent([CustomHTTPHeaderMapping].self, forKey: .extraHeaderMappings)) ?? []
    }

    /// 归一化后的 token 前缀（去掉首尾空白；空串保留 = 裸 token）。
    public var resolvedTokenType: String {
        tokenType.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// token 注入的请求头名（空白 → `Authorization`）。
    public var resolvedHeaderName: String {
        let trimmed = headerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Authorization" : trimmed
    }

    /// 注入头里的值：`Bearer <token>`（tokenType 为空则裸 token）。
    public func authorizationHeaderValue(token: String) -> String {
        let type = resolvedTokenType
        return type.isEmpty ? token : "\(type) \(token)"
    }

    /// 配置校验：通过返回 nil；不通过返回中文原因。端点强制 loopback（SSRF 限制）。
    public var validationError: String? {
        if let issue = LoopbackEndpointPolicy.validationError(for: endpoint) { return issue }
        let tokenPath = tokenJSONPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if tokenPath.isEmpty { return "Token JSONPath 不能为空" }
        if let error = JSONPath.validationError(for: tokenPath) {
            return "Token JSONPath 无效：\(error.message)"
        }
        if let raw = expiresAtJSONPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let error = JSONPath.validationError(for: raw) {
                return "过期时间 JSONPath 无效：\(error.message)"
            }
        }
        if let raw = expiresInJSONPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let error = JSONPath.validationError(for: raw) {
                return "有效秒数 JSONPath 无效：\(error.message)"
            }
        }
        for (index, header) in headers.enumerated() {
            let name = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty {
                if !header.value.isEmpty { return "请求头第 \(index + 1) 行缺少名称" }
                continue
            }
            if let issue = HTTPHeaderValidation.issue(name: name, value: Self.expandTemplate(header.value, variables: variables)) {
                return "请求头「\(HTTPHeaderValidation.safeDisplay(name))」不合法：\(issue)"
            }
        }
        for mapping in extraHeaderMappings {
            let name = mapping.headerName.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { return "额外请求头映射缺少请求头名" }
            if let issue = HTTPHeaderValidation.issue(name: name, value: "x") {
                return "额外请求头映射的请求头名「\(HTTPHeaderValidation.safeDisplay(name))」不合法：\(issue)"
            }
            let path = mapping.jsonPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.isEmpty { return "额外请求头映射「\(name)」缺少 JSONPath" }
            if let error = JSONPath.validationError(for: path) {
                return "额外请求头映射「\(name)」的 JSONPath 无效：\(error.message)"
            }
        }
        if let issue = HTTPHeaderValidation.issue(name: resolvedHeaderName, value: "x") {
            return "Token 请求头名「\(HTTPHeaderValidation.safeDisplay(resolvedHeaderName))」不合法：\(issue)"
        }
        return nil
    }

    /// 把 `{{name}}` 替换成 `variables` 里的值（未知占位符原样保留）。
    static func expandTemplate(_ text: String, variables: [CustomHTTPKeyValue]) -> String {
        guard text.contains("{{") else { return text }
        var table: [String: String] = [:]
        for variable in variables {
            let key = variable.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            table[key] = variable.value
        }
        var result = ""
        var rest = text[...]
        while let open = rest.range(of: "{{") {
            result += rest[..<open.lowerBound]
            let afterOpen = rest[open.upperBound...]
            guard let close = afterOpen.range(of: "}}") else {
                result += rest[open.lowerBound...]
                return result
            }
            let rawKey = String(afterOpen[..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = table[rawKey] {
                result += value
            } else {
                result += "{{\(rawKey)}}"
            }
            rest = afterOpen[close.upperBound...]
        }
        result += rest
        return result
    }
}

/// 自定义 HTTP 凭证的缓存结果（存在 vault 密文里）。
public struct CustomHTTPCachedToken: Codable, Equatable, Hashable, Sendable {
    public var accessToken: String
    public var expiresAt: Date?
    public var fetchedAt: Date
    /// 从响应 JSON 映射出来的额外请求头（名字 → 值）。
    public var extraHeaders: [String: String]

    public init(
        accessToken: String,
        expiresAt: Date? = nil,
        fetchedAt: Date = Date(),
        extraHeaders: [String: String] = [:]
    ) {
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.fetchedAt = fetchedAt
        self.extraHeaders = extraHeaders
    }

    enum CodingKeys: String, CodingKey {
        case accessToken, expiresAt, fetchedAt, extraHeaders
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.accessToken = (try? container.decodeIfPresent(String.self, forKey: .accessToken)) ?? ""
        self.expiresAt = try? container.decodeIfPresent(Date.self, forKey: .expiresAt)
        self.fetchedAt = (try? container.decodeIfPresent(Date.self, forKey: .fetchedAt)) ?? Date(timeIntervalSince1970: 0)
        self.extraHeaders = (try? container.decodeIfPresent([String: String].self, forKey: .extraHeaders)) ?? [:]
    }

    public func isExpired(now: Date, leeway: TimeInterval = CredentialTokenFreshness.defaultLeeway) -> Bool {
        CredentialTokenFreshness.isExpired(expiresAt: expiresAt, now: now, leeway: leeway)
    }
}

/// 自定义 HTTP 凭证在 vault 密文里存的内容（配置 + 上次抓取的 token 缓存）。
public struct CustomHTTPStoredState: Codable, Equatable, Hashable, Sendable {
    public var configuration: CustomHTTPCredentialConfig
    public var cachedToken: CustomHTTPCachedToken?

    public init(configuration: CustomHTTPCredentialConfig = CustomHTTPCredentialConfig(), cachedToken: CustomHTTPCachedToken? = nil) {
        self.configuration = configuration
        self.cachedToken = cachedToken
    }
}

/// 自定义 HTTP 凭证端点的 SSRF 限制：只允许 http/https 且 host 必须是 loopback（127.0.0.1 / localhost / [::1]）。
public enum LoopbackEndpointPolicy {
    public static let allowedSchemes: Set<String> = ["http", "https"]
    public static let allowedHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    public static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), allowedSchemes.contains(scheme) else { return false }
        guard let host = url.host?.lowercased(), allowedHosts.contains(host) else { return false }
        return true
    }

    /// 校验原始地址串；通过返回 nil，否则返回中文原因。
    public static func validationError(for raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "端点不能为空" }
        guard let components = URLComponents(string: trimmed) else {
            return "端点不是合法地址"
        }
        guard let scheme = components.scheme?.lowercased(), allowedSchemes.contains(scheme) else {
            return "端点只允许 http/https 协议"
        }
        guard let host = components.host?.lowercased(), allowedHosts.contains(host), !host.isEmpty else {
            return "自定义 HTTP 凭证端点只允许本机回环地址（127.0.0.1 / localhost / [::1]），不接受「\(components.host ?? "")」"
        }
        return nil
    }
}

/// 自定义 HTTP 凭证提供者错误（文案不含响应体 / token / 密钥）。
public enum CustomHTTPCredentialError: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String)
    case requestFailed(String)
    case unexpectedStatus(Int)
    case responseTooLarge(limit: Int)
    case invalidJSON
    case tokenNotFound(jsonPath: String)
    case invalidExpiry(field: String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            return "自定义 HTTP 凭证配置有误：\(message)"
        case .requestFailed(let detail):
            return "请求本地凭证端点失败：\(detail)"
        case .unexpectedStatus(let code):
            return "本地凭证端点返回 HTTP \(code)"
        case .responseTooLarge(let limit):
            return "本地凭证端点响应体超过上限（\(limit) 字节）"
        case .invalidJSON:
            return "本地凭证端点返回的不是合法 JSON"
        case .tokenNotFound(let path):
            return "本地凭证端点响应里没有找到 token（JSONPath：\(path)）"
        case .invalidExpiry(let field):
            return "本地凭证端点响应的过期字段无法解析：\(field)"
        }
    }
}

/// 自定义 HTTP 凭证抓取器：请求本机端点（超时 5 秒、只 loopback、响应上限 1 MB），用 JSONPath 取 token 与过期时间。
public final class CustomHTTPCredentialFetcher: @unchecked Sendable {
    public static let defaultTimeout: TimeInterval = 5
    public static let defaultMaxResponseBytes = 1_048_576

    public let transport: CredentialHTTPTransport
    public let clock: @Sendable () -> Date
    public let maxResponseBytes: Int
    public let timeout: TimeInterval

    public init(
        transport: @escaping CredentialHTTPTransport = CredentialHTTP.urlSessionTransport(timeout: 5),
        clock: @escaping @Sendable () -> Date = { Date() },
        maxResponseBytes: Int = CustomHTTPCredentialFetcher.defaultMaxResponseBytes,
        timeout: TimeInterval = CustomHTTPCredentialFetcher.defaultTimeout
    ) {
        self.transport = transport
        self.clock = clock
        self.maxResponseBytes = maxResponseBytes
        self.timeout = timeout
    }

    /// 构造将要发出的 `URLRequest`（独立暴露便于单测断言模板展开 / 头）。
    public func makeRequest(configuration: CustomHTTPCredentialConfig) throws -> URLRequest {
        if let issue = configuration.validationError {
            throw CustomHTTPCredentialError.invalidConfiguration(issue)
        }
        let raw = configuration.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), LoopbackEndpointPolicy.isAllowed(url) else {
            throw CustomHTTPCredentialError.invalidConfiguration("端点只允许本机回环地址（127.0.0.1 / localhost / [::1]）")
        }
        var request = URLRequest(url: url)
        request.httpMethod = configuration.method.rawValue
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        var hasAccept = false
        for header in configuration.headers {
            let name = header.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let value = CustomHTTPCredentialConfig.expandTemplate(header.value, variables: configuration.variables)
            if let issue = HTTPHeaderValidation.issue(name: name, value: value) {
                throw CustomHTTPCredentialError.invalidConfiguration("请求头「\(HTTPHeaderValidation.safeDisplay(name))」不合法：\(issue)")
            }
            if name.caseInsensitiveCompare("Accept") == .orderedSame { hasAccept = true }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if !hasAccept {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if let body = configuration.body {
            let expanded = CustomHTTPCredentialConfig.expandTemplate(body, variables: configuration.variables)
            if !expanded.isEmpty {
                request.httpBody = Data(expanded.utf8)
            }
        }
        return request
    }

    /// 拉取一次 token（不读写 vault；缓存策略由调用方 / `CredentialTokenService` 决定）。
    public func fetchToken(configuration: CustomHTTPCredentialConfig, now: Date? = nil) async throws -> CustomHTTPCachedToken {
        let request = try makeRequest(configuration: configuration)
        let fetchTime = now ?? clock()
        let response: CredentialEndpointResponse
        do {
            response = try await transport(request)
        } catch let error as CredentialTransportError {
            switch error {
            case .responseTooLarge(let limit):
                throw CustomHTTPCredentialError.responseTooLarge(limit: limit)
            case .invalidResponse:
                throw CustomHTTPCredentialError.requestFailed("无法识别的响应")
            case .transportFailed(let detail):
                throw CustomHTTPCredentialError.requestFailed(detail)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CustomHTTPCredentialError.requestFailed(error.localizedDescription)
        }
        guard (200...299).contains(response.statusCode) else {
            throw CustomHTTPCredentialError.unexpectedStatus(response.statusCode)
        }
        if response.body.count > maxResponseBytes {
            throw CustomHTTPCredentialError.responseTooLarge(limit: maxResponseBytes)
        }
        guard let text = String(data: response.body, encoding: .utf8),
              let root = JSONPathValue.parse(text) else {
            throw CustomHTTPCredentialError.invalidJSON
        }
        let tokenPath = configuration.tokenJSONPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenValues: [JSONPathValue]
        do {
            tokenValues = try JSONPath.values(at: tokenPath, in: root)
        } catch {
            throw CustomHTTPCredentialError.invalidConfiguration("Token JSONPath 无效：\((error as? JSONPathError)?.message ?? "语法错误")")
        }
        guard let token = tokenValues.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            throw CustomHTTPCredentialError.tokenNotFound(jsonPath: tokenPath)
        }
        let expiresAt = try Self.resolveExpiresAt(configuration: configuration, root: root, now: fetchTime)
        var extraHeaders: [String: String] = [:]
        for mapping in configuration.extraHeaderMappings {
            let name = mapping.headerName.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = mapping.jsonPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !path.isEmpty else { continue }
            guard let value = JSONPath.firstValue(at: path, in: root)?.stringValue,
                  !value.isEmpty else { continue }
            if HTTPHeaderValidation.issue(name: name, value: value) == nil {
                extraHeaders[name] = value
            }
        }
        return CustomHTTPCachedToken(
            accessToken: token,
            expiresAt: expiresAt,
            fetchedAt: fetchTime,
            extraHeaders: extraHeaders
        )
    }

    static func resolveExpiresAt(
        configuration: CustomHTTPCredentialConfig,
        root: JSONPathValue,
        now: Date
    ) throws -> Date? {
        if let rawPath = configuration.expiresAtJSONPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty {
            guard let value = JSONPath.firstValue(at: rawPath, in: root) else {
                throw CustomHTTPCredentialError.invalidExpiry(field: rawPath)
            }
            return try parseAbsoluteExpiry(value, field: rawPath)
        }
        if let rawPath = configuration.expiresInJSONPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty {
            guard let value = JSONPath.firstValue(at: rawPath, in: root) else {
                throw CustomHTTPCredentialError.invalidExpiry(field: rawPath)
            }
            let seconds: Double?
            switch value {
            case .number(let number):
                seconds = number
            case .string(let text):
                seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
            default:
                seconds = nil
            }
            guard let seconds, seconds.isFinite, seconds >= 0 else {
                throw CustomHTTPCredentialError.invalidExpiry(field: rawPath)
            }
            return now.addingTimeInterval(seconds)
        }
        return nil
    }

    /// 绝对过期时间：数值按 Unix 秒（`> 1e11` 视为毫秒）；字符串按 ISO8601 或数字。
    static func parseAbsoluteExpiry(_ value: JSONPathValue, field: String) throws -> Date {
        switch value {
        case .number(let number):
            return try unixTimestamp(number, field: field)
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let number = Double(trimmed) {
                return try unixTimestamp(number, field: field)
            }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: trimmed) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: trimmed) { return date }
            let plain = DateFormatter()
            plain.locale = Locale(identifier: "en_US_POSIX")
            plain.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            plain.timeZone = TimeZone(secondsFromGMT: 0)
            if let date = plain.date(from: trimmed) { return date }
            throw CustomHTTPCredentialError.invalidExpiry(field: field)
        default:
            throw CustomHTTPCredentialError.invalidExpiry(field: field)
        }
    }

    private static func unixTimestamp(_ number: Double, field: String) throws -> Date {
        guard number.isFinite, number >= 0 else {
            throw CustomHTTPCredentialError.invalidExpiry(field: field)
        }
        let seconds = number > 100_000_000_000 ? number / 1000 : number
        return Date(timeIntervalSince1970: seconds)
    }
}
